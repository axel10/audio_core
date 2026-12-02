import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import 'package:flutter/foundation.dart';
import 'apple_file_access.dart';
import 'apple_file_access_holder.dart';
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

class AndroidOutputDirectory {
  const AndroidOutputDirectory({
    required this.displayPath,
    required this.treeUri,
  });

  final String displayPath;
  final String treeUri;

  Map<String, Object?> toMap() {
    return <String, Object?>{'displayPath': displayPath, 'treeUri': treeUri};
  }

  factory AndroidOutputDirectory.fromMap(Map<Object?, Object?> map) {
    return AndroidOutputDirectory(
      displayPath: map['displayPath'] as String? ?? '',
      treeUri: map['treeUri'] as String? ?? '',
    );
  }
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
    bool overwrite = false,
  }) {
    final baseName = p.basenameWithoutExtension(inputPath);
    final isAppPrivateDirectory = Platform.isAndroid &&
        (outputDirectory.contains('app.vynody.player') ||
         outputDirectory.contains('com.example') ||
         outputDirectory.contains('/data/user/') ||
         outputDirectory.contains('/data/data/') ||
         outputDirectory.contains('/Android/data/'));
    final outputPath = (Platform.isAndroid && !isAppPrivateDirectory)
        ? p.join(
            Directory.systemTemp.path,
            'audio_converter',
            '$baseName.${outputFormat.value}',
          )
        : _generateUniqueOutputPath(
            inputPath: inputPath,
            outputDirectory: outputDirectory,
            outputFormat: outputFormat,
            ensureUnique: !overwrite,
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

  static const MethodChannel _androidSafChannel = MethodChannel(
    'com.example.audio_converter/saf',
  );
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
    final directory = Directory(tempDir);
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
        request.outputFormat == AudioFormat.m4a) {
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
        final rawResult = await _androidConverterChannel
            .invokeMapMethod<String, Object?>(
              'convertFileWithTransformer',
              request.toMap(),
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
            final file = File(wavPath!);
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
    AndroidOutputDirectory? androidOutputDirectory,
    bool useSystemEncoder = false,
    AudioConverterProgressCallback? onProgress,
    bool overwrite = false,
  }) async {
    ConvertRequest buildRequest() => ConvertRequest.forOutputDirectory(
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
      overwrite: overwrite,
    );

    if (!_isApplePlatform) {
      return convertFile(buildRequest(), onProgress: onProgress);
    }

    final scopedOutputDirectory = outputDirectory.trim();
    if (scopedOutputDirectory.isEmpty) {
      return AppleFileAccess.withRead(
        inputPath,
        () => convertFile(buildRequest(), onProgress: onProgress),
      );
    }

    // 先持有输出目录安全作用域，再构造输出路径（避免重名 existsSync 探测在无权限时误判）。
    final outputLease = await AppleFileAccess.hold(
      path: scopedOutputDirectory,
      holder: AppleFileAccessHolder.converter,
    );
    try {
      return await AppleFileAccess.withRead(
        inputPath,
        () => convertFile(buildRequest(), onProgress: onProgress),
      );
    } finally {
      await outputLease.release();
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
    AndroidOutputDirectory? androidOutputDirectory,
    bool useSystemEncoder = false,
    AudioConverterProgressCallback? onProgress,
    bool copyMetadata = true,
    AudioCoreController? audioCoreController,
    bool overwrite = false,
  }) async {
    List<ConvertRequest> buildRequests() => inputPaths.map((inputPath) {
      return ConvertRequest.forOutputDirectory(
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
        overwrite: overwrite,
      );
    }).toList();

    Future<void> copyAllMetadata(
      List<ConvertRequest> requests,
      List<ConvertResult> results,
    ) async {
      if (!copyMetadata) return;
      for (var index = 0; index < results.length; index++) {
        final result = results[index];
        final metadataPath = (inputPaths.length > index)
            ? inputPaths[index]
            : null;

        if (result.success && metadataPath != null) {
          final targetPath = result.outputPath ?? requests[index].outputPath;
          await _copyMetadataInternal(
            sourcePath: metadataPath,
            targetPath: targetPath,
            controller: audioCoreController,
          );
        }
      }
    }

    if (Platform.isAndroid && androidOutputDirectory != null) {
      final requests = buildRequests();
      final results = <ConvertResult>[];
      for (var index = 0; index < requests.length; index++) {
        final request = requests[index];
        final result = await convertAndSaveToAndroidDirectory(
          request,
          androidOutputDirectory,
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
          overwrite: overwrite,
        );
        results.add(
          result.conversionResult.copyWith(
            success: result.success,
            outputPath: result.outputPath ?? result.conversionResult.outputPath,
            errorMessage: result.errorMessage,
          ),
        );
      }
      await copyAllMetadata(requests, results);
      return results;
    }

    if (_isApplePlatform) {
      final scopedOutputDirectory = outputDirectory.trim();
      Future<List<ConvertResult>> runUnderInputScope() =>
          AppleFileAccess.withReadMany(inputPaths, () async {
            final requests = buildRequests();
            final results = await convertFiles(
              requests,
              onProgress: onProgress,
            );
            // 元数据复制仍在输入读租约与输出目录租约有效期内执行，避免释放后写标签触发 EPERM。
            await copyAllMetadata(requests, results);
            return results;
          });

      if (scopedOutputDirectory.isEmpty) {
        return runUnderInputScope();
      }

      final outputLease = await AppleFileAccess.hold(
        path: scopedOutputDirectory,
        holder: AppleFileAccessHolder.converter,
      );
      try {
        return await runUnderInputScope();
      } finally {
        await outputLease.release();
      }
    }

    final requests = buildRequests();
    final results = await convertFiles(requests, onProgress: onProgress);
    await copyAllMetadata(requests, results);
    return results;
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
      final activeController = controller ?? AudioCoreController();
      if (!activeController.isInitialized) {
        await activeController.initialize();
      }
      await activeController.copyMetadataPairs(
        [AudioTrack(id: sourcePath, uri: sourcePath)],
        [AudioTrack(id: targetPath, uri: targetPath)],
      );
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
    if (Platform.isIOS) {
      final picked = await AppleFileAccess.pickAndAuthorizeFiles(
        extensions: extensions,
        allowMultiple: false,
      );
      return (picked == null || picked.isEmpty) ? null : picked.first;
    }
    final result = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: extensions,
      allowMultiple: false,
      withData: false,
    );
    return result?.files.single.path;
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
    if (Platform.isIOS) {
      return AppleFileAccess.pickAndAuthorizeFiles(
        extensions: extensions,
        allowMultiple: true,
      );
    }
    final result = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: extensions,
      allowMultiple: true,
      withData: false,
    );
    return result?.files.map((file) => file.path).whereType<String>().toList();
  }

  Future<String?> pickOutputDirectory() async {
    if (Platform.isIOS) {
      final pick = await AppleFileAccess.pickAndAuthorizeDirectory();
      return pick.path;
    }
    return FilePicker.getDirectoryPath();
  }

  Future<AndroidOutputDirectory?> pickAndroidOutputDirectory() async {
    if (!Platform.isAndroid) {
      return null;
    }

    final result = await _androidSafChannel.invokeMapMethod<String, Object?>(
      'pickOutputDirectory',
    );
    if (result == null) {
      return null;
    }

    return AndroidOutputDirectory.fromMap(result);
  }

  Future<String?> saveFileToAndroidDirectory({
    required AndroidOutputDirectory directory,
    required String sourcePath,
    String? fileName,
    bool overwrite = false,
  }) async {
    if (!Platform.isAndroid) {
      return null;
    }

    final resolvedFileName = fileName?.trim().isNotEmpty == true
        ? fileName!.trim()
        : p.basename(sourcePath);
    final result = await _androidSafChannel.invokeMapMethod<String, Object?>(
      'saveFileToDirectory',
      <String, Object?>{
        'treeUri': directory.treeUri,
        'sourcePath': sourcePath,
        'fileName': resolvedFileName,
        'overwrite': overwrite,
      },
    );
    return result?['savedUri']?.toString();
  }

  Future<ConvertAndSaveResult> convertAndSaveToAndroidDirectory(
    ConvertRequest request,
    AndroidOutputDirectory directory, {
    AudioConverterProgressCallback? onProgress,
    bool overwrite = false,
  }) async {
    final result = await convertFile(request, onProgress: onProgress);
    if (!result.success || result.outputPath == null) {
      return ConvertAndSaveResult(
        conversionResult: result,
        temporaryPath: result.outputPath,
      );
    }

    final tempPath = result.outputPath!;
    try {
      final savedUri = await saveFileToAndroidDirectory(
        directory: directory,
        sourcePath: tempPath,
        fileName: p.basename(tempPath),
        overwrite: overwrite,
      );
      if (savedUri == null) {
        return ConvertAndSaveResult(
          conversionResult: result,
          temporaryPath: tempPath,
          saveErrorMessage:
              'Android export failed: no saved path was returned.',
        );
      }

      try {
        await File(tempPath).delete();
      } catch (_) {
        // Cleanup is best-effort.
      }

      return ConvertAndSaveResult(
        conversionResult: result.copyWith(outputPath: savedUri),
        savedPath: savedUri,
        temporaryPath: tempPath,
      );
    } catch (error) {
      return ConvertAndSaveResult(
        conversionResult: result,
        temporaryPath: tempPath,
        saveErrorMessage: 'Android export failed: $error',
      );
    }
  }

  String buildOutputPath({
    required String inputPath,
    required String outputDirectory,
    required AudioFormat outputFormat,
    bool ensureUnique = true,
  }) {
    return _generateUniqueOutputPath(
      inputPath: inputPath,
      outputDirectory: outputDirectory,
      outputFormat: outputFormat,
      ensureUnique: ensureUnique,
    );
  }
}

String _generateUniqueOutputPath({
  required String inputPath,
  required String outputDirectory,
  required AudioFormat outputFormat,
  bool ensureUnique = true,
}) {
  final normalizedOutputDirectory = outputDirectory.trim();
  final baseName = p.basenameWithoutExtension(inputPath);
  final ext = outputFormat.value;
  final preferredPath = p.join(normalizedOutputDirectory, '$baseName.$ext');
  if (!ensureUnique || !File(preferredPath).existsSync()) {
    return preferredPath;
  }

  for (var index = 1; index < 1000; index++) {
    final candidate = p.join(
      normalizedOutputDirectory,
      '$baseName ($index).$ext',
    );
    if (!File(candidate).existsSync()) {
      return candidate;
    }
  }

  return preferredPath;
}
