import 'dart:typed_data';
import 'package:scoped_file_access/scoped_file_access.dart';
import '../rust/api/simple_api.dart' as rust;
import '../track_artwork.dart';
import '../visualizer_player_controller.dart';

mixin TrackArtworkSupport {
  String normalizeArtworkPath(String path);

  static bool _isLocalFilePath(String path) {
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

  Future<GeneratedTrackArtwork> generateTrackArtwork({
    required String path,
    Uint8List? artworkBytes,
    required String cacheRootPath,
    required bool saveLargeArtwork,
    TrackArtworkOptions options = const TrackArtworkOptions(),
  }) async {
    await AudioCoreController.ensureRustLibInitialized();
    final normalizedPath = normalizeArtworkPath(path);
    Future<rust.TrackArtworkResult> invoke(String readablePath) =>
        rust.generateTrackArtwork(
          path: readablePath,
          artworkBytes: artworkBytes,
          cacheRootPath: normalizeArtworkPath(cacheRootPath),
          saveLargeArtwork: saveLargeArtwork,
          thumbnailSize: options.thumbnailSize,
          meshStylePreset: options.meshStylePreset.index,
          hueCohesion: options.hueCohesion,
          paletteBlurRadius: options.paletteBlurRadius,
          meshMuddyPenaltyMultiplier: options.meshMuddyPenaltyMultiplier,
          meshPopulationStrength: options.meshPopulationStrength,
          meshContrastStrength: options.meshContrastStrength,
          meshHarmonyStrength: options.meshHarmonyStrength,
          meshVibrancyStrength: options.meshVibrancyStrength,
        );

    final result = (artworkBytes == null &&
            ScopedFileAccess.usesScopedLeases &&
            _isLocalFilePath(normalizedPath))
        ? await ScopedFileAccess.withReadAccess(normalizedPath, invoke)
        : await invoke(normalizedPath);
    return GeneratedTrackArtwork.fromRust(result);
  }
}
