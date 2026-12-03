import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import '../fft_processor.dart';
import '../rust/api/simple_api.dart' as rust;
import '../rust/api/simple/controller.dart' show PlaybackErrorKind;
import '../rust/api/simple/equalizer.dart';
import '../rust/api/simple/reverb.dart';
import 'package:scoped_file_access/scoped_file_access.dart';
import '../track_metadata.dart';
import '../track_metadata_update.dart';
import '../audio_details.dart';
import 'audio_engine_interface.dart';
import 'flutter_taglib_metadata_bridge.dart';
import 'track_artwork_support.dart';

class RustAudioEngine with TrackArtworkSupport, FileWriteLeaseSupport
    implements AudioEngine {
  RustAudioEngine({
    @visibleForTesting Future<void> Function(String path)? loadAudioOverride,
    @visibleForTesting
    Future<void> Function(String path, int durationMs)? crossfadeAudioOverride,
    @visibleForTesting Future<void> Function(double volume)?
    setAudioVolumeOverride,
    @visibleForTesting Future<void> Function()? disposeAudioOverride,
    @visibleForTesting Future<String?> Function(String path)? fingerprintOverride,
    @visibleForTesting Future<void> Function()? prepareForFileWriteOverride,
    @visibleForTesting Future<void> Function()? finishFileWriteOverride,
    @visibleForTesting String? Function()? loadedAudioPathOverride,
  }) : _loadAudioOverride = loadAudioOverride,
       _crossfadeAudioOverride = crossfadeAudioOverride,
       _setAudioVolumeOverride = setAudioVolumeOverride,
       _disposeAudioOverride = disposeAudioOverride,
       _fingerprintOverride = fingerprintOverride,
       _prepareForFileWriteOverride = prepareForFileWriteOverride,
       _finishFileWriteOverride = finishFileWriteOverride,
       _loadedAudioPathOverride = loadedAudioPathOverride;

  static const MethodChannel _appleChannel = MethodChannel('audio_core.player');

  final Future<void> Function(String path)? _loadAudioOverride;
  final Future<void> Function(String path, int durationMs)?
  _crossfadeAudioOverride;
  final Future<void> Function(double volume)? _setAudioVolumeOverride;
  final Future<void> Function()? _disposeAudioOverride;
  final Future<String?> Function(String path)? _fingerprintOverride;
  final Future<void> Function()? _prepareForFileWriteOverride;
  final Future<void> Function()? _finishFileWriteOverride;
  final String? Function()? _loadedAudioPathOverride;

  final _statusController = StreamController<AudioStatus>.broadcast();
  StreamSubscription? _subscription;
  Timer? _crossfadeCleanupTimer;
  final List<ScopedAccessLease> _preparedWriteLeases =
      <ScopedAccessLease>[];
  double _currentVolume = 1.0;
  final ScopedAccessClient _playbackLeaseClient = ScopedAccessClient(
    holder: ScopedAccessHolder.playback,
  );
  String? _currentPlaybackPath;

  void _cancelCrossfadeCleanup() {
    _crossfadeCleanupTimer?.cancel();
    _crossfadeCleanupTimer = null;
  }

  Future<void> _retryAfterScopeRefresh({
    required ScopedLeaseEpoch epoch,
    required String path,
    required Future<void> Function() reacquire,
    required Future<void> Function() action,
  }) async {
    try {
      await action();
    } catch (_) {
      if (!epoch.isCurrent) rethrow;
      final refreshed = await _playbackLeaseClient.forceRefreshScope(path);
      if (!refreshed || !epoch.isCurrent) rethrow;
      await reacquire();
      if (!epoch.isCurrent) return;
      await action();
    }
  }

  @override
  Stream<AudioStatus> get statusStream => _statusController.stream;

  @override
  Future<void> initialize() async {
    _subscription = rust.subscribePlaybackState().listen((state) {
      _currentVolume = state.volume.clamp(0.0, 1.0);
      final nativeError = state.error?.trim();
      final hasError = nativeError != null && nativeError.isNotEmpty;
      final isErrorState = state.playbackState == 'ERROR';
      if (hasError || isErrorState) {
        debugPrint(
          '[RustAudioEngine] Playback error state=${state.playbackState ?? "null"} '
          'path=${state.path ?? "null"} kind=${state.errorKind?.name ?? "unknown"} '
          'error=${hasError ? nativeError : "<missing native error>"}',
        );
      }
      final propagatedError = hasError
          ? nativeError
          : (isErrorState
                ? 'Native playback entered ERROR without a reason'
                : null);
      _statusController.add(
        AudioStatus(
          path: state.path,
          playbackState: state.playbackState,
          position: Duration(milliseconds: state.positionMs.toInt()),
          duration: Duration(milliseconds: state.durationMs.toInt()),
          isPlaying: state.isPlaying,
          volume: state.volume,
          updateTimeSinceEpochMs: DateTime.now().millisecondsSinceEpoch,
          error: propagatedError,
          // 原生没有给 kind 时按曲目错误兜底，与引入 kind 之前的行为一致。
          errorKind: propagatedError == null
              ? null
              : (state.errorKind ?? PlaybackErrorKind.track),
        ),
      );
    });
  }

  Future<void> _disposeNativeAudio() =>
      _disposeAudioOverride != null ? _disposeAudioOverride() : rust.disposeAudio();

  Future<void> _loadNativeAudio(String path) => _loadAudioOverride != null
      ? _loadAudioOverride(path)
      : rust.loadAudioFile(path: path);

  /// 只在 transition 的音量交接处使用；`setVolume()` 仍走原生，
  /// 这个注入口仅用于测试环境（flutter_rust_bridge 未初始化）。
  Future<void> _setNativeAudioVolume(double volume) =>
      _setAudioVolumeOverride != null
      ? _setAudioVolumeOverride(volume)
      : rust.setAudioVolume(volume: volume);

  Future<void> _crossfadeNativeAudio(String path, int durationMs) =>
      _crossfadeAudioOverride != null
      ? _crossfadeAudioOverride(path, durationMs)
      : rust.crossfadeToAudioFile(path: path, durationMs: durationMs);

  @override
  Future<void> dispose() async {
    _cancelCrossfadeCleanup();
    _currentPlaybackPath = null;
    await _subscription?.cancel();
    await _statusController.close();
    await _disposeNativeAudio();
    // 释放所有写租约与 playback 租约。非 Apple 平台上这些都是 no-op，
    // 不需要再包一层平台判断——那会让每条生命周期路径都要理解租约模型。
    while (_preparedWriteLeases.isNotEmpty) {
      final lease = _preparedWriteLeases.removeLast();
      await lease.release();
    }
    await _playbackLeaseClient.releaseAll();
  }

  @override
  Future<void> stop() async {
    _cancelCrossfadeCleanup();
    _currentPlaybackPath = null;
    await _disposeNativeAudio();
    await _playbackLeaseClient.releaseAll();
  }

  @override
  Future<void> load(String path) async {
    _cancelCrossfadeCleanup();
    final epoch = _playbackLeaseClient.beginEpoch();
    _currentPlaybackPath = path;
    try {
      await _playbackLeaseClient.holdExclusive(
        path,
        epoch: epoch,
        refreshOnFailure: false,
      );
      if (!epoch.isCurrent) return;
      await _retryAfterScopeRefresh(
        epoch: epoch,
        path: path,
        reacquire: () => _playbackLeaseClient.holdExclusive(
          path,
          epoch: epoch,
          refreshOnFailure: false,
        ),
        action: () => _loadNativeAudio(path),
      );
    } catch (e, st) {
      debugPrint('[RustAudioEngine] loadAudioFile failed for "$path": $e\n$st');
      rethrow;
    }
  }

  @override
  Future<void> crossfade(
    String path,
    Duration duration, {
    Duration? position,
  }) async {
    _cancelCrossfadeCleanup();
    final prevPath = _currentPlaybackPath;
    final epoch = _playbackLeaseClient.beginEpoch();
    _currentPlaybackPath = path;
    final desiredPaths = <String>[
      if (prevPath != null && prevPath.isNotEmpty) prevPath,
      path,
    ];
    try {
      await _playbackLeaseClient.sync(desiredPaths, epoch: epoch);
      if (!epoch.isCurrent) return;
      await _retryAfterScopeRefresh(
        epoch: epoch,
        path: path,
        reacquire: () => _playbackLeaseClient.sync(
          desiredPaths,
          epoch: epoch,
          refreshOnFailure: false,
        ),
        action: () => _crossfadeNativeAudio(path, duration.inMilliseconds),
      );
      if (!epoch.isCurrent) return;
      // 淡出结束后才把独占权收回到新曲目上。通过 epoch 确保切歌后的旧定时器不会误释新曲目。
      final cleanupDelay = duration + const Duration(milliseconds: 150);
      _crossfadeCleanupTimer = Timer(cleanupDelay, () {
        _crossfadeCleanupTimer = null;
        if (!epoch.isCurrent) return;
        unawaited(_playbackLeaseClient.holdExclusive(path, epoch: epoch));
      });
    } catch (e, st) {
      debugPrint(
        '[RustAudioEngine] crossfadeToAudioFile failed for "$path": $e\n$st',
      );
      rethrow;
    }
  }

  @override
  Future<void> transition(
    String path,
    Duration duration, {
    Duration? position,
    required bool autoPlay,
    double? targetVolume,
  }) async {
    _cancelCrossfadeCleanup();
    final prevPath = _currentPlaybackPath;
    final epoch = _playbackLeaseClient.beginEpoch();
    _currentPlaybackPath = path;
    final desiredPaths = <String>[
      if (prevPath != null && prevPath.isNotEmpty) prevPath,
      path,
    ];
    try {
      // 先持有目标曲目而不立刻释放旧曲目，确保旧曲目淡出期间仍有读取权限。
      // sync 内部会在失败时先刷新书签再重持，避免后台失权导致自动续播失败。
      await _playbackLeaseClient.sync(desiredPaths, epoch: epoch);
      if (!epoch.isCurrent) return;
      final resolvedTargetVolume = (targetVolume ?? _currentVolume)
          .clamp(0.0, 1.0)
          .toDouble();

      if (duration > Duration.zero) {
        await rust.pauseAudio(fadeDurationMs: duration.inMilliseconds);
        if (!epoch.isCurrent) return;
      }

      await _setNativeAudioVolume(resolvedTargetVolume);
      if (!epoch.isCurrent) return;
      await _retryAfterScopeRefresh(
        epoch: epoch,
        path: path,
        reacquire: () => _playbackLeaseClient.sync(
          desiredPaths,
          epoch: epoch,
          refreshOnFailure: false,
        ),
        action: () => _loadNativeAudio(path),
      );
      if (!epoch.isCurrent) return;
      await _playbackLeaseClient.holdExclusive(
        path,
        epoch: epoch,
        refreshOnFailure: false,
      );
      if (!epoch.isCurrent) return;
      if (position != null) {
        await rust.seekAudioMs(positionMs: position.inMilliseconds);
      }

      if (autoPlay) {
        await rust.playAudio(fadeDurationMs: duration.inMilliseconds);
      }
      _currentVolume = resolvedTargetVolume;
    } catch (e, st) {
      debugPrint('[RustAudioEngine] transition failed for "$path": $e\n$st');
      rethrow;
    }
  }

  @override
  Future<void> play({Duration? fadeDuration}) async {
    try {
      await rust.playAudio(fadeDurationMs: fadeDuration?.inMilliseconds ?? 0);
    } catch (e, st) {
      debugPrint('[RustAudioEngine] playAudio failed: $e\n$st');
      rethrow;
    }
  }

  @override
  Future<void> pause({Duration? fadeDuration}) =>
      rust.pauseAudio(fadeDurationMs: fadeDuration?.inMilliseconds ?? 0);

  @override
  Future<void> seek(Duration position) async {
    try {
      await rust.seekAudioMs(positionMs: position.inMilliseconds);
    } catch (e, st) {
      debugPrint('[RustAudioEngine] seekAudioMs failed: $e\n$st');
      rethrow;
    }
  }

  @override
  Future<void> setVolume(double volume) =>
      rust.setAudioVolume(volume: volume).then((_) {
        _currentVolume = volume.clamp(0.0, 1.0);
      });

  @override
  Future<void> setPlaybackSpeed(double speed) async {
    print('[AudioTrace][DartEngineSpeed] forwarding speed=$speed');
    await rust.setPlaybackSpeed(speed: speed);
    print('[AudioTrace][DartEngineSpeed] forwarded speed=$speed');
  }

  @override
  Future<double> getPlaybackSpeed() async {
    final speed = await rust.getPlaybackSpeed();
    return speed;
  }

  @override
  Future<String> getDecodeEngine() => Future.value(rust.getAudioDecodeEngine());

  @override
  Future<Duration> getDuration() async {
    final ms = await rust.getAudioDurationMs();
    return Duration(milliseconds: ms.toInt());
  }

  @override
  Future<PositionSnapshot> getCurrentPosition() async {
    final ms = await rust.getAudioPositionMs();
    return PositionSnapshot(
      position: Duration(milliseconds: ms.toInt()),
      takenAtMs: DateTime.now().millisecondsSinceEpoch,
    );
  }

  @override
  Future<List<double>> getLatestFft() async {
    final data = await rust.getLatestFft();
    return data.map((e) => e.toDouble()).toList();
  }

  @override
  Future<void> updateVisualizerFftOptions(
    VisualizerOptimizationOptions options,
  ) async {}

  @override
  Future<void> setFftCaptureEnabled(bool enabled) async {}

  @override
  bool get fftDataIsPreGrouped => false;

  @override
  Future<List<double>> getWaveform({
    required String path,
    required int expectedChunks,
    int sampleStride = 0,
  }) => loadWaveformFromRust(
    path: path,
    expectedChunks: expectedChunks,
    sampleStride: sampleStride,
  );

  @override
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

  @override
  Future<Float32List> getAudioPcm({String? path, int sampleStride = 0}) async {
    if (path != null && path.isNotEmpty) {
      return ScopedFileAccess.withReadAccess(
        path,
        (readablePath) => rust.getAudioPcm(
          path: readablePath,
          sampleStride: BigInt.from(sampleStride),
        ),
      );
    }
    return rust.getAudioPcm(
      path: path,
      sampleStride: BigInt.from(sampleStride),
    );
  }

  @override
  Future<int> getAudioPcmChannelCount({String? path}) async {
    if (path != null && path.isNotEmpty) {
      return ScopedFileAccess.withReadAccess(
        path,
        (readablePath) => rust.getAudioPcmChannelCount(path: readablePath),
      );
    }
    return rust.getAudioPcmChannelCount(path: path);
  }

  @override
  Future<void> setEqualizerConfig(EqualizerConfig config) =>
      rust.setAudioEqualizerConfig(config: config);

  @override
  Future<EqualizerConfig> getEqualizerConfig() =>
      rust.getAudioEqualizerConfig();

  @override
  Future<void> setNormalizationGain(double gainDb) =>
      rust.setAudioNormalizationGain(gainDb: gainDb);

  @override
  Future<void> setReverbConfig(ReverbConfig config) =>
      rust.setAudioReverbConfig(config: config);

  @override
  Future<ReverbConfig> getReverbConfig() => rust.getAudioReverbConfig();

  @override
  bool get supportsCrossfade => true;

  @override
  String normalizeArtworkPath(String path) => path;

  @override
  Future<String?> extractFingerprint(String path) async {
    Future<String?> run(String targetPath) => _fingerprintOverride != null
        ? _fingerprintOverride(targetPath)
        : rust.getAudioFingerprint(path: targetPath);
    try {
      return await ScopedFileAccess.withReadAccess(path, run);
    } catch (e) {
      return null;
    }
  }

  @override
  Future<void> prepareForFileWrite() async {
    if (_prepareForFileWriteOverride != null) {
      await _prepareForFileWriteOverride();
    } else {
      await rust.prepareForFileWrite();
    }
    // 写当前曲目时额外持有 writer 租约。非 Apple 平台上 hold 返回假租约、
    // release 是 no-op，所以这里不需要判平台。
    final currentPath = _loadedAudioPathOverride != null
        ? _loadedAudioPathOverride()
        : await rust.getLoadedAudioPath();
    if (currentPath != null && currentPath.isNotEmpty) {
      final lease = await ScopedFileAccess.hold(
        currentPath,
        holder: ScopedAccessHolder.writer,
      );
      _preparedWriteLeases.add(lease);
    }
  }

  @override
  Future<void> finishFileWrite() async {
    try {
      if (_finishFileWriteOverride != null) {
        await _finishFileWriteOverride();
      } else {
        await rust.finishFileWrite();
      }
    } finally {
      if (_preparedWriteLeases.isNotEmpty) {
        final lease = _preparedWriteLeases.removeLast();
        await lease.release();
      }
    }
  }

  @override
  Future<bool> updateTrackMetadata({
    required String path,
    required Map<String, Object?> metadata,
  }) async {
    return updateTrackMetadataWithFlutterTaglib(
      path: path,
      fallbackMediaUri: metadata['fallbackMediaUri'] as String?,
      metadata: metadata,
    );
  }

  @override
  Future<List<bool>> updateTrackMetadataBatch({
    required List<TrackMetadataWriteRequest> requests,
  }) async {
    return updateTrackMetadataBatchWithFlutterTaglib(requests: requests);
  }

  @override
  Future<bool> supportsBatchMetadataWrite() async => true;

  @override
  Future<List<bool>> copyTrackMetadataBatch({
    required List<TrackMetadataCopyRequest> requests,
  }) async {
    return copyTrackMetadataBatchWithFlutterTaglib(requests: requests);
  }

  @override
  Future<TrackMetadata> getTrackMetadata({
    required String path,
    String? fallbackMediaUri,
  }) async {
    try {
      final metadata = await readTrackMetadataWithFlutterTaglib(
        path,
        fallbackMediaUri: fallbackMediaUri,
      );
      return metadata ??
          TrackMetadata(
            error: 'Failed to read metadata via flutter_taglib.',
            genres: const <String>[],
            pictures: const [],
          );
    } catch (e) {
      return TrackMetadata(
        error: e.toString(),
        genres: const <String>[],
        pictures: const [],
      );
    }
  }

  @override
  Future<AudioDetails> getAudioDetails({
    required String path,
    String? fallbackMediaUri,
  }) async {
    if (Platform.isIOS && path.startsWith('ipod-library://')) {
      final iosDetails = await _getIosMediaAudioDetails(path);
      if (iosDetails != null) {
        return iosDetails;
      }
      throw StateError('Failed to inspect iOS media library audio details: $path');
    }
    return getAudioDetailsWithFlutterTaglib(
      path: path,
      fallbackMediaUri: fallbackMediaUri,
    );
  }

  Future<AudioDetails?> _getIosMediaAudioDetails(String uri) async {
    try {
      final raw = await _appleChannel.invokeMethod<Map<Object?, Object?>>(
        'getIosMediaAudioDetails',
        <String, Object?>{'uri': uri},
      );
      if (raw == null) return null;

      final durationMs = (raw['durationMs'] as num?)?.toInt() ?? 0;
      final bitrate = (raw['bitrate'] as num?)?.toInt() ?? 0;
      final sampleRate = (raw['sampleRate'] as num?)?.toInt() ?? 0;
      final channels = (raw['channels'] as num?)?.toInt() ?? 0;
      final rawBitDepth = (raw['bitDepth'] as num?)?.toInt();
      final bitDepth = (rawBitDepth != null && rawBitDepth > 0) ? rawBitDepth : null;

      return AudioDetails(
        formatName: (raw['formatName'] as String?) ?? '',
        codecName: (raw['codecName'] as String?) ?? '',
        duration: durationMs > 0 ? Duration(milliseconds: durationMs) : Duration.zero,
        bitrate: bitrate,
        sampleRate: sampleRate,
        channels: channels,
        bitDepth: bitDepth,
        bitrateMode: '',
        fileSize: 0,
      );
    } catch (e) {
      debugPrint('[RustAudioEngine] getIosMediaAudioDetails failed for "$uri": $e');
      return null;
    }
  }

  @override
  Future<void> removeAllTags({String? path}) async {
    final targetPath = path?.trim();
    if (targetPath == null || targetPath.isEmpty) {
      throw ArgumentError.value(path, 'path', 'Path is required here.');
    }
    final success = await removeAllTagsWithFlutterTaglib(targetPath);
    if (!success) {
      throw StateError('Failed to remove tags via flutter_taglib.');
    }
  }
}
