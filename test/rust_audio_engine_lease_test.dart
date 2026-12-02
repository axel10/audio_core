import 'package:audio_core/audio_core.dart';
import 'package:audio_core/src/audio_engine/rust_audio_engine.dart';
import 'package:flutter_test/flutter_test.dart';

class _PlaybackRecordingGateway implements AppleFileAccessGateway {
  final List<String> calls = <String>[];

  @override
  Future<bool> beginScopedAccess({
    required String path,
    required String holder,
  }) async {
    calls.add('begin:$holder:$path');
    return true;
  }

  @override
  Future<void> endScopedAccess({
    required String path,
    required String holder,
  }) async {
    calls.add('end:$holder:$path');
  }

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
  Future<String?> pickAndAuthorizeDirectory() async => null;

  @override
  Future<List<String>?> pickAndAuthorizeFiles({
    List<String>? extensions,
    bool allowMultiple = false,
  }) async => null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _PlaybackRecordingGateway gateway;

  setUp(() {
    gateway = _PlaybackRecordingGateway();
    AppleFileAccess.setGatewayForTest(
      gateway,
      isSupportedOverride: true,
      isIOSOverride: true,
    );
  });

  tearDown(() {
    AppleFileAccess.setGatewayForTest(null);
  });

  test('load 独占持有当前本地曲目，切到远程流时释放本地 playback 租约', () async {
    final engine = RustAudioEngine(
      isAppleOverride: true,
      loadAudioOverride: (_) async {},
      crossfadeAudioOverride: (_, _) async {},
      disposeAudioOverride: () async {},
    );

    await engine.load('/ext/album/1.flac');
    expect(
      AppleFileAccess.heldPaths(holder: AppleFileAccessHolder.playback),
      equals(<String>{'/ext/album/1.flac'}),
    );

    await engine.load('/ext/album/2.flac');
    expect(
      AppleFileAccess.heldPaths(holder: AppleFileAccessHolder.playback),
      equals(<String>{'/ext/album/2.flac'}),
    );
    expect(
      gateway.calls,
      contains('end:${AppleFileAccessHolder.playback}:/ext/album/1.flac'),
    );

    await engine.load('http://127.0.0.1:8080/proxy/track.mp3');
    expect(
      AppleFileAccess.heldPaths(holder: AppleFileAccessHolder.playback),
      isEmpty,
    );

    await engine.dispose();
  });

  test('crossfade 期间双曲目同时持有 playback 租约，淡入完成后自动释放旧曲目', () async {
    final engine = RustAudioEngine(
      isAppleOverride: true,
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
      AppleFileAccess.heldPaths(holder: AppleFileAccessHolder.playback),
      equals(<String>{'/ext/album/1.flac', '/ext/album/2.flac'}),
    );

    // 等待 duration(120ms) + 150ms 缓冲后，旧曲目租约应自动回收
    await Future<void>.delayed(const Duration(milliseconds: 350));
    expect(
      AppleFileAccess.heldPaths(holder: AppleFileAccessHolder.playback),
      equals(<String>{'/ext/album/2.flac'}),
    );

    await engine.stop();
    expect(
      AppleFileAccess.heldPaths(holder: AppleFileAccessHolder.playback),
      isEmpty,
    );
    await engine.dispose();
  });

  test('extractFingerprint 对本地路径成对申请并释放 reader 租约，跳过远程流', () async {
    final engine = RustAudioEngine(
      isAppleOverride: true,
      loadAudioOverride: (_) async {},
      crossfadeAudioOverride: (_, _) async {},
      disposeAudioOverride: () async {},
      fingerprintOverride: (path) async {
        expect(
          gateway.calls,
          contains('begin:${AppleFileAccessHolder.reader}:/ext/album/fp.flac'),
        );
        return 'fp-123';
      },
    );

    final fp = await engine.extractFingerprint('/ext/album/fp.flac');
    expect(fp, 'fp-123');
    expect(
      gateway.calls,
      containsAllInOrder(<String>[
        'begin:${AppleFileAccessHolder.reader}:/ext/album/fp.flac',
        'end:${AppleFileAccessHolder.reader}:/ext/album/fp.flac',
      ]),
    );

    gateway.calls.clear();
    final remoteEngine = RustAudioEngine(
      isAppleOverride: true,
      loadAudioOverride: (_) async {},
      crossfadeAudioOverride: (_, _) async {},
      disposeAudioOverride: () async {},
      fingerprintOverride: (_) async => 'fp-remote',
    );
    expect(
      await remoteEngine.extractFingerprint('https://example.com/a.flac'),
      'fp-remote',
    );
    expect(gateway.calls, isEmpty);

    await engine.dispose();
    await remoteEngine.dispose();
  });

  test('prepareForFileWrite / finishFileWrite 统一经由 AppleFileAccess 管理 writer 租约', () async {
    final engine = RustAudioEngine(
      isAppleOverride: true,
      loadAudioOverride: (_) async {},
      crossfadeAudioOverride: (_, _) async {},
      disposeAudioOverride: () async {},
      prepareForFileWriteOverride: () async {},
      finishFileWriteOverride: () async {},
      loadedAudioPathOverride: () => '/ext/album/writing.flac',
    );

    await engine.prepareForFileWrite();
    expect(
      AppleFileAccess.heldPaths(holder: AppleFileAccessHolder.writer),
      equals(<String>{'/ext/album/writing.flac'}),
    );
    expect(
      gateway.calls,
      contains('begin:${AppleFileAccessHolder.writer}:/ext/album/writing.flac'),
    );

    // 嵌套调用去重且仅在最外层 finish 时真正释放
    await engine.prepareForFileWrite();
    await engine.finishFileWrite();
    expect(
      AppleFileAccess.heldPaths(holder: AppleFileAccessHolder.writer),
      equals(<String>{'/ext/album/writing.flac'}),
    );

    await engine.finishFileWrite();
    expect(
      AppleFileAccess.heldPaths(holder: AppleFileAccessHolder.writer),
      isEmpty,
    );
    expect(
      gateway.calls,
      contains('end:${AppleFileAccessHolder.writer}:/ext/album/writing.flac'),
    );

    // 未配对 finish 时，dispose 也应兜底清理 writer 租约
    await engine.prepareForFileWrite();
    expect(
      AppleFileAccess.heldPaths(holder: AppleFileAccessHolder.writer),
      isNotEmpty,
    );
    await engine.dispose();
    expect(
      AppleFileAccess.heldPaths(holder: AppleFileAccessHolder.writer),
      isEmpty,
    );
  });
}
