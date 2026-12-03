import 'dart:async';
import 'dart:typed_data';
import 'package:scoped_file_access/scoped_file_access.dart';
import '../fft_processor.dart';
import '../track_artwork.dart';
import '../rust/api/simple/equalizer.dart';
import '../rust/api/simple/reverb.dart';
import '../rust/api/simple/controller.dart' show PlaybackErrorKind;
import '../rust/api/simple_api.dart' as rust;
import '../track_metadata.dart';
import '../track_metadata_update.dart';
import '../audio_details.dart';

/// Define a snapshot for highly accurate position synchronization.
class PositionSnapshot {
  final Duration position;
  final int takenAtMs;

  PositionSnapshot({required this.position, required this.takenAtMs});
}

/// Define a unified status update for all platforms.
class AudioStatus {
  final String? path;
  final String? playbackState;
  final Duration position;
  final Duration duration;
  final bool isPlaying;
  final double volume;
  final String? error;

  /// 错误归属：为空时按曲目错误处理（保持旧行为）。
  final PlaybackErrorKind? errorKind;
  final int? updateTimeSinceEpochMs;

  AudioStatus({
    this.path,
    this.playbackState,
    required this.position,
    required this.duration,
    required this.isPlaying,
    required this.volume,
    this.updateTimeSinceEpochMs,
    this.error,
    this.errorKind,
  });
}

abstract class AudioEngine {
  Future<void> initialize();
  Future<void> stop();
  Future<void> dispose();

  Future<void> load(String path);
  Future<void> crossfade(String path, Duration duration, {Duration? position});
  Future<void> transition(
    String path,
    Duration duration, {
    Duration? position,
    required bool autoPlay,
    double? targetVolume,
  }) async {
    throw UnimplementedError('transition is not implemented on this platform.');
  }

  Future<void> play({Duration? fadeDuration});
  Future<void> pause({Duration? fadeDuration});
  Future<void> seek(Duration position);
  Future<void> setVolume(double volume);
  Future<void> setPlaybackSpeed(double speed);
  Future<double> getPlaybackSpeed();

  Future<Duration> getDuration();
  Future<PositionSnapshot> getCurrentPosition();

  // Visualization
  Future<List<double>> getLatestFft();
  Future<void> updateVisualizerFftOptions(
    VisualizerOptimizationOptions options,
  );
  Future<void> setFftCaptureEnabled(bool enabled) async {}
  bool get fftDataIsPreGrouped;
  Future<Float32List> getAudioPcm({String? path, int sampleStride});

  Future<int> getAudioPcmChannelCount({String? path});
  Future<List<double>> getWaveform({
    required String path,
    required int expectedChunks,
    int sampleStride = 0,
  });

  Stream<List<double>> streamWaveform({
    required String path,
    required int expectedChunks,
    int sampleStride = 0,
  }) async* {
    final waveform = await getWaveform(
      path: path,
      expectedChunks: expectedChunks,
      sampleStride: sampleStride,
    );
    if (waveform.isNotEmpty) {
      yield waveform;
    }
  }

  // Effects
  Future<void> setEqualizerConfig(EqualizerConfig config);
  Future<EqualizerConfig> getEqualizerConfig();
  Future<void> setNormalizationGain(double gainDb) async {}
  Future<void> setReverbConfig(ReverbConfig config);
  Future<ReverbConfig> getReverbConfig();

  // Platform specific features (optional or capabilities-based)
  bool get supportsCrossfade;

  // Audio Fingerprinting
  Future<String?> extractFingerprint(String path);

  // Status updates
  Stream<AudioStatus> get statusStream;

  Future<String> getDecodeEngine();

  // File synchronization (locking)
  //
  // 写标签必须走 [withFileWriteLease]：它内部完成「引擎暂停读 + 申请写租约」和
  // 释放，异常路径也会释放。不要直接调下面两个受保护方法，否则漏释放会让文件
  // 一直处于独占状态（Apple 上表现为后续读写 EPERM）。

  /// 在写标签等文件修改操作期间持有写锁与租约，结束后（含异常）自动释放。
  ///
  /// 实现由 [FileWriteLeaseSupport] 统一提供，子类只需 `with
  /// FileWriteLeaseSupport`，不要各自手写，避免配对逻辑分裂。
  Future<T> withFileWriteLease<T>(Future<T> Function() action);

  /// 仅供 [withFileWriteLease] 与平台实现内部使用。
  Future<void> prepareForFileWrite();

  /// 仅供 [withFileWriteLease] 与平台实现内部使用。
  Future<void> finishFileWrite();

  // Native metadata updates
  Future<bool> updateTrackMetadata({
    required String path,
    required Map<String, Object?> metadata,
  });

  Future<List<bool>> updateTrackMetadataBatch({
    required List<TrackMetadataWriteRequest> requests,
  }) async {
    throw UnimplementedError(
      'updateTrackMetadataBatch is not implemented on this platform.',
    );
  }

  Future<bool> supportsBatchMetadataWrite() async => true;

  Future<List<bool>> copyTrackMetadataBatch({
    required List<TrackMetadataCopyRequest> requests,
  }) async {
    throw UnimplementedError(
      'copyTrackMetadataBatch is not implemented on this platform.',
    );
  }

  Future<TrackMetadata> getTrackMetadata({
    required String path,
    String? fallbackMediaUri,
  }) async {
    throw UnimplementedError(
      'getTrackMetadata is not implemented on this platform.',
    );
  }

  Future<AudioDetails> getAudioDetails({
    required String path,
    String? fallbackMediaUri,
  }) async {
    throw UnimplementedError(
      'getAudioDetails is not implemented on this platform.',
    );
  }

  Future<GeneratedTrackArtwork> generateTrackArtwork({
    required String path,
    Uint8List? artworkBytes,
    required String cacheRootPath,
    required bool saveLargeArtwork,
    TrackArtworkOptions options = const TrackArtworkOptions(),
  }) async {
    throw UnimplementedError(
      'generateTrackArtwork is not implemented on this platform.',
    );
  }

  Future<void> removeAllTags({String? path});
}

bool _isLocalFilePathForRead(String path) {
  final trimmed = path.trim();
  if (trimmed.isEmpty) return false;
  if (trimmed.startsWith('http://') ||
      trimmed.startsWith('https://') ||
      trimmed.startsWith('ipod-library://')) {
    return false;
  }
  final schemeSep = trimmed.indexOf('://');
  if (schemeSep != -1) {
    return trimmed.startsWith('file://');
  }
  return true;
}

Future<List<double>> loadWaveformFromRust({
  required String path,
  required int expectedChunks,
  int sampleStride = 0,
}) async {
  if (expectedChunks <= 0) return const <double>[];
  Future<List<double>> invoke(String resolvedPath) async {
    final waveform = await rust.getAudioWaveform(
      path: resolvedPath,
      expectedChunks: BigInt.from(expectedChunks),
      sampleStride: BigInt.from(sampleStride),
    );
    return waveform.toList(growable: false);
  }

  // withReadAccess 在非 Apple 平台是 no-op，不需要先判平台再决定要不要包。
  // 保留 _isLocalFilePathForRead：content:// / http:// 这类非本地路径传进
  // 租约通道没有意义，插件内部也会直接透传。
  if (_isLocalFilePathForRead(path)) {
    return ScopedFileAccess.withReadAccess(path, invoke);
  }
  return invoke(path);
}

/// [AudioEngine.withFileWriteLease] 的唯一实现。
///
/// 各引擎 `with FileWriteLeaseSupport` 即可，不要各自手写配对逻辑——那是
/// 「写完忘了释放」这类 bug 的来源。释放失败会被吞掉，以免掩盖业务侧的原始错误。
///
/// 不加 `on AudioEngine` 约束：`class X with M implements AudioEngine` 的 mixin
/// 应用发生在 `implements` 之前，`on` 约束会因为父类是 Object 而失败。
mixin FileWriteLeaseSupport {
  Future<void> prepareForFileWrite();

  Future<void> finishFileWrite();

  Future<T> withFileWriteLease<T>(Future<T> Function() action) async {
    await prepareForFileWrite();
    try {
      return await action();
    } finally {
      try {
        await finishFileWrite();
      } catch (_) {
        // 释放失败不能掩盖 action 的真实错误（原实现用 catchError 静默吞掉）。
      }
    }
  }
}
