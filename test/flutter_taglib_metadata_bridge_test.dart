import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_taglib/flutter_taglib.dart' as taglib;
import 'package:scoped_file_access/scoped_file_access.dart';
import 'package:scoped_file_access/testing.dart';

import 'package:audio_core/src/audio_engine/flutter_taglib_metadata_bridge.dart';

class _MemoryGrantStorage implements GrantKeyValueStorage {
  String? _raw;

  @override
  Future<String?> getString(String key) async => _raw;

  @override
  Future<void> setString(String key, String value) async {
    _raw = value;
  }
}

class _FakeSafHostApi extends AndroidSafHostApi {
  int? nextFd;

  @override
  Future<int?> openFileDescriptor({
    required String uri,
    required String mode,
  }) async => nextFd;
}

void main() {
  group('flutter_taglib metadata bridge', () {
    late Directory tempDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync(
        'flutter_taglib_metadata_bridge_test',
      );
    });

    tearDown(() {
      resetFlutterTaglibFileAccessConfigForTest();
      ScopedFileAccess.setBackendForTest(null);
      taglib.TagLibFile.isAndroidOverride = null;
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('configureFlutterTaglibFileAccess routes batch URI & FD resolution through ScopedFileAccess', () async {
      final store = AndroidSafGrantStore(storage: _MemoryGrantStorage());
      await store.saveMapping(
        '/storage/emulated/0/Music',
        'content://com.android.externalstorage.documents/tree/primary%3AMusic',
      );
      final safApi = _FakeSafHostApi()..nextFd = 123;
      ScopedFileAccess.setBackendForTest(
        AndroidScopedFileAccessBackend(safApi: safApi, grantStore: store),
      );
      configureFlutterTaglibFileAccess(force: true);
      taglib.TagLibFile.isAndroidOverride = true;

      final resolvedMap = await taglib.TagLibFile.resolveBatchReadableUris(
        <String>['/storage/emulated/0/Music/track.flac'],
      );
      expect(
        resolvedMap?['/storage/emulated/0/Music/track.flac'],
        'content://com.android.externalstorage.documents/tree/primary%3AMusic/document/primary%3AMusic%2Ftrack.flac',
      );

      final fd = await taglib.TagLibFile.openAndroidFileDescriptorForTest(
        '/storage/emulated/0/Music/track.flac',
        mode: 'r',
      );
      expect(fd, 123);
    });

    test('writing a year only does not also persist a duplicate DATE field', () async {
      final source = File(
        'flutter_taglib/test/assets/01 TempleOS Hymn Risen (Remix).mp3',
      );
      final target = File('${tempDir.path}/year_only.mp3');
      source.copySync(target.path);

      final success = await updateTrackMetadataWithFlutterTaglib(
        path: target.path,
        metadata: const <String, Object?>{
          'year': 2023,
          'clearBeforeWrite': true,
        },
      );

      expect(success, isTrue);

      final file = taglib.TagLibFile.open(target.path);
      expect(file, isNotNull);
      expect(file!.properties[taglib.TagProperties.year], equals(['2023']));
      expect(file.properties.containsKey(taglib.TagProperties.date), isFalse);
      file.close();
    });

    test('getAudioDetailsWithFlutterTaglib extracts bitDepth correctly', () async {
      final flacDetails = await getAudioDetailsWithFlutterTaglib(
        path: 'flutter_taglib/test/assets/01 TempleOS Hymn Risen (Remix).flac',
      );
      expect(flacDetails.bitDepth, equals(16));
      expect(flacDetails.formatName, equals('flac'));

      final mp3Details = await getAudioDetailsWithFlutterTaglib(
        path: 'flutter_taglib/test/assets/01 TempleOS Hymn Risen (Remix).mp3',
      );
      expect(mp3Details.bitDepth, isNull);
      expect(mp3Details.formatName, equals('mp3'));
    });
  });
}
