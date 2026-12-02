import 'package:audio_core/audio_core.dart';
import 'package:flutter_test/flutter_test.dart';

class _OrderRecordingGateway implements AppleFileAccessGateway {
  final List<String> events = <String>[];
  final Set<String> activeScopes = <String>{};

  @override
  Future<bool> beginScopedAccess({
    required String path,
    required String holder,
  }) async {
    events.add('begin:$holder:$path');
    activeScopes.add('$holder:$path');
    return true;
  }

  @override
  Future<void> endScopedAccess({
    required String path,
    required String holder,
  }) async {
    events.add('end:$holder:$path');
    activeScopes.remove('$holder:$path');
  }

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
  Future<String?> pickAndAuthorizeDirectory() async => null;

  @override
  Future<List<String>?> pickAndAuthorizeFiles({
    List<String>? extensions,
    bool allowMultiple = false,
  }) async => null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _OrderRecordingGateway gateway;

  setUp(() {
    gateway = _OrderRecordingGateway();
    AppleFileAccess.setGatewayForTest(
      gateway,
      isSupportedOverride: true,
      isIOSOverride: true,
    );
  });

  tearDown(() {
    AppleFileAccess.setGatewayForTest(null);
  });

  test('convertFilesToOutputDirectory 在释放输入与输出租约前完成元数据复制', () async {
    const inputPath = '/ext/in/track.flac';
    const outputDir = '/ext/out';
    bool outputHeldDuringConvert = false;
    bool inputHeldDuringConvert = false;
    bool outputHeldDuringMetadataCopy = false;
    bool inputHeldDuringMetadataCopy = false;

    final converter = AudioConverter(
      isAppleOverride: true,
      convertFileOverride: (request) async {
        outputHeldDuringConvert = gateway.activeScopes.contains(
          '${AppleFileAccessHolder.converter}:$outputDir',
        );
        inputHeldDuringConvert = gateway.activeScopes.contains(
          '${AppleFileAccessHolder.reader}:$inputPath',
        );
        gateway.events.add('convert:${request.inputPath}->${request.outputPath}');
        return ConvertResult(
          success: true,
          outputPath: request.outputPath,
          outputFormat: request.outputFormat,
        );
      },
      copyMetadataOverride: (sourcePath, targetPath) async {
        outputHeldDuringMetadataCopy = gateway.activeScopes.contains(
          '${AppleFileAccessHolder.converter}:$outputDir',
        );
        inputHeldDuringMetadataCopy = gateway.activeScopes.contains(
          '${AppleFileAccessHolder.reader}:$inputPath',
        );
        gateway.events.add('copyMetadata:$sourcePath->$targetPath');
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
      gateway.activeScopes,
      isEmpty,
      reason: '转码与元数据复制完成后所有安全作用域必须全部释放',
    );

    final copyIdx = gateway.events.indexWhere((e) => e.startsWith('copyMetadata:'));
    final endConverterIdx = gateway.events.indexOf(
      'end:${AppleFileAccessHolder.converter}:$outputDir',
    );
    final endReaderIdx = gateway.events.indexOf(
      'end:${AppleFileAccessHolder.reader}:$inputPath',
    );
    expect(copyIdx, greaterThan(-1));
    expect(copyIdx, lessThan(endReaderIdx));
    expect(copyIdx, lessThan(endConverterIdx));
  });

  test('convertToOutputDirectory 先持有输出目录租约再执行转码并在结束后释放', () async {
    const inputPath = '/ext/in/solo.wav';
    const outputDir = '/ext/out';
    bool outputHeldDuringConvert = false;
    bool inputHeldDuringConvert = false;

    final converter = AudioConverter(
      isAppleOverride: true,
      convertFileOverride: (request) async {
        outputHeldDuringConvert = gateway.activeScopes.contains(
          '${AppleFileAccessHolder.converter}:$outputDir',
        );
        inputHeldDuringConvert = gateway.activeScopes.contains(
          '${AppleFileAccessHolder.reader}:$inputPath',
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
    expect(gateway.activeScopes, isEmpty);
  });
}
