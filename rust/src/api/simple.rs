pub mod audio_fingerprint;
pub mod loudness;
#[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos", target_os = "ios"))]
pub mod controller;
pub mod equalizer;
pub mod reverb;
#[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos", target_os = "ios"))]
pub mod fft;
#[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos", target_os = "ios"))]
pub(crate) mod resampler;

#[cfg(target_os = "windows")]
pub(crate) mod wasapi_sink;

pub mod metadata;
pub mod palette;

use super::audio_converter;
use std::path::Path;

#[cfg(target_os = "android")]
pub mod controller {
    use super::equalizer::EqualizerConfig;
    use super::reverb::ReverbConfig;
    use ffmpeg_core::AudioSource;
    use std::cmp;
    use std::path::Path;

    const WAVEFORM_RMS_WINDOWS_PER_CHUNK: usize = 8;
    const WAVEFORM_PRECISION_SCALE: f64 = 10000.0;

    #[derive(Debug, Clone, Copy, PartialEq)]
    pub enum FadeMode {
        Sequential,
        Crossfade,
    }

    #[derive(Debug, Clone, Copy)]
    pub struct FadeSettings {
        pub fade_on_switch: bool,
        pub fade_on_pause_resume: bool,
        pub duration_ms: i64,
        pub mode: FadeMode,
    }

    impl Default for FadeSettings {
        fn default() -> Self {
            Self {
                fade_on_switch: true,
                fade_on_pause_resume: true,
                duration_ms: 250,
                mode: FadeMode::Crossfade,
            }
        }
    }

    #[derive(Debug, Clone, Default, serde::Serialize, serde::Deserialize)]
    pub struct AudioDeviceDesc {
        pub id: String,
        pub name: String,
        pub is_default: bool,
    }

    #[derive(Debug, Clone, Copy, PartialEq, Eq, Default, serde::Serialize, serde::Deserialize)]
    pub enum AudioOutputMode {
        #[default]
        Shared,
        WasapiExclusive,
    }

    #[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
    pub struct ActiveAudioHardwareFormat {
        pub mode: AudioOutputMode,
        pub device_name: String,
        pub sample_rate: u32,
        pub bit_depth: u16,
        pub channels: u16,
        pub is_bit_perfect: bool,
    }

    /// 与桌面端 `controller::PlaybackErrorKind` 保持同构：frb 只生成一份 Dart 结构，
    /// 变体顺序必须一致，否则 Android 侧 SSE 解出来的 kind 会错位。
    #[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
    pub enum PlaybackErrorKind {
        /// 曲目层面的错误（解码失败、文件不存在/无法打开）。
        #[default]
        Track,
        /// 输出设备层面的错误，可由上层自动恢复。
        OutputDevice,
    }

    #[derive(Debug, Clone, Default)]
    pub struct PlaybackState {
        pub playback_state: Option<String>,
        pub position_ms: i64,
        pub duration_ms: i64,
        pub is_playing: bool,
        pub volume: f32,
        pub path: Option<String>,
        pub error: Option<String>,
        pub error_kind: Option<PlaybackErrorKind>,
    }

    pub struct SpeedShared {
        speed_factor: std::sync::atomic::AtomicU32,
    }

    impl SpeedShared {
        pub fn new(speed: f32) -> Self {
            Self {
                speed_factor: std::sync::atomic::AtomicU32::new(
                    speed.to_bits(),
                ),
            }
        }

        pub fn get_speed(&self) -> f32 {
            f32::from_bits(self.speed_factor.load(std::sync::atomic::Ordering::Relaxed))
        }

        pub fn set_speed(&self, speed: f32) {
            self.speed_factor.store(
                speed.to_bits(),
                std::sync::atomic::Ordering::Relaxed,
            );
        }
    }

    pub fn init_app() {}
    pub fn load_audio_file(_path: String) -> Result<(), String> {
        Ok(())
    }
    pub fn crossfade_to_audio_file(_path: String, _duration_ms: i64) -> Result<(), String> {
        Ok(())
    }
    pub fn play_audio(_fade_duration_ms: i64) -> Result<(), String> {
        Ok(())
    }
    pub fn pause_audio(_fade_duration_ms: i64) -> Result<(), String> {
        Ok(())
    }
    pub fn toggle_audio() -> Result<bool, String> {
        Ok(false)
    }
    pub fn seek_audio_ms(_position_ms: i64) -> Result<(), String> {
        Ok(())
    }
    pub fn set_audio_volume(_volume: f32) -> Result<(), String> {
        Ok(())
    }
    pub fn get_audio_position_ms() -> i64 {
        0
    }
    pub fn get_audio_duration_ms() -> i64 {
        0
    }
    pub fn get_audio_pcm_channel_count(_path: Option<String>) -> Result<i32, String> {
        let target_path = parse_target_path(_path, "path is required for channel count")?;
        let source = AudioSource::open(Path::new(&target_path))
            .map_err(|e| format!("open audio source failed: {e}"))?;
        Ok(source.channels() as i32)
    }
    pub fn is_audio_playing() -> bool {
        false
    }
    pub fn get_loaded_audio_path() -> Option<String> {
        None
    }
    pub fn get_audio_decode_engine() -> String {
        "unknown".to_string()
    }
    pub fn get_latest_fft() -> Vec<f32> {
        vec![]
    }
    pub fn get_audio_pcm(path: Option<String>, sample_stride: usize) -> Result<Vec<f32>, String> {
        let target_path = parse_target_path(path, "path is required for PCM extraction")?;
        read_audio_pcm(&target_path, sample_stride)
    }
    fn get_audio_waveform_fallback_with_pcm(
        pcm: Vec<f32>,
        channels: usize,
        expected_chunks: usize,
    ) -> Result<Vec<f64>, String> {
        if pcm.is_empty() {
            return Ok(Vec::new());
        }
        let mono = mix_to_mono_samples(&pcm, channels);
        if mono.is_empty() {
            return Ok(vec![0.0; expected_chunks]);
        }
        Ok(reduce_waveform_chunks(&mono, expected_chunks)
            .into_iter()
            .map(round_waveform_precision)
            .collect())
    }

    pub fn get_audio_waveform(
        path: Option<String>,
        expected_chunks: usize,
        sample_stride: usize,
    ) -> Result<Vec<f64>, String> {
        if expected_chunks == 0 {
            return Ok(Vec::new());
        }

        let target_path = match path {
            Some(path) if path.trim().is_empty() => {
                return Err("path is empty".to_string());
            }
            Some(path) => path,
            None => return Err("path is required when no audio is loaded".to_string()),
        };

        let start_time = std::time::Instant::now();
        log::info!(
            "[WaveformRust] start: path={} chunks={} stride={}",
            target_path,
            expected_chunks,
            sample_stride
        );

        if !target_path.starts_with("pipe:") && !target_path.contains("://") {
            match try_get_dsf_waveform(Path::new(&target_path), expected_chunks, sample_stride) {
                Ok(Some(dsf_waveform)) => {
                    let non_zero = dsf_waveform.iter().filter(|&&v| v > 0.0).count();
                    let max_val = dsf_waveform.iter().copied().fold(0.0f64, f64::max);
                    log::info!(
                        "[WaveformRust] DSF fast-path done in {}ms: chunks={} non_zero={} max={:.5} path={}",
                        start_time.elapsed().as_millis(),
                        dsf_waveform.len(),
                        non_zero,
                        max_val,
                        target_path
                    );
                    return Ok(dsf_waveform);
                }
                Ok(None) => {}
                Err(e) => {
                    log::warn!(
                        "[WaveformRust] DSF fast-path failed ({}), falling back to FFmpeg: {}",
                        e,
                        target_path
                    );
                }
            }
        }

        let mut source = AudioSource::open_for_waveform(Path::new(&target_path)).map_err(|e| {
            log::error!(
                "[WaveformRust] AudioSource::open_for_waveform failed after {}ms for {}: {}",
                start_time.elapsed().as_millis(),
                target_path,
                e
            );
            format!("open audio source failed: {}", e)
        })?;
        let channels = source.channels() as usize;
        let sample_rate = source.sample_rate();
        if channels == 0 || sample_rate == 0 {
            log::error!(
                "[WaveformRust] invalid audio source: channels={} sample_rate={} path={}",
                channels,
                sample_rate,
                target_path
            );
            return Err("invalid audio source".to_string());
        }

        let duration_secs = source.total_duration().map(|d| d.as_secs_f64()).unwrap_or(0.0);
        log::info!(
            "[WaveformRust] opened in {}ms: is_dsd={} channels={} sample_rate={} duration_secs={:.3} path={}",
            start_time.elapsed().as_millis(),
            source.is_dsd(),
            channels,
            sample_rate,
            duration_secs,
            target_path
        );
        if duration_secs <= 0.0 {
            log::warn!(
                "[WaveformRust] duration <= 0, entering full in-memory fallback for {}",
                target_path
            );
            // Fallback: decode everything from source
            let mut pcm = Vec::new();
            let stride = sample_stride.max(1);
            if stride <= 1 {
                for sample in source {
                    pcm.push(sample);
                }
            } else {
                let frames_per_window = 1024usize;
                let mut window_index = 0usize;
                let mut done = false;
                while !done {
                    let keep_window = window_index % stride == 0;
                    window_index = window_index.saturating_add(1);
                    for _ in 0..frames_per_window {
                        for _ in 0..channels {
                            match source.next() {
                                Some(sample) if keep_window => pcm.push(sample),
                                Some(_) => {}
                                None => {
                                    done = true;
                                    break;
                                }
                            }
                        }
                        if done {
                            break;
                        }
                    }
                }
            }
            let result = get_audio_waveform_fallback_with_pcm(pcm, channels, expected_chunks);
            log::info!(
                "[WaveformRust] fallback done in {}ms: ok={} len={}",
                start_time.elapsed().as_millis(),
                result.is_ok(),
                result.as_ref().map(|v| v.len()).unwrap_or(0)
            );
            return result;
        }

        let estimated_total_frames = (duration_secs * sample_rate as f64).round() as usize;
        let stride = sample_stride.max(1);

        let estimated_total_mono_samples = if stride <= 1 {
            estimated_total_frames
        } else {
            let total_blocks = estimated_total_frames / 1024;
            let kept_blocks = (total_blocks + stride - 1) / stride;
            kept_blocks * 1024
        };

        if estimated_total_mono_samples == 0 {
            return Ok(vec![0.0; expected_chunks]);
        }

        let mut window_count = expected_chunks.saturating_mul(WAVEFORM_RMS_WINDOWS_PER_CHUNK);
        if estimated_total_mono_samples < window_count {
            window_count = expected_chunks.max(estimated_total_mono_samples);
        }

        let mut window_sum_sq = vec![0.0; window_count];
        let mut window_sample_counts = vec![0usize; window_count];

        let mut mono_sample_idx = 0usize;
        let frames_per_block = 1024usize;
        let block_samples = frames_per_block.saturating_mul(channels);
        let mut batch = Vec::with_capacity(block_samples);
        let inv_channels = 1.0f64 / channels as f64;
        let window_count_u64 = window_count as u64;
        let est_total_u64 = estimated_total_mono_samples as u64;
        let max_window_idx = window_count - 1;

        let mut block_idx = 0usize;
        loop {
            batch.clear();
            while batch.len() < block_samples {
                let remaining = block_samples - batch.len();
                match source.read_samples(&mut batch, remaining) {
                    Ok(0) => break,
                    Ok(_) => {}
                    Err(e) => {
                        log::warn!(
                            "[WaveformRust] read_samples error after {}ms (mono_samples={}): {}",
                            start_time.elapsed().as_millis(),
                            mono_sample_idx,
                            e
                        );
                        break;
                    }
                }
            }
            if batch.is_empty() {
                break;
            }

            let keep_block = stride <= 1 || block_idx % stride == 0;
            block_idx = block_idx.saturating_add(1);

            if keep_block {
                let frames = batch.len() / channels;
                for frame in 0..frames {
                    let base = frame * channels;
                    let mut sum = 0.0f64;
                    for c in 0..channels {
                        sum += batch[base + c] as f64;
                    }
                    let mono = sum * inv_channels;

                    let w = ((mono_sample_idx as u64 * window_count_u64) / est_total_u64) as usize;
                    let w = w.min(max_window_idx);

                    window_sum_sq[w] += mono * mono;
                    window_sample_counts[w] += 1;

                    mono_sample_idx += 1;
                }
            }

            if batch.len() < block_samples {
                break;
            }
        }

        let mut envelope = vec![0.0; window_count];
        for w in 0..window_count {
            let count = window_sample_counts[w];
            if count > 0 {
                envelope[w] = (window_sum_sq[w] / count as f64).sqrt();
            }
        }

        let mut out = vec![0.0; expected_chunks];
        for chunk in 0..expected_chunks {
            let start = (chunk * window_count) / expected_chunks;
            let end = ((chunk + 1) * window_count) / expected_chunks;
            let mut max_value = 0.0;
            for value in &envelope[start..end] {
                if *value > max_value {
                    max_value = *value;
                }
            }
            out[chunk] = max_value.clamp(0.0, 1.0);
        }

        let rounded: Vec<f64> = out.into_iter().map(round_waveform_precision).collect();
        let non_zero = rounded.iter().filter(|&&v| v > 0.0).count();
        let max_val = rounded.iter().copied().fold(0.0f64, f64::max);
        log::info!(
            "[WaveformRust] done in {}ms: mono_samples={} est_total={} chunks={} non_zero={} max={:.5}",
            start_time.elapsed().as_millis(),
            mono_sample_idx,
            estimated_total_mono_samples,
            rounded.len(),
            non_zero,
            max_val
        );

        Ok(rounded)
    }
    pub fn set_audio_equalizer_config(_config: EqualizerConfig) -> Result<(), String> {
        Ok(())
    }
    pub fn set_audio_normalization_gain(_gain_db: f32) -> Result<(), String> {
        Ok(())
    }
    pub fn get_audio_equalizer_config() -> EqualizerConfig {
        EqualizerConfig::default()
    }
    pub fn set_audio_reverb_config(_config: ReverbConfig) -> Result<(), String> {
        Ok(())
    }
    pub fn get_audio_reverb_config() -> ReverbConfig {
        ReverbConfig::default()
    }
    pub fn set_playback_speed(_speed: f32) -> Result<(), String> {
        Ok(())
    }
    pub fn get_playback_speed() -> Result<f32, String> {
        Ok(1.0)
    }
    pub fn dispose_audio() -> Result<(), String> {
        Ok(())
    }
    pub fn snapshot_playback_state() -> PlaybackState {
        PlaybackState::default()
    }
    pub fn prepare_for_file_write() -> Result<(), String> {
        Ok(())
    }
    pub fn finish_file_write() -> Result<(), String> {
        Ok(())
    }
    pub fn handle_device_changed() -> Result<(), String> {
        Ok(())
    }
    pub fn get_audio_output_devices() -> Result<Vec<AudioDeviceDesc>, String> {
        Ok(Vec::new())
    }
    pub fn set_audio_output_mode(
        _mode: AudioOutputMode,
        _device_id: Option<String>,
        _release_on_pause: bool,
        _bit_perfect: bool,
    ) -> Result<(), String> {
        Ok(())
    }
    pub fn get_active_audio_hardware_format() -> Option<ActiveAudioHardwareFormat> {
        None
    }

    fn parse_target_path(path: Option<String>, empty_error: &str) -> Result<String, String> {
        match path {
            Some(path) if path.trim().is_empty() => Err("path is empty".to_string()),
            Some(path) => Ok(path),
            None => Err(empty_error.to_string()),
        }
    }

    fn read_audio_pcm(path: &str, sample_stride: usize) -> Result<Vec<f32>, String> {
        let mut source =
            AudioSource::open(Path::new(path)).map_err(|e| format!("open audio source failed: {e}"))?;
        let channels = source.channels() as usize;
        let sample_rate = source.sample_rate();
        if channels == 0 || sample_rate == 0 {
            return Err("invalid audio source".to_string());
        }

        let stride = sample_stride.max(1);
        let mut pcm = Vec::new();
        if stride <= 1 {
            for sample in &mut source {
                pcm.push(sample);
            }
            return Ok(pcm);
        }

        let frames_per_window = 1024usize;
        let mut window_index = 0usize;
        let mut done = false;
        while !done {
            let keep_window = window_index.is_multiple_of(stride);
            window_index = window_index.saturating_add(1);
            for _ in 0..frames_per_window {
                for _ in 0..channels {
                    match source.next() {
                        Some(sample) if keep_window => pcm.push(sample),
                        Some(_) => {}
                        None => {
                            done = true;
                            break;
                        }
                    }
                }
                if done {
                    break;
                }
            }
        }

        Ok(pcm)
    }

    /// Fast DSF waveform extraction using 1-bit DSD density (`count_ones`)
    /// demodulation instead of FFmpeg's `swr_convert` FIR filter.
    ///
    /// Returns `Ok(None)` if the file is not a standard DSF file so the caller
    /// can transparently fall back to the FFmpeg decoder path.
    fn try_get_dsf_waveform(
        path: &Path,
        expected_chunks: usize,
        sample_stride: usize,
    ) -> Result<Option<Vec<f64>>, String> {
        use std::fs::File;
        use std::io::{BufReader, Read, Seek, SeekFrom};

        let file = File::open(path).map_err(|e| format!("open failed: {}", e))?;
        let mut reader = BufReader::with_capacity(64 * 1024, file);

        // DSD chunk (28 bytes)
        let mut dsd_hdr = [0u8; 28];
        if reader.read_exact(&mut dsd_hdr).is_err() || &dsd_hdr[0..4] != b"DSD " {
            return Ok(None);
        }
        let dsd_chunk_size = u64::from_le_bytes(dsd_hdr[4..12].try_into().unwrap());
        if dsd_chunk_size != 28 {
            return Ok(None);
        }

        // fmt chunk (52 bytes)
        let mut fmt_hdr = [0u8; 52];
        reader
            .read_exact(&mut fmt_hdr)
            .map_err(|e| format!("read fmt chunk failed: {}", e))?;
        if &fmt_hdr[0..4] != b"fmt " {
            return Ok(None);
        }
        let fmt_chunk_size = u64::from_le_bytes(fmt_hdr[4..12].try_into().unwrap());
        let format_version = u32::from_le_bytes(fmt_hdr[12..16].try_into().unwrap());
        let format_id = u32::from_le_bytes(fmt_hdr[16..20].try_into().unwrap());
        let channels = u32::from_le_bytes(fmt_hdr[24..28].try_into().unwrap()) as usize;
        let dsd_sample_rate = u32::from_le_bytes(fmt_hdr[28..32].try_into().unwrap());
        let bits_per_sample = u32::from_le_bytes(fmt_hdr[32..36].try_into().unwrap());
        let sample_count = u64::from_le_bytes(fmt_hdr[36..44].try_into().unwrap());
        let block_size = u32::from_le_bytes(fmt_hdr[44..48].try_into().unwrap()) as usize;

        if fmt_chunk_size != 52
            || format_version != 1
            || format_id != 0
            || channels == 0
            || channels > 16
            || dsd_sample_rate == 0
            || (bits_per_sample != 1 && bits_per_sample != 8)
            || block_size == 0
            || block_size > 1_048_576
        {
            return Ok(None);
        }

        // data chunk header (12 bytes)
        let mut data_hdr = [0u8; 12];
        reader
            .read_exact(&mut data_hdr)
            .map_err(|e| format!("read data header failed: {}", e))?;
        if &data_hdr[0..4] != b"data" {
            return Ok(None);
        }
        let data_chunk_size = u64::from_le_bytes(data_hdr[4..12].try_into().unwrap());
        if data_chunk_size <= 12 {
            return Ok(None);
        }

        let total_data_bytes = data_chunk_size - 12;
        let frame_bytes = (block_size as u64).saturating_mul(channels as u64);
        if frame_bytes == 0 {
            return Ok(None);
        }
        let mut total_blocks = total_data_bytes / frame_bytes;
        if sample_count > 0 {
            let audio_bytes_per_ch = sample_count / 8;
            let audio_blocks = (audio_bytes_per_ch + block_size as u64 - 1) / block_size as u64;
            if audio_blocks > 0 && audio_blocks < total_blocks {
                total_blocks = audio_blocks;
            }
        }
        if total_blocks == 0 {
            return Ok(None);
        }

        // Boxcar integration window sized to roughly ~11 kHz effective low-pass
        // (32 bytes = 256 bits for DSD64, 64 bytes for DSD128, etc.).
        let target_sub = (dsd_sample_rate / (8 * 11_025)).max(16) as usize;
        let sub_bytes = target_sub.min(block_size).max(1);
        let subs_per_block = block_size / sub_bytes;
        if subs_per_block == 0 {
            return Ok(None);
        }

        let window_count = expected_chunks.saturating_mul(WAVEFORM_RMS_WINDOWS_PER_CHUNK);
        let mut window_sum_sq = vec![0.0f64; window_count];
        let mut window_sample_counts = vec![0usize; window_count];

        let inv_half_bits = 2.0f64 / (sub_bytes * 8) as f64;
        let inv_channels = 1.0f64 / channels as f64;
        let window_count_u64 = window_count as u64;
        let max_window_idx = window_count - 1;
        let total_pos = total_blocks.saturating_mul(subs_per_block as u64);
        let stride = sample_stride.max(1) as u64;

        let mut block_buf = vec![0u8; block_size * channels];
        for b in 0..total_blocks {
            if stride > 1 && b % stride != 0 {
                reader
                    .seek(SeekFrom::Current(frame_bytes as i64))
                    .map_err(|e| format!("seek block failed: {}", e))?;
                continue;
            }

            if let Err(e) = reader.read_exact(&mut block_buf) {
                if e.kind() == std::io::ErrorKind::UnexpectedEof {
                    break;
                }
                return Err(format!("read block failed: {}", e));
            }

            let base_pos = b.saturating_mul(subs_per_block as u64);
            for s in 0..subs_per_block {
                let offset = s * sub_bytes;
                let mut sum_amp = 0.0f64;
                for c in 0..channels {
                    let ch_base = c * block_size + offset;
                    let slice = &block_buf[ch_base..ch_base + sub_bytes];
                    let ones: u32 = slice.iter().map(|&byte| byte.count_ones()).sum();
                    sum_amp += (ones as f64) * inv_half_bits - 1.0;
                }
                let mono = sum_amp * inv_channels;

                let pos = base_pos + s as u64;
                let w = ((pos * window_count_u64) / total_pos) as usize;
                let w = w.min(max_window_idx);

                window_sum_sq[w] += mono * mono;
                window_sample_counts[w] += 1;
            }
        }

        let mut envelope = vec![0.0f64; window_count];
        for w in 0..window_count {
            let count = window_sample_counts[w];
            if count > 0 {
                envelope[w] = (window_sum_sq[w] / count as f64).sqrt();
            }
        }

        let mut out = vec![0.0f64; expected_chunks];
        for chunk in 0..expected_chunks {
            let start = (chunk * window_count) / expected_chunks;
            let end = ((chunk + 1) * window_count) / expected_chunks;
            let mut max_value = 0.0f64;
            for value in &envelope[start..end] {
                if *value > max_value {
                    max_value = *value;
                }
            }
            out[chunk] = max_value.clamp(0.0, 1.0);
        }

        Ok(Some(
            out.into_iter().map(round_waveform_precision).collect(),
        ))
    }

    fn mix_to_mono_samples(pcm: &[f32], channels: usize) -> Vec<f64> {
        let safe_channels = channels.max(1);
        if safe_channels == 1 {
            return pcm.iter().map(|sample| *sample as f64).collect();
        }

        let frame_count = pcm.len() / safe_channels;
        let mut out = vec![0.0; frame_count];

        for frame in 0..frame_count {
            let base = frame * safe_channels;
            let mut sum = 0.0;
            for channel in 0..safe_channels {
                sum += pcm[base + channel] as f64;
            }
            out[frame] = sum / safe_channels as f64;
        }

        out
    }

    fn reduce_waveform_chunks(samples: &[f64], expected_chunks: usize) -> Vec<f64> {
        let mut out = vec![0.0; expected_chunks];
        if samples.is_empty() {
            return out;
        }

        let window_count = cmp::max(
            expected_chunks,
            cmp::min(
                samples.len(),
                expected_chunks.saturating_mul(WAVEFORM_RMS_WINDOWS_PER_CHUNK),
            ),
        );
        let mut envelope = vec![0.0; window_count];

        for window in 0..window_count {
            let start = (window * samples.len()) / window_count;
            let end = ((window + 1) * samples.len()) / window_count;
            if end <= start {
                continue;
            }
            envelope[window] = compute_rms(samples, start, end);
        }

        for chunk in 0..expected_chunks {
            let start = (chunk * window_count) / expected_chunks;
            let end = ((chunk + 1) * window_count) / expected_chunks;
            let mut max_value = 0.0;
            for value in &envelope[start..end] {
                if *value > max_value {
                    max_value = *value;
                }
            }
            out[chunk] = max_value.clamp(0.0, 1.0);
        }

        out
    }

    fn compute_rms(samples: &[f64], start: usize, end: usize) -> f64 {
        let mut sum = 0.0;
        for sample in &samples[start..end] {
            sum += sample * sample;
        }
        (sum / (end - start) as f64).sqrt()
    }

    fn round_waveform_precision(value: f64) -> f64 {
        (value * WAVEFORM_PRECISION_SCALE).round() / WAVEFORM_PRECISION_SCALE
    }
}

#[cfg(target_os = "android")]
pub mod fft {
    pub const RAW_FFT_BINS: usize = 0;
}

use crate::frb_generated::StreamSink;
use std::sync::{Condvar, Mutex, OnceLock};
use std::thread;
use std::time::Duration;

pub use audio_fingerprint::get_audio_fingerprint;
pub use loudness::{
    analyze_album_loudness, analyze_track_loudness, AlbumLoudnessResult, TrackLoudnessResult,
};
pub use controller::{
    crossfade_to_audio_file, dispose_audio, get_audio_decode_engine, get_audio_duration_ms,
    get_audio_equalizer_config, get_audio_pcm, get_audio_position_ms, get_audio_reverb_config,
    get_audio_waveform, get_latest_fft, get_loaded_audio_path, init_app, is_audio_playing,
    load_audio_file, pause_audio, play_audio, seek_audio_ms, set_audio_equalizer_config,
    set_audio_normalization_gain, set_audio_reverb_config, set_audio_volume, set_playback_speed,
    get_playback_speed,
    toggle_audio, FadeMode, FadeSettings, PlaybackState,
};
pub use metadata::{
    generate_track_artwork, get_audio_details, get_track_metadata, remove_all_tags,
    update_track_metadata, AudioDetails, TrackArtworkResult, TrackMetadataUpdate, TrackPicture,
};

const PLAYBACK_STATE_PUSH_INTERVAL: Duration = Duration::from_millis(500);
static PLAYBACK_STATE_NOTIFY: OnceLock<(Mutex<()>, Condvar)> = OnceLock::new();

fn playback_state_notify_pair() -> &'static (Mutex<()>, Condvar) {
    PLAYBACK_STATE_NOTIFY.get_or_init(|| (Mutex::new(()), Condvar::new()))
}

#[flutter_rust_bridge::frb(sync)]
pub fn greet(name: String) -> String {
    format!("Hello, {name}!")
}

#[flutter_rust_bridge::frb(sync)]
pub fn get_capabilities() -> String {
    audio_converter::simple::get_capabilities()
}

#[flutter_rust_bridge::frb]
pub fn convert_file_with_progress(request_json: String, progress_sink: StreamSink<String>) {
    audio_converter::simple::convert_file_with_progress(request_json, progress_sink)
}

fn push_state() -> PlaybackState {
    controller::snapshot_playback_state()
}

fn trigger_state_push(
    sink: &StreamSink<PlaybackState, flutter_rust_bridge::for_generated::SseCodec>,
) -> bool {
    sink.add(push_state()).is_ok()
}

#[allow(dead_code)]
pub(super) fn notify_playback_state_changed() {
    let (_, cvar) = playback_state_notify_pair();
    cvar.notify_all();
}

#[flutter_rust_bridge::frb(sync)]
pub fn subscribe_playback_state(
    sink: StreamSink<PlaybackState, flutter_rust_bridge::for_generated::SseCodec>,
) {
    thread::spawn(move || {
        let (lock, cvar) = playback_state_notify_pair();
        let mut guard = lock.lock().expect("playback state notify mutex poisoned");

        if !trigger_state_push(&sink) {
            return;
        }

        loop {
            let (next_guard, _) = cvar
                .wait_timeout(guard, PLAYBACK_STATE_PUSH_INTERVAL)
                .expect("playback state notify wait failed");
            guard = next_guard;
            if !trigger_state_push(&sink) {
                break;
            }
        }
    });
}
