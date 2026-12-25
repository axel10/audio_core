use std::collections::VecDeque;
use std::path::Path;
use std::slice;
use std::time::Duration;

use ffmpeg::util::mathematics::{rescale::TIME_BASE, Rescale};
use ffmpeg::{codec, frame, media, software, util::format::sample::Type as SampleType};
use ffmpeg_next as ffmpeg;
use log::{error, info, warn};

use crate::{ensure_initialized, AudioProbe, Error, Result};

// DSD decoders expose a PCM-equivalent stream at the DSD clock rate divided
// by eight (for example, 352.8 kHz for DSD64). It must be low-pass filtered
// before downsampling; Rodio's output converter only discards samples.
// Target 176.4 kHz (or 192 kHz for 48k-family DSD), providing clean power-of-2
// integer decimation with FFmpeg polyphase filtering without 48kHz fractional artifacts.
pub const DSD_OUTPUT_SAMPLE_RATE_44K: u32 = 176_400;
pub const DSD_OUTPUT_SAMPLE_RATE_48K: u32 = 192_000;
pub const DSD_WAVEFORM_SAMPLE_RATE_44K: u32 = 11_025;
pub const DSD_WAVEFORM_SAMPLE_RATE_48K: u32 = 12_000;
const PENDING_SAMPLES_THRESHOLD: usize = 16_384;

fn is_dsd_codec(codec_id: ffmpeg::codec::Id) -> bool {
    matches!(
        codec_id,
        ffmpeg::codec::Id::DSD_LSBF
            | ffmpeg::codec::Id::DSD_MSBF
            | ffmpeg::codec::Id::DSD_LSBF_PLANAR
            | ffmpeg::codec::Id::DSD_MSBF_PLANAR
    )
}

fn is_again(error: &ffmpeg::Error) -> bool {
    matches!(
        *error,
        ffmpeg::Error::Other {
            errno,
        } if errno == ffmpeg::error::EAGAIN || errno == ffmpeg::error::EWOULDBLOCK
    )
}

fn input_duration(input: &ffmpeg::format::context::Input, sample_rate: u32) -> Option<Duration> {
    if input.duration() > 0 {
        return Some(Duration::from_micros(input.duration() as u64));
    }

    let stream = input.streams().best(media::Type::Audio)?;
    if stream.duration() <= 0 || sample_rate == 0 {
        return None;
    }

    let duration_us = stream.duration().rescale(stream.time_base(), TIME_BASE);
    (duration_us > 0).then(|| Duration::from_micros(duration_us as u64))
}

fn build_resampler(
    source_format: ffmpeg::format::Sample,
    source_layout: ffmpeg::ChannelLayout,
    source_rate: u32,
    target_format: ffmpeg::format::Sample,
    target_layout: ffmpeg::ChannelLayout,
    target_rate: u32,
) -> Result<software::resampling::Context> {
    software::resampler(
        (source_format, source_layout, source_rate),
        (target_format, target_layout, target_rate),
    )
    .map_err(Error::from)
}

fn frame_layout(frame: &frame::Audio) -> ffmpeg::ChannelLayout {
    if frame.channel_layout().is_empty() {
        ffmpeg::ChannelLayout::default(i32::from(frame.channels()))
    } else {
        frame.channel_layout()
    }
}

fn normalize_input_frame(frame: &mut frame::Audio, fallback_rate: u32) -> ffmpeg::ChannelLayout {
    let layout = frame_layout(frame);
    if frame.channel_layout().is_empty() {
        frame.set_channel_layout(layout);
    }
    if frame.rate() == 0 && fallback_rate != 0 {
        frame.set_rate(fallback_rate);
    }
    layout
}

pub struct AudioSource {
    probe: AudioProbe,
    input: ffmpeg::format::context::Input,
    stream_index: usize,
    decoder: codec::decoder::Audio,
    resampler: software::resampling::Context,
    source_format: ffmpeg::format::Sample,
    source_layout: ffmpeg::ChannelLayout,
    source_rate: u32,
    target_format: ffmpeg::format::Sample,
    target_layout: ffmpeg::ChannelLayout,
    target_rate: u32,
    resample_to_fixed_rate: bool,
    pending_samples: VecDeque<f32>,
    finished: bool,
}

unsafe impl Send for AudioSource {}

impl AudioSource {
    pub fn open(path: impl AsRef<Path>) -> Result<Self> {
        Self::open_with_options(path, false)
    }

    /// Opens an audio source configured for waveform envelope extraction.
    /// For DSD inputs, downsamples directly to 11.025 kHz / 12 kHz instead of
    /// 176.4 kHz / 192 kHz to dramatically reduce CPU and sample processing cost.
    pub fn open_for_waveform(path: impl AsRef<Path>) -> Result<Self> {
        Self::open_with_options(path, true)
    }

    fn open_with_options(path: impl AsRef<Path>, for_waveform: bool) -> Result<Self> {
        ensure_initialized()?;

        let path_ref = path.as_ref();
        let input = ffmpeg::format::input(path_ref).map_err(|e| {
            let err = Error::from(e);
            error!(
                "[ffmpeg_core][AudioSource] open format input failed for {:?}: {}",
                path_ref, err
            );
            err
        })?;
        let stream = input.streams().best(media::Type::Audio).ok_or_else(|| {
            warn!(
                "[ffmpeg_core][AudioSource] no audio stream found for {:?}",
                path_ref
            );
            Error::NoAudioStream
        })?;

        let stream_index = stream.index();
        let context =
            codec::context::Context::from_parameters(stream.parameters()).map_err(|e| {
                let err = Error::from(e);
                error!(
                    "[ffmpeg_core][AudioSource] codec context creation failed: {}",
                    err
                );
                err
            })?;
        let mut decoder = context.decoder().audio().map_err(|e| {
            let err = Error::from(e);
            error!(
                "[ffmpeg_core][AudioSource] decoder creation failed: {}",
                err
            );
            err
        })?;
        decoder.set_packet_time_base(stream.time_base());

        let source_layout = if decoder.channel_layout().is_empty() {
            ffmpeg::ChannelLayout::default(i32::from(decoder.channels()))
        } else {
            decoder.channel_layout()
        };
        let source_format = decoder.format();
        let source_rate = decoder.rate();
        if source_rate == 0 {
            return Err(Error::InvalidSampleRate);
        }
        let channel_count = source_layout.channels() as u16;
        if channel_count == 0 {
            return Err(Error::InvalidChannelCount);
        }

        let is_dsd = is_dsd_codec(decoder.id());
        let resample_to_fixed_rate = is_dsd;
        let target_format = ffmpeg::format::Sample::F32(SampleType::Packed);
        let target_layout = source_layout;
        let target_rate = if resample_to_fixed_rate {
            let is_48k_family = source_rate % 48_000 == 0 && source_rate % 44_100 != 0;
            if for_waveform {
                if is_48k_family {
                    DSD_WAVEFORM_SAMPLE_RATE_48K
                } else {
                    DSD_WAVEFORM_SAMPLE_RATE_44K
                }
            } else if is_48k_family {
                DSD_OUTPUT_SAMPLE_RATE_48K
            } else {
                DSD_OUTPUT_SAMPLE_RATE_44K
            }
        } else {
            source_rate
        };
        let resampler = build_resampler(
            source_format,
            source_layout,
            source_rate,
            target_format,
            target_layout,
            target_rate,
        )
        .map_err(|e| {
            error!(
                "[ffmpeg_core][AudioSource] resampler creation failed: {}",
                e
            );
            e
        })?;

        let total_duration = input_duration(&input, source_rate);
        let probe = AudioProbe {
            channels: channel_count,
            sample_rate: target_rate,
            total_duration,
            seekable: true,
            is_dsd,
        };

        Ok(Self {
            probe,
            input,
            stream_index,
            decoder,
            resampler,
            source_format,
            source_layout,
            source_rate,
            target_format,
            target_layout,
            target_rate,
            resample_to_fixed_rate,
            pending_samples: VecDeque::new(),
            finished: false,
        })
    }

    pub fn probe(&self) -> &AudioProbe {
        &self.probe
    }

    pub fn is_dsd(&self) -> bool {
        self.probe.is_dsd
    }

    pub fn channels(&self) -> u16 {
        self.probe.channels
    }

    pub fn sample_rate(&self) -> u32 {
        self.probe.sample_rate
    }

    pub fn total_duration(&self) -> Option<Duration> {
        self.probe.total_duration
    }

    pub fn current_span_len(&self) -> Option<usize> {
        if self.pending_samples.is_empty() {
            None
        } else {
            Some(self.pending_samples.len())
        }
    }

    /// Reads up to `max_samples` interleaved f32 samples into `out` (appending to `out`).
    /// Returns the number of samples appended, or `0` on EOF.
    pub fn read_samples(&mut self, out: &mut Vec<f32>, max_samples: usize) -> Result<usize> {
        if max_samples == 0 {
            return Ok(0);
        }
        if self.pending_samples.is_empty() && !self.refill()? {
            return Ok(0);
        }
        let take = max_samples.min(self.pending_samples.len());
        let (front, back) = self.pending_samples.as_slices();
        if take <= front.len() {
            out.extend_from_slice(&front[..take]);
        } else {
            out.extend_from_slice(front);
            out.extend_from_slice(&back[..take - front.len()]);
        }
        if take == self.pending_samples.len() {
            self.pending_samples.clear();
        } else {
            self.pending_samples.drain(..take);
        }
        Ok(take)
    }

    pub fn seek_to(&mut self, position: Duration) -> Result<()> {
        if !self.probe.seekable {
            return Err(Error::Message(
                "seek is not supported for this media".to_string(),
            ));
        }

        let target_ts = position.as_micros().min(i64::MAX as u128) as i64;
        self.input
            .seek(target_ts, ..target_ts)
            .map_err(Error::from)?;
        self.decoder.flush();
        self.resampler = build_resampler(
            self.source_format,
            self.source_layout,
            self.source_rate,
            self.target_format,
            self.target_layout,
            self.target_rate,
        )?;
        self.pending_samples.clear();
        self.finished = false;
        Ok(())
    }

    fn push_resampled_frame(&mut self, input: &mut frame::Audio) -> Result<()> {
        let input_layout = normalize_input_frame(input, self.source_rate);
        let input_rate = input.rate();
        let input_format = input.format();
        let input_changed = input_format != self.source_format
            || input_layout != self.source_layout
            || input_rate != self.source_rate;

        if input_changed {
            info!(
                "[ffmpeg_core][AudioSource] reconfiguring resampler: format {} -> {}, layout {}ch -> {}ch, rate {} -> {}",
                self.source_format.name(),
                input_format.name(),
                self.source_layout.channels(),
                input_layout.channels(),
                self.source_rate,
                input_rate
            );

            self.source_format = input_format;
            self.source_layout = input_layout;
            self.source_rate = input_rate;
            self.target_layout = input_layout;
            if !self.resample_to_fixed_rate {
                self.target_rate = input_rate;
            }
            self.probe.channels = input_layout.channels() as u16;
            self.probe.sample_rate = self.target_rate;
            self.resampler = build_resampler(
                self.source_format,
                self.source_layout,
                self.source_rate,
                self.target_format,
                self.target_layout,
                self.target_rate,
            )?;
        }

        let mut output = frame::Audio::empty();
        self.resampler.run(input, &mut output).map_err(|error| {
            error!(
                "[ffmpeg_core][AudioSource] resampler.run failed: {} (frame format={} rate={} layout={}ch)",
                error,
                input.format().name(),
                input.rate(),
                input_layout.channels()
            );
            Error::from(error)
        })?;
        self.push_audio_frame(&output);
        Ok(())
    }

    fn push_audio_frame(&mut self, frame: &frame::Audio) {
        if frame.samples() == 0 || frame.planes() == 0 {
            return;
        }

        let sample_count = frame.samples().saturating_mul(frame.channels() as usize);
        if sample_count == 0 {
            return;
        }

        let samples =
            unsafe { slice::from_raw_parts(frame.data(0).as_ptr() as *const f32, sample_count) };
        self.pending_samples.extend(samples.iter().copied());
    }

    fn drain_decoder(&mut self) -> Result<()> {
        let mut decoded = frame::Audio::empty();
        loop {
            match self.decoder.receive_frame(&mut decoded) {
                Ok(()) => {
                    self.push_resampled_frame(&mut decoded)?;
                }
                Err(error) if is_again(&error) => break,
                Err(ffmpeg::Error::Eof) => break,
                Err(error) => {
                    error!(
                        "[ffmpeg_core][AudioSource] decoder.receive_frame failed: {}",
                        error
                    );
                    return Err(Error::from(error));
                }
            }
        }
        Ok(())
    }

    fn drain_resampler(&mut self) -> Result<()> {
        let mut output = frame::Audio::empty();
        unsafe {
            output.alloc(self.target_format, 1024, self.target_layout);
        }
        loop {
            match self.resampler.flush(&mut output) {
                Ok(Some(_)) => {
                    self.push_audio_frame(&output);
                    output = frame::Audio::empty();
                    unsafe {
                        output.alloc(self.target_format, 1024, self.target_layout);
                    }
                }
                Ok(None) => break,
                Err(error) => {
                    error!(
                        "[ffmpeg_core][AudioSource] drain_resampler failed: {}",
                        error
                    );
                    return Err(Error::from(error));
                }
            }
        }
        Ok(())
    }

    fn refill(&mut self) -> Result<bool> {
        if self.finished {
            return Ok(false);
        }

        while self.pending_samples.len() < PENDING_SAMPLES_THRESHOLD {
            let mut packet = ffmpeg::Packet::empty();
            match packet.read(&mut self.input) {
                Ok(()) => {
                    if packet.stream() != self.stream_index {
                        continue;
                    }

                    if let Err(e) = self.decoder.send_packet(&packet) {
                        error!(
                            "[ffmpeg_core][AudioSource] decoder.send_packet failed: {}",
                            e
                        );
                        return Err(Error::from(e));
                    }
                    if let Err(e) = self.drain_decoder() {
                        error!("[ffmpeg_core][AudioSource] drain_decoder failed: {}", e);
                        return Err(e);
                    }
                }
                Err(error) if is_again(&error) => continue,
                Err(ffmpeg::Error::Eof) => {
                    if let Err(e) = self.decoder.send_eof() {
                        if e != ffmpeg::Error::Eof {
                            warn!("[ffmpeg_core][AudioSource] decoder.send_eof warning: {}", e);
                        }
                    }
                    if let Err(e) = self.drain_decoder() {
                        error!(
                            "[ffmpeg_core][AudioSource] drain_decoder on EOF failed: {}",
                            e
                        );
                        return Err(e);
                    }
                    if let Err(e) = self.drain_resampler() {
                        error!("[ffmpeg_core][AudioSource] drain_resampler failed: {}", e);
                        return Err(e);
                    }
                    self.finished = true;
                    break;
                }
                Err(error) => {
                    error!("[ffmpeg_core][AudioSource] packet.read failed: {}", error);
                    return Err(Error::from(error));
                }
            }
        }

        Ok(!self.pending_samples.is_empty())
    }
}

impl Iterator for AudioSource {
    type Item = f32;

    fn next(&mut self) -> Option<Self::Item> {
        if self.pending_samples.is_empty() {
            match self.refill() {
                Ok(true) => {}
                Ok(false) => return None,
                Err(error) => {
                    warn!("[ffmpeg_core][AudioSource] refill error: {}", error);
                    self.finished = true;
                    return None;
                }
            }
        }

        self.pending_samples.pop_front()
    }

    fn size_hint(&self) -> (usize, Option<usize>) {
        let len = self.pending_samples.len();
        (len, Some(len))
    }
}

#[cfg(test)]
mod tests {
    use super::is_dsd_codec;
    use ffmpeg_next as ffmpeg;

    #[test]
    fn identifies_all_ffmpeg_dsd_codecs() {
        assert!(is_dsd_codec(ffmpeg::codec::Id::DSD_LSBF));
        assert!(is_dsd_codec(ffmpeg::codec::Id::DSD_MSBF));
        assert!(is_dsd_codec(ffmpeg::codec::Id::DSD_LSBF_PLANAR));
        assert!(is_dsd_codec(ffmpeg::codec::Id::DSD_MSBF_PLANAR));
        assert!(!is_dsd_codec(ffmpeg::codec::Id::FLAC));
    }

    #[test]
    fn read_samples_matches_iterator_and_hits_eof() {
        let track_path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../example/assets/test_music/01 Summer drop.m4a");
        if !track_path.exists() {
            return;
        }
        let mut iter_source = super::AudioSource::open(&track_path).expect("open iter_source");
        let mut batch_source = super::AudioSource::open(&track_path).expect("open batch_source");

        let mut iter_head = Vec::with_capacity(10_000);
        for s in (&mut iter_source).take(10_000) {
            iter_head.push(s);
        }

        let mut batch_head = Vec::with_capacity(10_000);
        while batch_head.len() < 10_000 {
            let need = 10_000 - batch_head.len();
            let n = batch_source
                .read_samples(&mut batch_head, need.min(4096))
                .expect("read_samples");
            if n == 0 {
                break;
            }
        }
        assert_eq!(iter_head, batch_head);

        let mut scratch = Vec::with_capacity(16_384);
        let mut total_read = batch_head.len();
        loop {
            scratch.clear();
            let n = batch_source
                .read_samples(&mut scratch, 16_384)
                .expect("drain read_samples");
            if n == 0 {
                break;
            }
            assert_eq!(n, scratch.len());
            total_read += n;
        }
        assert!(total_read > 1_000_000);
    }
}
