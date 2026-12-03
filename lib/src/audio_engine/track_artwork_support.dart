import 'dart:typed_data';
import 'package:scoped_file_access/scoped_file_access.dart';
import '../rust/api/simple_api.dart' as rust;
import '../track_artwork.dart';
import '../visualizer_player_controller.dart';

mixin TrackArtworkSupport {
  String normalizeArtworkPath(String path);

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

    final result = artworkBytes == null
        ? await ScopedFileAccess.withReadAccess(normalizedPath, invoke)
        : await invoke(normalizedPath);
    return GeneratedTrackArtwork.fromRust(result);
  }
}
