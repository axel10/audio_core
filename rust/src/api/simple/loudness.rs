use std::path::Path;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Mutex;
use std::time::Instant;

use ebur128::{EbuR128, Mode};
use ffmpeg_core::AudioSource;

const CHUNK_FRAMES: usize = 4096;
const MIN_FINITE_LUFS: f64 = -70.0;
const MIN_FINITE_DBTP: f64 = -120.0;
const SHORTTERM_WARMUP_SECONDS: u64 = 3;
const SHORTTERM_SAMPLE_INTERVAL_MS: u64 = 500;
const MAX_PERCEPTUAL_OFFSET_LU: f64 = 8.5;
const LOW_BAND_CUTOFF_HZ: f64 = 250.0;
const VOCAL_BAND_CENTER_HZ: f64 = 1100.0;
const VOCAL_BAND_Q: f64 = 0.55;

#[derive(Debug, Clone)]
pub struct TrackLoudnessResult {
    pub path: String,
    pub loudness_lufs: f64,
    pub perceptual_lufs: f64,
    pub short_term_p90_lufs: f64,
    pub lra_lu: f64,
    pub mid_to_low_db: f64,
    pub true_peak: f64,
    pub true_peak_dbtp: f64,
    pub sample_rate: u32,
    pub channels: u16,
    pub duration_ms: u64,
    pub elapsed_ms: u64,
}

#[derive(Debug, Clone)]
pub struct AlbumLoudnessResult {
    pub tracks: Vec<TrackLoudnessResult>,
    pub album_lufs: f64,
    pub album_perceptual_lufs: f64,
    pub album_lra_lu: f64,
    pub album_mid_to_low_db: f64,
    pub album_true_peak: f64,
    pub album_true_peak_dbtp: f64,
    pub total_elapsed_ms: u64,
}

/// Analyzes integrated loudness (LUFS) and true peak for a single audio file.
pub fn analyze_track_loudness(path: String) -> anyhow::Result<TrackLoudnessResult> {
    let (result, _) = analyze_track_internal(&path)?;
    Ok(result)
}

/// Analyzes each track individually and computes the combined album loudness
/// via `EbuR128::loudness_global_multiple`.
///
/// `threads` controls the maximum number of worker threads used to decode and
/// analyze tracks concurrently (defaults to `1` when `None` or `<= 1`).
pub fn analyze_album_loudness(
    paths: Vec<String>,
    threads: Option<u32>,
) -> anyhow::Result<AlbumLoudnessResult> {
    if paths.is_empty() {
        return Err(anyhow::anyhow!("paths must not be empty"));
    }

    let started = Instant::now();
    let worker_count = threads.unwrap_or(1).max(1).min(paths.len() as u32) as usize;
    let mut tracks = Vec::with_capacity(paths.len());
    let mut analyzers = Vec::with_capacity(paths.len());
    let mut album_true_peak = 0.0_f64;

    if worker_count <= 1 {
        for path in &paths {
            let (track, analyzer) = analyze_track_internal(path)?;
            if track.true_peak > album_true_peak {
                album_true_peak = track.true_peak;
            }
            tracks.push(track);
            analyzers.push(analyzer);
        }
    } else {
        let slots: Vec<Mutex<Option<anyhow::Result<(TrackLoudnessResult, EbuR128)>>>> =
            (0..paths.len()).map(|_| Mutex::new(None)).collect();
        let next_index = AtomicUsize::new(0);

        std::thread::scope(|scope| {
            for _ in 0..worker_count {
                scope.spawn(|| loop {
                    let idx = next_index.fetch_add(1, Ordering::Relaxed);
                    if idx >= paths.len() {
                        break;
                    }
                    let res = analyze_track_internal(&paths[idx]);
                    if let Ok(mut guard) = slots[idx].lock() {
                        *guard = Some(res);
                    }
                });
            }
        });

        for slot in slots {
            let res = slot
                .into_inner()
                .map_err(|_| anyhow::anyhow!("loudness worker mutex poisoned"))?
                .ok_or_else(|| anyhow::anyhow!("loudness worker missed track result"))?;
            let (track, analyzer) = res?;
            if track.true_peak > album_true_peak {
                album_true_peak = track.true_peak;
            }
            tracks.push(track);
            analyzers.push(analyzer);
        }
    }

    let raw_album_lufs = EbuR128::loudness_global_multiple(analyzers.iter())
        .map_err(|e| anyhow::anyhow!("ebur128 album loudness failed: {e}"))?;
    let album_lufs = sanitize_lufs(raw_album_lufs);
    let album_lra_lu = EbuR128::loudness_range_multiple(analyzers.iter())
        .ok()
        .filter(|v| v.is_finite() && *v >= 0.0)
        .unwrap_or(0.0);
    let album_short_term_p90 = if tracks.is_empty() {
        album_lufs
    } else {
        tracks
            .iter()
            .map(|t| t.short_term_p90_lufs)
            .fold(f64::NEG_INFINITY, f64::max)
            .max(album_lufs)
    };
    let album_mid_to_low_db = if tracks.is_empty() {
        0.0
    } else {
        tracks.iter().map(|t| t.mid_to_low_db).sum::<f64>() / tracks.len() as f64
    };
    let album_perceptual_lufs = compute_perceptual_lufs(
        album_lufs,
        album_short_term_p90,
        album_lra_lu,
        album_mid_to_low_db,
    );

    Ok(AlbumLoudnessResult {
        tracks,
        album_lufs,
        album_perceptual_lufs,
        album_lra_lu,
        album_mid_to_low_db,
        album_true_peak,
        album_true_peak_dbtp: linear_to_dbtp(album_true_peak),
        total_elapsed_ms: started.elapsed().as_millis() as u64,
    })
}

fn analyze_track_internal(path: &str) -> anyhow::Result<(TrackLoudnessResult, EbuR128)> {
    let started = Instant::now();
    let mut source = AudioSource::open(Path::new(path))
        .map_err(|e| anyhow::anyhow!("failed to open audio '{path}': {e:?}"))?;

    let sample_rate = source.sample_rate();
    let channels = source.channels();
    if sample_rate == 0 || channels == 0 {
        return Err(anyhow::anyhow!(
            "invalid audio format for '{path}': sample_rate={sample_rate}, channels={channels}"
        ));
    }

    let mut analyzer = EbuR128::new(
        channels as u32,
        sample_rate,
        Mode::I | Mode::S | Mode::LRA | Mode::TRUE_PEAK,
    )
    .map_err(|e| anyhow::anyhow!("ebur128 init failed for '{path}': {e}"))?;

    let channels_usize = channels as usize;
    let chunk_capacity = CHUNK_FRAMES * channels_usize;
    let mut buffer = Vec::with_capacity(chunk_capacity);
    let mut total_samples: u64 = 0;
    let warmup_samples = SHORTTERM_WARMUP_SECONDS * sample_rate as u64 * channels as u64;
    let shortterm_interval_samples = ((sample_rate as u64 * SHORTTERM_SAMPLE_INTERVAL_MS / 1000)
        * channels as u64)
        .max(channels as u64);
    let mut next_shortterm_sample = warmup_samples;
    let mut short_term_samples: Vec<f64> = Vec::new();
    let mut low_filters: Vec<Biquad> = (0..channels_usize)
        .map(|_| Biquad::low_pass(sample_rate as f64, LOW_BAND_CUTOFF_HZ, std::f64::consts::FRAC_1_SQRT_2))
        .collect();
    let mut mid_filters: Vec<Biquad> = (0..channels_usize)
        .map(|_| Biquad::band_pass(sample_rate as f64, VOCAL_BAND_CENTER_HZ, VOCAL_BAND_Q))
        .collect();
    let mut low_energy_sum = 0.0_f64;
    let mut mid_energy_sum = 0.0_f64;

    loop {
        while buffer.len() < chunk_capacity {
            let remaining = chunk_capacity - buffer.len();
            match source.read_samples(&mut buffer, remaining) {
                Ok(0) => break,
                Ok(_) => {}
                Err(e) => {
                    log::warn!("[loudness] read_samples error for '{path}': {e}");
                    break;
                }
            }
        }

        if buffer.len() < chunk_capacity {
            break;
        }

        for frame in buffer.chunks_exact(channels_usize) {
            for (ch, &sample) in frame.iter().enumerate() {
                let s = sample as f64;
                let low = low_filters[ch].process(s);
                let mid = mid_filters[ch].process(s);
                low_energy_sum += low * low;
                mid_energy_sum += mid * mid;
            }
        }

        analyzer
            .add_frames_f32(&buffer)
            .map_err(|e| anyhow::anyhow!("ebur128 add_frames_f32 failed: {e}"))?;
        total_samples += buffer.len() as u64;
        buffer.clear();

        if total_samples >= next_shortterm_sample {
            if let Ok(st) = analyzer.loudness_shortterm() {
                if st.is_finite() && st > MIN_FINITE_LUFS {
                    short_term_samples.push(st);
                }
            }
            next_shortterm_sample = total_samples + shortterm_interval_samples;
        }
    }

    if !buffer.is_empty() {
        let usable_len = (buffer.len() / channels_usize) * channels_usize;
        if usable_len > 0 {
            let tail = &buffer[..usable_len];
            for frame in tail.chunks_exact(channels_usize) {
                for (ch, &sample) in frame.iter().enumerate() {
                    let s = sample as f64;
                    let low = low_filters[ch].process(s);
                    let mid = mid_filters[ch].process(s);
                    low_energy_sum += low * low;
                    mid_energy_sum += mid * mid;
                }
            }
            analyzer
                .add_frames_f32(tail)
                .map_err(|e| anyhow::anyhow!("ebur128 add_frames_f32 failed: {e}"))?;
            total_samples += usable_len as u64;
            if total_samples >= warmup_samples {
                if let Ok(st) = analyzer.loudness_shortterm() {
                    if st.is_finite() && st > MIN_FINITE_LUFS {
                        short_term_samples.push(st);
                    }
                }
            }
        }
    }

    let raw_lufs = analyzer
        .loudness_global()
        .map_err(|e| anyhow::anyhow!("ebur128 loudness_global failed for '{path}': {e}"))?;
    let loudness_lufs = sanitize_lufs(raw_lufs);

    let lra_lu = analyzer
        .loudness_range()
        .ok()
        .filter(|v| v.is_finite() && *v >= 0.0)
        .unwrap_or(0.0);

    let short_term_p90_lufs = percentile_sorted(&mut short_term_samples, 0.90)
        .unwrap_or(loudness_lufs)
        .max(MIN_FINITE_LUFS);
    let mid_to_low_db = if total_samples > 0 {
        let denom = total_samples as f64;
        let low_db = 10.0 * (low_energy_sum / denom).max(1e-12).log10();
        let mid_db = 10.0 * (mid_energy_sum / denom).max(1e-12).log10();
        (mid_db - low_db).clamp(-24.0, 24.0)
    } else {
        0.0
    };
    let perceptual_lufs = compute_perceptual_lufs(
        loudness_lufs,
        short_term_p90_lufs,
        lra_lu,
        mid_to_low_db,
    );

    let mut true_peak = 0.0_f64;
    for ch in 0..channels as u32 {
        let ch_peak = analyzer
            .true_peak(ch)
            .map_err(|e| anyhow::anyhow!("ebur128 true_peak({ch}) failed: {e}"))?;
        if ch_peak > true_peak {
            true_peak = ch_peak;
        }
    }

    let total_frames = total_samples / channels as u64;
    let duration_ms = total_frames.saturating_mul(1000) / sample_rate as u64;

    let result = TrackLoudnessResult {
        path: path.to_string(),
        loudness_lufs,
        perceptual_lufs,
        short_term_p90_lufs,
        lra_lu,
        mid_to_low_db,
        true_peak,
        true_peak_dbtp: linear_to_dbtp(true_peak),
        sample_rate,
        channels,
        duration_ms,
        elapsed_ms: started.elapsed().as_millis() as u64,
    };

    Ok((result, analyzer))
}

#[derive(Debug, Clone, Copy)]
struct Biquad {
    b0: f64,
    b1: f64,
    b2: f64,
    a1: f64,
    a2: f64,
    z1: f64,
    z2: f64,
}

impl Biquad {
    fn low_pass(sample_rate: f64, cutoff_hz: f64, q: f64) -> Self {
        let fc = cutoff_hz.clamp(20.0, sample_rate * 0.45);
        let w0 = 2.0 * std::f64::consts::PI * fc / sample_rate;
        let cos_w0 = w0.cos();
        let alpha = w0.sin() / (2.0 * q);
        let a0 = 1.0 + alpha;
        Self {
            b0: ((1.0 - cos_w0) * 0.5) / a0,
            b1: (1.0 - cos_w0) / a0,
            b2: ((1.0 - cos_w0) * 0.5) / a0,
            a1: (-2.0 * cos_w0) / a0,
            a2: (1.0 - alpha) / a0,
            z1: 0.0,
            z2: 0.0,
        }
    }

    fn band_pass(sample_rate: f64, center_hz: f64, q: f64) -> Self {
        let fc = center_hz.clamp(40.0, sample_rate * 0.45);
        let w0 = 2.0 * std::f64::consts::PI * fc / sample_rate;
        let cos_w0 = w0.cos();
        let alpha = w0.sin() / (2.0 * q);
        let a0 = 1.0 + alpha;
        Self {
            b0: alpha / a0,
            b1: 0.0,
            b2: -alpha / a0,
            a1: (-2.0 * cos_w0) / a0,
            a2: (1.0 - alpha) / a0,
            z1: 0.0,
            z2: 0.0,
        }
    }

    #[inline]
    fn process(&mut self, x: f64) -> f64 {
        let y = self.b0 * x + self.z1;
        self.z1 = self.b1 * x - self.a1 * y + self.z2;
        self.z2 = self.b2 * x - self.a2 * y;
        y
    }
}

fn percentile_sorted(values: &mut [f64], quantile: f64) -> Option<f64> {
    if values.is_empty() {
        return None;
    }
    values.sort_by(|a, b| a.total_cmp(b));
    let idx = ((values.len() - 1) as f64 * quantile.clamp(0.0, 1.0)).round() as usize;
    Some(values[idx])
}

/// Computes perceptual loudness by combining:
/// 1) 90th-percentile short-term anchoring + LRA dynamic damping, and
/// 2) Vocal-mid vs low-bass spectral ratio compensation for sparse,
///    vocal-heavy tracks with light accompaniment.
fn compute_perceptual_lufs(
    integrated_lufs: f64,
    short_term_p90_lufs: f64,
    lra_lu: f64,
    mid_to_low_db: f64,
) -> f64 {
    if !integrated_lufs.is_finite() || integrated_lufs <= MIN_FINITE_LUFS {
        return MIN_FINITE_LUFS;
    }
    let st_excess = (short_term_p90_lufs - integrated_lufs).max(0.0);
    let lra_excess = (lra_lu - 3.0).max(0.0);
    let dynamic_offset = 0.65 * st_excess + (0.35 * lra_excess).min(2.5);
    let mid_excess = (mid_to_low_db + 2.0).max(0.0);
    let spectral_offset = (mid_excess * 0.90).min(4.5);
    let total_offset = (dynamic_offset + spectral_offset).clamp(0.0, MAX_PERCEPTUAL_OFFSET_LU);
    (integrated_lufs + total_offset).max(MIN_FINITE_LUFS)
}

fn sanitize_lufs(value: f64) -> f64 {
    if value.is_finite() {
        value.max(MIN_FINITE_LUFS)
    } else {
        MIN_FINITE_LUFS
    }
}

fn linear_to_dbtp(peak: f64) -> f64 {
    if peak > 0.0 && peak.is_finite() {
        (20.0 * peak.log10()).max(MIN_FINITE_DBTP)
    } else {
        MIN_FINITE_DBTP
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sanitize_handles_non_finite_and_silence() {
        assert_eq!(sanitize_lufs(f64::NEG_INFINITY), MIN_FINITE_LUFS);
        assert_eq!(sanitize_lufs(f64::NAN), MIN_FINITE_LUFS);
        assert_eq!(sanitize_lufs(-14.25), -14.25);
        assert_eq!(linear_to_dbtp(0.0), MIN_FINITE_DBTP);
        assert!((linear_to_dbtp(1.0) - 0.0).abs() < 1e-9);
    }

    #[test]
    fn empty_album_returns_error() {
        assert!(analyze_album_loudness(Vec::new(), None).is_err());
        assert!(analyze_album_loudness(Vec::new(), Some(4)).is_err());
    }

    #[test]
    fn perceptual_lufs_damps_sparse_high_lra_tracks_more_than_flat_tracks() {
        let flat = compute_perceptual_lufs(-9.46, -8.50, 2.4, -3.63);
        let mid_light = compute_perceptual_lufs(-14.40, -13.40, 2.6, -0.85);
        let sparse = compute_perceptual_lufs(-14.85, -13.20, 5.6, 1.28);
        let flat_offset = flat - (-9.46);
        let mid_light_offset = mid_light - (-14.40);
        let sparse_offset = sparse - (-14.85);
        assert!(flat_offset > 0.5 && flat_offset < 0.8, "flat_offset={flat_offset}");
        assert!(mid_light_offset > 1.5 && mid_light_offset < 1.9, "mid_light_offset={mid_light_offset}");
        assert!(sparse_offset > 4.7 && sparse_offset < 5.2, "sparse_offset={sparse_offset}");
        assert!(sparse_offset > flat_offset + 4.0);
    }

    #[test]
    fn perceptual_lufs_clamps_extreme_offset_and_silence() {
        assert_eq!(
            compute_perceptual_lufs(MIN_FINITE_LUFS, -10.0, 12.0, 5.0),
            MIN_FINITE_LUFS
        );
        let extreme = compute_perceptual_lufs(-24.0, -10.0, 18.0, 10.0);
        assert!((extreme - (-24.0 + MAX_PERCEPTUAL_OFFSET_LU)).abs() < 1e-9);
    }

    #[test]
    fn biquad_separates_low_bass_from_vocal_mid_sine_waves() {
        let sr = 48_000.0;
        let mut lp = Biquad::low_pass(sr, LOW_BAND_CUTOFF_HZ, std::f64::consts::FRAC_1_SQRT_2);
        let mut bp = Biquad::band_pass(sr, VOCAL_BAND_CENTER_HZ, VOCAL_BAND_Q);

        let mut low_at_100 = 0.0_f64;
        let mut mid_at_100 = 0.0_f64;
        for i in 0..4800 {
            let x = (2.0 * std::f64::consts::PI * 100.0 * (i as f64) / sr).sin();
            let l = lp.process(x);
            let m = bp.process(x);
            if i >= 2400 {
                low_at_100 += l * l;
                mid_at_100 += m * m;
            }
        }
        assert!(low_at_100 > mid_at_100 * 10.0);

        let mut lp2 = Biquad::low_pass(sr, LOW_BAND_CUTOFF_HZ, std::f64::consts::FRAC_1_SQRT_2);
        let mut bp2 = Biquad::band_pass(sr, VOCAL_BAND_CENTER_HZ, VOCAL_BAND_Q);
        let mut low_at_1k = 0.0_f64;
        let mut mid_at_1k = 0.0_f64;
        for i in 0..4800 {
            let x = (2.0 * std::f64::consts::PI * 1100.0 * (i as f64) / sr).sin();
            let l = lp2.process(x);
            let m = bp2.process(x);
            if i >= 2400 {
                low_at_1k += l * l;
                mid_at_1k += m * m;
            }
        }
        assert!(mid_at_1k > low_at_1k * 100.0);
    }

    #[test]
    fn percentile_sorted_handles_empty_and_quantiles() {
        let mut empty: Vec<f64> = Vec::new();
        assert_eq!(percentile_sorted(&mut empty, 0.9), None);
        let mut vals = vec![-12.0, -18.0, -15.0, -10.0, -20.0];
        assert_eq!(percentile_sorted(&mut vals, 0.0), Some(-20.0));
        assert_eq!(percentile_sorted(&mut vals, 0.5), Some(-15.0));
        assert_eq!(percentile_sorted(&mut vals, 1.0), Some(-10.0));
    }

    #[test]
    fn verify_human_album_against_rsgain_benchmark() {
        let dir = Path::new("/Volumes/Untitled/music/human");
        if !dir.exists() {
            return;
        }

        let mut paths: Vec<String> = std::fs::read_dir(dir)
            .expect("read human album dir")
            .filter_map(|entry| entry.ok())
            .map(|entry| entry.path())
            .filter(|p| {
                p.extension().and_then(|e| e.to_str()) == Some("flac")
                    && !p
                        .file_name()
                        .and_then(|n| n.to_str())
                        .unwrap_or("")
                        .starts_with("._")
            })
            .map(|p| p.to_string_lossy().to_string())
            .collect();
        paths.sort();
        assert_eq!(paths.len(), 15);

        let album = analyze_album_loudness(paths, Some(4)).expect("analyze human album");
        for t in &album.tracks {
            let name = Path::new(&t.path)
                .file_name()
                .and_then(|n| n.to_str())
                .unwrap_or(&t.path);
            println!(
                "Track: {:<48} | LUFS: {:>6.2} | TruePeak: {:.6} ({:>6.2} dBTP) | {} ms",
                name, t.loudness_lufs, t.true_peak, t.true_peak_dbtp, t.elapsed_ms
            );
        }
        println!(
            "Album: LUFS: {:>6.2} | TruePeak: {:.6} ({:>6.2} dBTP) | total {} ms",
            album.album_lufs, album.album_true_peak, album.album_true_peak_dbtp, album.total_elapsed_ms
        );

        // rsgain reference: Album = -8.68 LUFS, TruePeak = 1.235053
        assert!(
            (album.album_lufs - (-8.68)).abs() <= 0.05,
            "album_lufs={} expected ~ -8.68",
            album.album_lufs
        );
        assert!(
            (album.album_true_peak - 1.235053).abs() <= 0.02,
            "album_true_peak={} expected ~ 1.235053",
            album.album_true_peak
        );
    }

    #[test]
    fn analyze_bundled_test_track_produces_valid_loudness() {
        let track_path = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../example/assets/test_music/01 Summer drop.m4a");
        if !track_path.exists() {
            return;
        }
        let res = analyze_track_loudness(track_path.to_string_lossy().to_string())
            .expect("analyze bundled test track");
        println!(
            "Bundled track: LUFS={:.2}, perceptual={:.2}, LRA={:.2}, TruePeak={:.4} ({:.2} dBTP), duration={}ms, elapsed={}ms",
            res.loudness_lufs,
            res.perceptual_lufs,
            res.lra_lu,
            res.true_peak,
            res.true_peak_dbtp,
            res.duration_ms,
            res.elapsed_ms
        );
        assert!(res.loudness_lufs.is_finite() && res.loudness_lufs > MIN_FINITE_LUFS);
        assert!(res.perceptual_lufs.is_finite() && res.perceptual_lufs >= res.loudness_lufs);
        assert!(res.true_peak > 0.0);
        assert!(res.duration_ms > 180_000);
    }
}
