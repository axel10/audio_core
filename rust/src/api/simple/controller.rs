use super::equalizer::{clamp_normalization_gain_db, EqSource, EqualizerConfig, EqualizerShared};
use super::reverb::ReverbConfig;
use crate::reverb_dsp::{ReverbShared, ReverbSource};
use super::fft::{clear_fft_buffer, FftSource, RAW_FFT_BINS};
use super::resampler::normalize_audio_source;
#[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos", target_os = "ios"))]
use ffmpeg_core::AudioSource as CoreAudioSource;
use log::{debug, error, info, warn};
use rodio::cpal::traits::{DeviceTrait, HostTrait};
use rodio::{
    Decoder, DeviceSinkBuilder, MixerDeviceSink, Player, Source,
};
use std::fs::File;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock};
use std::thread;
use std::time::Duration;
use std::{cmp, f64};
 
#[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos", target_os = "ios"))]
struct FfmpegAudioSource {
    inner: CoreAudioSource,
}
 
#[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos", target_os = "ios"))]
impl FfmpegAudioSource {
    fn open(path: impl AsRef<std::path::Path>) -> Result<Self, String> {
        CoreAudioSource::open(path)
            .map(|inner| Self { inner })
            .map_err(|error| error.to_string())
    }
 
    fn seek_to(&mut self, position: Duration) -> Result<(), String> {
        self.inner
            .seek_to(position)
            .map_err(|error| error.to_string())
    }
 
    fn total_duration(&self) -> Option<Duration> {
        self.inner.total_duration()
    }
}
 
#[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos", target_os = "ios"))]
impl Iterator for FfmpegAudioSource {
    type Item = rodio::Sample;
 
    fn next(&mut self) -> Option<Self::Item> {
        self.inner.next()
    }
 
    fn size_hint(&self) -> (usize, Option<usize>) {
        self.inner.size_hint()
    }
}
 
enum DecoderBackend {
    #[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos", target_os = "ios"))]
    Ffmpeg(FfmpegAudioSource),
    Symphonia {
        source: Box<dyn Source<Item = f32> + Send>,
        engine: &'static str,
    },
}
 
impl DecoderBackend {
    #[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos", target_os = "ios"))]
    fn open(path: &str) -> Result<Self, String> {
        info!("[DecoderBackend] Attempting to open audio path: {}", path);
        match FfmpegAudioSource::open(path) {
            Ok(ffmpeg_source) => {
                info!("[DecoderBackend] Successfully opened via FFmpeg backend");
                Ok(Self::Ffmpeg(ffmpeg_source))
            }
            Err(ffmpeg_error) => {
                let is_url = path.starts_with("http://") || path.starts_with("https://");
                if is_url {
                    error!(
                        "[DecoderBackend] FFmpeg backend failed to open network stream {} (error: {})",
                        path, ffmpeg_error
                    );
                    return Err(format!("FFmpeg failed to open network stream: {ffmpeg_error}"));
                }
                warn!(
                    "[DecoderBackend] FFmpeg backend failed to open (error: {}). Falling back to Symphonia",
                    ffmpeg_error
                );
                let file = File::open(path).map_err(|e| format!("open file failed: {e}"))?;
                match Self::open_symphonia(file) {
                    Ok(symphonia_source) => {
                        info!("[DecoderBackend] Successfully opened via Symphonia backend");
                        Ok(symphonia_source)
                    }
                    Err(symphonia_error) => {
                        error!(
                            "[DecoderBackend] Symphonia backend also failed to open (error: {})",
                            symphonia_error
                        );
                        Err(symphonia_error)
                    }
                }
            }
        }
    }

    #[cfg(not(any(target_os = "windows", target_os = "linux", target_os = "macos", target_os = "ios")))]
    fn open(path: &str) -> Result<Self, String> {
        let file = File::open(path).map_err(|e| format!("open file failed: {e}"))?;
        Self::open_symphonia(file)
    }
 
    fn open_symphonia(file: File) -> Result<Self, String> {
        let decoder = Decoder::try_from(file).map_err(|e| format!("decode failed: {e}"))?;
        let source: Box<dyn Source<Item = f32> + Send> = Box::new(decoder);
 
        Ok(Self::Symphonia {
            source,
            engine: "symphonia",
        })
    }
 
    fn total_duration(&self) -> Option<Duration> {
        match self {
            #[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos", target_os = "ios"))]
            Self::Ffmpeg(source) => source.total_duration(),
            Self::Symphonia { source, .. } => source.total_duration(),
        }
    }
 
    fn engine(&self) -> &'static str {
        match self {
            #[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos", target_os = "ios"))]
            Self::Ffmpeg(_) => "ffmpeg",
            Self::Symphonia { engine, .. } => engine,
        }
    }
 
    fn into_source(self) -> Box<dyn Source<Item = f32> + Send> {
        match self {
            #[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos", target_os = "ios"))]
            Self::Ffmpeg(source) => Box::new(source),
            Self::Symphonia { source, .. } => source,
        }
    }

    fn seek_to(&mut self, position: Duration) -> Result<(), String> {
        match self {
            #[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos", target_os = "ios"))]
            Self::Ffmpeg(source) => source.seek_to(position),
            Self::Symphonia { .. } => {
                Err("Symphonia backend does not support fast seeking".to_string())
            }
        }
    }
}
 
#[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos", target_os = "ios"))]
impl Source for FfmpegAudioSource {
    fn current_span_len(&self) -> Option<usize> {
        self.inner.current_span_len()
    }

    fn channels(&self) -> rodio::ChannelCount {
        std::num::NonZero::new(self.inner.channels())
            .expect("ffmpeg source channels must be non-zero")
    }

    fn sample_rate(&self) -> rodio::SampleRate {
        std::num::NonZero::new(self.inner.sample_rate())
            .expect("ffmpeg source sample rate must be non-zero")
    }

    fn total_duration(&self) -> Option<Duration> {
        self.inner.total_duration()
    }

    fn try_seek(&mut self, pos: Duration) -> Result<(), rodio::source::SeekError> {
        self.seek_to(pos).map_err(|error| {
            rodio::source::SeekError::Other(std::sync::Arc::new(std::io::Error::other(error)))
        })
    }
}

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
            fade_on_switch: false,
            fade_on_pause_resume: false,
            duration_ms: 500,
            mode: FadeMode::Sequential,
        }
    }
}

const DEFAULT_OUTPUT_POLL_INTERVAL: Duration = Duration::from_millis(1000);
const CROSSFADE_TICK_INTERVAL: Duration = Duration::from_millis(16);
const WAVEFORM_RMS_WINDOWS_PER_CHUNK: usize = 8;
const WAVEFORM_PRECISION_SCALE: f64 = 10000.0;
const PLAYBACK_SAMPLE_RATE: u32 = 44_100;

static PLAYER_CONTROLLER: OnceLock<Mutex<PlayerController>> = OnceLock::new();
static DEFAULT_OUTPUT_MONITOR: OnceLock<()> = OnceLock::new();
static DEFAULT_OUTPUT_HOST: OnceLock<rodio::cpal::Host> = OnceLock::new();

/// Reuse a single cpal `Host` instead of probing/spawning a new backend
/// connection (e.g. a PulseAudio client thread) on every poll tick.
fn default_audio_host() -> &'static rodio::cpal::Host {
    DEFAULT_OUTPUT_HOST.get_or_init(rodio::cpal::default_host)
}

fn controller() -> &'static Mutex<PlayerController> {
    PLAYER_CONTROLLER.get_or_init(|| Mutex::new(PlayerController::new()))
}

#[derive(Debug, Clone, Default, serde::Serialize, serde::Deserialize)]
pub struct AudioDeviceDesc {
    pub id: String,
    pub name: String,
    pub is_default: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub enum AudioOutputMode {
    Shared,
    WasapiExclusive,
}

impl Default for AudioOutputMode {
    fn default() -> Self {
        Self::Shared
    }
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

struct OutputSinkConfig {
    channel_count: rodio::ChannelCount,
    sample_rate: rodio::SampleRate,
}

impl OutputSinkConfig {
    fn channel_count(&self) -> rodio::ChannelCount {
        self.channel_count
    }
    fn sample_rate(&self) -> rodio::SampleRate {
        self.sample_rate
    }
}

enum OutputSink {
    Shared(MixerDeviceSink),
    #[cfg(target_os = "windows")]
    WasapiExclusive(super::wasapi_sink::wasapi_impl::WasapiExclusiveSink),
}

impl OutputSink {
    fn mixer(&self) -> rodio::mixer::Mixer {
        match self {
            Self::Shared(s) => s.mixer().clone(),
            #[cfg(target_os = "windows")]
            Self::WasapiExclusive(w) => w.mixer(),
        }
    }

    fn config(&self) -> OutputSinkConfig {
        match self {
            Self::Shared(s) => OutputSinkConfig {
                channel_count: s.config().channel_count(),
                sample_rate: s.config().sample_rate(),
            },
            #[cfg(target_os = "windows")]
            Self::WasapiExclusive(w) => OutputSinkConfig {
                channel_count: std::num::NonZero::new(w.format_config().channels)
                    .unwrap_or_else(|| std::num::NonZero::new(2).unwrap()),
                sample_rate: std::num::NonZero::new(w.format_config().sample_rate)
                    .unwrap_or_else(|| std::num::NonZero::new(44100).unwrap()),
            },
        }
    }

    fn play(&self) {
        if let Self::Shared(s) = self {
            s.play();
        }
    }

    fn pause(&self) {
        if let Self::Shared(s) = self {
            s.pause();
        }
    }
}

/// 播放错误归属的层级。
///
/// 输出设备错误（切默认设备、拔耳机、独占流被抢占）由内核的设备监视器自行恢复，
/// **不能**当成曲目问题上报，否则上层会把「音乐还在放」的情况显示成「歌曲已损坏」。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, serde::Serialize)]
pub enum PlaybackErrorKind {
    /// 曲目层面的错误（解码失败、文件不存在/无法打开）。
    #[default]
    Track,
    /// 输出设备层面的错误，可由 `poll_output_device` / `play_all` 自动恢复。
    OutputDevice,
}

#[derive(Debug, Clone, Default, serde::Serialize)]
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

struct PlaybackDeck {
    player: Arc<Player>,
    latest_fft: Arc<Mutex<Vec<f32>>>,
    loaded_path: String,
    loaded_duration: Duration,
    source_start_offset: Duration,
    gain: f32,
    normalization_gain_bits: Arc<AtomicU32>,
    decode_engine: String,
}

impl PlaybackDeck {
    fn playback_position(&self) -> Duration {
        let mut pos = self
            .source_start_offset
            .saturating_add(self.player.get_pos());
        if !self.loaded_duration.is_zero() {
            pos = pos.min(self.loaded_duration);
        }
        pos
    }

    fn is_playing(&self) -> bool {
        !self.player.is_paused() && !self.player.empty()
    }

    fn apply_master_volume(&self, master_volume: f32) {
        self.player
            .set_volume((master_volume * self.gain).clamp(0.0, 1.0));
    }

    fn clear(&self) {
        self.player.clear();
        self.player.pause();
        clear_fft_buffer(&self.latest_fft);
    }
}

struct PlayerController {
    output_mode: AudioOutputMode,
    target_output_device_id: Option<String>,
    release_on_pause: bool,
    bit_perfect: bool,
    sink: Option<OutputSink>,
    active_output_device_name: Option<String>,
    pending_output_device_name: Option<String>,
    current_deck: Option<PlaybackDeck>,
    incoming_deck: Option<PlaybackDeck>,
    equalizer: Arc<EqualizerShared>,
    normalization_gain_db: f32,
    reverb: Arc<ReverbShared>,
    playback_speed: Arc<SpeedShared>,
    volume: f32,
    transition_generation: u64,
    volume_fade_generation: u64,
    cached_path: Option<String>,
    cached_pcm: Option<Arc<Vec<f32>>>,
    cached_channels: usize,
    cached_sample_rate: u32,
    pending_edit: Option<PendingEdit>,
    pause_fade_in_progress: bool,
    pending_playback_state: Option<String>,
    last_decode_engine: Option<String>,
    last_fft_request_time: Arc<Mutex<std::time::Instant>>,
    last_error: Option<String>,
    last_error_kind: Option<PlaybackErrorKind>,
    sink_invalidated: bool,
    shared_sink_buffer: SharedSinkBufferState,
    /// `dispose_audio` 显式释放过输出流。设备监视器必须尊重这个状态，
    /// 否则轮询会把「刻意释放」当成「流挂了」，1 秒后又开一条 paused 流。
    audio_disposed: bool,
}

/// 跟踪共享模式输出流（`OutputSink::Shared`）在暂停期间的底层音频缓冲状态。
///
/// Windows WASAPI 共享模式下 `cpal::Stream::pause()` 仅调用 `IAudioClient::Stop()`
/// 而不会清空 endpoint buffer。若在暂停期间执行了 seek 或切换曲目，恢复播放前必须
/// 重建共享输出流，否则会先播出滞留在系统缓冲区内的旧音频片段。
#[flutter_rust_bridge::frb(ignore)]
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
struct SharedSinkBufferState {
    /// 共享流是在正在播放的状态下被暂停的，系统缓冲区内可能残留未播完的旧音频帧。
    has_stale_buffer: bool,
    /// 暂停期间已替换播放源（seek 或切歌），下次恢复播放前需要重建共享流以清空缓冲。
    needs_reset_on_play: bool,
}

impl SharedSinkBufferState {
    fn clear(&mut self) {
        self.has_stale_buffer = false;
        self.needs_reset_on_play = false;
    }

    /// 共享流进入暂停态时调用；仅当此前确实处于播放状态，缓冲区才可能残留旧数据。
    fn mark_paused(&mut self, was_playing: bool) {
        if was_playing {
            self.has_stale_buffer = true;
        }
    }

    /// 在暂停状态下替换当前播放源（如暂停后 seek 或加载新曲目）时调用。
    fn mark_paused_deck_replaced(&mut self) {
        if self.has_stale_buffer {
            self.needs_reset_on_play = true;
            self.has_stale_buffer = false;
        }
    }

    /// 即将以 `auto_play = true` 打开新曲目时，是否需要先销毁并重建共享流。
    fn take_needs_rebuild_for_auto_play(&mut self) -> bool {
        let should_rebuild = self.needs_reset_on_play || self.has_stale_buffer;
        self.clear();
        should_rebuild
    }

    /// 恢复播放（`play_all`）时，是否需要先重建共享流。
    fn needs_reset_on_play(&self) -> bool {
        self.needs_reset_on_play
    }

    /// 共享流直接恢复播放（无需重建）时，清空残留标记。
    fn mark_resumed(&mut self) {
        self.has_stale_buffer = false;
    }
}

struct PendingEdit {
    path: String,
    position: Duration,
    was_playing: bool,
    gain: f32,
}

struct EndNotifySource<I, F>
where
    F: FnMut(),
{
    input: I,
    callback: F,
    signal_sent: bool,
}

impl<I, F> EndNotifySource<I, F>
where
    F: FnMut(),
{
    fn new(input: I, callback: F) -> Self {
        Self {
            input,
            callback,
            signal_sent: false,
        }
    }
}

impl<I, F> Iterator for EndNotifySource<I, F>
where
    I: Iterator,
    F: FnMut(),
{
    type Item = I::Item;

    fn next(&mut self) -> Option<Self::Item> {
        let next = self.input.next();
        if !self.signal_sent && next.is_none() {
            self.signal_sent = true;
            (self.callback)();
        }
        next
    }
}

impl<I, F> Source for EndNotifySource<I, F>
where
    I: Source,
    F: FnMut(),
{
    fn current_span_len(&self) -> Option<usize> {
        self.input.current_span_len()
    }

    fn channels(&self) -> rodio::ChannelCount {
        self.input.channels()
    }

    fn sample_rate(&self) -> rodio::SampleRate {
        self.input.sample_rate()
    }

    fn total_duration(&self) -> Option<Duration> {
        self.input.total_duration()
    }

    fn try_seek(&mut self, pos: Duration) -> Result<(), rodio::source::SeekError> {
        self.input.try_seek(pos)
    }
}

#[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos", target_os = "ios"))]
const BUFFER_DURATION_SECS: usize = 3;
#[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos", target_os = "ios"))]
const MIN_PREFETCH_BUFFER_CAPACITY: usize = 176_400; // ~2 seconds of 44.1kHz stereo
#[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos", target_os = "ios"))]
const MICRO_RAMP_SAMPLES: usize = 256; // ~5.8ms micro-ramp in at 44.1kHz stereo

#[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos", target_os = "ios"))]
struct PrefetchSource {
    consumer: rtrb::Consumer<f32>,
    stop_flag: Arc<AtomicBool>,
    is_eof: Arc<AtomicBool>,
    channels: rodio::ChannelCount,
    sample_rate: rodio::SampleRate,
    total_duration: Option<Duration>,
    ramp_counter: usize,
    last_sample: f32,
    underrun_ramp: usize,
}

#[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos", target_os = "ios"))]
impl PrefetchSource {
    fn new<S>(source: S) -> Self
    where
        S: Source<Item = f32> + Send + 'static,
    {
        let channels = source.channels();
        let sample_rate = source.sample_rate();
        let total_duration = source.total_duration();

        let samples_per_sec = (sample_rate.get() as usize).saturating_mul(channels.get() as usize);
        let capacity = samples_per_sec
            .saturating_mul(BUFFER_DURATION_SECS)
            .max(MIN_PREFETCH_BUFFER_CAPACITY);

        // Target ~0.8s of audio pre-roll before releasing to playback engine
        let target_preroll = (samples_per_sec * 8 / 10).min(capacity / 2).max(4096);

        let (mut producer, consumer) = rtrb::RingBuffer::<f32>::new(capacity);
        let stop_flag = Arc::new(AtomicBool::new(false));
        let is_eof = Arc::new(AtomicBool::new(false));

        let preroll_sync = Arc::new((Mutex::new(false), Condvar::new()));
        let thread_preroll_sync = Arc::clone(&preroll_sync);

        let thread_stop_flag = Arc::clone(&stop_flag);
        let thread_is_eof = Arc::clone(&is_eof);

        thread::Builder::new()
            .name("AudioPrefetchWorker".to_string())
            .spawn(move || {
                let mut source = source;
                let mut preroll_notified = false;

                while !thread_stop_flag.load(Ordering::Relaxed) {
                    let available = producer.slots();
                    if available == 0 {
                        if !preroll_notified {
                            let (lock, cvar) = &*thread_preroll_sync;
                            if let Ok(mut ready) = lock.lock() {
                                *ready = true;
                                cvar.notify_all();
                            }
                            preroll_notified = true;
                        }
                        thread::sleep(Duration::from_millis(50));
                        continue;
                    }

                    // Fill in chunks up to 4096 samples to sustain high I/O throughput
                    let chunk_size = available.min(4096);
                    let mut eof = false;

                    for _ in 0..chunk_size {
                        match source.next() {
                            Some(sample) => {
                                if producer.push(sample).is_err() {
                                    // Consumer dropped
                                    return;
                                }
                            }
                            None => {
                                eof = true;
                                break;
                            }
                        }
                    }

                    if !preroll_notified {
                        let slots_filled = capacity.saturating_sub(producer.slots());
                        if slots_filled >= target_preroll || eof {
                            let (lock, cvar) = &*thread_preroll_sync;
                            if let Ok(mut ready) = lock.lock() {
                                *ready = true;
                                cvar.notify_all();
                            }
                            preroll_notified = true;
                        }
                    }

                    if eof {
                        thread_is_eof.store(true, Ordering::Release);
                        break;
                    }
                }

                if !preroll_notified {
                    let (lock, cvar) = &*thread_preroll_sync;
                    if let Ok(mut ready) = lock.lock() {
                        *ready = true;
                        cvar.notify_all();
                    }
                }
            })
            .expect("spawn audio prefetch thread failed");

        // Wait with a bounded timeout for pre-roll so start of playback has a full cushion
        {
            let (lock, cvar) = &*preroll_sync;
            if let Ok(ready_guard) = lock.lock() {
                let _ = cvar.wait_timeout_while(
                    ready_guard,
                    Duration::from_millis(500),
                    |ready| !*ready,
                );
            }
        }

        Self {
            consumer,
            stop_flag,
            is_eof,
            channels,
            sample_rate,
            total_duration,
            ramp_counter: 0,
            last_sample: 0.0,
            underrun_ramp: MICRO_RAMP_SAMPLES,
        }
    }
}

#[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos", target_os = "ios"))]
impl Drop for PrefetchSource {
    fn drop(&mut self) {
        self.stop_flag.store(true, Ordering::Release);
    }
}

#[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos", target_os = "ios"))]
impl Iterator for PrefetchSource {
    type Item = f32;

    fn next(&mut self) -> Option<Self::Item> {
        match self.consumer.pop() {
            Ok(mut sample) => {
                if self.ramp_counter < MICRO_RAMP_SAMPLES {
                    let ramp = self.ramp_counter as f32 / MICRO_RAMP_SAMPLES as f32;
                    sample *= ramp;
                    self.ramp_counter += 1;
                }
                if self.underrun_ramp < MICRO_RAMP_SAMPLES {
                    let ramp = self.underrun_ramp as f32 / MICRO_RAMP_SAMPLES as f32;
                    sample *= ramp;
                    self.underrun_ramp += 1;
                }
                self.last_sample = sample;
                Some(sample)
            }
            Err(_) => {
                if self.is_eof.load(Ordering::Acquire) && self.consumer.is_empty() {
                    None
                } else {
                    self.underrun_ramp = 0;
                    if self.last_sample.abs() > 1e-4 {
                        self.last_sample *= 0.85;
                        Some(self.last_sample)
                    } else {
                        self.last_sample = 0.0;
                        Some(0.0)
                    }
                }
            }
        }
    }
}

#[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos", target_os = "ios"))]
impl Source for PrefetchSource {
    fn current_span_len(&self) -> Option<usize> {
        None
    }

    fn channels(&self) -> rodio::ChannelCount {
        self.channels
    }

    fn sample_rate(&self) -> rodio::SampleRate {
        self.sample_rate
    }

    fn total_duration(&self) -> Option<Duration> {
        self.total_duration
    }

    fn try_seek(&mut self, _pos: Duration) -> Result<(), rodio::source::SeekError> {
        Err(rodio::source::SeekError::Other(std::sync::Arc::new(
            std::io::Error::other("PrefetchSource seeks via deck recreation"),
        )))
    }
}

impl PlayerController {
    fn new() -> Self {
        Self {
            output_mode: AudioOutputMode::Shared,
            target_output_device_id: None,
            release_on_pause: true,
            bit_perfect: false,
            sink: None,
            active_output_device_name: None,
            pending_output_device_name: None,
            current_deck: None,
            incoming_deck: None,
            equalizer: EqualizerShared::new(EqualizerConfig::default()),
            normalization_gain_db: 0.0,
            reverb: ReverbShared::new(ReverbConfig::default()),
            playback_speed: Arc::new(SpeedShared::new(1.0)),
            volume: 1.0,
            transition_generation: 0,
            volume_fade_generation: 0,
            cached_path: None,
            cached_pcm: None,
            cached_channels: 0,
            cached_sample_rate: 0,
            pending_edit: None,
            pause_fade_in_progress: false,
            pending_playback_state: None,
            last_decode_engine: None,
            last_fft_request_time: Arc::new(Mutex::new(std::time::Instant::now())),
            last_error: None,
            last_error_kind: None,
            sink_invalidated: false,
            shared_sink_buffer: SharedSinkBufferState::default(),
            audio_disposed: false,
        }
    }

    fn record_fft_request(&self) {
        if let Ok(mut last) = self.last_fft_request_time.lock() {
            *last = std::time::Instant::now();
        }
    }

    fn ensure_audio_output(&mut self) -> Result<(), String> {
        // 真正需要输出流了（播放/加载/切换输出设置），解除 dispose 留下的静默期。
        self.audio_disposed = false;
        if self.sink.is_some() {
            return Ok(());
        }

        #[cfg(target_os = "windows")]
        if self.output_mode == AudioOutputMode::WasapiExclusive {
            let (target_sr, target_ch) = self.get_desired_exclusive_format();
            match super::wasapi_sink::wasapi_impl::WasapiExclusiveSink::open(
                self.target_output_device_id.as_deref(),
                target_sr,
                target_ch,
            ) {
                Ok(w_sink) => {
                    let dev_name = w_sink.device_name().to_string();
                    info!(
                        "[WasapiExclusive] Opened WASAPI exclusive sink on '{}' ({}Hz, {}ch)",
                        dev_name, target_sr, target_ch
                    );
                    self.active_output_device_name = Some(dev_name);
                    self.sink = Some(OutputSink::WasapiExclusive(w_sink));
                    return Ok(());
                }
                Err(e) => {
                    warn!(
                        "[WasapiExclusive] Failed to open WASAPI exclusive sink: {e}, falling back to shared output"
                    );
                }
            }
        }

        info!("[AudioDeviceMonitor] ensure_audio_output: opening new default output");
        let (sink, device_name) = Self::open_current_default_output()?;
        info!(
            "[AudioDeviceMonitor] ensure_audio_output: opened device '{}'",
            device_name
        );
        self.sink = Some(OutputSink::Shared(sink));
        self.active_output_device_name = Some(device_name);
        Ok(())
    }

    fn get_desired_exclusive_format(&self) -> (u32, u16) {
        if self.cached_sample_rate > 0 && self.cached_channels > 0 {
            (self.cached_sample_rate, self.cached_channels as u16)
        } else {
            (PLAYBACK_SAMPLE_RATE, 2)
        }
    }

    fn open_current_default_output() -> Result<(MixerDeviceSink, String), String> {
        let device = default_audio_host()
            .default_output_device()
            .ok_or_else(|| "no default audio output device available".to_string())?;
        Self::open_output_device(device)
    }

    fn open_output_device(device: rodio::cpal::Device) -> Result<(MixerDeviceSink, String), String> {
        let device_name = describe_output_device(&device);
        let preferred = DeviceSinkBuilder::from_device(device.clone())
            .map_err(|e| format!("prepare preferred audio device failed: {e}"))?
            .with_sample_rate(
                std::num::NonZeroU32::new(PLAYBACK_SAMPLE_RATE)
                    .expect("playback sample rate must be non-zero"),
            )
            .with_buffer_size(rodio::cpal::BufferSize::Fixed(2048));
        let sink = match preferred
            .with_error_callback(report_audio_stream_error)
            .open_stream()
        {
            Ok(sink) => sink,
            Err(preferred_error) => {
                info!(
                    "[AudioTrace][Output] preferred sample_rate={} rejected: {}; falling back to device default",
                    PLAYBACK_SAMPLE_RATE, preferred_error
                );
                let builder = DeviceSinkBuilder::from_device(device)
                    .map_err(|e| format!("open default audio device failed: {e}"))?
                    .with_error_callback(report_audio_stream_error);

                builder
                    .open_sink_or_fallback()
                    .or_else(|_| {
                        info!(
                            "[AudioTrace][Output] default device fallback failed, trying open_default_sink"
                        );
                        DeviceSinkBuilder::open_default_sink()
                    })
                    .map_err(|e| format!("open default audio device failed: {e}"))?
            }
        };
        info!(
            "[AudioTrace][Output] device={} channels={} sample_rate={} buffer_size={:?}",
            device_name,
            sink.config().channel_count(),
            sink.config().sample_rate(),
            sink.config().buffer_size()
        );
        Ok((sink, device_name))
    }

    fn create_player(&self) -> Result<Arc<Player>, String> {
        let sink = self
            .sink
            .as_ref()
            .ok_or_else(|| "audio output is not initialized".to_string())?;
        Ok(Arc::new(Player::connect_new(&sink.mixer())))
    }

    fn public_deck(&self) -> Option<&PlaybackDeck> {
        self.incoming_deck.as_ref().or(self.current_deck.as_ref())
    }

    pub(super) fn public_path(&self) -> Option<&str> {
        self.public_deck().map(|deck| deck.loaded_path.as_str())
    }

    fn public_position(&self) -> Duration {
        self.public_deck()
            .map(PlaybackDeck::playback_position)
            .unwrap_or(Duration::ZERO)
    }

    fn any_deck_playing(&self) -> bool {
        self.current_deck
            .as_ref()
            .map(PlaybackDeck::is_playing)
            .unwrap_or(false)
            || self
                .incoming_deck
                .as_ref()
                .map(PlaybackDeck::is_playing)
                .unwrap_or(false)
    }

    fn invalidate_waveform_cache(&mut self) {
        self.cached_path = None;
        self.cached_pcm = None;
        self.cached_channels = 0;
        self.cached_sample_rate = 0;
    }

    fn warm_waveform_cache_for_public_path(&mut self) {
        // Immediately release the previous song's PCM cache and do not warm a new one in memory
        self.invalidate_waveform_cache();
    }

    fn open_deck_from_path(
        &mut self,
        path: &str,
        start_offset: Duration,
        auto_play: bool,
        gain: f32,
    ) -> Result<PlaybackDeck, String> {
        let backend = DecoderBackend::open(path)?;
        self.open_deck_from_backend(path, backend, start_offset, auto_play, gain)
    }

    fn open_deck_from_backend(
        &mut self,
        path: &str,
        mut backend: DecoderBackend,
        start_offset: Duration,
        auto_play: bool,
        gain: f32,
    ) -> Result<PlaybackDeck, String> {
        let total = backend.total_duration().unwrap_or(Duration::ZERO);
        let clamped_offset = if total.is_zero() {
            start_offset
        } else {
            start_offset.min(total)
        };

        let mut seek_success = false;
        if clamped_offset > Duration::ZERO {
            if let Ok(()) = backend.seek_to(clamped_offset) {
                seek_success = true;
                info!("[DecoderBackend] Fast seeked backend to {:?}", clamped_offset);
            } else {
                warn!("[DecoderBackend] Fast seek failed or not supported, falling back to skip_duration");
            }
        }

        let decode_engine = backend.engine().to_string();
        let decoded_source = backend.into_source();
        let src_channels = decoded_source.channels().get();
        let src_sample_rate = decoded_source.sample_rate().get();
        self.cached_channels = src_channels as usize;
        self.cached_sample_rate = src_sample_rate;

        #[cfg(target_os = "windows")]
        if self.output_mode == AudioOutputMode::WasapiExclusive {
            let needs_reopen = match &self.sink {
                Some(OutputSink::WasapiExclusive(w)) => {
                    w.format_config().sample_rate != src_sample_rate
                        || w.format_config().channels != src_channels
                }
                _ => true,
            };
            if needs_reopen {
                info!(
                    "[WasapiExclusive] Auto-switching hardware sample rate: {}Hz, {}ch",
                    src_sample_rate, src_channels
                );
                self.sink = None;
                if let Ok(w_sink) = super::wasapi_sink::wasapi_impl::WasapiExclusiveSink::open(
                    self.target_output_device_id.as_deref(),
                    src_sample_rate,
                    src_channels,
                ) {
                    self.active_output_device_name = Some(w_sink.device_name().to_string());
                    self.sink = Some(OutputSink::WasapiExclusive(w_sink));
                }
            }
        }

        if auto_play && self.shared_sink_buffer.take_needs_rebuild_for_auto_play() {
            if matches!(self.sink, Some(OutputSink::Shared(_))) {
                info!(
                    "[AudioOutput] Rebuilding shared sink before auto_play to flush stale paused buffer"
                );
                self.sink = None;
                self.active_output_device_name = None;
            }
        }

        self.ensure_audio_output()?;

        let player = self.create_player()?;
        let latest_fft = Arc::new(Mutex::new(vec![0.0; RAW_FFT_BINS]));
        clear_fft_buffer(&latest_fft);

        // 音量必须在这里套用 master volume，无条件、无分支。
        // 曾经在 WasapiExclusive + bit_perfect 下强制 set_volume(1.0)（想保持数字直通），
        // 结果是：任何「重建 deck」的路径都会把实际输出拉回满电平，而 c.volume 不变，
        // 于是 UI 仍显示旧音量、耳朵却是 100%。手动切歌之所以没这个问题，是因为
        // 走淡入淡出/crossfade 时 drive_volume_fade / drive_crossfade 会不断重设
        // master volume；而自动播完切歌走 ImmediateTransition → load_audio_file(auto_play=false)
        // → play_audio(0) → play_all()，在独占 + 释放设备于暂停时还会 replace_current_from_path
        // 重建一次 deck，这条链路上没有任何地方补 master volume。
        // bit-perfect 的语义只包含「不做重采样 / 旁路 EQ 与变速」（见 is_bit_perfect 分支），
        // 不包含跳过数字音量。
        player.set_volume((self.volume * gain).clamp(0.0, 1.0));

        info!(
            "[AudioTrace][Decode] path={} engine={} channels={} sample_rate={} duration_ms={} master_volume={} gain={} applied_volume={} auto_play={}",
            path,
            decode_engine,
            decoded_source.channels(),
            decoded_source.sample_rate(),
            total.as_millis(),
            self.volume,
            gain,
            (self.volume * gain).clamp(0.0, 1.0),
            auto_play
        );
        let output_config = self
            .sink
            .as_ref()
            .ok_or_else(|| "audio output is not initialized".to_string())?
            .config();
        let output_channels = output_config.channel_count();
        let output_sample_rate = output_config.sample_rate();
        info!(
            "[AudioTrace][Chain] normalize_source from_channels={} from_sample_rate={} to_channels={} to_sample_rate={}",
            decoded_source.channels(),
            decoded_source.sample_rate(),
            output_channels,
            output_sample_rate
        );
        let normalized_source: Box<dyn Source<Item = f32> + Send> =
            normalize_audio_source(decoded_source, output_channels, output_sample_rate);
        let is_bit_perfect = self.output_mode == AudioOutputMode::WasapiExclusive && self.bit_perfect;
        let pre_seek_source: Box<dyn Source<Item = f32> + Send> =
            if clamped_offset > Duration::ZERO && !seek_success {
                Box::new(normalized_source.skip_duration(clamped_offset))
            } else {
                normalized_source
            };

        #[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos", target_os = "ios"))]
        let prefetched_source: Box<dyn Source<Item = f32> + Send> = Box::new(PrefetchSource::new(pre_seek_source));
        #[cfg(not(any(target_os = "windows", target_os = "linux", target_os = "macos", target_os = "ios")))]
        let prefetched_source: Box<dyn Source<Item = f32> + Send> = pre_seek_source;

        let normalization_gain_bits = Arc::new(AtomicU32::new(self.normalization_gain_db.to_bits()));
        let post_prefetch_source: Box<dyn Source<Item = f32> + Send> = if is_bit_perfect {
            prefetched_source
        } else {
            let eq_source = EqSource::new_with_normalization(
                prefetched_source,
                Arc::clone(&self.equalizer),
                Arc::clone(&normalization_gain_bits),
            );
            Box::new(ReverbSource::new(eq_source, Arc::clone(&self.reverb)))
        };

        let speed_source: Box<dyn Source<Item = f32> + Send> = if is_bit_perfect {
            post_prefetch_source
        } else {
            Box::new(SpeedSource::new(post_prefetch_source, Arc::clone(&self.playback_speed)))
        };
        let fft_source = FftSource::new(
            speed_source,
            Arc::clone(&latest_fft),
            Arc::clone(&self.last_fft_request_time),
        );
        let playback_source = fft_source;

        let end_path = path.to_string();
        let notifying_source = EndNotifySource::new(
            playback_source,
            move || {
                if let Ok(mut c) = controller().lock() {
                    c.mark_track_ended(&end_path);
                }
            },
        );
        info!(
            "[AudioTrace][Chain] before_player channels={} sample_rate={} speed={}",
            notifying_source.channels(),
            notifying_source.sample_rate(),
            self.playback_speed.get_speed()
        );
        player.append(notifying_source);
        if auto_play {
            if let Some(sink) = self.sink.as_ref() {
                sink.play();
            }
            player.play();
        } else {
            player.pause();
            if let Some(sink) = self.sink.as_ref() {
                sink.pause();
                if matches!(sink, OutputSink::Shared(_)) {
                    self.shared_sink_buffer.mark_paused_deck_replaced();
                }
            }
            #[cfg(target_os = "windows")]
            if self.output_mode == AudioOutputMode::WasapiExclusive && self.release_on_pause {
                info!("[WasapiExclusive] Releasing exclusive sink after paused deck setup");
                self.sink = None;
                self.active_output_device_name = None;
            }
        }

        Ok(PlaybackDeck {
            player,
            latest_fft,
            loaded_path: path.to_string(),
            loaded_duration: total,
            source_start_offset: clamped_offset,
            gain,
            normalization_gain_bits,
            decode_engine,
        })
    }

    #[allow(dead_code)]
    fn replace_current_from_path(
        &mut self,
        path: &str,
        start_offset: Duration,
        auto_play: bool,
    ) -> Result<(), String> {
        let backend = DecoderBackend::open(path)?;
        self.replace_current_from_backend(path, backend, start_offset, auto_play)
    }

    fn replace_current_from_backend(
        &mut self,
        path: &str,
        backend: DecoderBackend,
        start_offset: Duration,
        auto_play: bool,
    ) -> Result<(), String> {
        self.pause_fade_in_progress = false;
        // 与 dispose 同理：这次通知会先于本次加载的结果发出，旧错误不能搭上这帧。
        self.clear_last_error();
        self.clear_pending_playback_state();
        let previous_public_path = self.public_path().map(str::to_string);
        let deck = self.open_deck_from_backend(path, backend, start_offset, auto_play, 1.0)?;
        self.last_decode_engine = Some(deck.decode_engine.clone());

        self.transition_generation = self.transition_generation.wrapping_add(1);
        if let Some(incoming) = self.incoming_deck.take() {
            incoming.clear();
        }
        if let Some(current) = self.current_deck.replace(deck) {
            current.clear();
        }
        if previous_public_path.as_deref() != Some(path) {
            self.warm_waveform_cache_for_public_path();
        }
        super::notify_playback_state_changed();
        Ok(())
    }

    fn settle_to_public_deck(&mut self) {
        if self.incoming_deck.is_none() {
            return;
        }

        let previous_public_path = self.public_path().map(str::to_string);
        self.transition_generation = self.transition_generation.wrapping_add(1);
        if let Some(mut incoming) = self.incoming_deck.take() {
            incoming.gain = 1.0;
            incoming.apply_master_volume(self.volume);
            if let Some(current) = self.current_deck.take() {
                current.clear();
            }
            self.current_deck = Some(incoming);
        }
        if previous_public_path.as_deref() != self.public_path() {
            self.warm_waveform_cache_for_public_path();
        }
        super::notify_playback_state_changed();
    }

    fn playback_state_snapshot(&self) -> PlaybackState {
        let public_deck = self.public_deck();
        let is_playing = public_deck.map(PlaybackDeck::is_playing).unwrap_or(false)
            && !self.pause_fade_in_progress
            && self.sink.is_some();

        PlaybackState {
            playback_state: self.pending_playback_state.clone(),
            position_ms: self.public_position().as_millis().min(i64::MAX as u128) as i64,
            duration_ms: public_deck
                .map(|deck| deck.loaded_duration.as_millis().min(i64::MAX as u128) as i64)
                .unwrap_or(0),
            is_playing,
            volume: self.volume,
            path: public_deck.map(|deck| deck.loaded_path.clone()),
            error: self.last_error.clone(),
            error_kind: self.last_error_kind,
        }
    }

    /// 唯一写入 `last_error` 的入口：消息与归属必须同时落库，避免出现
    /// 「有 error 但没有 kind」导致上层按曲目损坏兜底。
    fn set_last_error(&mut self, message: impl Into<String>, kind: PlaybackErrorKind) {
        self.last_error = Some(message.into());
        self.last_error_kind = Some(kind);
    }

    fn clear_last_error(&mut self) {
        self.last_error = None;
        self.last_error_kind = None;
    }

    fn clear_pending_playback_state(&mut self) {
        self.pending_playback_state = None;
        super::notify_playback_state_changed();
    }

    fn mark_track_ended(&mut self, path: &str) {
        if self.public_path() == Some(path) {
            self.pending_playback_state = Some("ENDED".to_string());
            super::notify_playback_state_changed();
        }
    }

    fn play_all(&mut self) -> Result<(), String> {
        #[cfg(target_os = "windows")]
        if self.output_mode == AudioOutputMode::WasapiExclusive
            && (self.sink.is_none() || self.sink_invalidated)
        {
            if let Some(path) = self.public_path().map(str::to_string) {
                let pos = self.public_position();
                info!(
                    "[WasapiExclusive] Re-acquiring exclusive sink on play at pos {:?}",
                    pos
                );
                self.sink_invalidated = false;
                self.sink = None;
                self.active_output_device_name = None;
                return self.replace_current_from_path(&path, pos, true);
            }
        }

        if self.sink_invalidated
            || self.sink.is_none()
            || self.shared_sink_buffer.needs_reset_on_play()
        {
            if let Some(path) = self.public_path().map(str::to_string) {
                let pos = self.public_position();
                info!(
                    "[AudioOutput] Re-acquiring sink on play at pos {:?} (invalidated={}, missing={}, reset_shared={})",
                    pos,
                    self.sink_invalidated,
                    self.sink.is_none(),
                    self.shared_sink_buffer.needs_reset_on_play()
                );
                self.sink_invalidated = false;
                self.shared_sink_buffer.clear();
                self.sink = None;
                self.active_output_device_name = None;
                return self.replace_current_from_path(&path, pos, true);
            }
        }

        if let Some(sink) = self.sink.as_ref() {
            sink.play();
            if matches!(sink, OutputSink::Shared(_)) {
                self.shared_sink_buffer.mark_resumed();
            }
        }
        if let Some(current) = self.current_deck.as_ref() {
            current.player.play();
        }
        if let Some(incoming) = self.incoming_deck.as_ref() {
            incoming.player.play();
        }
        Ok(())
    }

    fn pause_all(&mut self) {
        let was_playing = self.any_deck_playing();
        if let Some(current) = self.current_deck.as_ref() {
            current.player.pause();
        }
        if let Some(incoming) = self.incoming_deck.as_ref() {
            incoming.player.pause();
        }
        if let Some(sink) = self.sink.as_ref() {
            sink.pause();
            if matches!(sink, OutputSink::Shared(_)) {
                self.shared_sink_buffer.mark_paused(was_playing);
            }
        }
        #[cfg(target_os = "windows")]
        if self.output_mode == AudioOutputMode::WasapiExclusive && self.release_on_pause {
            info!("[WasapiExclusive] Releasing exclusive sink on pause");
            self.sink = None;
            self.active_output_device_name = None;
        }
    }

    fn toggle_all(&mut self) -> Result<bool, String> {
        let public_deck = self
            .public_deck()
            .ok_or_else(|| "player is not initialized".to_string())?;
        let is_paused = public_deck.player.is_paused()
            || self.sink.is_none()
            || self.sink_invalidated;
        if is_paused {
            self.play_all()?;
            Ok(true)
        } else {
            self.pause_all();
            Ok(false)
        }
    }

    fn set_master_volume(&mut self, volume: f32) {
        self.volume = volume.clamp(0.0, 1.0);
        // Only apply immediately if no volume fade is active
        // (In a more complex impl, we'd adjust the target of the active fade)
        if let Some(current) = self.current_deck.as_ref() {
            current.apply_master_volume(self.volume);
        }
        if let Some(incoming) = self.incoming_deck.as_ref() {
            incoming.apply_master_volume(self.volume);
        }
    }

    fn start_volume_fade(&mut self, from: f32, to: f32, duration: Duration, on_complete: bool) {
        self.volume_fade_generation = self.volume_fade_generation.wrapping_add(1);
        let generation = self.volume_fade_generation;
        let master_volume_on_start = self.volume;

        thread::spawn(move || {
            drive_volume_fade(
                generation,
                from,
                to,
                duration,
                master_volume_on_start,
                on_complete,
            );
        });
    }

    #[allow(dead_code)]
    fn start_crossfade(&mut self, path: &str, duration: Duration) -> Result<(), String> {
        let backend = DecoderBackend::open(path)?;
        self.start_crossfade_with_backend(path, backend, duration)
    }

    fn start_crossfade_with_backend(
        &mut self,
        path: &str,
        backend: DecoderBackend,
        duration: Duration,
    ) -> Result<(), String> {
        if self.current_deck.is_none() || !self.any_deck_playing() || duration.is_zero() {
            return self.replace_current_from_backend(path, backend, Duration::ZERO, true);
        }

        let mut incoming = self.open_deck_from_backend(path, backend, Duration::ZERO, true, 0.0)?;
        incoming.gain = 0.0;
        incoming.apply_master_volume(self.volume);

        self.transition_generation = self.transition_generation.wrapping_add(1);
        let generation = self.transition_generation;

        if let Some(previous_incoming) = self.incoming_deck.replace(incoming) {
            previous_incoming.clear();
        }
        if let Some(current) = self.current_deck.as_mut() {
            current.gain = 1.0;
            current.apply_master_volume(self.volume);
        }
        self.warm_waveform_cache_for_public_path();

        thread::spawn(move || {
            drive_crossfade(generation, duration);
        });

        super::notify_playback_state_changed();
        Ok(())
    }

    fn poll_output_device(&mut self) {
        // dispose / stop 之后的「无输出流」是刻意的，不是故障。
        if self.audio_disposed {
            return;
        }

        #[cfg(target_os = "windows")]
        if self.output_mode == AudioOutputMode::WasapiExclusive {
            self.poll_exclusive_output_device();
            return;
        }

        let current_default_device = default_audio_host().default_output_device();
        let current_name = current_default_device.as_ref().map(describe_output_device);

        let device_changed = self.active_output_device_name != current_name;
        if !device_changed {
            self.pending_output_device_name = None;
        }
        // 注意：`sink.is_none()` 不再是恢复条件 —— 它同时代表「已释放」（dispose /
        // 独占 release_on_pause），会把刻意的释放撤销掉。只有在「确实有曲目在播，
        // 但输出流不见了」这种真异常下才补建。
        let sink_lost_while_playing = self.sink.is_none() && self.any_deck_playing();
        let immediate_recovery = self.sink_invalidated || sink_lost_while_playing;
        let debounced_device_change = if device_changed && !immediate_recovery {
            if self.pending_output_device_name == current_name {
                true
            } else {
                self.pending_output_device_name = current_name.clone();
                false
            }
        } else {
            false
        };
        let needs_recovery = immediate_recovery || debounced_device_change;

        if !needs_recovery {
            return;
        }
        self.pending_output_device_name = None;

        info!(
            "[AudioDeviceMonitor] Output device change/recovery detected: device_changed={}, sink_invalidated={}, sink_is_none={}, sink_lost_while_playing={}, current_name={:?}",
            device_changed,
            self.sink_invalidated,
            self.sink.is_none(),
            sink_lost_while_playing,
            current_name
        );

        let was_playing = self.any_deck_playing();
        let pos = self.public_position();
        let path = self.public_path().map(str::to_string);

        // Clear current dead output and reset invalidation flag
        self.sink = None;
        self.active_output_device_name = None;
        self.sink_invalidated = false;
        self.shared_sink_buffer.clear();

        // Attempt to open new output
        // 这一支只在共享模式下走，独占模式由 poll_exclusive_output_device 处理，
        // 所以这里固定开共享流是与 output_mode 一致的。
        if let Some(device) = current_default_device {
            match Self::open_output_device(device) {
                Ok((new_sink, name)) => {
                    self.sink = Some(OutputSink::Shared(new_sink));
                    self.active_output_device_name = Some(name);
                    self.clear_last_error();
                    if let Some(p) = path {
                        info!("[AudioDeviceMonitor] Restoring playback to {}", p);
                        if let Err(message) = self.replace_current_from_path(&p, pos, was_playing) {
                            error!(
                                "[AudioDeviceMonitor] playback restore failed path={}: {}",
                                p, message
                            );
                            self.set_last_error(
                                format!("playback restore failed: {message}"),
                                PlaybackErrorKind::OutputDevice,
                            );
                            super::notify_playback_state_changed();
                        }
                    } else if let Some(sink) = self.sink.as_ref() {
                        sink.pause();
                    }
                }
                Err(e) => {
                    warn!(
                        "[AudioDeviceMonitor] Failed to open default audio output during recovery: {}",
                        e
                    );
                }
            }
        }
    }

    /// 独占模式的恢复路径。
    ///
    /// 独占流不走 cpal，`active_output_device_name` 是 WASAPI 的友好名、
    /// `describe_output_device` 给的是 cpal 的 DeviceId，两者口径不同，比名字只会
    /// 得到「永远变了」。所以这里只听服务线程自己的健康信号：设备被拔掉/被抢占时
    /// `GetBuffer`/`ReleaseBuffer` 会失败并置位，这里据此重建独占流并接回原曲目。
    #[cfg(target_os = "windows")]
    fn poll_exclusive_output_device(&mut self) {
        let exclusive_failed = match self.sink.as_ref() {
            Some(OutputSink::WasapiExclusive(sink)) => sink.has_failed(),
            _ => false,
        };

        if !(exclusive_failed || self.sink_invalidated) {
            return;
        }

        let was_playing = self.any_deck_playing();
        let pos = self.public_position();
        let path = self.public_path().map(str::to_string);

        info!(
            "[WasapiExclusive] Sink unhealthy (failed={}, invalidated={}), rebuilding output",
            exclusive_failed, self.sink_invalidated
        );

        self.sink = None;
        self.active_output_device_name = None;
        self.sink_invalidated = false;
        self.shared_sink_buffer.clear();

        let Some(p) = path else {
            return;
        };

        // open_deck_from_backend 会按 output_mode 重新尝试独占流，失败才回落共享，
        // 所以这里不需要自己分派。
        if let Err(message) = self.replace_current_from_path(&p, pos, was_playing) {
            error!(
                "[WasapiExclusive] restore failed path={}: {}",
                p, message
            );
            self.set_last_error(
                format!("playback restore failed: {message}"),
                PlaybackErrorKind::OutputDevice,
            );
            super::notify_playback_state_changed();
        }
    }

    fn dispose_audio(&mut self) {
        self.transition_generation = self.transition_generation.wrapping_add(1);
        self.pause_fade_in_progress = false;
        // 顺序很关键：clear_pending_playback_state() 会立刻推一帧快照出去，
        // 若那时 last_error 还在，上层就当成「刚刚发生的错误」再弹一次提示。
        self.clear_last_error();
        // 释放后不再自动恢复输出流，直到真正需要播放。
        self.audio_disposed = true;
        self.clear_pending_playback_state();
        if let Some(incoming) = self.incoming_deck.take() {
            incoming.clear();
        }
        if let Some(current) = self.current_deck.take() {
            current.clear();
        }
        self.active_output_device_name = None;
        self.sink = None;
        self.sink_invalidated = false;
        self.shared_sink_buffer.clear();
        self.cached_path = None;
        self.cached_pcm = None;
        self.cached_channels = 0;
        self.cached_sample_rate = 0;
        self.pending_edit = None;
        self.last_decode_engine = None;
    }

    fn prepare_for_file_write(&mut self) -> Result<(), String> {
        let (path, pos, was_playing, gain) = {
            let deck = self
                .public_deck()
                .ok_or_else(|| "no audio is currently loaded".to_string())?;
            (
                deck.loaded_path.clone(),
                self.public_position(),
                deck.is_playing(),
                deck.gain,
            )
        };

        self.pending_edit = Some(PendingEdit {
            path: path.clone(),
            position: pos,
            was_playing,
            gain,
        });

        info!(
            "[PlayerController] Preparing for file write. Releasing handle for: {}",
            path
        );

        self.transition_generation = self.transition_generation.wrapping_add(1);
        if let Some(incoming) = self.incoming_deck.take() {
            incoming.clear();
        }
        if let Some(current) = self.current_deck.take() {
            current.clear();
        }

        Ok(())
    }

    fn finish_file_write(&mut self) -> Result<(), String> {
        let edit = self
            .pending_edit
            .take()
            .ok_or_else(|| "no pending edit state found".to_string())?;

        info!(
            "[PlayerController] File write finished. Restoring playback for: {}",
            edit.path
        );

        let deck =
            self.open_deck_from_path(&edit.path, edit.position, edit.was_playing, edit.gain)?;
        self.current_deck = Some(deck);
        self.clear_last_error();
        self.clear_pending_playback_state();

        if self.public_path() != Some(&edit.path) {
            self.warm_waveform_cache_for_public_path();
        }

        Ok(())
    }
}

fn describe_output_device(device: &rodio::cpal::Device) -> String {
    format!("{:?}", device.id())
}

fn report_audio_stream_error(error: rodio::cpal::Error) {
    let message = format!("audio output stream error: {error}");
    let is_transient = message.contains("underrun") || message.contains("overrun");
    if is_transient {
        warn!("[AudioDeviceMonitor] Transient stream warning: {}", message);
    } else {
        error!("[AudioDeviceMonitor] Fatal audio stream error: {}", message);
        if let Ok(mut controller) = controller().lock() {
            controller.set_last_error(message, PlaybackErrorKind::OutputDevice);
            controller.sink_invalidated = true;
            super::notify_playback_state_changed();
        }
    }
}

fn start_default_output_monitor() {
    DEFAULT_OUTPUT_MONITOR.get_or_init(|| {
        thread::spawn(|| loop {
            thread::sleep(DEFAULT_OUTPUT_POLL_INTERVAL);

            if let Ok(mut c) = controller().lock() {
                c.poll_output_device();
            }
        });
    });
}

pub(crate) fn snapshot_playback_state() -> PlaybackState {
    controller()
        .lock()
        .map(|c| c.playback_state_snapshot())
        .unwrap_or(PlaybackState {
            playback_state: None,
            position_ms: 0,
            duration_ms: 0,
            is_playing: false,
            volume: 1.0,
            path: None,
            error: None,
            error_kind: None,
        })
}

pub(crate) fn stress_diagnostic_details() -> serde_json::Value {
    controller()
        .lock()
        .map(|c| {
            serde_json::json!({
                "decode_engine": c.last_decode_engine,
                "output_device": c.active_output_device_name,
                "playback_speed": c.playback_speed.get_speed(),
                "volume": c.volume,
                "has_output_sink": c.sink.is_some(),
                "audio_disposed": c.audio_disposed,
                "sink_invalidated": c.sink_invalidated,
                "transition_generation": c.transition_generation,
            })
        })
        .unwrap_or_else(|_| serde_json::json!({"controller_lock": "poisoned"}))
}

pub(super) fn _snapshot_loaded_path() -> Option<String> {
    controller()
        .lock()
        .ok()
        .and_then(|c| c.public_path().map(str::to_string))
}

pub fn get_audio_pcm(path: Option<String>, sample_stride: usize) -> Result<Vec<f32>, String> {
    let use_cache = sample_stride == 0;
    let (target_path, verify_loaded_path) = {
        let c = controller()
            .lock()
            .map_err(|_| "player lock poisoned".to_string())?;

        match path {
            Some(ref explicit_path) if explicit_path.trim().is_empty() => {
                return Err("path is empty".to_string());
            }
            Some(explicit_path) => {
                if use_cache && c.cached_path.as_deref() == Some(explicit_path.as_str()) {
                    if let Some(cached) = c.cached_pcm.as_ref() {
                        return Ok((**cached).clone());
                    }
                }
                (explicit_path, false)
            }
            None => {
                let Some(public_path) = c.public_path().map(str::to_string) else {
                    return Err("no audio is currently loaded".to_string());
                };

                if use_cache && c.cached_path.as_deref() == Some(public_path.as_str()) {
                    if let Some(cached) = c.cached_pcm.as_ref() {
                        return Ok((**cached).clone());
                    }
                }

                (public_path, true)
            }
        }
    };

    let mut source = CoreAudioSource::open(&target_path)
        .map_err(|e| format!("open audio source failed: {}", e))?;
    let channels = source.channels() as usize;
    let sample_rate = source.sample_rate();
    let mut pcm = Vec::new();
    let sample_stride = sample_stride.max(1);
    if sample_stride <= 1 {
        for sample in source {
            pcm.push(sample);
        }
    } else {
        let frame_size = 1024;
        let mut count = 0;
        'outer: loop {
            let should_read = count % sample_stride == 0;
            count += 1;
            if should_read {
                for _ in 0..frame_size {
                    for _ in 0..channels {
                        if let Some(s) = source.next() {
                            pcm.push(s);
                        } else {
                            break 'outer;
                        }
                    }
                }
            } else {
                for _ in 0..frame_size {
                    for _ in 0..channels {
                        if source.next().is_none() {
                            break 'outer;
                        }
                    }
                }
            }
        }
    }

    if verify_loaded_path {
        let current_loaded_path = controller()
            .lock()
            .map_err(|_| "player lock poisoned".to_string())?
            .public_path()
            .map(str::to_string);

        if current_loaded_path.as_deref() != Some(target_path.as_str()) {
            return Err("loaded audio changed during PCM extraction, please retry".to_string());
        }
    }

    if use_cache {
        if let Ok(mut c) = controller().lock() {
            if c.public_path() == Some(target_path.as_str()) {
                c.cached_path = Some(target_path);
                c.cached_pcm = Some(Arc::new(pcm.clone()));
                c.cached_channels = channels;
                c.cached_sample_rate = sample_rate;
            }
        }
    }

    Ok(pcm)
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

    let target_path = {
        let c = controller()
            .lock()
            .map_err(|_| "player lock poisoned".to_string())?;

        match path {
            Some(ref explicit_path) if explicit_path.trim().is_empty() => {
                return Err("path is empty".to_string());
            }
            Some(explicit_path) => {
                if c.cached_path.as_deref() == Some(explicit_path.as_str()) {
                    if let Some(cached) = c.cached_pcm.as_ref() {
                        return get_audio_waveform_fallback_with_pcm((**cached).clone(), c.cached_channels as usize, expected_chunks);
                    }
                }
                explicit_path
            }
            None => {
                let Some(public_path) = c.public_path().map(str::to_string) else {
                    return Err("no audio is currently loaded".to_string());
                };

                if c.cached_path.as_deref() == Some(public_path.as_str()) {
                    if let Some(cached) = c.cached_pcm.as_ref() {
                        return get_audio_waveform_fallback_with_pcm((**cached).clone(), c.cached_channels as usize, expected_chunks);
                    }
                }

                public_path
            }
        }
    };

    let mut source = CoreAudioSource::open(&target_path)
        .map_err(|e| format!("open audio source failed: {}", e))?;
    let channels = source.channels() as usize;
    let sample_rate = source.sample_rate();
    if channels == 0 || sample_rate == 0 {
        return Err("invalid audio source".to_string());
    }

    let duration_secs = source.total_duration().map(|d| d.as_secs_f64()).unwrap_or(0.0);
    if duration_secs <= 0.0 {
        // Fallback: decode everything from source
        let mut pcm = Vec::new();
        let stride = sample_stride.max(1);
        if stride <= 1 {
            for sample in source {
                pcm.push(sample);
            }
        } else {
            let frame_size = 1024;
            let mut count = 0;
            'outer: loop {
                let should_read = count % stride == 0;
                count += 1;
                if should_read {
                    for _ in 0..frame_size {
                        for _ in 0..channels {
                            if let Some(s) = source.next() {
                                pcm.push(s);
                            } else {
                                break 'outer;
                            }
                        }
                    }
                } else {
                    for _ in 0..frame_size {
                        for _ in 0..channels {
                            if source.next().is_none() {
                                break 'outer;
                            }
                        }
                    }
                }
            }
        }
        return get_audio_waveform_fallback_with_pcm(pcm, channels, expected_chunks);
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
    let mut window_sample_counts = vec![0; window_count];

    let mut mono_sample_idx = 0;
    let mut frame_buf = vec![0.0f32; channels];

    if stride <= 1 {
        loop {
            let mut got_frame = true;
            for c in 0..channels {
                if let Some(s) = source.next() {
                    frame_buf[c] = s;
                } else {
                    got_frame = false;
                    break;
                }
            }
            if !got_frame {
                break;
            }

            let mut sum = 0.0;
            for &s in &frame_buf {
                sum += s as f64;
            }
            let mono = sum / channels as f64;

            let w = (mono_sample_idx * window_count) / estimated_total_mono_samples;
            let w = w.min(window_count - 1);

            window_sum_sq[w] += mono * mono;
            window_sample_counts[w] += 1;

            mono_sample_idx += 1;
        }
    } else {
        let mut block_idx = 0usize;
        let mut done = false;
        while !done {
            let keep_block = block_idx % stride == 0;
            block_idx += 1;

            for _ in 0..1024 {
                let mut got_frame = true;
                for c in 0..channels {
                    if let Some(s) = source.next() {
                        frame_buf[c] = s;
                    } else {
                        got_frame = false;
                        break;
                    }
                }
                if !got_frame {
                    done = true;
                    break;
                }

                if keep_block {
                    let mut sum = 0.0;
                    for &s in &frame_buf {
                        sum += s as f64;
                    }
                    let mono = sum / channels as f64;

                    let w = (mono_sample_idx * window_count) / estimated_total_mono_samples;
                    let w = w.min(window_count - 1);

                    window_sum_sq[w] += mono * mono;
                    window_sample_counts[w] += 1;

                    mono_sample_idx += 1;
                }
            }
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

    Ok(out.into_iter().map(round_waveform_precision).collect())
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

pub fn get_audio_pcm_channel_count(path: Option<String>) -> Result<i32, String> {
    let target_path = {
        let c = controller()
            .lock()
            .map_err(|_| "player lock poisoned".to_string())?;

        match path {
            Some(ref explicit_path) if explicit_path.trim().is_empty() => {
                return Err("path is empty".to_string());
            }
            Some(explicit_path) => {
                if c.cached_path.as_deref() == Some(explicit_path.as_str()) && c.cached_channels > 0
                {
                    return Ok(c.cached_channels as i32);
                }
                explicit_path
            }
            None => {
                let Some(public_path) = c.public_path().map(str::to_string) else {
                    return Err("no audio is currently loaded".to_string());
                };

                if c.cached_path.as_deref() == Some(public_path.as_str()) && c.cached_channels > 0 {
                    return Ok(c.cached_channels as i32);
                }

                public_path
            }
        }
    };

    let source = CoreAudioSource::open(&target_path)
        .map_err(|e| format!("open audio source failed: {}", e))?;
    Ok(source.channels() as i32)
}

fn drive_crossfade(generation: u64, duration: Duration) {
    let steps =
        ((duration.as_millis() / CROSSFADE_TICK_INTERVAL.as_millis().max(1)).max(1)) as usize;

    for step in 1..=steps {
        thread::sleep(CROSSFADE_TICK_INTERVAL);

        let Ok(mut c) = controller().lock() else {
            return;
        };
        if c.transition_generation != generation {
            return;
        }

        let progress = step as f32 / steps as f32;
        let master_volume = c.volume;
        if let Some(current) = c.current_deck.as_mut() {
            current.gain = (1.0 - progress).clamp(0.0, 1.0);
            current.apply_master_volume(master_volume);
        }
        if let Some(incoming) = c.incoming_deck.as_mut() {
            incoming.gain = progress.clamp(0.0, 1.0);
            incoming.apply_master_volume(master_volume);
        }
    }

    if let Ok(mut c) = controller().lock() {
        if c.transition_generation != generation {
            return;
        }
        c.settle_to_public_deck();
    }
}

fn drive_volume_fade(
    generation: u64,
    from: f32,
    to: f32,
    duration: Duration,
    _base_volume: f32,
    pause_on_complete: bool,
) {
    let steps =
        ((duration.as_millis() / CROSSFADE_TICK_INTERVAL.as_millis().max(1)).max(1)) as usize;

    for step in 1..=steps {
        thread::sleep(CROSSFADE_TICK_INTERVAL);

        let Ok(mut c) = controller().lock() else {
            return;
        };
        if c.volume_fade_generation != generation {
            return;
        }

        let progress = step as f32 / steps as f32;
        let current_gain = from + (to - from) * progress;
        let master_volume = c.volume;

        if let Some(deck) = c.current_deck.as_mut() {
            deck.gain = current_gain;
            deck.apply_master_volume(master_volume);
        }
    }

    if pause_on_complete {
        if let Ok(mut c) = controller().lock() {
            if c.volume_fade_generation == generation {
                let master_volume = c.volume;
                c.pause_all();
                c.pause_fade_in_progress = false;
                if let Some(deck) = c.current_deck.as_mut() {
                    deck.gain = 1.0;
                    deck.apply_master_volume(master_volume);
                }
            }
        }
    }
}

pub fn init_app() {
    #[cfg(target_os = "android")]
    crate::init_platform_logger();

    flutter_rust_bridge::setup_default_user_utils();
    #[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos", target_os = "ios"))]
    let _ = env_logger::builder()
        .filter_level(log::LevelFilter::Info)
        .filter_module("pulseaudio", log::LevelFilter::Off)
        .try_init();

    info!("[AudioDeviceMonitor] init_app called, starting monitor thread...");
    start_default_output_monitor();

    #[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos", target_os = "ios"))]
    let stress_arg = std::env::args()
        .any(|arg| arg == "--audio-stress-test" || arg == "--stress-test");
    let stress_env = std::env::var_os("VYNODY_AUDIO_STRESS_DIR").is_some();
    if stress_arg || stress_env {
        crate::stress_test::start();
    }

    if let Ok(mut c) = controller().lock() {
        #[cfg(target_os = "windows")]
        let defer_sink = c.output_mode == AudioOutputMode::WasapiExclusive && c.release_on_pause;
        #[cfg(not(target_os = "windows"))]
        let defer_sink = false;

        if defer_sink {
            info!("[WasapiExclusive] init_app: deferring exclusive sink opening until playback");
        } else {
            match c.ensure_audio_output() {
                Ok(()) => {
                    info!(
                        "[AudioDeviceMonitor] initial audio output ensured, sink={}",
                        c.sink.is_some()
                    );
                    if let Some(sink) = c.sink.as_ref() {
                        sink.pause();
                    }
                }
                Err(message) => {
                    error!("[AudioDeviceMonitor] initial audio output failed: {}", message);
                    c.set_last_error(
                        format!("audio output initialization failed: {message}"),
                        PlaybackErrorKind::OutputDevice,
                    );
                    super::notify_playback_state_changed();
                }
            }
        }
    }
}

pub fn load_audio_file(path: String) -> Result<(), String> {
    let backend = match DecoderBackend::open(&path) {
        Ok(b) => b,
        Err(msg) => {
            error!("[load_audio_file] path={}: {}", path, msg);
            if let Ok(mut c) = controller().lock() {
                c.set_last_error(msg.clone(), PlaybackErrorKind::Track);
                super::notify_playback_state_changed();
            }
            return Err(msg);
        }
    };

    let mut c = controller()
        .lock()
        .map_err(|_| "player lock poisoned".to_string())?;
    match c.replace_current_from_backend(&path, backend, Duration::ZERO, false) {
        Ok(()) => {
            c.clear_last_error();
            Ok(())
        }
        Err(msg) => {
            error!("[load_audio_file] path={}: {}", path, msg);
            c.set_last_error(msg.clone(), PlaybackErrorKind::Track);
            super::notify_playback_state_changed();
            Err(msg)
        }
    }
}

pub fn crossfade_to_audio_file(path: String, duration_ms: i64) -> Result<(), String> {
    let backend = match DecoderBackend::open(&path) {
        Ok(b) => b,
        Err(msg) => {
            error!("[crossfade_to_audio_file] path={}: {}", path, msg);
            if let Ok(mut c) = controller().lock() {
                c.set_last_error(msg.clone(), PlaybackErrorKind::Track);
                super::notify_playback_state_changed();
            }
            return Err(msg);
        }
    };

    let mut c = controller()
        .lock()
        .map_err(|_| "player lock poisoned".to_string())?;
    c.clear_last_error();
    c.clear_pending_playback_state();
    let duration = Duration::from_millis(duration_ms.max(0) as u64);
    match c.start_crossfade_with_backend(&path, backend, duration) {
        Ok(()) => Ok(()),
        Err(msg) => {
            error!("[crossfade_to_audio_file] path={}: {}", path, msg);
            c.set_last_error(msg.clone(), PlaybackErrorKind::Track);
            super::notify_playback_state_changed();
            Err(msg)
        }
    }
}

pub fn play_audio(fade_duration_ms: i64) -> Result<(), String> {
    let mut c = controller()
        .lock()
        .map_err(|_| "player lock poisoned".to_string())?;
    if c.public_deck().is_none() {
        let msg = "player is not initialized".to_string();
        error!("[play_audio] {}", msg);
        c.set_last_error(msg.clone(), PlaybackErrorKind::Track);
        super::notify_playback_state_changed();
        return Err(msg);
    }

    c.pause_fade_in_progress = false;
    c.clear_last_error();
    c.clear_pending_playback_state();
    let duration = Duration::from_millis(fade_duration_ms.max(0) as u64);
    if !duration.is_zero() {
        let master_volume = c.volume;
        c.play_all()?;
        if let Some(deck) = c.current_deck.as_mut() {
            deck.gain = 0.0;
            deck.apply_master_volume(master_volume);
        }
        c.start_volume_fade(0.0, 1.0, duration, false);
    } else {
        c.play_all()?;
    }
    c.clear_last_error();
    super::notify_playback_state_changed();
    Ok(())
}

pub fn pause_audio(fade_duration_ms: i64) -> Result<(), String> {
    let mut c = controller()
        .lock()
        .map_err(|_| "player lock poisoned".to_string())?;
    if c.public_deck().is_none() {
        return Err("player is not initialized".to_string());
    }

    let duration = Duration::from_millis(fade_duration_ms.max(0) as u64);
    if !duration.is_zero() {
        c.pause_fade_in_progress = true;
        c.start_volume_fade(1.0, 0.0, duration, true);
    } else {
        c.pause_fade_in_progress = false;
        c.pause_all();
        super::notify_playback_state_changed();
    }
    Ok(())
}

pub fn toggle_audio() -> Result<bool, String> {
    let mut c = controller()
        .lock()
        .map_err(|_| "player lock poisoned".to_string())?;
    let res = c.toggle_all()?;
    super::notify_playback_state_changed();
    Ok(res)
}

pub fn seek_audio_ms(position_ms: i64) -> Result<(), String> {
    crate::stress_test::notify_seek(position_ms);

    let mut c = controller()
        .lock()
        .map_err(|_| "player lock poisoned".to_string())?;

    c.settle_to_public_deck();
    c.clear_pending_playback_state();

    let target_ms = position_ms.max(0) as u64;
    let mut target = Duration::from_millis(target_ms);
    let has_sink = c.sink.is_some();
    let Some(current) = c.current_deck.as_mut() else {
        return Err("audio is not loaded".to_string());
    };

    if !current.loaded_duration.is_zero() {
        target = target.min(current.loaded_duration);
    }

    let empty = current.player.empty();
    let was_playing = current.is_playing() && has_sink;
    info!(
        "[RustSeekLog] seek_audio_ms position_ms={} target_ms={} empty={} was_playing={}",
        position_ms, target_ms, empty, was_playing
    );

    if !was_playing || target < current.source_start_offset || !has_sink {
        let path = current.loaded_path.clone();
        info!(
            "[RustSeekLog] not playing ({}) or target before source_start_offset, falling back to replace_current_from_path path={} was_playing={}",
            !was_playing, path, was_playing
        );
        return c.replace_current_from_path(&path, target, was_playing);
    }

    let relative_target = target - current.source_start_offset;
    let seek_result = current.player.try_seek(relative_target);
    debug!(
        "[RustSeekLog] try_seek result is_ok={}",
        seek_result.is_ok()
    );

    if seek_result.is_ok() {
        clear_fft_buffer(&current.latest_fft);
        super::notify_playback_state_changed();
        return Ok(());
    }

    let path = current.loaded_path.clone();
    info!(
        "[RustSeekLog] falling back to replace_current_from_path path={} was_playing={}",
        path, was_playing
    );
    c.replace_current_from_path(&path, target, was_playing)
}

pub fn set_audio_volume(volume: f32) -> Result<(), String> {
    let mut c = controller()
        .lock()
        .map_err(|_| "player lock poisoned".to_string())?;

    c.set_master_volume(volume);
    Ok(())
}

pub fn set_playback_speed(speed: f32) -> Result<(), String> {
    let c = controller()
        .lock()
        .map_err(|_| "player lock poisoned".to_string())?;

    info!("[set_playback_speed] Called with speed={}", speed);
    c.playback_speed.set_speed(speed);
    Ok(())
}

pub fn get_playback_speed() -> Result<f32, String> {
    let c = controller()
        .lock()
        .map_err(|_| "player lock poisoned".to_string())?;

    Ok(c.playback_speed.get_speed())
}

pub fn get_audio_equalizer_config() -> EqualizerConfig {
    controller()
        .lock()
        .map(|c| c.equalizer.current_config())
        .unwrap_or_default()
}

pub fn set_audio_equalizer_config(config: EqualizerConfig) -> Result<(), String> {
    let c = controller()
        .lock()
        .map_err(|_| "player lock poisoned".to_string())?;

    c.equalizer.set_config(config);
    Ok(())
}

pub fn set_audio_normalization_gain(gain_db: f32) -> Result<(), String> {
    let mut c = controller()
        .lock()
        .map_err(|_| "player lock poisoned".to_string())?;

    let clamped = clamp_normalization_gain_db(gain_db);
    c.normalization_gain_db = clamped;
    c.equalizer.set_normalization_gain_db(clamped);

    // During crossfade, only update the incoming deck so the outgoing track
    // retains its own normalization gain while fading out.
    if let Some(incoming) = c.incoming_deck.as_ref() {
        incoming
            .normalization_gain_bits
            .store(clamped.to_bits(), Ordering::Release);
    } else if let Some(current) = c.current_deck.as_ref() {
        current
            .normalization_gain_bits
            .store(clamped.to_bits(), Ordering::Release);
    }
    Ok(())
}

pub fn get_audio_reverb_config() -> ReverbConfig {
    controller()
        .lock()
        .map(|c| c.reverb.current_config())
        .unwrap_or_default()
}

pub fn set_audio_reverb_config(config: ReverbConfig) -> Result<(), String> {
    let c = controller()
        .lock()
        .map_err(|_| "player lock poisoned".to_string())?;

    c.reverb.set_config(config);
    Ok(())
}

pub fn dispose_audio() -> Result<(), String> {
    let mut c = controller()
        .lock()
        .map_err(|_| "player lock poisoned".to_string())?;

    c.dispose_audio();
    Ok(())
}

pub fn is_audio_playing() -> bool {
    if let Ok(c) = controller().lock() {
        return c.any_deck_playing();
    }
    false
}

pub fn get_audio_duration_ms() -> i64 {
    if let Ok(c) = controller().lock() {
        if let Some(deck) = c.public_deck() {
            return deck.loaded_duration.as_millis().min(i64::MAX as u128) as i64;
        }
    }
    0
}

pub fn get_audio_position_ms() -> i64 {
    if let Ok(c) = controller().lock() {
        return c.public_position().as_millis().min(i64::MAX as u128) as i64;
    }
    0
}

pub fn get_latest_fft() -> Vec<f32> {
    if let Ok(c) = controller().lock() {
        c.record_fft_request();
        if let Some(deck) = c.public_deck() {
            if let Ok(fft) = deck.latest_fft.lock() {
                return fft.clone();
            }
        }
    }
    vec![0.0; RAW_FFT_BINS]
}

pub fn get_loaded_audio_path() -> Option<String> {
    if let Ok(c) = controller().lock() {
        return c.public_path().map(str::to_string);
    }
    None
}

pub fn get_audio_decode_engine() -> String {
    if let Ok(c) = controller().lock() {
        if let Some(deck) = c.public_deck() {
            return deck.decode_engine.clone();
        }
        if let Some(engine) = c.last_decode_engine.as_ref() {
            return engine.clone();
        }
    }
    "unknown".to_string()
}

pub fn handle_device_changed() -> Result<(), String> {
    // Legacy stub: device switching is now fully handled by internal periodic polling in Rust.
    Ok(())
}

pub fn get_audio_output_devices() -> Result<Vec<AudioDeviceDesc>, String> {
    #[cfg(target_os = "windows")]
    {
        super::wasapi_sink::wasapi_impl::enumerate_wasapi_render_devices()
    }
    #[cfg(not(target_os = "windows"))]
    {
        let mut list = Vec::new();
        if let Some(dev) = default_audio_host().default_output_device() {
            let name = describe_output_device(&dev);
            list.push(AudioDeviceDesc {
                id: name.clone(),
                name,
                is_default: true,
            });
        }
        Ok(list)
    }
}

pub fn set_audio_output_mode(
    mode: AudioOutputMode,
    device_id: Option<String>,
    release_on_pause: bool,
    bit_perfect: bool,
) -> Result<(), String> {
    let mut c = controller()
        .lock()
        .map_err(|_| "player lock poisoned".to_string())?;

    info!(
        "[AudioOutput] Setting audio output mode: {:?}, device: {:?}, release_on_pause: {}, bit_perfect: {}",
        mode, device_id, release_on_pause, bit_perfect
    );

    c.output_mode = mode;
    c.target_output_device_id = device_id;
    c.release_on_pause = release_on_pause;
    c.bit_perfect = bit_perfect;

    let was_playing = c.any_deck_playing();
    let pos = c.public_position();
    let path = c.public_path().map(str::to_string);

    // Reset sink to force reinitialization with new backend/device
    c.sink = None;
    c.active_output_device_name = None;
    c.sink_invalidated = false;
    c.shared_sink_buffer.clear();
    if let Some(d) = c.current_deck.take() {
        d.clear();
    }
    if let Some(d) = c.incoming_deck.take() {
        d.clear();
    }

    if was_playing || !c.release_on_pause || c.output_mode != AudioOutputMode::WasapiExclusive {
        if let Err(e) = c.ensure_audio_output() {
            error!("[AudioOutput] Failed to open new audio output sink: {e}");
            return Err(e);
        }
        if !was_playing && path.is_none() {
            if let Some(sink) = c.sink.as_ref() {
                sink.pause();
            }
        }
    }

    if let Some(p) = path {
        if let Err(message) = c.replace_current_from_path(&p, pos, was_playing) {
            error!("[AudioOutput] Failed to resume track {p}: {message}");
            c.set_last_error(
                format!("resume track failed: {message}"),
                PlaybackErrorKind::OutputDevice,
            );
        }
    }

    super::notify_playback_state_changed();
    Ok(())
}

pub fn get_active_audio_hardware_format() -> Option<ActiveAudioHardwareFormat> {
    let c = controller().lock().ok()?;
    match &c.sink {
        #[cfg(target_os = "windows")]
        Some(OutputSink::WasapiExclusive(w)) => {
            let cfg = w.format_config();
            Some(ActiveAudioHardwareFormat {
                mode: AudioOutputMode::WasapiExclusive,
                device_name: w.device_name().to_string(),
                sample_rate: cfg.sample_rate,
                bit_depth: cfg.bit_depth,
                channels: cfg.channels,
                is_bit_perfect: c.bit_perfect,
            })
        }
        Some(OutputSink::Shared(s)) => {
            Some(ActiveAudioHardwareFormat {
                mode: AudioOutputMode::Shared,
                device_name: c
                    .active_output_device_name
                    .clone()
                    .unwrap_or_else(|| "Default Audio Device".to_string()),
                sample_rate: s.config().sample_rate().get(),
                bit_depth: 32,
                channels: s.config().channel_count().get(),
                is_bit_perfect: false,
            })
        }
        None => None,
    }
}

pub fn prepare_for_file_write() -> Result<(), String> {
    let mut c = controller()
        .lock()
        .map_err(|_| "player lock poisoned".to_string())?;
    c.prepare_for_file_write()
}

pub fn finish_file_write() -> Result<(), String> {
    let mut c = controller()
        .lock()
        .map_err(|_| "player lock poisoned".to_string())?;
    c.finish_file_write()
}


pub struct SpeedShared {
    speed_factor: std::sync::atomic::AtomicU32,
}

const SPEED_UNITY_EPSILON: f32 = 0.005;

fn normalize_playback_speed(speed: f32) -> f32 {
    if speed.is_finite() {
        speed.clamp(0.25, 4.0)
    } else {
        1.0
    }
}

impl SpeedShared {
    pub fn new(speed: f32) -> Self {
        Self {
            speed_factor: std::sync::atomic::AtomicU32::new(
                normalize_playback_speed(speed).to_bits(),
            ),
        }
    }

    pub fn get_speed(&self) -> f32 {
        f32::from_bits(self.speed_factor.load(std::sync::atomic::Ordering::Relaxed))
    }

    pub fn set_speed(&self, speed: f32) {
        self.speed_factor.store(
            normalize_playback_speed(speed).to_bits(),
            std::sync::atomic::Ordering::Relaxed,
        );
    }
}

pub enum SpeedState<I>
where
    I: Source<Item = f32>,
{
    Bypassed(I),
    Stretched(rodio_wsola::Wsola<I>),
}

pub struct SpeedSource<I>
where
    I: Source<Item = f32>,
{
    state: Option<SpeedState<I>>,
    shared: Arc<SpeedShared>,
    last_speed: f32,
    first_pull_logged: bool,
    last_input_sample_rate: u32,
}

impl<I> SpeedSource<I>
where
    I: Source<Item = f32>,
{
    pub fn new(input: I, shared: Arc<SpeedShared>) -> Self {
        let sample_rate = input.sample_rate().get();
        Self {
            state: Some(SpeedState::Bypassed(input)),
            shared,
            last_speed: 1.0,
            first_pull_logged: false,
            last_input_sample_rate: sample_rate,
        }
    }
}

impl<I> Iterator for SpeedSource<I>
where
    I: Source<Item = f32>,
{
    type Item = f32;

    fn next(&mut self) -> Option<Self::Item> {
        let speed = normalize_playback_speed(self.shared.get_speed());

        if !self.first_pull_logged {
            let (channels, sample_rate) = match self.state.as_ref().unwrap() {
                SpeedState::Bypassed(i) => (i.channels().get(), i.sample_rate().get()),
                SpeedState::Stretched(wsola) => (wsola.channels().get(), wsola.sample_rate().get()),
            };
            info!(
                "[AudioTrace][Speed] first_pull speed={} input_channels={} input_sample_rate={}",
                speed,
                channels,
                sample_rate
            );
            self.first_pull_logged = true;
        }

        let input_sample_rate = match self.state.as_ref().unwrap() {
            SpeedState::Bypassed(i) => i.sample_rate().get(),
            SpeedState::Stretched(wsola) => wsola.sample_rate().get(),
        };
        if input_sample_rate != self.last_input_sample_rate {
            debug!(
                "[AudioTrace][Speed] input_sample_rate_changed {} -> {}",
                self.last_input_sample_rate,
                input_sample_rate
            );
            self.last_input_sample_rate = input_sample_rate;
        }

        if (speed - 1.0).abs() < SPEED_UNITY_EPSILON {
            // Transition to bypassed if we are currently stretched
            if let Some(SpeedState::Stretched(_)) = &self.state {
                info!("[SpeedSource] Bypassing wsola processor (speed={})", speed);
                if let Some(SpeedState::Stretched(wsola)) = self.state.take() {
                    self.state = Some(SpeedState::Bypassed(wsola.into_inner()));
                }
            }
            self.last_speed = 1.0;
            
            match self.state.as_mut().unwrap() {
                SpeedState::Bypassed(i) => i.next(),
                _ => unreachable!(),
            }
        } else {
            // We need a stretched state
            let mut wsola_exists = false;
            if let Some(SpeedState::Stretched(_)) = &self.state {
                wsola_exists = true;
            }

            if !wsola_exists {
                info!("[SpeedSource] Initializing wsola processor for speed={}", speed);
                if let Some(SpeedState::Bypassed(input)) = self.state.take() {
                    let wsola = rodio_wsola::Wsola::new(input, speed);
                    self.state = Some(SpeedState::Stretched(wsola));
                }
                self.last_speed = speed;
            } else if (speed - self.last_speed).abs() > 0.005 {
                info!("[SpeedSource] Updating wsola speed to {} (speed={})", speed, speed);
                if let Some(SpeedState::Stretched(ref mut wsola)) = &mut self.state {
                    wsola.set_speed(speed);
                }
                self.last_speed = speed;
            }

            match self.state.as_mut().unwrap() {
                SpeedState::Stretched(wsola) => wsola.next(),
                _ => unreachable!(),
            }
        }
    }
}

impl<I> Source for SpeedSource<I>
where
    I: Source<Item = f32>,
{
    fn current_span_len(&self) -> Option<usize> {
        None
    }

    fn channels(&self) -> rodio::ChannelCount {
        match self.state.as_ref().unwrap() {
            SpeedState::Bypassed(i) => i.channels(),
            SpeedState::Stretched(wsola) => wsola.channels(),
        }
    }

    fn sample_rate(&self) -> rodio::SampleRate {
        match self.state.as_ref().unwrap() {
            SpeedState::Bypassed(i) => i.sample_rate(),
            SpeedState::Stretched(wsola) => wsola.sample_rate(),
        }
    }

    fn total_duration(&self) -> Option<Duration> {
        match self.state.as_ref().unwrap() {
            SpeedState::Bypassed(i) => i.total_duration(),
            SpeedState::Stretched(wsola) => wsola.total_duration(),
        }
    }

    fn try_seek(&mut self, pos: Duration) -> Result<(), rodio::source::SeekError> {
        self.first_pull_logged = false;
        let old_state = self.state.take().unwrap();
        let mut input = match old_state {
            SpeedState::Bypassed(i) => i,
            SpeedState::Stretched(wsola) => wsola.into_inner(),
        };
        let res = input.try_seek(pos);
        self.last_input_sample_rate = input.sample_rate().get();
        self.state = Some(SpeedState::Bypassed(input));
        self.last_speed = 1.0;
        res
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn playback_speed_normalizes_invalid_and_unity_values() {
        assert_eq!(normalize_playback_speed(1.0), 1.0);
        assert_eq!(normalize_playback_speed(f32::NAN), 1.0);
        assert_eq!(normalize_playback_speed(f32::INFINITY), 1.0);
        assert_eq!(normalize_playback_speed(0.1), 0.25);
        assert_eq!(normalize_playback_speed(8.0), 4.0);
    }

    #[test]
    fn shared_sink_buffer_state_pause_then_seek_resets_on_play() {
        let mut state = SharedSinkBufferState::default();

        // 正在播放时暂停，缓冲区可能残留旧帧
        state.mark_paused(true);
        assert!(!state.needs_reset_on_play());

        // 暂停态连续拖动进度条多次：仅标记待重置，不立即清除
        state.mark_paused_deck_replaced();
        assert!(state.needs_reset_on_play());
        state.mark_paused_deck_replaced();
        assert!(state.needs_reset_on_play());

        // 恢复播放重建 sink 后复位
        state.clear();
        assert!(!state.needs_reset_on_play());
    }

    #[test]
    fn shared_sink_buffer_state_pause_then_direct_resume_keeps_sink() {
        let mut state = SharedSinkBufferState::default();

        state.mark_paused(true);
        assert!(!state.needs_reset_on_play());

        // 未经 seek/切歌直接恢复播放，不需要重建 sink
        state.mark_resumed();
        assert!(!state.needs_reset_on_play());
        assert!(!state.take_needs_rebuild_for_auto_play());
    }

    #[test]
    fn shared_sink_buffer_state_pause_then_auto_play_rebuilds_sink() {
        let mut state = SharedSinkBufferState::default();

        // 场景 A：暂停后直接切歌并自动播放
        state.mark_paused(true);
        assert!(state.take_needs_rebuild_for_auto_play());
        assert!(!state.take_needs_rebuild_for_auto_play());

        // 场景 B：暂停 -> seek -> 未点播放，直接切歌并自动播放
        state.mark_paused(true);
        state.mark_paused_deck_replaced();
        assert!(state.take_needs_rebuild_for_auto_play());
        assert!(!state.needs_reset_on_play());
    }

    #[test]
    fn shared_sink_buffer_state_never_played_load_does_not_reset() {
        let mut state = SharedSinkBufferState::default();

        // 从未播放过时触发暂停态加载，不应误触发重建
        state.mark_paused(false);
        state.mark_paused_deck_replaced();
        assert!(!state.needs_reset_on_play());
        assert!(!state.take_needs_rebuild_for_auto_play());
    }

    #[test]
    fn test_streaming_waveform_parity() {
        let test_file = "../example/assets/test_music/01 Summer drop.m4a";
        if !std::path::Path::new(test_file).exists() {
            eprintln!("Test file not found: {}, skipping test", test_file);
            return;
        }

        // 1. Calculate using our new streaming function
        let expected_chunks = 80;
        let sample_stride = 4;
        let streaming_result = get_audio_waveform(Some(test_file.to_string()), expected_chunks, sample_stride)
            .expect("streaming waveform calculation failed");

        // 2. Calculate using fallback (in-memory) calculation
        let pcm = get_audio_pcm(Some(test_file.to_string()), sample_stride)
            .expect("get_audio_pcm failed");
        let channels = get_audio_pcm_channel_count(Some(test_file.to_string()))
            .expect("get_audio_pcm_channel_count failed") as usize;
        let fallback_result = get_audio_waveform_fallback_with_pcm(pcm, channels, expected_chunks)
            .expect("fallback waveform calculation failed");

        assert_eq!(streaming_result.len(), expected_chunks);
        assert_eq!(fallback_result.len(), expected_chunks);

        let mut diff_sum = 0.0;
        for i in 0..expected_chunks {
            let diff = (streaming_result[i] - fallback_result[i]).abs();
            diff_sum += diff;
        }
        let avg_diff = diff_sum / expected_chunks as f64;
        println!("Average difference between streaming and in-memory waveform: {}", avg_diff);

        // Since they should be very close, we check if the average difference is extremely small (e.g. < 0.01)
        assert!(avg_diff < 0.01, "Waveforms differ significantly: avg_diff = {}", avg_diff);
    }
}
