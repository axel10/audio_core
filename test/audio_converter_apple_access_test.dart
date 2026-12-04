import 'package:audio_core/audio_core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:scoped_file_access/scoped_file_access.dart';
import 'package:scoped_file_access/testing.dart';

class _OrderRecordingHostApi extends AppleFileAccessHostApi {
  final List<String> events = <String>[];
  final Set<String> activeScopes = <String>{};

  @override
  Future<AppleDirectoryPickResult> pickAndAuthorizeDirectory() async =>
      AppleDirectoryPickResult();

  @override
  Future<List<String>?> pickAndAuthorizeFiles({
    List<String>? extensions,
    required bool allowMultiple,
  }) async => null;

  @override
  Future<bool> registerPersistentAccess(String path) async => true;

  @override
  Future<void> forgetPersistentAccess(String path) async {}

  @override
  Future<bool> hasPersistentAccess(String path) async => true;

  @override
  Future<List<String>> listPersistentAccessPaths() async => const <String>[];

  @override
  Future<String?> resolveBookmarkPath(String path) async => null;

  @override
  Future<bool> beginScopedAccess(String path, AppleAccessHolder holderEnum) async {
    final holder = ScopedAccessHolder.fromWire(holderEnum).id;
    events.add('begin:$holder:$path');
    activeScopes.add('$holder:$path');
    return true;
  }

  @override
  Future<void> endScopedAccess(String path, AppleAccessHolder holderEnum) async {
    final holder = ScopedAccessHolder.fromWire(holderEnum).id;
    events.add('end:$holder:$path');
    activeScopes.remove('$holder:$path');
  }

  @override
  Future<List<String>> syncHolderPaths(
    AppleAccessHolder holderEnum,
    List<String> paths,
    int generation,
  ) async {
    final holder = ScopedAccessHolder.fromWire(holderEnum).id;
    final desired = paths.toSet();
    final prefix = '$holder:';
    final current = activeScopes
        .where((e) => e.startsWith(prefix))
        .map((e) => e.substring(prefix.length))
        .toSet();
    for (final p in desired.difference(current)) {
      events.add('begin:$holder:$p');
      activeScopes.add('$holder:$p');
    }
    for (final stale in current.difference(desired)) {
      events.add('end:$holder:$stale');
      activeScopes.remove('$holder:$stale');
    }
    return const <String>[];
  }

  @override
  Future<List<String>> refreshActiveScopes() async => const <String>[];

  @override
  Future<bool> forceRefreshScope(String path) async => true;

  @override
  Future<String?> getDirectoryDisplayName(String path) async => null;

  @override
  Future<List<String>> drainPendingOpenedFiles() async => const <String>[];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _OrderRecordingHostApi hostApi;

  setUp(() {
    hostApi = _OrderRecordingHostApi();
    ScopedFileAccess.setBackendForTest(
      AppleScopedFileAccessBackend(hostApi: hostApi),
    );
  });

  tearDown(() {
    ScopedFileAccess.setBackendForTest(null);
  });

  test('convertFilesToOutputDirectory 在释放输入与输出租约前完成元数据复制', () async {
    const inputPath = '/ext/in/track.flac';
    const outputDir = '/ext/out';
    // 输出目录租约由 withWritableFile → _withTransient 统一用 writer holder 持有，
    // 不再由业务层用 converter holder 手工申请。
    const outputHolder = ScopedAccessHolder.writer;
    bool outputHeldDuringConvert = false;
    bool inputHeldDuringConvert = false;
    bool outputHeldDuringMetadataCopy = false;
    bool inputHeldDuringMetadataCopy = false;

    final converter = AudioConverter(
      isAppleOverride: true,
      convertFileOverride: (request) async {
        outputHeldDuringConvert = hostApi.activeScopes.contains(
          '$outputHolder:$outputDir',
        );
        inputHeldDuringConvert = hostApi.activeScopes.contains(
          '${ScopedAccessHolder.reader}:$inputPath',
        );
        hostApi.events.add('convert:${request.inputPath}->${request.outputPath}');
        return ConvertResult(
          success: true,
          outputPath: request.outputPath,
          outputFormat: request.outputFormat,
        );
      },
      copyMetadataOverride: (sourcePath, targetPath) async {
        outputHeldDuringMetadataCopy = hostApi.activeScopes.contains(
          '$outputHolder:$outputDir',
        );
        inputHeldDuringMetadataCopy = hostApi.activeScopes.contains(
          '${ScopedAccessHolder.reader}:$inputPath',
        );
        hostApi.events.add('copyMetadata:$sourcePath->$targetPath');
      },
    );

    final results = await converter.convertFilesToOutputDirectory(
      inputPaths: const <String>[inputPath],
      outputDirectory: outputDir,
      outputFormat: AudioFormat.m4a,
      copyMetadata: true,
    );

    expect(results, hasLength(1));
    expect(results.first.success, isTrue);
    expect(outputHeldDuringConvert, isTrue);
    expect(inputHeldDuringConvert, isTrue);
    expect(
      outputHeldDuringMetadataCopy,
      isTrue,
      reason: '复制元数据时输出目录安全作用域必须仍处于激活状态',
    );
    expect(
      inputHeldDuringMetadataCopy,
      isTrue,
      reason: '复制元数据时输入文件读租约必须仍处于激活状态',
    );
    expect(
      hostApi.activeScopes,
      isEmpty,
      reason: '转码与元数据复制完成后所有安全作用域必须全部释放',
    );

    final copyIdx = hostApi.events.indexWhere((e) => e.startsWith('copyMetadata:'));
    final endConverterIdx = hostApi.events.indexOf('end:$outputHolder:$outputDir');
    final endReaderIdx = hostApi.events.indexOf(
      'end:${ScopedAccessHolder.reader}:$inputPath',
    );
    expect(copyIdx, greaterThan(-1));
    expect(copyIdx, lessThan(endReaderIdx));
    expect(copyIdx, lessThan(endConverterIdx));
  });

  test('convertToOutputDirectory 先持有输出目录租约再执行转码并在结束后释放', () async {
    const inputPath = '/ext/in/solo.wav';
    const outputDir = '/ext/out';
    // 同前：holder 已统一为 writer。
    const outputHolder = ScopedAccessHolder.writer;
    bool outputHeldDuringConvert = false;
    bool inputHeldDuringConvert = false;

    final converter = AudioConverter(
      isAppleOverride: true,
      convertFileOverride: (request) async {
        outputHeldDuringConvert = hostApi.activeScopes.contains(
          '$outputHolder:$outputDir',
        );
        inputHeldDuringConvert = hostApi.activeScopes.contains(
          '${ScopedAccessHolder.reader}:$inputPath',
        );
        return ConvertResult(
          success: true,
          outputPath: request.outputPath,
          outputFormat: request.outputFormat,
        );
      },
    );

    final result = await converter.convertToOutputDirectory(
      inputPath: inputPath,
      outputDirectory: outputDir,
      outputFormat: AudioFormat.flac,
    );

    expect(result.success, isTrue);
    expect(outputHeldDuringConvert, isTrue);
    expect(inputHeldDuringConvert, isTrue);
    expect(hostApi.activeScopes, isEmpty);
  });
}
