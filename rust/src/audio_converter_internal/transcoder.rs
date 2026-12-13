use ffmpeg::util::mathematics::{rescale::TIME_BASE, Rescale};
use ffmpeg::{codec, filter, format, frame, media, Dictionary};
use ffmpeg_core::ffmpeg;

use super::common::ensure_ffmpeg_initialized;
use super::debug::{
    codec_context_bit_rate, debug_frame_limit, debug_packet_limit, describe_audio_frame,
    describe_channel_layout, describe_packet, push_log_line,
};
use super::formats::{
    codec_spec_for_format, encoder_quality_for_bitrate, normalize_path, output_bitrate_mode,
    output_channel_layout, output_format_key, output_sample_format, output_sample_rate,
    uses_lossy_bitrate_controls,
};
use crate::api::audio_converter::models::{
    emit_conversion_event, AndroidConvertRequest, AndroidConvertResult, ConversionEvent,
    ConversionFailure,
};
use crate::frb_generated::StreamSink;

struct Transcoder<'a> {
    input_path: String,
    stream_index: usize,
    output_stream_index: usize,
    output_format_key: String,
    filter: filter::Graph,
    decoder: codec::decoder::Audio,
    encoder: codec::encoder::Audio,
    decoder_time_base: ffmpeg::Rational,
    encoder_time_base: ffmpeg::Rational,
    out_time_base: ffmpeg::Rational,
    debug_log: String,
    input_packet_logs: usize,
    decoded_frame_logs: usize,
    filtered_frame_logs: usize,
    encoded_packet_logs: usize,
    input_duration_us: Option<i64>,
    input_sample_rate: u32,
    decoded_sample_count: u64,
    trim_start_sample: u64,
    trim_start_us: i64,
    trim_end_sample: Option<u64>,
    progress_sink: Option<&'a StreamSink<String>>,
    last_reported_position_us: Option<i64>,
    last_reported_fraction: f64,
    progress_debug_logs: usize,
    progress_emit_logs: usize,
}

const PROGRESS_EMIT_INTERVAL_US: i64 = 100_000;
const PROGRESS_EMIT_FRACTION_STEP: f64 = 0.002;

fn resolve_trim_bounds_ms(
    start_ms: Option<i64>,
    end_ms: Option<i64>,
) -> Result<(Option<i64>, Option<i64>), String> {
    let normalized_start = start_ms.map(|ms| ms.max(0));
    if let Some(end) = end_ms {
        let effective_start = normalized_start.unwrap_or(0);
        if end <= effective_start {
            return Err("invalid trim range: endMs must be greater than startMs".to_string());
        }
    }
    Ok((normalized_start.filter(|&ms| ms > 0), end_ms))
}

fn ms_to_sample_index(ms: i64, sample_rate: u32) -> Option<u64> {
    if ms <= 0 || sample_rate == 0 {
        return None;
    }
    let samples = (ms as u128).saturating_mul(u128::from(sample_rate)) / 1000;
    Some(samples.min(u128::from(u64::MAX)) as u64)
}

fn slice_audio_frame(
    src: &frame::Audio,
    start_sample: usize,
    len: usize,
) -> Result<frame::Audio, String> {
    let total_samples = src.samples();
    if start_sample.saturating_add(len) > total_samples {
        return Err(format!(
            "slice_audio_frame out of bounds: start={start_sample} len={len} total={total_samples}"
        ));
    }
    let sample_fmt = src.format();
    let bps = sample_fmt.bytes();
    if bps == 0 {
        return Err(format!("unsupported sample format for slicing: {}", sample_fmt.name()));
    }
    let channel_layout = if src.channel_layout().is_empty() {
        ffmpeg::ChannelLayout::default(i32::from(src.channels()))
    } else {
        src.channel_layout()
    };

    let mut dst = frame::Audio::new(sample_fmt, len, channel_layout);
    dst.set_rate(src.rate());

    if src.is_planar() {
        let planes = src.planes();
        let copy_bytes = len * bps;
        let start_byte = start_sample * bps;
        for plane in 0..planes {
            let src_plane = src.data(plane);
            let dst_plane = dst.data_mut(plane);
            if src_plane.len() < start_byte + copy_bytes || dst_plane.len() < copy_bytes {
                return Err("planar audio frame buffer smaller than expected".to_string());
            }
            dst_plane[..copy_bytes]
                .copy_from_slice(&src_plane[start_byte..start_byte + copy_bytes]);
        }
    } else {
        let channels = usize::from(src.channels().max(1));
        let stride = bps * channels;
        let copy_bytes = len * stride;
        let start_byte = start_sample * stride;
        let src_data = src.data(0);
        let dst_data = dst.data_mut(0);
        if src_data.len() < start_byte + copy_bytes || dst_data.len() < copy_bytes {
            return Err("packed audio frame buffer smaller than expected".to_string());
        }
        dst_data[..copy_bytes].copy_from_slice(&src_data[start_byte..start_byte + copy_bytes]);
    }

    Ok(dst)
}

fn build_transcoder<'a>(
    ictx: &mut format::context::Input,
    octx: &mut format::context::Output,
    request: &AndroidConvertRequest,
    progress_sink: Option<&'a StreamSink<String>>,
) -> Result<Transcoder<'a>, String> {
    let input_stream = ictx
        .streams()
        .best(media::Type::Audio)
        .ok_or_else(|| "could not find an audio stream in the input file".to_string())?;

    let context = codec::context::Context::from_parameters(input_stream.parameters())
        .map_err(|error| error.to_string())?;
    let mut decoder = context
        .decoder()
        .audio()
        .map_err(|error| error.to_string())?;
    decoder
        .set_parameters(input_stream.parameters())
        .map_err(|error| error.to_string())?;
    // Keep decoder timestamp interpretation explicit so frame timestamps can be
    // traced back to the packet time base we feed into the decoder.
    let decoder_time_base = decoder.time_base();
    decoder.set_packet_time_base(decoder_time_base);

    let output_format_key = output_format_key(&request.output_format);
    let codec_spec = codec_spec_for_format(&output_format_key, request.aac_encoder.as_deref())
        .ok_or_else(|| format!("unsupported output format: {}", request.output_format))?;
    let codec = codec_spec.find().ok_or_else(|| {
        format!(
            "encoder not available for output format: {}",
            request.output_format
        )
    })?;

    let global_header = octx
        .format()
        .flags()
        .contains(format::flag::Flags::GLOBAL_HEADER);

    let mut stream = octx.add_stream(codec).map_err(|error| error.to_string())?;
    let context = codec::context::Context::from_parameters(stream.parameters())
        .map_err(|error| error.to_string())?;
    let mut encoder = context
        .encoder()
        .audio()
        .map_err(|error| error.to_string())?;

    let sample_rate = output_sample_rate(&output_format_key, request.sample_rate, decoder.rate());
    let channel_layout = output_channel_layout(
        request.channels,
        decoder.channel_layout(),
        decoder.channels(),
        Some(&codec),
    );
    let sample_format = output_sample_format(&codec, decoder.format());

    if global_header {
        encoder.set_flags(codec::flag::Flags::GLOBAL_HEADER);
    }

    encoder.set_rate(sample_rate as i32);
    encoder.set_channel_layout(channel_layout);
    unsafe {
        (*encoder.as_mut_ptr()).ch_layout.nb_channels = channel_layout.channels();
    }
    encoder.set_format(sample_format);
    encoder.set_time_base((1, sample_rate as i32));
    let is_vbr = matches!(output_bitrate_mode(request), Some("vbr"));
    if uses_lossy_bitrate_controls(&output_format_key) {
        if !is_vbr || output_format_key == "opus" {
            encoder.set_bit_rate(
                request
                    .bit_rate
                    .map(|bit_rate| bit_rate as usize)
                    .unwrap_or_else(|| decoder.bit_rate()),
            );
        }

        if is_vbr && output_format_key != "opus" {
            let is_fdkaac = request.aac_encoder.as_deref() == Some("fdkaac")
                && (output_format_key == "aac"
                    || output_format_key == "m4a"
                    || output_format_key == "m4b"
                    || output_format_key == "caf");

            if !is_fdkaac {
                encoder.set_flags(codec::flag::Flags::QSCALE);
                if let Some(bit_rate) = request.bit_rate {
                    const FF_QP2LAMBDA: i32 = 118;
                    match output_format_key.as_str() {
                        "mp3" => {
                            let quality = if bit_rate <= 128_000 {
                                6
                            } else if bit_rate <= 192_000 {
                                4
                            } else if bit_rate <= 256_000 {
                                2
                            } else {
                                0
                            };
                            encoder.set_quality(quality);
                        }
                        "aac" | "m4a" | "m4b" | "caf" => {
                            let q_val = if bit_rate <= 128_000 {
                                0.8
                            } else if bit_rate <= 192_000 {
                                1.2
                            } else if bit_rate <= 256_000 {
                                1.6
                            } else {
                                2.0
                            };
                            let q = (q_val * FF_QP2LAMBDA as f64).round() as usize;
                            encoder.set_quality(q);
                        }
                        "ogg" => {
                            let q_val = if bit_rate <= 128_000 {
                                0.3
                            } else if bit_rate <= 192_000 {
                                0.6
                            } else if bit_rate <= 256_000 {
                                0.8
                            } else {
                                1.0
                            };
                            let q = (q_val * FF_QP2LAMBDA as f64).round() as usize;
                            encoder.set_quality(q);
                        }
                        _ => {}
                    }
                }
            }
        }
    }

    let mut options = Dictionary::new();
    if output_format_key == "opus" && is_vbr {
        options.set("vbr", "on");
    }
    if (output_format_key == "aac"
        || output_format_key == "m4a"
        || output_format_key == "m4b"
        || output_format_key == "caf")
        && is_vbr
        && request.aac_encoder.as_deref() == Some("fdkaac")
    {
        if let Some(bit_rate) = request.bit_rate {
            let vbr_mode = if bit_rate <= 128_000 {
                "3"
            } else if bit_rate <= 192_000 {
                "4"
            } else {
                "5"
            };
            options.set("vbr", vbr_mode);
        } else {
            options.set("vbr", "4");
        }
    }

    let encoder = encoder
        .open_as_with(codec, options)
        .map_err(|error| error.to_string())?;
    stream.set_time_base((1, sample_rate as i32));
    stream.set_parameters(&encoder);

    let input_sample_rate = decoder.rate();
    let (trim_start_ms, trim_end_ms) = resolve_trim_bounds_ms(request.start_ms, request.end_ms)?;
    let trim_start_sample = trim_start_ms
        .and_then(|ms| ms_to_sample_index(ms, input_sample_rate))
        .unwrap_or(0);
    let trim_end_sample = trim_end_ms.and_then(|ms| ms_to_sample_index(ms, input_sample_rate));
    let trim_start_us = trim_start_ms.map(|ms| ms.saturating_mul(1000)).unwrap_or(0);
    let trim_end_us = trim_end_ms.map(|ms| ms.saturating_mul(1000));

    let filter = build_filter_graph(&decoder, &encoder)?;
    let encoder_time_base = encoder.time_base();
    let out_time_base = stream.time_base();
    let raw_input_duration_us = match ictx.duration() {
        duration if duration > 0 => Some(duration),
        _ => match input_stream.duration() {
            duration if duration > 0 => Some(duration.rescale(input_stream.time_base(), TIME_BASE)),
            _ => None,
        },
    };
    let input_duration_us = match (trim_end_us, raw_input_duration_us) {
        (Some(end_us), _) => Some((end_us - trim_start_us).max(0)),
        (None, Some(total_us)) if trim_start_us > 0 => Some((total_us - trim_start_us).max(0)),
        _ => raw_input_duration_us,
    };
    let mut debug_log = String::new();
    push_log_line(
        &mut debug_log,
        format!(
            "request input={} output={} format={} sampleRate={:?} channels={:?} bitRate={:?} bitRateMode={:?}",
            request.input_path,
            request.output_path,
            request.output_format,
            request.sample_rate,
            request.channels,
            request.bit_rate,
            request.bit_rate_mode
        ),
    );
    push_log_line(
        &mut debug_log,
        format!(
            "decoder stream_index={} stream_time_base={} codec_time_base={} packet_time_base={} stream_start_time={} stream_duration={} container_duration_us={:?} resolved_duration_us={:?} rate={} format={} layout={} decoder_channels={} bit_rate={}",
            input_stream.index(),
            input_stream.time_base(),
            decoder.time_base(),
            decoder.packet_time_base(),
            input_stream.start_time(),
            input_stream.duration(),
            match ictx.duration() {
                duration if duration > 0 => Some(duration),
                _ => None,
            },
            input_duration_us,
            decoder.rate(),
            decoder.format().name(),
            describe_channel_layout(decoder.channel_layout()),
            decoder.channels(),
            decoder.bit_rate()
        ),
    );
    push_log_line(
        &mut debug_log,
        format!(
            "encoder codec={} time_base={} rate={} format={} layout={} frame_size={} bit_rate={}",
            codec.name(),
            encoder.time_base(),
            encoder.rate(),
            encoder.format().name(),
            describe_channel_layout(encoder.channel_layout()),
            encoder.frame_size(),
            codec_context_bit_rate(&encoder)
        ),
    );
    push_log_line(&mut debug_log, "filter_graph:");
    push_log_line(&mut debug_log, filter.dump());

    Ok(Transcoder {
        stream_index: input_stream.index(),
        output_stream_index: stream.index(),
        output_format_key,
        filter,
        decoder,
        encoder,
        decoder_time_base,
        encoder_time_base,
        out_time_base,
        debug_log,
        input_packet_logs: 0,
        decoded_frame_logs: 0,
        filtered_frame_logs: 0,
        encoded_packet_logs: 0,
        input_path: request.input_path.clone(),
        input_duration_us,
        input_sample_rate,
        decoded_sample_count: 0,
        trim_start_sample,
        trim_start_us,
        trim_end_sample,
        progress_sink,
        last_reported_position_us: None,
        last_reported_fraction: -1.0,
        progress_debug_logs: 0,
        progress_emit_logs: 0,
    })
}

fn build_filter_graph(
    decoder: &codec::decoder::Audio,
    encoder: &codec::encoder::Audio,
) -> Result<filter::Graph, String> {
    let decoder_channel_layout = if decoder.channel_layout().is_empty() {
        ffmpeg::ChannelLayout::default(i32::from(decoder.channels()))
    } else {
        decoder.channel_layout()
    };
    let mut graph = filter::Graph::new();
    let args = format!(
        "time_base={}:sample_rate={}:sample_fmt={}:channel_layout=0x{:x}",
        decoder.time_base(),
        decoder.rate(),
        decoder.format().name(),
        decoder_channel_layout.bits()
    );

    graph
        .add(
            &filter::find("abuffer").ok_or_else(|| "abuffer filter not available".to_string())?,
            "in",
            &args,
        )
        .map_err(|error| error.to_string())?;
    graph
        .add(
            &filter::find("abuffersink")
                .ok_or_else(|| "abuffersink filter not available".to_string())?,
            "out",
            "",
        )
        .map_err(|error| error.to_string())?;

    graph
        .output("in", 0)
        .map_err(|error| error.to_string())?
        .input("out", 0)
        .map_err(|error| error.to_string())?
        .parse(&format!(
            "aformat=sample_fmts={}:sample_rates={}:channel_layouts=0x{:x}",
            encoder.format().name(),
            encoder.rate(),
            encoder.channel_layout().bits()
        ))
        .map_err(|error| error.to_string())?;
    graph.validate().map_err(|error| error.to_string())?;

    if let Some(codec) = encoder.codec() {
        if !codec
            .capabilities()
            .contains(ffmpeg::codec::capabilities::Capabilities::VARIABLE_FRAME_SIZE)
        {
            graph
                .get("out")
                .ok_or_else(|| "missing filter sink".to_string())?
                .sink()
                .set_frame_size(encoder.frame_size());
        }
    }

    Ok(graph)
}

impl<'a> Transcoder<'a> {
    fn position_from_samples(&self, sample_count: u64) -> Option<i64> {
        let rate = self.input_sample_rate;
        if rate == 0 {
            return None;
        }

        let micros = (sample_count as i128).saturating_mul(1_000_000_i128) / i128::from(rate);
        Some(micros.clamp(i128::from(i64::MIN), i128::from(i64::MAX)) as i64)
    }

    fn fallback_position_us(&self, decoded_samples: usize) -> Option<i64> {
        self.position_from_samples(
            self.decoded_sample_count
                .saturating_add(decoded_samples as u64),
        )
    }

    fn log_progress_decision(
        &mut self,
        frame_timestamp: Option<i64>,
        frame_position_us: Option<i64>,
        sample_position_us: Option<i64>,
        chosen_position_us: Option<i64>,
        chosen_source: &str,
        total_duration_us: Option<i64>,
    ) {
        if self.progress_debug_logs >= debug_frame_limit() {
            return;
        }

        push_log_line(
            &mut self.debug_log,
            format!(
                "progress_debug[{}] frame_timestamp={} frame_position_us={:?} sample_position_us={:?} chosen_position_us={:?} source={} total_duration_us={:?} decoded_sample_count={} last_reported_position_us={:?}",
                self.progress_debug_logs,
                frame_timestamp
                    .map(|value| value.to_string())
                    .unwrap_or_else(|| "none".to_string()),
                frame_position_us,
                sample_position_us,
                chosen_position_us,
                chosen_source,
                total_duration_us,
                self.decoded_sample_count,
                self.last_reported_position_us,
            ),
        );
        self.progress_debug_logs += 1;
    }

    fn emit_progress(
        &mut self,
        current_position_us: Option<i64>,
        message: Option<String>,
        force: bool,
    ) {
        let total_duration_us = self.input_duration_us;
        let current_file_progress = match (current_position_us, total_duration_us) {
            (Some(position), Some(total)) if total > 0 => {
                Some((position as f64 / total as f64).clamp(0.0, 1.0))
            }
            _ => None,
        };

        let should_emit = force
            || match (current_position_us, self.last_reported_position_us) {
                (Some(position), Some(last)) => position - last >= PROGRESS_EMIT_INTERVAL_US,
                (Some(_), None) => true,
                (None, None) => force,
                _ => false,
            }
            || match current_file_progress {
                Some(progress) => {
                    self.last_reported_fraction < 0.0
                        || (progress - self.last_reported_fraction).abs()
                            >= PROGRESS_EMIT_FRACTION_STEP
                }
                None => force,
            };

        if !should_emit {
            return;
        }

        if let Some(position) = current_position_us {
            self.last_reported_position_us = Some(position);
        }
        if let Some(progress) = current_file_progress {
            self.last_reported_fraction = progress;
        }

        if self.progress_emit_logs < debug_frame_limit() {
            push_log_line(
                &mut self.debug_log,
                format!(
                    "progress_emit[{}] position_us={:?} progress={:?} message={:?} force={} last_position_us={:?} last_fraction={}",
                    self.progress_emit_logs,
                    current_position_us,
                    current_file_progress,
                    message,
                    force,
                    self.last_reported_position_us,
                    self.last_reported_fraction,
                ),
            );
            self.progress_emit_logs += 1;
        }

        emit_conversion_event(
            self.progress_sink,
            &ConversionEvent::progress(
                0,
                1,
                self.input_path.clone(),
                current_file_progress,
                current_position_us,
                total_duration_us,
                message,
            ),
        );
    }

    fn report_stage(&mut self, message: impl Into<String>) {
        self.emit_progress(None, Some(message.into()), true);
    }

    fn finish_debug_log(mut self) -> String {
        push_log_line(
            &mut self.debug_log,
            format!(
                "summary inputPacketsLogged={} decodedFramesLogged={} filteredFramesLogged={} encodedPacketsLogged={}",
                self.input_packet_logs,
                self.decoded_frame_logs,
                self.filtered_frame_logs,
                self.encoded_packet_logs
            ),
        );
        self.debug_log
    }

    fn send_packet_to_decoder(&mut self, packet: &ffmpeg::Packet) -> Result<(), String> {
        if self.input_packet_logs < debug_packet_limit() {
            push_log_line(
                &mut self.debug_log,
                format!(
                    "input_packet[{}] tb={} {}",
                    self.input_packet_logs,
                    self.decoder_time_base,
                    describe_packet(packet)
                ),
            );
            self.input_packet_logs += 1;
        }
        self.decoder
            .send_packet(packet)
            .map_err(|error| error.to_string())
    }

    fn send_eof_to_decoder(&mut self) -> Result<(), String> {
        self.decoder.send_eof().map_err(|error| error.to_string())
    }

    fn send_eof_to_encoder(&mut self) -> Result<(), String> {
        self.encoder.send_eof().map_err(|error| error.to_string())
    }

    fn reached_trim_end(&self) -> bool {
        self.trim_end_sample
            .is_some_and(|end| self.decoded_sample_count >= end)
    }

    fn receive_and_process_decoded_frames(
        &mut self,
        octx: &mut format::context::Output,
    ) -> Result<bool, String> {
        if self.reached_trim_end() {
            return Ok(false);
        }
        let mut decoded = frame::Audio::empty();
        loop {
            match self.decoder.receive_frame(&mut decoded) {
                Ok(()) => {
                    let frame_timestamp = decoded.timestamp();
                    decoded.set_pts(frame_timestamp);
                    let frame_position_us = frame_timestamp
                        .map(|value| value.rescale(self.decoder_time_base, TIME_BASE));
                    let sample_position_us = self.fallback_position_us(decoded.samples());
                    let (current_position_us, position_source) =
                        match (frame_position_us, sample_position_us) {
                            (Some(frame), Some(sample)) if frame >= 0 => {
                                (Some(frame.max(sample)), "frame_or_sample_max")
                            }
                            (Some(frame), _) if frame >= 0 => (Some(frame), "frame_timestamp"),
                            (_, Some(sample)) => (Some(sample), "sample_fallback"),
                            (Some(frame), _) => (Some(frame), "negative_frame_timestamp"),
                            _ => (None, "missing"),
                        };
                    let relative_position_us =
                        current_position_us.map(|pos| (pos - self.trim_start_us).max(0));
                    if self.decoded_frame_logs < debug_frame_limit() {
                        push_log_line(
                            &mut self.debug_log,
                            format!(
                                "decoded_frame[{}] {}",
                                self.decoded_frame_logs,
                                describe_audio_frame(&decoded)
                            ),
                        );
                        self.decoded_frame_logs += 1;
                    }
                    self.log_progress_decision(
                        frame_timestamp,
                        frame_position_us,
                        sample_position_us,
                        relative_position_us,
                        position_source,
                        self.input_duration_us,
                    );
                    self.emit_progress(
                        relative_position_us,
                        Some("Transcoding audio".to_string()),
                        false,
                    );
                    let frame_samples = decoded.samples();
                    let frame_start_sample = self.decoded_sample_count;
                    let frame_end_sample = frame_start_sample.saturating_add(frame_samples as u64);
                    self.decoded_sample_count = frame_end_sample;

                    let has_trim = self.trim_start_sample > 0 || self.trim_end_sample.is_some();
                    if has_trim {
                        let trim_start = self.trim_start_sample;
                        let trim_end = self.trim_end_sample.unwrap_or(u64::MAX);

                        if frame_end_sample <= trim_start {
                            continue;
                        }
                        if frame_start_sample >= trim_end {
                            return Ok(false);
                        }

                        let keep_start = trim_start.saturating_sub(frame_start_sample) as usize;
                        let keep_end = (trim_end.min(frame_end_sample) - frame_start_sample) as usize;
                        let keep_len = keep_end.saturating_sub(keep_start);
                        if keep_len == 0 {
                            if self.reached_trim_end() {
                                return Ok(false);
                            }
                            continue;
                        }

                        let rel_pts = if self.input_sample_rate > 0 {
                            let rel_samples = (frame_start_sample + keep_start as u64)
                                .saturating_sub(trim_start) as i64;
                            Some(rel_samples.rescale(
                                ffmpeg::Rational::new(1, self.input_sample_rate as i32),
                                self.decoder_time_base,
                            ))
                        } else {
                            frame_timestamp
                        };

                        if keep_start == 0 && keep_len == frame_samples {
                            decoded.set_pts(rel_pts);
                            self.add_frame_to_filter(&decoded)?;
                        } else {
                            let mut sliced = slice_audio_frame(&decoded, keep_start, keep_len)?;
                            sliced.set_pts(rel_pts);
                            self.add_frame_to_filter(&sliced)?;
                        }
                        self.get_and_process_filtered_frames(octx)?;
                        if self.reached_trim_end() {
                            return Ok(false);
                        }
                    } else {
                        self.add_frame_to_filter(&decoded)?;
                        self.get_and_process_filtered_frames(octx)?;
                    }
                }
                Err(error) if matches!(error, ffmpeg::Error::Other { errno } if errno == ffmpeg::util::error::EAGAIN) =>
                {
                    break;
                }
                Err(error) if error == ffmpeg::Error::Eof => {
                    return Ok(false);
                }
                Err(error) => {
                    if self.decoded_sample_count > 0 {
                        push_log_line(
                            &mut self.debug_log,
                            format!(
                                "Warning: Ignored decoder error near EOF (decoded samples: {}): {error}",
                                self.decoded_sample_count
                            ),
                        );
                        return Ok(false);
                    } else {
                        return Err(error.to_string());
                    }
                }
            }
        }

        Ok(true)
    }

    fn add_frame_to_filter(&mut self, frame: &frame::Audio) -> Result<(), String> {
        self.filter
            .get("in")
            .ok_or_else(|| "missing filter source".to_string())?
            .source()
            .add(frame)
            .map_err(|error| error.to_string())
    }

    fn flush_filter(&mut self) -> Result<(), String> {
        self.filter
            .get("in")
            .ok_or_else(|| "missing filter source".to_string())?
            .source()
            .flush()
            .map_err(|error| error.to_string())
    }

    fn get_and_process_filtered_frames(
        &mut self,
        octx: &mut format::context::Output,
    ) -> Result<(), String> {
        let mut filtered = frame::Audio::empty();
        loop {
            match self
                .filter
                .get("out")
                .ok_or_else(|| "missing filter sink".to_string())?
                .sink()
                .frame(&mut filtered)
            {
                Ok(()) => {
                    if self.filtered_frame_logs < debug_frame_limit() {
                        push_log_line(
                            &mut self.debug_log,
                            format!(
                                "filtered_frame[{}] {}",
                                self.filtered_frame_logs,
                                describe_audio_frame(&filtered)
                            ),
                        );
                        self.filtered_frame_logs += 1;
                    }
                    self.send_frame_to_encoder(&filtered)?;
                    self.receive_and_process_encoded_packets(octx)?;
                }
                Err(error) if matches!(error, ffmpeg::Error::Other { errno } if errno == ffmpeg::util::error::EAGAIN) =>
                {
                    break;
                }
                Err(error) if error == ffmpeg::Error::Eof => {
                    break;
                }
                Err(error) => return Err(error.to_string()),
            }
        }

        Ok(())
    }

    fn send_frame_to_encoder(&mut self, frame: &frame::Audio) -> Result<(), String> {
        self.encoder
            .send_frame(frame)
            .map_err(|error| error.to_string())
    }

    fn receive_and_process_encoded_packets(
        &mut self,
        octx: &mut format::context::Output,
    ) -> Result<(), String> {
        let mut encoded = ffmpeg::Packet::empty();
        loop {
            match self.encoder.receive_packet(&mut encoded) {
                Ok(()) => {
                    encoded.set_stream(self.output_stream_index);
                    if self.encoded_packet_logs < debug_packet_limit() {
                        push_log_line(
                            &mut self.debug_log,
                            format!(
                                "encoded_packet_before_rescale[{}] tb={} {}",
                                self.encoded_packet_logs,
                                self.encoder_time_base,
                                describe_packet(&encoded)
                            ),
                        );
                    }
                    encoded.rescale_ts(self.encoder_time_base, self.out_time_base);
                    if self.encoded_packet_logs < debug_packet_limit() {
                        push_log_line(
                            &mut self.debug_log,
                            format!(
                                "encoded_packet_after_rescale[{}] tb={} {}",
                                self.encoded_packet_logs,
                                self.out_time_base,
                                describe_packet(&encoded)
                            ),
                        );
                        self.encoded_packet_logs += 1;
                    }
                    if self.output_format_key == "flac" {
                        encoded
                            .write(octx)
                            .map_err(|error| format!("write_packet failed: {error}"))?;
                    } else {
                        encoded
                            .write_interleaved(octx)
                            .map_err(|error| format!("write_interleaved failed: {error}"))?;
                    }
                }
                Err(error) if matches!(error, ffmpeg::Error::Other { errno } if errno == ffmpeg::util::error::EAGAIN) =>
                {
                    break;
                }
                Err(error) if error == ffmpeg::Error::Eof => {
                    break;
                }
                Err(error) => return Err(format!("receive_packet failed: {error}")),
            }
        }

        Ok(())
    }
}

pub(crate) fn transcode_direct(
    request: &AndroidConvertRequest,
    progress_sink: Option<&StreamSink<String>>,
) -> Result<AndroidConvertResult, ConversionFailure> {
    ensure_ffmpeg_initialized().map_err(ConversionFailure::from)?;

    let _ = request.allow_fallback_to_ffmpeg.unwrap_or(true);
    let _ = request.extra_options.as_ref();
    let mut debug_log = String::new();
    push_log_line(
        &mut debug_log,
        format!(
            "request input={} output={} format={} sampleRate={:?} channels={:?} bitRate={:?} bitRateMode={:?}",
            request.input_path,
            request.output_path,
            request.output_format,
            request.sample_rate,
            request.channels,
            request.bit_rate,
            request.bit_rate_mode
        ),
    );

    let input_path = normalize_path(&request.input_path);
    let output_path = normalize_path(&request.output_path);
    if let Some(parent) = std::path::Path::new(&output_path).parent() {
        if !parent.as_os_str().is_empty() {
            std::fs::create_dir_all(parent).map_err(|error| {
                ConversionFailure::with_log(
                    format!("failed to create output directory: {error}"),
                    debug_log.clone(),
                )
            })?;
        }
    }

    if progress_sink.is_some() {
        emit_conversion_event(
            progress_sink,
            &ConversionEvent::progress(
                0,
                1,
                input_path.clone(),
                Some(0.0),
                Some(0),
                None,
                Some("Opening input file".to_string()),
            ),
        );
    }
    resolve_trim_bounds_ms(request.start_ms, request.end_ms).map_err(|error| {
        ConversionFailure::with_log(error, debug_log.clone())
    })?;

    push_log_line(
        &mut debug_log,
        format!("stage=open_input path={input_path}"),
    );
    let mut ictx = format::input(&input_path).map_err(|error| {
        ConversionFailure::with_log(format!("open_input failed: {error}"), debug_log.clone())
    })?;
    push_log_line(
        &mut debug_log,
        format!("stage=open_output path={output_path}"),
    );
    let result = transcode_with_open_input(
        &mut ictx,
        &output_path,
        request,
        progress_sink,
        &mut debug_log,
    );
    if result.is_err() {
        let _ = std::fs::remove_file(&output_path);
    }
    result
}

fn transcode_with_open_input(
    ictx: &mut format::context::Input,
    output_path: &str,
    request: &AndroidConvertRequest,
    progress_sink: Option<&StreamSink<String>>,
    debug_log: &mut String,
) -> Result<AndroidConvertResult, ConversionFailure> {
    let mut octx = format::output(output_path).map_err(|error| {
        ConversionFailure::with_log(format!("open_output failed: {error}"), debug_log.clone())
    })?;
    push_log_line(debug_log, "stage=build_transcoder");
    let mut transcoder =
        build_transcoder(ictx, &mut octx, request, progress_sink).map_err(|error| {
            ConversionFailure::with_log(
                format!("build_transcoder failed: {error}"),
                debug_log.clone(),
            )
        })?;

    octx.set_metadata(ictx.metadata().to_owned());
    push_log_line(&mut transcoder.debug_log, "stage=write_header");
    octx.write_header().map_err(|error| {
        ConversionFailure::with_log(
            format!("write_header failed: {error}"),
            transcoder.debug_log.clone(),
        )
    })?;
    transcoder.report_stage("Encoding audio");

    for (stream, mut packet) in ictx.packets() {
        if stream.index() == transcoder.stream_index {
            packet.rescale_ts(stream.time_base(), transcoder.decoder_time_base);
            if let Err(error) = transcoder.send_packet_to_decoder(&packet) {
                if transcoder.decoded_sample_count > 0 || transcoder.decoded_frame_logs > 0 {
                    push_log_line(
                        &mut transcoder.debug_log,
                        format!("warning: send_packet_to_decoder ignored non-fatal error: {error}"),
                    );
                    break;
                } else {
                    return Err(ConversionFailure::with_log(
                        format!("send_packet_to_decoder failed: {error}"),
                        transcoder.debug_log.clone(),
                    ));
                }
            }
            let should_continue = transcoder
                .receive_and_process_decoded_frames(&mut octx)
                .map_err(|error| {
                    ConversionFailure::with_log(
                        format!("receive_and_process_decoded_frames failed: {error}"),
                        transcoder.debug_log.clone(),
                    )
                })?;
            if !should_continue {
                break;
            }
        }
    }

    if !transcoder.reached_trim_end() {
        transcoder.send_eof_to_decoder().map_err(|error| {
            ConversionFailure::with_log(
                format!("send_eof_to_decoder failed: {error}"),
                transcoder.debug_log.clone(),
            )
        })?;
        let _ = transcoder
            .receive_and_process_decoded_frames(&mut octx)
            .map_err(|error| {
                ConversionFailure::with_log(
                    format!("drain_decoded_frames failed: {error}"),
                    transcoder.debug_log.clone(),
                )
            })?;
    }
    transcoder.flush_filter().map_err(|error| {
        ConversionFailure::with_log(
            format!("flush_filter failed: {error}"),
            transcoder.debug_log.clone(),
        )
    })?;
    transcoder
        .get_and_process_filtered_frames(&mut octx)
        .map_err(|error| {
            ConversionFailure::with_log(
                format!("process_filtered_frames failed: {error}"),
                transcoder.debug_log.clone(),
            )
        })?;
    transcoder.send_eof_to_encoder().map_err(|error| {
        ConversionFailure::with_log(
            format!("send_eof_to_encoder failed: {error}"),
            transcoder.debug_log.clone(),
        )
    })?;
    transcoder
        .receive_and_process_encoded_packets(&mut octx)
        .map_err(|error| {
            ConversionFailure::with_log(
                format!("drain_encoded_packets failed: {error}"),
                transcoder.debug_log.clone(),
            )
        })?;

    push_log_line(&mut transcoder.debug_log, "stage=write_trailer");
    octx.write_trailer().map_err(|error| {
        ConversionFailure::with_log(
            format!("write_trailer failed: {error}"),
            transcoder.debug_log.clone(),
        )
    })?;
    let raw_log = transcoder.finish_debug_log();

    Ok(AndroidConvertResult {
        success: true,
        command: None,
        output_path: Some(output_path.to_string()),
        engine: Some("rust-ffmpeg".to_string()),
        output_format: Some(output_format_key(&request.output_format)),
        error_code: None,
        error_message: None,
        stdout: None,
        stderr: None,
        raw_log: Some(raw_log),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    #[test]
    fn resolve_trim_bounds_rejects_inverted_range() {
        assert!(resolve_trim_bounds_ms(Some(5000), Some(5000)).is_err());
        assert!(resolve_trim_bounds_ms(Some(6000), Some(4000)).is_err());
        assert!(resolve_trim_bounds_ms(None, Some(0)).is_err());
    }

    #[test]
    fn resolve_trim_bounds_normalizes_negative_start() {
        assert_eq!(resolve_trim_bounds_ms(Some(-100), Some(2000)).unwrap(), (None, Some(2000)));
        assert_eq!(resolve_trim_bounds_ms(Some(1000), Some(2000)).unwrap(), (Some(1000), Some(2000)));
        assert_eq!(resolve_trim_bounds_ms(None, None).unwrap(), (None, None));
    }

    #[test]
    fn transcode_direct_trims_wav_to_flac_accurately() {
        let unique = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let temp_dir = std::env::temp_dir().join(format!("vynody_trim_test_{unique}"));
        std::fs::create_dir_all(&temp_dir).unwrap();
        let input_wav = temp_dir.join("input.wav");
        let output_flac = temp_dir.join("trimmed.flac");

        // Write a 2-second 44100Hz 16-bit stereo PCM WAV file.
        let sample_rate: u32 = 44_100;
        let channels: u16 = 2;
        let total_frames: u32 = sample_rate * 2;
        let data_bytes: u32 = total_frames * u32::from(channels) * 2;
        {
            let mut file = std::fs::File::create(&input_wav).unwrap();
            file.write_all(b"RIFF").unwrap();
            file.write_all(&(36 + data_bytes).to_le_bytes()).unwrap();
            file.write_all(b"WAVE").unwrap();
            file.write_all(b"fmt ").unwrap();
            file.write_all(&16u32.to_le_bytes()).unwrap();
            file.write_all(&1u16.to_le_bytes()).unwrap(); // PCM
            file.write_all(&channels.to_le_bytes()).unwrap();
            file.write_all(&sample_rate.to_le_bytes()).unwrap();
            file.write_all(&(sample_rate * u32::from(channels) * 2).to_le_bytes()).unwrap();
            file.write_all(&(channels * 2).to_le_bytes()).unwrap();
            file.write_all(&16u16.to_le_bytes()).unwrap();
            file.write_all(b"data").unwrap();
            file.write_all(&data_bytes.to_le_bytes()).unwrap();
            let mut pcm = Vec::with_capacity(data_bytes as usize);
            for i in 0..total_frames {
                let sample = ((i % 100) as i16) * 200;
                pcm.extend_from_slice(&sample.to_le_bytes());
                pcm.extend_from_slice(&sample.to_le_bytes());
            }
            file.write_all(&pcm).unwrap();
        }

        let request = AndroidConvertRequest {
            input_path: input_wav.to_string_lossy().to_string(),
            output_path: output_flac.to_string_lossy().to_string(),
            output_format: "flac".to_string(),
            sample_rate: None,
            channels: None,
            bit_rate: None,
            bit_rate_mode: None,
            aac_encoder: None,
            allow_fallback_to_ffmpeg: Some(true),
            extra_options: None,
            start_ms: Some(500),
            end_ms: Some(1500),
        };

        let result = transcode_direct(&request, None);
        assert!(result.is_ok(), "transcode_direct failed: {:?}", result.err());
        let ok = result.unwrap();
        assert!(ok.success);

        let meta = std::fs::metadata(&output_flac).unwrap();
        assert!(meta.len() > 0, "trimmed FLAC should be non-empty");

        let probe = format::input(&output_flac).unwrap();
        let duration_ms = probe.duration() / 1000;
        assert!(
            (900..=1100).contains(&duration_ms),
            "expected ~1000ms trimmed FLAC, got {duration_ms}ms"
        );

        let _ = std::fs::remove_dir_all(&temp_dir);
    }
}
