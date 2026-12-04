import 'package:audio_core/src/audio_engine/rust_audio_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:scoped_file_access/scoped_file_access.dart';
import 'package:scoped_file_access/testing.dart';

class _PlaybackRecordingHostApi extends AppleFileAccessHostApi {
  final List<String> calls = <String>[];
  final Map<String, Set<String>> activeByHolder = <String, Set<String>>{};
  final Map<String, int> lastGenByHolder = <String, int>{};
  final List<String> forceRefreshCalls = <String>[];
  final Set<String> failedSyncPaths = <String>{};
  Duration? syncDelay;

  @override
  Future<AppleDirectoryPickResult> pickAndAuthorizeDirectory() async =>
      AppleDirectoryPickResult();

  @override
  Future<List<String>?> pickAndAuthorizeFiles({
    List<String>? extensions,
    required bool allowMultiple,
  }) async => null;

  @override
  Future<bool> registerPersistentAccess(String path) async {
    calls.add('register:$path');
    return true;
  }

  @override
  Future<void> forgetPersistentAccess(String path) async {
    calls.add('forget:$path');
  }

  @override
  Future<bool> hasPersistentAccess(String path) async => true;

  @override
  Future<List<String>> listPersistentAccessPaths() async => const <String>[];

  @override
  Future<String?> resolveBookmarkPath(String path) async => null;

  @override
  Future<bool> beginScopedAccess(String path, AppleAccessHolder holderEnum) async {
    final holder = ScopedAccessHolder.fromWire(holderEnum).id;
    calls.add('begin:$holder:$path');
    activeByHolder.putIfAbsent(holder, () => <String>{}).add(path);
    return true;
  }

  @override
  Future<void> endScopedAccess(String path, AppleAccessHolder holderEnum) async {
    final holder = ScopedAccessHolder.fromWire(holderEnum).id;
    calls.add('end:$holder:$path');
    activeByHolder[holder]?.remove(path);
  }

  @override
  Future<List<String>> syncHolderPaths(
    AppleAccessHolder holderEnum,
    List<String> paths,
    int generation,
  ) async {
    final holder = ScopedAccessHolder.fromWire(holderEnum).id;
    calls.add('sync:$holder:$generation:${paths.join(",")}');
    if (syncDelay != null) {
      await Future<void>.delayed(syncDelay!);
    }
    final lastGen = lastGenByHolder[holder];
    if (lastGen != null && generation < lastGen) {
      return const <String>[];
    }
    lastGenByHolder[holder] = generation;
    final current = activeByHolder.putIfAbsent(holder, () => <String>{});
    final desired = paths.toSet();
    for (final p in desired) {
      if (!current.contains(p)) {
        calls.add('begin:$holder:$p');
        current.add(p);
      }
    }
    for (final stale in current.where((p) => !desired.contains(p)).toList()) {
      calls.add('end:$holder:$stale');
      current.remove(stale);
    }
    return paths.where(failedSyncPaths.contains).toList(growable: false);
  }

  @override
  Future<List<String>> refreshActiveScopes() async => const <String>[];

  @override
  Future<bool> forceRefreshScope(String path) async {
    forceRefreshCalls.add(path);
    return true;
  }

  @override
  Future<String?> getDirectoryDisplayName(String path) async => null;

  @override
  Future<List<String>> drainPendingOpenedFiles() async => const <String>[];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _PlaybackRecordingHostApi hostApi;

  setUp(() {
    hostApi = _PlaybackRecordingHostApi();
    ScopedFileAccess.setBackendForTest(
      AppleScopedFileAccessBackend(hostApi: hostApi),
    );
  });

  tearDown(() {
    ScopedFileAccess.setBackendForTest(null);
  });

  test('load 独占持有当前本地曲目，切到远程流时释放本地 playback 租约', () async {
    final engine = RustAudioEngine(
      loadAudioOverride: (_) async {},
      crossfadeAudioOverride: (_, _) async {},
      disposeAudioOverride: () async {},
    );

    await engine.load('/ext/album/1.flac');
    expect(
      ScopedFileAccess.heldPaths(holder: ScopedAccessHolder.playback),
      equals(<String>{'/ext/album/1.flac'}),
    );

    await engine.load('/ext/album/2.flac');
    expect(
      ScopedFileAccess.heldPaths(holder: ScopedAccessHolder.playback),
      equals(<String>{'/ext/album/2.flac'}),
    );
    expect(
      hostApi.calls,
      contains('end:${ScopedAccessHolder.playback}:/ext/album/1.flac'),
    );

    await engine.load('http://127.0.0.1:8080/proxy/track.mp3');
    expect(
      ScopedFileAccess.heldPaths(holder: ScopedAccessHolder.playback),
      isEmpty,
    );

    await engine.dispose();
  });

  test('crossfade 期间双曲目同时持有 playback 租约，淡入完成后自动释放旧曲目', () async {
    final engine = RustAudioEngine(
      loadAudioOverride: (_) async {},
      crossfadeAudioOverride: (_, _) async {},
      disposeAudioOverride: () async {},
    );

    await engine.load('/ext/album/1.flac');
    await engine.crossfade(
      '/ext/album/2.flac',
      const Duration(milliseconds: 120),
    );

    // 淡入刚启动：新旧曲目必须同时保有 playback 租约
    expect(
      ScopedFileAccess.heldPaths(holder: ScopedAccessHolder.playback),
      equals(<String>{'/ext/album/1.flac', '/ext/album/2.flac'}),
    );

    // 等待 duration(120ms) + 150ms 缓冲后，旧曲目租约应自动回收
    await Future<void>.delayed(const Duration(milliseconds: 350));
    expect(
      ScopedFileAccess.heldPaths(holder: ScopedAccessHolder.playback),
      equals(<String>{'/ext/album/2.flac'}),
    );

    await engine.stop();
    expect(
      ScopedFileAccess.heldPaths(holder: ScopedAccessHolder.playback),
      isEmpty,
    );
    await engine.dispose();
  });

  test('extractFingerprint 对本地路径成对申请并释放 reader 租约，跳过远程流', () async {
    final engine = RustAudioEngine(
      loadAudioOverride: (_) async {},
      crossfadeAudioOverride: (_, _) async {},
      disposeAudioOverride: () async {},
      fingerprintOverride: (path) async {
        expect(
          hostApi.calls,
          contains('begin:${ScopedAccessHolder.reader}:/ext/album/fp.flac'),
        );
        return 'fp-123';
      },
    );

    final fp = await engine.extractFingerprint('/ext/album/fp.flac');
    expect(fp, 'fp-123');
    expect(
      hostApi.calls,
      containsAllInOrder(<String>[
        'begin:${ScopedAccessHolder.reader}:/ext/album/fp.flac',
        'end:${ScopedAccessHolder.reader}:/ext/album/fp.flac',
      ]),
    );

    hostApi.calls.clear();
    final remoteEngine = RustAudioEngine(
      loadAudioOverride: (_) async {},
      crossfadeAudioOverride: (_, _) async {},
      disposeAudioOverride: () async {},
      fingerprintOverride: (_) async => 'fp-remote',
    );
    expect(
      await remoteEngine.extractFingerprint('https://example.com/a.flac'),
      'fp-remote',
    );
    expect(hostApi.calls, isEmpty);

    await engine.dispose();
    await remoteEngine.dispose();
  });

  test('prepareForFileWrite / finishFileWrite 统一经由 ScopedFileAccess 管理 writer 租约', () async {
    final engine = RustAudioEngine(
      loadAudioOverride: (_) async {},
      crossfadeAudioOverride: (_, _) async {},
      disposeAudioOverride: () async {},
      prepareForFileWriteOverride: () async {},
      finishFileWriteOverride: () async {},
      loadedAudioPathOverride: () => '/ext/album/writing.flac',
    );

    await engine.prepareForFileWrite();
    expect(
      ScopedFileAccess.heldPaths(holder: ScopedAccessHolder.writer),
      equals(<String>{'/ext/album/writing.flac'}),
    );
    expect(
      hostApi.calls,
      contains('begin:${ScopedAccessHolder.writer}:/ext/album/writing.flac'),
    );

    // 嵌套调用去重且仅在最外层 finish 时真正释放
    await engine.prepareForFileWrite();
    await engine.finishFileWrite();
    expect(
      ScopedFileAccess.heldPaths(holder: ScopedAccessHolder.writer),
      equals(<String>{'/ext/album/writing.flac'}),
    );

    await engine.finishFileWrite();
    expect(
      ScopedFileAccess.heldPaths(holder: ScopedAccessHolder.writer),
      isEmpty,
    );
    expect(
      hostApi.calls,
      contains('end:${ScopedAccessHolder.writer}:/ext/album/writing.flac'),
    );

    // 未配对 finish 时，dispose 也应兜底清理 writer 租约
    await engine.prepareForFileWrite();
    expect(
      ScopedFileAccess.heldPaths(holder: ScopedAccessHolder.writer),
      isNotEmpty,
    );
    await engine.dispose();
    expect(
      ScopedFileAccess.heldPaths(holder: ScopedAccessHolder.writer),
      isEmpty,
    );
  });

  test('crossfade 期间快速切歌时旧清理定时器不得误释放新曲目 playback 租约', () async {
    hostApi.syncDelay = const Duration(milliseconds: 10);
    final engine = RustAudioEngine(
      loadAudioOverride: (_) async {},
      crossfadeAudioOverride: (_, _) async {},
      disposeAudioOverride: () async {},
    );

    await engine.load('/ext/album/A.flac');
    await engine.crossfade('/ext/album/B.flac', const Duration(milliseconds: 40));
    // 淡出尚未结束即快速切换到 C
    await engine.load('/ext/album/C.flac');

    await Future<void>.delayed(const Duration(milliseconds: 260));

    expect(
      ScopedFileAccess.heldPaths(holder: ScopedAccessHolder.playback),
      equals(<String>{'/ext/album/C.flac'}),
    );
    expect(
      hostApi.activeByHolder[ScopedAccessHolder.playback.id],
      equals(<String>{'/ext/album/C.flac'}),
    );

    await engine.dispose();
  });

  test('load 首次失败时触发 forceRefreshScope 并自动重试成功', () async {
    var attempts = 0;
    final engine = RustAudioEngine(
      loadAudioOverride: (_) async {
        attempts++;
        if (attempts == 1) {
          throw StateError('Permission denied');
        }
      },
      crossfadeAudioOverride: (_, _) async {},
      disposeAudioOverride: () async {},
    );

    await engine.load('/ext/album/revoked.flac');
    expect(attempts, 2);
    expect(hostApi.forceRefreshCalls, ['/ext/album/revoked.flac']);
    expect(
      ScopedFileAccess.heldPaths(holder: ScopedAccessHolder.playback),
      equals(<String>{'/ext/album/revoked.flac'}),
    );

    await engine.dispose();
  });

  test('transition 的 sync 失败路径先刷新作用域再重持（默认 sequential 切歌）', () async {
    const track = '/ext/album/transition_sync.flac';
    hostApi.failedSyncPaths.add(track);
    var syncsBeforeLoad = 0;
    final engine = RustAudioEngine(
      loadAudioOverride: (_) async {
        syncsBeforeLoad = hostApi.calls
            .where((call) => call.startsWith('sync:${ScopedAccessHolder.playback.id}:'))
            .length;
      },
      crossfadeAudioOverride: (_, _) async {},
      setAudioVolumeOverride: (_) async {},
      disposeAudioOverride: () async {},
    );

    await engine.transition(track, Duration.zero, autoPlay: false);

    expect(hostApi.forceRefreshCalls, [track]);
    expect(
      syncsBeforeLoad,
      2,
      reason: '必须先刷新并重持，再加载音频；不能带着 failed 状态继续',
    );
    await engine.dispose();
  });

  test('transition 首次加载失败时刷新作用域并重试（自动续播自愈）', () async {
    const track = '/ext/album/transition_load.flac';
    var attempts = 0;
    final engine = RustAudioEngine(
      loadAudioOverride: (_) async {
        attempts++;
        if (attempts == 1) throw StateError('Permission denied');
      },
      crossfadeAudioOverride: (_, _) async {},
      setAudioVolumeOverride: (_) async {},
      disposeAudioOverride: () async {},
    );

    await engine.transition(track, Duration.zero, autoPlay: false);

    expect(attempts, 2);
    expect(hostApi.forceRefreshCalls, [track]);
    expect(
      ScopedFileAccess.heldPaths(holder: ScopedAccessHolder.playback),
      equals(<String>{track}),
    );
    await engine.dispose();
  });
}
