import 'dart:async';
import 'package:flutter/foundation.dart';

import 'player_models.dart';
import 'playlist_models.dart';
import 'rust/api/simple/controller.dart' show PlaybackErrorKind;

/// Manages the actual audio engine session and transitions.
class PlayerController extends ChangeNotifier {
  PlayerController({required AudioVisualizerParent parent}) : _parent = parent;

  final AudioVisualizerParent _parent;

  String? _selectedPath;
  String? _error;
  Duration _duration = Duration.zero;
  bool _durationReady = false;
  Duration _position = Duration.zero;
  bool _isPlaying = false;
  double _volume = 1.0;
  double _playbackSpeed = 1.0;
  String? _lastFingerprint;

  FadeSettings _fadeSettings = const FadeSettings();
  PlayerState _playerState = PlayerState.idle;
  DateTime _lastCommandTime = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastPlayCommandTime = DateTime.fromMillisecondsSinceEpoch(0);
  bool _isAudioSessionTransitioning = false;

  /// Optional async hook invoked right before starting native playback
  /// (e.g. to ensure iOS AVAudioSession is active before AudioUnit starts).
  Future<void> Function()? onBeforePlay;

  // --- Getters ---
  String? get currentPath => _selectedPath;
  String? get error => _error;
  Duration get duration => _durationReady ? _duration : Duration.zero;
  Duration get position => _position;
  bool get isPlaying => _isPlaying;
  double get volume => _volume;
  double get playbackSpeed => _playbackSpeed;
  String? get lastFingerprint => _lastFingerprint;
  PlayerState get currentState => _playerState;
  FadeSettings get fadeSettings => _fadeSettings;
  bool get isAudioSessionTransitioning => _isAudioSessionTransitioning;

  set isAudioSessionTransitioning(bool value) {
    if (_isAudioSessionTransitioning != value) {
      _isAudioSessionTransitioning = value;
      notifyListeners();
    }
  }

  // --- Actions ---

  @internal
  Future<void> performTransition({
    required String uri,
    required bool autoPlay,
    Duration? position,
    required PlaybackReason reason,
    FadeSettings? fadeSetting,
    required void Function(bool progressing) onStateChanged,
  }) async {
    // Auto-infer autoNext / ended if current track naturally completed or ended,
    // even if caller forgot to pass PlaybackReason.autoNext.
    final isNaturallyCompleted =
        _playerState == PlayerState.completed ||
        (!_isPlaying &&
            _duration > Duration.zero &&
            _position >= _duration - const Duration(milliseconds: 1000));
    final effectiveReason =
        (reason == PlaybackReason.user && isNaturallyCompleted)
            ? PlaybackReason.autoNext
            : reason;

    final effectiveFadeSettings = fadeSetting ?? _fadeSettings;
    final switchingTracks = _selectedPath != null && _selectedPath != uri;
    final isActivelyPlaying = _isPlaying && _playerState == PlayerState.playing;

    // Fading is only valid if actively playing and not an automatic track transition.
    // When the previous track has already ended or is paused, transitions should be immediate
    // without stalling or fading out dead silence.
    final shouldFade =
        switchingTracks &&
        isActivelyPlaying &&
        effectiveFadeSettings.fadeOnSwitch &&
        effectiveFadeSettings.duration > Duration.zero &&
        effectiveReason != PlaybackReason.autoNext &&
        effectiveReason != PlaybackReason.ended &&
        (effectiveReason == PlaybackReason.user || autoPlay);

    PlaybackTransition strategy = const ImmediateTransition();

    if (shouldFade) {
      if (effectiveFadeSettings.mode == FadeMode.crossfade &&
          _parent.engine.supportsCrossfade) {
        strategy = NativeCrossfadeTransition(
          duration: effectiveFadeSettings.duration,
        );
      } else {
        // Fallback to sequential fade only when actively playing
        strategy = SequentialFadeTransition(
          duration: effectiveFadeSettings.duration,
          targetVolume: _volume,
        );
      }
    }

    onStateChanged(true);
    try {
      await strategy.execute(
        player: this,
        uri: uri,
        autoPlay: autoPlay,
        position: position,
      );
    } catch (e, st) {
      debugPrint('[PlayerController] performTransition failed for uri=$uri: $e\n$st');
      try {
        await _parent.engine.pause();
      } catch (_) {}
      setError('Playback failed: $e');
      rethrow;
    } finally {
      onStateChanged(false);
    }
  }

  Future<void> load(
    String path, {
    double? nativeVolume,
    bool autoPlay = false,
  }) async {
    _error = null;
    if (path.isEmpty) {
      setError('Selected file path is unavailable.');
      return;
    }

    _playerState = PlayerState.buffering;
    _durationReady = false;
    _duration = Duration.zero;
    notifyListeners();

    try {
      // debugPrint(
      //   '[PlayerController] load path=$path nativeVolume=${nativeVolume ?? _volume}',
      // );
      final resolvedPath = await _parent.resolvePlayableUri(path);
      await _parent.engine.load(resolvedPath);
      if (nativeVolume != null || _volume != 1.0) {
        await applyNativeVolume(nativeVolume ?? _volume);
      }
      final duration = await _parent.engine.getDuration();
      _selectedPath = path;
      _position = Duration.zero;
      _duration = duration;
      _durationReady = duration > Duration.zero;
      _lastCommandTime = DateTime.now();
      if (!autoPlay) {
        _isPlaying = false;
        _playerState = PlayerState.ready;
      } else {
        _isPlaying = true;
        _playerState = PlayerState.buffering;
      }

      _onTrackChanged(path);
    } catch (e) {
      debugPrint('[PlayerController] load failed for path=$path: $e');
      setError('Load failed: $e');
    }
    notifyListeners();
  }

  void _onTrackChanged(String? path) {
    if (path == null) {
      _lastFingerprint = null;
      return;
    }

    // Fetch fingerprint in background
    _lastFingerprint = null;
    // _parent.engine.extractFingerprint(path).then((value) {
    //   if (_selectedPath == path) {
    //      debugPrint('Audio Fingerprint for $path: $value');
    //      _lastFingerprint = value;
    //      notifyListeners();
    //   }
    // });
  }

  Future<void> togglePlayPause({FadeSettings? fadeSetting}) async {
    if (_isAudioSessionTransitioning) {
      debugPrint('[PlayerController] togglePlayPause ignored: Audio session is transitioning');
      return;
    }
    if (_selectedPath == null) {
      final handled = await _parent.handlePlayRequested();
      if (!handled) {
        await _parent.loadTrack(autoPlay: true, fadeSetting: fadeSetting);
      }
      return;
    }
    if (_isPlaying) {
      await pause(fadeSetting: fadeSetting);
    } else {
      await play(fadeSetting: fadeSetting);
    }
  }

  Future<void> pause({
    bool withFade = true,
    FadeSettings? fadeSetting,
    bool bypassGuard = false,
  }) async {
    if (!bypassGuard && _isAudioSessionTransitioning) {
      debugPrint('[PlayerController] pause ignored: Audio session is transitioning');
      return;
    }
    debugPrint(
      '[PlayerController] pause() called (withFade: $withFade, current isPlaying: $_isPlaying, state: $_playerState)',
    );
    try {
      _lastPlayCommandTime = DateTime.fromMillisecondsSinceEpoch(0);
      final fadeDuration = _pauseResumeFadeDuration(
        withFade: withFade && _isPlaying,
        fadeSetting: fadeSetting,
      );
      await _parent.engine.pause(fadeDuration: fadeDuration);
      _lastCommandTime = DateTime.now();
      _isPlaying = false;
      _playerState = PlayerState.paused;
      debugPrint(
        '[PlayerController] pause() completed: set isPlaying=false, state=paused',
      );
    } catch (e) {
      debugPrint('[PlayerController] pause failed: $e');
      setError('Pause failed: $e');
    }
    notifyListeners();
  }

  Future<void> play({
    bool withFade = true,
    FadeSettings? fadeSetting,
    bool bypassGuard = false,
  }) async {
    if (!bypassGuard && _isAudioSessionTransitioning) {
      debugPrint('[PlayerController] play ignored: Audio session is transitioning');
      return;
    }
    if (_selectedPath == null) {
      final handled = await _parent.handlePlayRequested();
      if (!handled) {
        await _parent.loadTrack(autoPlay: true, fadeSetting: fadeSetting);
      }
      return;
    }
    debugPrint('[PlayerController] play() called (path: $_selectedPath, state: $_playerState)');

    if (_playerState == PlayerState.completed) {
      final handled = await _parent.handlePlayRequested();
      if (handled) return;
    }

    try {
      final wasPaused = _playerState == PlayerState.paused;
      final wasReady = _playerState == PlayerState.ready;
      if (_playerState == PlayerState.completed) {
        await seek(Duration.zero);
      }

      final beforePlay = onBeforePlay;
      if (beforePlay != null) {
        try {
          await beforePlay();
        } catch (e) {
          debugPrint('[PlayerController] onBeforePlay failed: $e');
        }
      }

      final fadeDuration = _playFadeDuration(
        withFade: withFade,
        wasPaused: wasPaused,
        wasReady: wasReady,
        fadeSetting: fadeSetting,
      );
      await _parent.engine.play(fadeDuration: fadeDuration);
      _lastCommandTime = DateTime.now();
      _lastPlayCommandTime = _lastCommandTime;
      _isPlaying = true;
      _playerState = PlayerState.playing;
      debugPrint('[PlayerController] play() completed: set isPlaying=true, state=playing');
    } catch (e) {
      debugPrint('[PlayerController] play failed for path=$_selectedPath: $e');
      setError('Play failed: $e');
    }
    notifyListeners();
  }

  Future<void> seek(Duration target) async {
    if (_selectedPath == null) return;
    final wasPlaying = _isPlaying;
    final isNetworkStream = _selectedPath!.startsWith('http://') || _selectedPath!.startsWith('https://');
    try {
      if (_playerState == PlayerState.completed) {
        _playerState = PlayerState.paused;
      } else if (isNetworkStream) {
        _playerState = PlayerState.buffering;
        notifyListeners();
      }
      await _parent.engine.seek(target);
      _lastCommandTime = DateTime.now();
      _position = target;
      if (isNetworkStream) {
        _playerState = wasPlaying ? PlayerState.playing : PlayerState.paused;
      }
    } catch (e) {
      debugPrint('[PlayerController] seek failed for target=$target: $e');
      setError('Seek failed: $e');
    }
    notifyListeners();
  }

  Future<void> setVolume(double volume) async {
    _volume = volume.clamp(0.0, 1.0);
    await applyNativeVolume(_volume);
    notifyListeners();
  }

  Future<void> setPlaybackSpeed(double speed) async {
    _playbackSpeed = speed.clamp(0.5, 5.0);
    debugPrint(
      '[AudioTrace][DartSpeed] PlayerController requested=$speed applied=$_playbackSpeed',
    );
    await _parent.engine.setPlaybackSpeed(_playbackSpeed);
    notifyListeners();
  }

  void setFadeSettings(FadeSettings settings) {
    _fadeSettings = settings;
    notifyListeners();
  }

  Duration? _pauseResumeFadeDuration({
    required bool withFade,
    FadeSettings? fadeSetting,
  }) {
    final effectiveFadeSettings = fadeSetting ?? _fadeSettings;
    if (!withFade || !effectiveFadeSettings.fadeOnPauseResume) return null;
    if (effectiveFadeSettings.duration <= Duration.zero) return null;
    return effectiveFadeSettings.duration;
  }

  Duration? _playFadeDuration({
    required bool withFade,
    required bool wasPaused,
    required bool wasReady,
    FadeSettings? fadeSetting,
  }) {
    final effectiveFadeSettings = fadeSetting ?? _fadeSettings;
    if (!withFade || effectiveFadeSettings.duration <= Duration.zero) {
      return null;
    }

    if (wasPaused) {
      return effectiveFadeSettings.fadeOnPauseResume
          ? effectiveFadeSettings.duration
          : null;
    }

    if (wasReady) {
      return effectiveFadeSettings.fadeOnSwitch
          ? effectiveFadeSettings.duration
          : null;
    }

    return null;
  }

  @internal
  Future<void> applyNativeVolume(double volume) async {
    await _parent.engine.setVolume(volume.clamp(0.0, 1.0));
  }

  Future<void> stopPlayback() async {
    _lastPlayCommandTime = DateTime.fromMillisecondsSinceEpoch(0);
    _selectedPath = null;
    _position = Duration.zero;
    _duration = Duration.zero;
    _durationReady = false;
    _isPlaying = false;
    _playerState = PlayerState.idle;
    _onTrackChanged(null);
    notifyListeners();
  }

  // --- External Sync Interface ---

  @internal
  void applySnapshot(
    String? path,
    String? playbackState,
    Duration position,
    Duration duration,
    bool isPlaying,
    double nativeVolume, {
    String? error,
    PlaybackErrorKind? errorKind,
  }) {
    // debugPrint('[DartSnapshotLog] applySnapshot path=$path playbackState=$playbackState positionMs=${position.inMilliseconds} isPlaying=$isPlaying oldState=$_playerState');

    if (error != null) {
      // 输出设备错误（切默认设备、拔耳机、独占流被抢占）由内核的设备监视器自行恢复。
      // 这里既不能进 PlayerState.error，也不能写 _error：一旦写进去，上层会把
      // 「音乐还在播」的情况显示成「歌曲已损坏」。只留日志。
      if (errorKind == PlaybackErrorKind.outputDevice) {
        debugPrint(
          '[PlayerController] Ignoring output-device error state=$playbackState '
          'path=${path ?? "null"} positionMs=${position.inMilliseconds} error=$error',
        );
        return;
      }
      debugPrint(
        '[PlayerController] applySnapshot native error state=$playbackState '
        'kind=${errorKind?.name ?? "track"} '
        'path=${path ?? "null"} positionMs=${position.inMilliseconds} error=$error',
      );
      setError(error);
      return;
    }

    // 无错误的快照说明播放已恢复（设备错误被忽略时原生不会主动清错），顺手清掉残留消息。
    _error = null;

    final now = DateTime.now();
    final recentlyCommanded =
        now.difference(_lastCommandTime) < const Duration(milliseconds: 500);
    final recentlyStartedPlaying =
        now.difference(_lastPlayCommandTime) < const Duration(seconds: 2);
    final suppressTransientPause =
        !isPlaying &&
        playbackState != 'ENDED' &&
        _playerState == PlayerState.playing &&
        recentlyStartedPlaying;

    // Update duration and volume even if recently commanded.
    _duration = duration;
    _durationReady = duration > Duration.zero;

    _volume = nativeVolume;

    // Guard position and playing state to avoid "jumping" back to old state during command processing
    if (recentlyCommanded) {
      // debugPrint(
      //   '[PlayerController] applySnapshot recentlyCommanded '
      //   'path=${path ?? "nil"} playbackState=${playbackState ?? "nil"} '
      //   'suppressTransientPause=$suppressTransientPause',
      // );
      _selectedPath = path;
      _isPlaying = isPlaying;
      if (suppressTransientPause) {
        _isPlaying = true;
        _position = position > _position ? position : _position;
        _playerState = PlayerState.playing;
      } else if (!isPlaying) {
        _position = position;
        if (_selectedPath != null && playbackState == 'ENDED') {
          _playerState = PlayerState.completed;
        } else if (_selectedPath != null) {
          _playerState = PlayerState.paused;
        } else {
          _playerState = PlayerState.idle;
        }
      } else {
        _playerState = PlayerState.playing;
      }
      notifyListeners();
      return;
    }

    _selectedPath = path;
    if (suppressTransientPause) {
      // debugPrint(
      //   '[PlayerController] applySnapshot suppressTransientPause '
      //   'path=${path ?? "nil"} playbackState=${playbackState ?? "nil"}',
      // );
      _position = position > _position ? position : _position;
      _isPlaying = true;
      _playerState = PlayerState.playing;
      notifyListeners();
      return;
    }

    final prevIsPlaying = _isPlaying;
    final prevPlayerState = _playerState;

    _position = position;
    _isPlaying = isPlaying;

    if (_isPlaying) {
      _playerState = PlayerState.playing;
    } else if (_selectedPath != null && playbackState == 'ENDED') {
      _playerState = PlayerState.completed;
    } else if (_selectedPath != null) {
      _playerState = PlayerState.paused;
    }

    if (prevIsPlaying != _isPlaying || prevPlayerState != _playerState) {
      debugPrint(
        '[PlayerController] applySnapshot state changed: '
        'isPlaying $prevIsPlaying->$_isPlaying, '
        'state $prevPlayerState->$_playerState, '
        'nativeState=${playbackState ?? "null"}, posMs=${position.inMilliseconds}',
      );
    }

    notifyListeners();
  }

  @internal
  void setError(String? message) {
    _error = message;
    if (message != null) {
      _playerState = PlayerState.error;
      debugPrint('[PlayerController] Error: $message');
    }
    notifyListeners();
  }

  @internal
  void updatePosition(Duration position) {
    if (DateTime.now().difference(_lastCommandTime) <
        const Duration(milliseconds: 500)) {
      return;
    }

    _position = position;
    // Completion is now derived from native playback state, not the local
    // render timer, to avoid premature end-of-track transitions.
    notifyListeners();
  }

  @internal
  void updateDuration(Duration duration) {
    _duration = duration;
    _durationReady = duration > Duration.zero;
    notifyListeners();
  }

  @override
  void notifyListeners() {
    super.notifyListeners();
    _parent.notifyListeners();
  }
}

/// Defines the strategy for transitioning between two audio tracks.
abstract class PlaybackTransition {
  const PlaybackTransition();
  Future<void> execute({
    required PlayerController player,
    required String uri,
    required bool autoPlay,
    Duration? position,
  });
}

class SequentialFadeTransition extends PlaybackTransition {
  const SequentialFadeTransition({
    required this.duration,
    required this.targetVolume,
  });
  final Duration duration;
  final double targetVolume;

  @override
  Future<void> execute({
    required PlayerController player,
    required String uri,
    required bool autoPlay,
    Duration? position,
  }) async {
    debugPrint(
      '[SequentialFadeTransition] start uri=$uri autoPlay=$autoPlay '
      'positionMs=${position?.inMilliseconds} durationMs=${duration.inMilliseconds} '
      'initialIsPlaying=${player.isPlaying} currentVolume=${player.volume}',
    );

    final resolvedUri = await player._parent.resolvePlayableUri(uri);

    await player._parent.engine.transition(
      resolvedUri,
      duration,
      position: position,
      autoPlay: autoPlay,
      targetVolume: targetVolume,
    );

    final loadedDuration = await player._parent.engine.getDuration();
    player._selectedPath = uri;
    player._position = position ?? Duration.zero;
    player._duration = loadedDuration;
    player._durationReady = loadedDuration > Duration.zero;
    player._lastCommandTime = DateTime.now();
    if (autoPlay) {
      player._lastPlayCommandTime = player._lastCommandTime;
    }
    player._isPlaying = autoPlay;
    player._playerState = autoPlay ? PlayerState.playing : PlayerState.ready;
    player._onTrackChanged(uri);
    player.notifyListeners();
  }
}

class ImmediateTransition extends PlaybackTransition {
  const ImmediateTransition();
  @override
  Future<void> execute({
    required PlayerController player,
    required String uri,
    required bool autoPlay,
    Duration? position,
  }) async {
    await player.load(uri, autoPlay: autoPlay);
    if (player.currentState == PlayerState.error) {
      throw Exception(player.error ?? 'ImmediateTransition load failed');
    }
    if (position != null) await player.seek(position);
    if (autoPlay) await player.play(withFade: false, bypassGuard: true);
  }
}

class NativeCrossfadeTransition extends PlaybackTransition {
  const NativeCrossfadeTransition({required this.duration});
  final Duration duration;

  @override
  Future<void> execute({
    required PlayerController player,
    required String uri,
    required bool autoPlay,
    Duration? position,
  }) async {
    // Native crossfade handles current deck management internally in Rust.
    // It starts the new track immediately while the old one keeps playing (fading out).
    debugPrint(
      '[NativeCrossfadeTransition] start uri=$uri autoPlay=$autoPlay '
      'positionMs=${position?.inMilliseconds} durationMs=${duration.inMilliseconds}',
    );
    player._duration = Duration.zero;
    player._durationReady = false;

    final resolvedUri = await player._parent.resolvePlayableUri(uri);
    await player._parent.engine.crossfade(resolvedUri, duration, position: position);

    final loadedDuration = await player._parent.engine.getDuration();

    // We update local state immediately
    player._selectedPath = uri;
    player._position = position ?? Duration.zero;
    player._duration = loadedDuration;
    player._durationReady = loadedDuration > Duration.zero;
    player._lastCommandTime = DateTime.now();
    if (autoPlay) {
      player._lastPlayCommandTime = player._lastCommandTime;
      player._isPlaying = true;
      player._playerState = PlayerState.playing;
    }
    player._onTrackChanged(uri);
    player.notifyListeners();
    debugPrint(
      '[NativeCrossfadeTransition] done uri=$uri selected=${player.currentPath} '
      'isPlaying=${player.isPlaying} state=${player.currentState} '
      'durationMs=${player.duration.inMilliseconds}',
    );
  }
}
