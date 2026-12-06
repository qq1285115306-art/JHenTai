import 'dart:io';

import 'package:path/path.dart' as p;

import '../../model/gallery_image.dart';

/// A comic stored as a single `.zip` / `.cbz` archive that is read in place
/// instead of being unpacked into a gallery directory.
///
/// Only metadata is held in memory. Page bytes are extracted on demand by
/// [LocalArchiveService] and cached on disk.
class LocalArchiveGallery {
  /// Display title, derived from the archive's file name without extension.
  final String title;

  /// Absolute path of the archive file.
  final String path;

  /// Cover image, backed by a cached extracted page.
  GalleryImage cover;

  /// Number of image entries in the archive, 0 until the archive is scanned.
  int pageCount;

  /// Set when opening/parsing the archive failed, so the UI can show why.
  String? error;

  LocalArchiveGallery({
    required this.title,
    required this.path,
    required this.cover,
    this.pageCount = 0,
    this.error,
  });

  /// True when the path points at a supported archive file.
  static bool isArchivePath(String path) {
    final String lower = path.toLowerCase();
    return lower.endsWith('.zip') || lower.endsWith('.cbz');
  }

  /// Directory name used for this archive inside the extraction cache.
  ///
  /// Combines the file name, a hash of the full path and the archive's byte
  /// size. The size is part of the key so that replacing an archive with a
  /// different file of the same name invalidates the old extracted pages
  /// instead of silently showing stale images.
  String get cacheKey {
    final String base = p.basenameWithoutExtension(path);
    final String sanitized = base.replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]'), '_');
    final int hash = path.hashCode & 0x7FFFFFFF;

    int size = 0;
    try {
      size = File(path).lengthSync();
    } on FileSystemException {
      /// Archive disappeared or is unreadable; the size component is only used
      /// for cache identity, so 0 is a safe fallback.
      size = 0;
    }

    return '${sanitized}_${hash.toRadixString(16)}_$size';
  }
}
