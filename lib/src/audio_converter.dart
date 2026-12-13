import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:scoped_file_access/scoped_file_access.dart';
import 'visualizer_player_controller.dart';
import 'rust/api/simple.dart' as rust_api;

enum AudioFormat { aac, alac, aiff, caf, flac, m4a, m4b, mp3, ogg, opus, wav }

extension AudioFormatX on AudioFormat {
  String get value => switch (this) {
    AudioFormat.aac => 'aac',
    AudioFormat.alac => 'alac',
    AudioFormat.aiff => 'aiff',
    AudioFormat.caf => 'caf',
    AudioFormat.flac => 'flac',
    AudioFormat.m4a => 'm4a',
    AudioFormat.m4b => 'm4b',
    AudioFormat.mp3 => 'mp3',
    AudioFormat.ogg => 'ogg',
    AudioFormat.opus => 'opus',
    AudioFormat.wav => 'wav',
  };
}

AudioFormat audioFormatFromValue(String value) {
  return AudioFormat.values.firstWhere(
    (format) => format.value == value,
    orElse: () =>
        throw ArgumentError.value(value, 'value', 'Unsupported audio format'),
  );
}

enum AacEncoder { ffmpeg, fdkaac }

extension AacEncoderX on AacEncoder {
  String get value => switch (this) {
    AacEncoder.ffmpeg => 'ffmpeg',
    AacEncoder.fdkaac => 'fdkaac',
  };

  String get label => switch (this) {
    AacEncoder.ffmpeg => 'FFmpeg AAC',
    AacEncoder.fdkaac => 'FDK-AAC',
  };
}

AacEncoder aacEncoderFromValue(String value) {
  return AacEncoder.values.firstWhere(
    (encoder) => encoder.value == value,
    orElse: () =>
        throw ArgumentError.value(value, 'value', 'Unsupported AAC encoder'),
  );
}

enum BitRateMode { cbr, vbr }

extension BitRateModeX on BitRateMode {
  String get value => switch (this) {
    BitRateMode.cbr => 'cbr',
    BitRateMode.vbr => 'vbr',
  };
}

BitRateMode bitRateModeFromValue(String value) {
  return BitRateMode.values.firstWhere(
    (mode) => mode.value == value,
    orElse: () =>
        throw ArgumentError.value(value, 'value', 'Unsupported bit rate mode'),
  );
}

class ConvertRequest {
  const ConvertRequest({
    required this.inputPath,
    required this.outputPath,
    required this.outputFormat,
    this.sampleRate,
    this.channels,
    this.bitRate,
    this.bitRateMode,
    this.aacEncoder,
    this.allowFallbackToFfmpeg = true,
    this.extraOptions,
    this.customArgs,
    this.useSystemEncoder = false,
    this.startMs,
    this.endMs,
  });

  final String inputPath;
  final String outputPath;
  final AudioFormat outputFormat;
  final int? sampleRate;
  final int? channels;
  final int? bitRate;
  final BitRateMode? bitRateMode;
  final AacEncoder? aacEncoder;
  final bool allowFallbackToFfmpeg;
  final Map<String, String>? extraOptions;
  final List<String>? customArgs;
  final bool useSystemEncoder;
  final int? startMs;
  final int? endMs;

  /// 只用于覆盖 [outputPath]：`withWritableFile` 会把目标路径换成临时 staging
  /// 路径交给转换器，转换完成后再改回逻辑目标路径。
  ConvertRequest copyWith({String? outputPath}) {
    return ConvertRequest(
      inputPath: inputPath,
      outputPath: outputPath ?? this.outputPath,
      outputFormat: outputFormat,
      sampleRate: sampleRate,
      channels: channels,
      bitRate: bitRate,
      bitRateMode: bitRateMode,
      aacEncoder: aacEncoder,
      allowFallbackToFfmpeg: allowFallbackToFfmpeg,
      extraOptions: extraOptions,
      customArgs: customArgs,
      useSystemEncoder: useSystemEncoder,
      startMs: startMs,
      endMs: endMs,
    );
  }

  /// 构造「输出到某目录」的请求，只做纯路径拼接。
  ///
  /// 这里不做任何平台判断、不分配临时目录、不探测重名——临时中转由
  /// `ScopedFileAccess.withWritableFile` 决定，重名由调用方通过
  /// `_resolveUniqueScopedOutputPath` 处理。
  factory ConvertRequest.forOutputDirectory({
    required String inputPath,
    required String outputDirectory,
    required AudioFormat outputFormat,
    int? sampleRate,
    int? channels,
    int? bitRate,
    BitRateMode? bitRateMode,
    AacEncoder? aacEncoder,
    bool allowFallbackToFfmpeg = true,
    Map<String, String>? extraOptions,
    List<String>? customArgs,
    bool useSystemEncoder = false,
    int? startMs,
    int? endMs,
    bool overwrite = false,
  }) {
    final baseName = p.basenameWithoutExtension(inputPath);
    final outputPath = p.join(
      outputDirectory.trim(),
      '$baseName.${outputFormat.value}',
    );

    return ConvertRequest(
      inputPath: inputPath,
      outputPath: outputPath,
      outputFormat: outputFormat,
      sampleRate: sampleRate,
      channels: channels,
      bitRate: bitRate,
      bitRateMode: bitRateMode,
      aacEncoder: aacEncoder,
      allowFallbackToFfmpeg: allowFallbackToFfmpeg,
      extraOptions: extraOptions,
      customArgs: customArgs,
      useSystemEncoder: useSystemEncoder,
      startMs: startMs,
      endMs: endMs,
    );
  }

  Map<String, Object?> toMap() {
    return <String, Object?>{
      'inputPath': inputPath,
      'outputPath': outputPath,
      'outputFormat': outputFormat.value,
      'sampleRate': sampleRate,
      'channels': channels,
      'bitRate': bitRate,
      'bitRateMode': bitRateMode?.value,
      'aacEncoder': aacEncoder?.value,
      'allowFallbackToFfmpeg': allowFallbackToFfmpeg,
      'extraOptions': extraOptions,
      'customArgs': customArgs,
      'useSystemEncoder': useSystemEncoder,
      'startMs': startMs,
      'endMs': endMs,
    };
  }
}

class ConversionProgress {
  const ConversionProgress({
    required this.completedFiles,
    required this.totalFiles,
    required this.currentFilePath,
    this.currentFileProgress,
    this.currentPosition,
    this.totalDuration,
    this.message,
  });

  final int completedFiles;
  final int totalFiles;
  final String currentFilePath;
  final double? currentFileProgress;
  final Duration? currentPosition;
  final Duration? totalDuration;
  final String? message;

  double? get overallProgress {
    if (totalFiles <= 0) {
      return null;
    }
    final current = currentFileProgress ?? 0.0;
    return ((completedFiles + current.clamp(0.0, 1.0)) / totalFiles)
        .clamp(0.0, 1.0)
        .toDouble();
  }
}

class ConvertResult {
  const ConvertResult({
    required this.success,
    this.command,
    this.outputPath,
    this.engine,
    this.outputFormat,
    this.errorCode,
    this.errorMessage,
    this.stdout,
    this.stderr,
    this.rawLog,
  });

  final bool success;
  final String? command;
  final String? outputPath;
  final String? engine;
  final AudioFormat? outputFormat;
  final String? errorCode;
  final String? errorMessage;
  final String? stdout;
  final String? stderr;
  final String? rawLog;

  factory ConvertResult.fromMap(Map<Object?, Object?> map) {
    final outputFormatValue = map['outputFormat'] ?? map['output_format'];
    return ConvertResult(
      success: map['success'] as bool? ?? false,
      command: map['command'] as String?,
      outputPath: (map['outputPath'] ?? map['output_path']) as String?,
      engine: map['engine'] as String?,
      outputFormat: outputFormatValue == null
          ? null
          : audioFormatFromValue(outputFormatValue.toString()),
      errorCode: (map['errorCode'] ?? map['error_code']) as String?,
      errorMessage: (map['errorMessage'] ?? map['error_message']) as String?,
      stdout: map['stdout'] as String?,
      stderr: map['stderr'] as String?,
      rawLog: (map['rawLog'] ?? map['raw_log']) as String?,
    );
  }

  ConvertResult copyWith({
    bool? success,
    String? command,
    String? outputPath,
    String? engine,
    AudioFormat? outputFormat,
    String? errorCode,
    String? errorMessage,
    String? stdout,
    String? stderr,
    String? rawLog,
  }) {
    return ConvertResult(
      success: success ?? this.success,
      command: command ?? this.command,
      outputPath: outputPath ?? this.outputPath,
      engine: engine ?? this.engine,
      outputFormat: outputFormat ?? this.outputFormat,
      errorCode: errorCode ?? this.errorCode,
      errorMessage: errorMessage ?? this.errorMessage,
      stdout: stdout ?? this.stdout,
      stderr: stderr ?? this.stderr,
      rawLog: rawLog ?? this.rawLog,
    );
  }
}

class ConverterCapabilities {
  const ConverterCapabilities({
    required this.engine,
    required this.supportedOutputFormats,
    required this.supportsProgress,
    required this.supportsCancellation,
    required this.requiresExternalBinary,
    this.notes,
  });

  final String engine;
  final List<AudioFormat> supportedOutputFormats;
  final bool supportsProgress;
  final bool supportsCancellation;
  final bool requiresExternalBinary;
  final String? notes;

  factory ConverterCapabilities.fromMap(Map<Object?, Object?> map) {
    final rawFormats = map['supportedOutputFormats'];
    final formats = rawFormats is List
        ? rawFormats
              .map((value) => audioFormatFromValue(value.toString()))
              .toList(growable: false)
        : const <AudioFormat>[];
    return ConverterCapabilities(
      engine: map['engine'] as String? ?? 'unknown',
      supportedOutputFormats: formats,
      supportsProgress: map['supportsProgress'] as bool? ?? false,
      supportsCancellation: map['supportsCancellation'] as bool? ?? false,
      requiresExternalBinary: map['requiresExternalBinary'] as bool? ?? false,
      notes: map['notes'] as String?,
    );
  }
}

class ConvertAndSaveResult {
  const ConvertAndSaveResult({
    required this.conversionResult,
    this.savedPath,
    this.temporaryPath,
    this.saveCancelled = false,
    this.saveErrorMessage,
  });

  final ConvertResult conversionResult;
  final String? savedPath;
  final String? temporaryPath;
  final bool saveCancelled;
  final String? saveErrorMessage;

  bool get success =>
      conversionResult.success && !saveCancelled && saveErrorMessage == null;

  String? get outputPath =>
      savedPath ?? temporaryPath ?? conversionResult.outputPath;

  String? get errorMessage {
    if (saveErrorMessage != null) {
      return saveErrorMessage;
    }
    if (saveCancelled) {
      return 'Save dialog was cancelled.';
    }
    return conversionResult.errorMessage;
  }
}

typedef AudioConverterProgressCallback =
    void Function(ConversionProgress progress);

class AudioConverter {
  AudioConverter({
    @visibleForTesting bool? isAppleOverride,
    @visibleForTesting
    Future<ConvertResult> Function(ConvertRequest request)? convertFileOverride,
    @visibleForTesting
    Future<void> Function(String sourcePath, String targetPath)?
    copyMetadataOverride,
  }) : _isAppleOverride = isAppleOverride,
       _convertFileOverride = convertFileOverride,
       _copyMetadataOverride = copyMetadataOverride;

  final bool? _isAppleOverride;
  final Future<ConvertResult> Function(ConvertRequest request)?
  _convertFileOverride;
  final Future<void> Function(String sourcePath, String targetPath)?
  _copyMetadataOverride;

  static const MethodChannel _appleConverterChannel = MethodChannel(
    'audio_core.audio_converter',
  );
  static const MethodChannel _androidConverterChannel = MethodChannel(
    'my_exoplayer',
  );

  bool get _isApplePlatform =>
      _isAppleOverride ?? (Platform.isIOS || Platform.isMacOS);

  static const _appleTranscodeWavPrefix = 'audio_core_transcode_apple_';

  Future<void> _cleanupStaleAppleTranscodeWavs(String tempDir) async {
    final directory = Directory(tempDir); // scoped_file_access: allow-private-io
    if (!await directory.exists()) {
      return;
    }

    await for (final entity in directory.list()) {
      if (entity is! File) {
        continue;
      }
      final name = p.basename(entity.path);
      if (!name.startsWith(_appleTranscodeWavPrefix) ||
          !name.endsWith('.wav')) {
        continue;
      }
      try {
        await entity.delete();
      } on FileSystemException {
        // A stale file may already have been removed by another conversion.
      }
    }
  }

  Future<ConverterCapabilities> getCapabilities() async {
    if (_isApplePlatform) {
      final rawApple = await _appleConverterChannel.invokeMapMethod<String, Object?>(
        'getCapabilities',
      );
      final rawRust = rust_api.getCapabilities();
      
      final appleCap = rawApple != null ? ConverterCapabilities.fromMap(rawApple) : null;
      final rustCap = ConverterCapabilities.fromMap(
        jsonDecode(rawRust) as Map<Object?, Object?>,
      );
      
      if (appleCap != null) {
        final mergedFormats = {
          ...appleCap.supportedOutputFormats,
          ...rustCap.supportedOutputFormats,
        }.toList();
        
        return ConverterCapabilities(
          engine: 'hybrid',
          supportedOutputFormats: mergedFormats,
          supportsProgress: rustCap.supportsProgress,
          supportsCancellation: rustCap.supportsCancellation,
          requiresExternalBinary: false,
          notes: 'AAC/M4A/M4B via AVFoundation, others via Rust FFmpeg.',
        );
      }
      return rustCap;
    }

    final raw = rust_api.getCapabilities();
    return ConverterCapabilities.fromMap(
      jsonDecode(raw) as Map<Object?, Object?>,
    );
  }

  Future<ConvertResult> convertFile(
    ConvertRequest request, {
    AudioConverterProgressCallback? onProgress,
  }) async {
    if (_convertFileOverride != null) {
      return _convertFileOverride(request);
    }
    if (Platform.isAndroid &&
        request.useSystemEncoder &&
        request.outputFormat == AudioFormat.m4a &&
        request.startMs == null &&
        request.endMs == null) {
      onProgress?.call(
        ConversionProgress(
          completedFiles: 0,
          totalFiles: 1,
          currentFilePath: request.inputPath,
          currentFileProgress: 0.0,
          currentPosition: Duration.zero,
          message: 'Starting conversion',
        ),
      );

      try {
        // 输入可能在 SAF 授权目录里，原生侧打不开物理路径；由插件解析成
        // content:// 再交给 Media3Transformer，原生不再自己读授权映射表。
        final payload = request.toMap();
        payload['inputPath'] = await ScopedFileAccess.resolveReadableUri(
          request.inputPath,
        );
        final rawResult = await _androidConverterChannel
            .invokeMapMethod<String, Object?>(
              'convertFileWithTransformer',
              payload,
            );
        if (rawResult == null) {
          throw StateError('Android audio converter returned no result.');
        }

        final result = ConvertResult.fromMap(rawResult);
        onProgress?.call(
          ConversionProgress(
            completedFiles: 1,
            totalFiles: 1,
            currentFilePath: result.outputPath ?? request.inputPath,
            currentFileProgress: 1.0,
            currentPosition: null,
            totalDuration: null,
            message: result.success ? 'Completed' : 'Failed',
          ),
        );
        return result;
      } catch (error) {
        final message = error.toString();
        onProgress?.call(
          ConversionProgress(
            completedFiles: 1,
            totalFiles: 1,
            currentFilePath: request.inputPath,
            currentFileProgress: 1.0,
            message: 'Failed',
          ),
        );
        return ConvertResult(
          success: false,
          engine: 'my_exoplayer',
          outputFormat: request.outputFormat,
          errorCode: 'native_bridge_failed',
          errorMessage: message,
        );
      }
    }

    final isAppleAAC = _isApplePlatform &&
        (request.outputFormat == AudioFormat.aac ||
         request.outputFormat == AudioFormat.m4a ||
         request.outputFormat == AudioFormat.m4b);

    if (isAppleAAC) {
      onProgress?.call(
        ConversionProgress(
          completedFiles: 0,
          totalFiles: 1,
          currentFilePath: request.inputPath,
          currentFileProgress: 0.0,
          currentPosition: Duration.zero,
          message: 'Preparing WAV intermediate...',
        ),
      );

      final tempDir = Directory.systemTemp.path;
      String? wavPath;
      try {
        await _cleanupStaleAppleTranscodeWavs(tempDir);
        final currentWavPath = p.join(
          tempDir,
          '$_appleTranscodeWavPrefix${DateTime.now().microsecondsSinceEpoch}.wav',
        );
        wavPath = currentWavPath;

        final rustRequest = ConvertRequest(
          inputPath: request.inputPath,
          outputPath: currentWavPath,
          outputFormat: AudioFormat.wav,
          sampleRate: request.sampleRate,
          channels: request.channels,
          allowFallbackToFfmpeg: request.allowFallbackToFfmpeg,
          extraOptions: request.extraOptions,
          customArgs: request.customArgs,
          startMs: request.startMs,
          endMs: request.endMs,
        );
        final rustStream = rust_api.convertFileWithProgress(
          requestJson: jsonEncode(rustRequest.toMap()),
        );
        ConvertResult? rustResult;
        await for (final rawEvent in rustStream) {
          final event = jsonDecode(rawEvent);
          if (event is! Map) {
            continue;
          }
          if (event['kind'] == 'progress') {
            final currentPositionUs =
                event['currentPositionUs'] ?? event['current_position_us'];
            final totalDurationUs =
                event['totalDurationUs'] ?? event['total_duration_us'];
            onProgress?.call(
              ConversionProgress(
                completedFiles: 0,
                totalFiles: 1,
                currentFilePath: request.inputPath,
                currentFileProgress:
                    ((event['currentFileProgress'] ??
                                event['current_file_progress']) as num?)
                        ?.toDouble(),
                currentPosition: currentPositionUs is num
                    ? Duration(microseconds: currentPositionUs.toInt())
                    : null,
                totalDuration: totalDurationUs is num
                    ? Duration(microseconds: totalDurationUs.toInt())
                    : null,
                message: event['message'] as String? ?? 'Preparing WAV...',
              ),
            );
          } else if (event['kind'] == 'result' && event['result'] is Map) {
            rustResult = ConvertResult.fromMap(
              (event['result'] as Map).cast<Object?, Object?>(),
            );
          }
        }

        if (rustResult == null || !rustResult.success) {
          return rustResult ?? ConvertResult(
            success: false,
            engine: 'rust-ffmpeg',
            outputFormat: request.outputFormat,
            errorCode: 'rust_wav_transcode_failed',
            errorMessage: 'Rust WAV conversion ended without a result.',
          );
        }

        final swiftRequest = ConvertRequest(
          inputPath: currentWavPath,
          outputPath: request.outputPath,
          outputFormat: request.outputFormat,
          sampleRate: request.sampleRate,
          channels: request.channels,
          bitRate: request.bitRate,
          bitRateMode: request.bitRateMode,
          aacEncoder: request.aacEncoder,
          allowFallbackToFfmpeg: request.allowFallbackToFfmpeg,
          extraOptions: request.extraOptions,
          customArgs: request.customArgs,
          useSystemEncoder: request.useSystemEncoder,
        );
        final rawResult = await _appleConverterChannel.invokeMapMethod<String, Object?>(
          'convertFile',
          swiftRequest.toMap(),
        );
        if (rawResult == null) {
          throw StateError('Apple audio converter returned no result.');
        }
        final result = ConvertResult.fromMap(rawResult);
        onProgress?.call(
          ConversionProgress(
            completedFiles: 1,
            totalFiles: 1,
            currentFilePath: result.outputPath ?? request.inputPath,
            currentFileProgress: 1.0,
            currentPosition: null,
            totalDuration: null,
            message: result.success ? 'Completed' : 'Failed',
          ),
        );
        return result;
      } catch (error) {
        return ConvertResult(
          success: false,
          engine: 'AVFoundation',
          outputFormat: request.outputFormat,
          errorCode: 'apple_transcode_failed',
          errorMessage: error.toString(),
        );
      } finally {
        try {
          if (wavPath != null) {
            final file = File(wavPath); // scoped_file_access: allow-private-io
            if (await file.exists()) {
              await file.delete();
            }
          }
        } catch (_) {}
      }
    }

    final rawEvents = rust_api.convertFileWithProgress(
      requestJson: jsonEncode(request.toMap()),
    );
    ConvertResult? result;
    await for (final rawEvent in rawEvents) {
      final event = jsonDecode(rawEvent);
      if (event is! Map) {
        continue;
      }
      switch (event['kind']?.toString()) {
        case 'progress':
          final currentPositionUs =
              event['currentPositionUs'] ?? event['current_position_us'];
          final totalDurationUs =
              event['totalDurationUs'] ?? event['total_duration_us'];
          onProgress?.call(
            ConversionProgress(
              completedFiles:
                  (event['completedFiles'] ?? event['completed_files'])
                      as int? ??
                  0,
              totalFiles:
                  (event['totalFiles'] ?? event['total_files']) as int? ?? 1,
              currentFilePath:
                  (event['currentFilePath'] ?? event['current_file_path'])
                      as String? ??
                  request.inputPath,
              currentFileProgress:
                  ((event['currentFileProgress'] ??
                              event['current_file_progress'])
                          as num?)
                      ?.toDouble(),
              currentPosition: currentPositionUs is num
                  ? Duration(microseconds: currentPositionUs.toInt())
                  : null,
              totalDuration: totalDurationUs is num
                  ? Duration(microseconds: totalDurationUs.toInt())
                  : null,
              message: event['message'] as String?,
            ),
          );
          break;
        case 'result':
          final rawResult = event['result'];
          if (rawResult is Map) {
            result = ConvertResult.fromMap(rawResult.cast<Object?, Object?>());
          }
          break;
      }
    }

    if (result == null) {
      throw StateError('Rust progress stream ended without a final result.');
    }
    return result;
  }

  Future<ConvertResult> convertToOutputDirectory({
    required String inputPath,
    required String outputDirectory,
    required AudioFormat outputFormat,
    int? sampleRate,
    int? channels,
    int? bitRate,
    BitRateMode? bitRateMode,
    AacEncoder? aacEncoder,
    bool allowFallbackToFfmpeg = true,
    Map<String, String>? extraOptions,
    List<String>? customArgs,
    bool useSystemEncoder = false,
    int? startMs,
    int? endMs,
    String? outputFileName,
    AudioConverterProgressCallback? onProgress,
    bool overwrite = false,
  }) async {
    ConvertRequest buildRequest(String targetPath) =>
        ConvertRequest.forOutputDirectory(
          inputPath: inputPath,
          outputDirectory: outputDirectory,
          outputFormat: outputFormat,
          sampleRate: sampleRate,
          channels: channels,
          bitRate: bitRate,
          bitRateMode: bitRateMode,
          aacEncoder: aacEncoder,
          allowFallbackToFfmpeg: allowFallbackToFfmpeg,
          extraOptions: extraOptions,
          customArgs: customArgs,
          useSystemEncoder: useSystemEncoder,
          startMs: startMs,
          endMs: endMs,
          overwrite: overwrite,
        ).copyWith(outputPath: targetPath);

    // 重名探测走插件（SAF 下 File.existsSync 会误判），在写租约之外完成。
    final targetPath = await _resolveUniqueScopedOutputPath(
      inputPath: inputPath,
      outputDirectory: outputDirectory,
      outputFormat: outputFormat,
      outputFileName: outputFileName,
      overwrite: overwrite,
    );

    try {
      return await ScopedFileAccess.withWritableFile<ConvertResult>(
        targetPath,
        (writablePath) async {
          final result = await ScopedFileAccess.withReadAccess(
            inputPath,
            (_) => convertFile(
              buildRequest(writablePath),
              onProgress: onProgress,
            ),
          );
          if (!result.success) return result;
          // 目标路径是逻辑路径，不是插件分配的 staging 路径。
          return result.copyWith(outputPath: targetPath);
        },
        overwrite: overwrite,
      );
    } catch (error) {
      return ConvertResult(
        success: false,
        outputPath: null,
        errorCode: 'scoped_save_failed',
        errorMessage: 'Export failed: $error',
      );
    }
  }

  Future<List<ConvertResult>> convertFilesToOutputDirectory({
    required List<String> inputPaths,
    required String outputDirectory,
    required AudioFormat outputFormat,
    int? sampleRate,
    int? channels,
    int? bitRate,
    BitRateMode? bitRateMode,
    AacEncoder? aacEncoder,
    bool allowFallbackToFfmpeg = true,
    Map<String, String>? extraOptions,
    List<String>? customArgs,
    bool useSystemEncoder = false,
    AudioConverterProgressCallback? onProgress,
    bool copyMetadata = true,
    List<String>? metadataSourcePaths,
    AudioCoreController? audioCoreController,
    bool overwrite = false,
  }) async {
    String? sourceForIndex(int index) {
      if (metadataSourcePaths != null && metadataSourcePaths.length > index) {
        final candidate = metadataSourcePaths[index].trim();
        if (candidate.isNotEmpty) return candidate;
      }
      if (inputPaths.length > index) {
        return inputPaths[index];
      }
      return null;
    }

    AudioConverterProgressCallback? progressFor(int index) {
      if (onProgress == null) return null;
      return (progress) {
        onProgress(
          ConversionProgress(
            completedFiles: index,
            totalFiles: inputPaths.length,
            currentFilePath: progress.currentFilePath,
            currentFileProgress: progress.currentFileProgress,
            currentPosition: progress.currentPosition,
            totalDuration: progress.totalDuration,
            message: progress.message,
          ),
        );
      };
    }

    final results = <ConvertResult>[];
    await ScopedFileAccess.withReadAccessMany(inputPaths, (_) async {
      for (var index = 0; index < inputPaths.length; index++) {
        final inputPath = inputPaths[index];
        // 重名探测走插件：SAF 下 File.existsSync 会误判。
        final targetPath = await _resolveUniqueScopedOutputPath(
          inputPath: inputPath,
          outputDirectory: outputDirectory,
          outputFormat: outputFormat,
          overwrite: overwrite,
        );
        try {
          results.add(
            await ScopedFileAccess.withWritableFile<ConvertResult>(
              targetPath,
              (writablePath) async {
                final request = ConvertRequest.forOutputDirectory(
                  inputPath: inputPath,
                  outputDirectory: outputDirectory,
                  outputFormat: outputFormat,
                  sampleRate: sampleRate,
                  channels: channels,
                  bitRate: bitRate,
                  bitRateMode: bitRateMode,
                  aacEncoder: aacEncoder,
                  allowFallbackToFfmpeg: allowFallbackToFfmpeg,
                  extraOptions: extraOptions,
                  customArgs: customArgs,
                  useSystemEncoder: useSystemEncoder,
                ).copyWith(outputPath: writablePath);

                final rawResult = await convertFile(
                  request,
                  onProgress: progressFor(index),
                );
                if (!rawResult.success) return rawResult;

                // 标签必须在 commit 之前写到 staging 文件：SAF URI 写不进 TagLib。
                final metadataPath = sourceForIndex(index);
                if (copyMetadata && metadataPath != null) {
                  await _copyMetadataInternal(
                    sourcePath: metadataPath,
                    targetPath: writablePath,
                    controller: audioCoreController,
                  );
                }
                return rawResult.copyWith(outputPath: targetPath);
              },
              overwrite: overwrite,
            ),
          );
        } catch (error) {
          results.add(
            ConvertResult(
              success: false,
              outputPath: null,
              errorCode: 'scoped_save_failed',
              errorMessage: 'Export failed: $error',
            ),
          );
        }
      }
    });
    return results;
  }

  Future<String> _resolveUniqueScopedOutputPath({
    required String inputPath,
    required String outputDirectory,
    required AudioFormat outputFormat,
    String? outputFileName,
    required bool overwrite,
  }) async {
    final normalizedDir = outputDirectory.trim();
    final customBase = outputFileName?.trim();
    final baseName = (customBase != null && customBase.isNotEmpty)
        ? customBase
        : p.basenameWithoutExtension(inputPath);
    final ext = outputFormat.value;
    final preferredPath = p.join(normalizedDir, '$baseName.$ext');
    if (overwrite || !await ScopedFileAccess.fileExists(preferredPath)) {
      return preferredPath;
    }
    for (var index = 1; index < 1000; index++) {
      final candidate = p.join(normalizedDir, '$baseName ($index).$ext');
      if (!await ScopedFileAccess.fileExists(candidate)) {
        return candidate;
      }
    }
    return preferredPath;
  }

  Future<void> _copyMetadataInternal({
    required String sourcePath,
    required String targetPath,
    AudioCoreController? controller,
  }) async {
    if (sourcePath.trim().isEmpty || targetPath.trim().isEmpty) {
      return;
    }
    if (_copyMetadataOverride != null) {
      await _copyMetadataOverride(sourcePath, targetPath);
      return;
    }
    try {
      await ScopedFileAccess.withReadAccess(sourcePath, (readableSource) async {
        final activeController = controller ?? AudioCoreController();
        if (!activeController.isInitialized) {
          await activeController.initialize();
        }
        await activeController.copyMetadataPairs(
          [AudioTrack(id: sourcePath, uri: readableSource)],
          [AudioTrack(id: targetPath, uri: targetPath)],
        );
      });
    } catch (e) {
      debugPrint(
        '[AudioConverter] Failed to copy metadata from $sourcePath to $targetPath: $e',
      );
    }
  }

  Future<List<ConvertResult>> convertFiles(
    List<ConvertRequest> requests, {
    AudioConverterProgressCallback? onProgress,
  }) async {
    final results = <ConvertResult>[];
    for (var index = 0; index < requests.length; index++) {
      final request = requests[index];
      final result = await convertFile(
        request,
        onProgress: onProgress == null
            ? null
            : (progress) {
                onProgress(
                  ConversionProgress(
                    completedFiles: index,
                    totalFiles: requests.length,
                    currentFilePath: progress.currentFilePath,
                    currentFileProgress: progress.currentFileProgress,
                    currentPosition: progress.currentPosition,
                    totalDuration: progress.totalDuration,
                    message: progress.message,
                  ),
                );
              },
      );
      results.add(result);
    }
    return results;
  }

  Future<String?> pickInputFile({List<String>? allowedExtensions}) async {
    final extensions =
        allowedExtensions ??
        <String>[
          'aac',
          'aif',
          'aiff',
          'caf',
          'flac',
          'm4a',
          'm4b',
          'mp4',
          'mp3',
          'ogg',
          'opus',
          'wav',
        ];
    final picked = await ScopedFileAccess.pickFiles(
      extensions: extensions,
      allowMultiple: false,
    );
    return (picked == null || picked.isEmpty) ? null : picked.first;
  }

  Future<List<String>?> pickInputFiles({
    List<String>? allowedExtensions,
  }) async {
    final extensions =
        allowedExtensions ??
        <String>[
          'aac',
          'aif',
          'aiff',
          'caf',
          'flac',
          'm4a',
          'm4b',
          'mp4',
          'mp3',
          'ogg',
          'opus',
          'wav',
        ];
    return ScopedFileAccess.pickFiles(
      extensions: extensions,
      allowMultiple: true,
    );
  }

  Future<String?> pickOutputDirectory() async {
    final pick = await ScopedFileAccess.pickDirectory();
    return pick.path;
  }

  /// 预测本次转码的落盘路径（重名时带 `(1)` 后缀），供 UI 预览。
  ///
  /// 存在性探测走 `ScopedFileAccess.exists`，Android SAF 授权目录下也能给出
  /// 正确结果。但预测终究只是预测——最终路径以 [ConvertResult.outputPath]
  /// 为准，不要拿这里的返回值做文件操作（转码与写盘之间可能有并发写入）。
  Future<String> buildOutputPath({
    required String inputPath,
    required String outputDirectory,
    required AudioFormat outputFormat,
    bool ensureUnique = true,
  }) {
    return _resolveUniqueScopedOutputPath(
      inputPath: inputPath,
      outputDirectory: outputDirectory,
      outputFormat: outputFormat,
      overwrite: !ensureUnique,
    );
  }
}
