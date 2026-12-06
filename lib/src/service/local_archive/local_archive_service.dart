import 'dart:io';

import 'package:path/path.dart' as p;

import '../../model/gallery_image.dart';
import '../path_service.dart';
import '../log.dart';
import '../gallery_download/gallery_download_service.dart' show DownloadStatus;
import 'local_archive_gallery.dart';
import 'zip_reader.dart';

/// Extracts pages out of `.zip` / `.cbz` comic archives into a disk cache and
/// exposes them as plain files, which is what the rest of the app (and
/// [EHImage]) already knows how to read.
///
/// Design: the archive is treated like a pack of pages. The first time an
/// archive is opened its page list is read from the central directory (cheap —
/// no decompression), then every page is extracted once into
/// `{visibleDir}/archive_cache/{key}`. Later opens reuse the files when they
/// are already present and the archive has not changed.
class LocalArchiveService {
  static const String cacheDirectoryName = 'archive_cache';

  /// Upper bound for the extraction cache. Reading an archive copies its pages
  /// to disk, so an unbounded cache would eventually duplicate a whole library.
  /// When exceeded, the least recently used archive directories are deleted.
  static const int maxCacheBytes = 8 * 1024 * 1024 * 1024;

  /// Set to true if you want newly extracted pages logged individually.
  static const bool verboseLog = false;

  Directory get cacheRoot => Directory(p.join(pathService.getVisibleDir().path, cacheDirectoryName));

  /// Extracts (or reuses) every page of [gallery] and returns them as
  /// [GalleryImage]s whose `path` is relative to [pathService.getVisibleDir],
  /// matching how local gallery images are addressed everywhere else.
  ///
  /// Throws [FormatException] / [FileSystemException] when the archive is
  /// unreadable; callers surface the message via [LocalArchiveGallery.error].
  Future<List<GalleryImage>> extractPages(LocalArchiveGallery gallery) async {
    final ZipReader reader = await ZipReader.open(gallery.path);
    try {
      final List<ZipEntry> images = reader.imageEntries();
      gallery.pageCount = images.length;
      if (images.isEmpty) {
        return const [];
      }

      final Directory targetDir = Directory(p.join(cacheRoot.path, gallery.cacheKey));
      await targetDir.create(recursive: true);

      final String visibleDir = pathService.getVisibleDir().path;
      final List<GalleryImage> result = <GalleryImage>[];

      for (int i = 0; i < images.length; i++) {
        final ZipEntry entry = images[i];
        final String fileName = _pageFileName(i, entry);
        final File output = File(p.join(targetDir.path, fileName));

        /// Reuse a previously extracted page. Comparing the length is enough
        /// here because page files are named deterministically per archive and
        /// are only written after a successful full extraction.
        final bool reusable = await output.exists() && await output.length() == entry.uncompressedSize;

        if (!reusable) {
          final List<int> bytes = await reader.readEntry(entry);
          await output.writeAsBytes(bytes, flush: false);
          if (verboseLog) {
            log.debug('Extracted archive page ${entry.name} -> ${output.path}');
          }
        }

        result.add(
          GalleryImage(
            url: '',
            path: p.relative(output.path, from: visibleDir),
            downloadStatus: DownloadStatus.downloaded,
          ),
        );
      }

      return result;
    } finally {
      await reader.close();

      /// Keep the cache bounded. Runs after the current archive has been
      /// written so the archive being read is the most recently used entry and
      /// is evicted last.
      await enforceCacheLimit(keepKey: gallery.cacheKey);
    }
  }

  /// Extracts just the first page of [gallery] to serve as its cover.
  ///
  /// Returns null when the archive has no image entries.
  Future<GalleryImage?> extractCover(LocalArchiveGallery gallery) async {
    final ZipReader reader = await ZipReader.open(gallery.path);
    try {
      final List<ZipEntry> images = reader.imageEntries();
      gallery.pageCount = images.length;
      if (images.isEmpty) {
        return null;
      }

      final ZipEntry entry = images.first;
      final Directory targetDir = Directory(p.join(cacheRoot.path, gallery.cacheKey));
      await targetDir.create(recursive: true);

      final File output = File(p.join(targetDir.path, _pageFileName(0, entry)));
      if (!await output.exists()) {
        final List<int> bytes = await reader.readEntry(entry);
        await output.writeAsBytes(bytes, flush: false);
      }

      return GalleryImage(
        url: '',
        path: p.relative(output.path, from: pathService.getVisibleDir().path),
        downloadStatus: DownloadStatus.downloaded,
      );
    } finally {
      await reader.close();
    }
  }

  /// Removes the extracted cache of one archive.
  Future<void> deleteCache(LocalArchiveGallery gallery) async {
    final Directory dir = Directory(p.join(cacheRoot.path, gallery.cacheKey));
    if (await dir.exists()) {
      await dir.delete(recursive: true);
    }
  }

  /// Removes cache directories that no longer belong to any known archive.
  Future<void> pruneCache(Set<String> validKeys) async {
    final Directory root = cacheRoot;
    if (!await root.exists()) {
      return;
    }
    try {
      await for (final FileSystemEntity entity in root.list()) {
        if (entity is! Directory) {
          continue;
        }
        final String key = p.basename(entity.path);
        if (!validKeys.contains(key)) {
          await entity.delete(recursive: true);
          log.info('Pruned stale archive cache: $key');
        }
      }
    } on FileSystemException catch (e) {
      log.error('Prune archive cache failed', e);
    }
  }

  /// Deletes least recently used cache directories until the total size of the
  /// extraction cache drops below [maxCacheBytes].
  ///
  /// [keepKey] is never deleted, which protects the archive currently being
  /// read even when the cache is far over the limit.
  Future<void> enforceCacheLimit({String? keepKey}) async {
    final Directory root = cacheRoot;
    if (!await root.exists()) {
      return;
    }

    final List<_CacheEntry> entries = [];
    int total = 0;

    try {
      await for (final FileSystemEntity entity in root.list()) {
        if (entity is! Directory) {
          continue;
        }
        try {
          final int size = await _directorySize(entity);
          final FileStat stat = await entity.stat();
          entries.add(_CacheEntry(key: p.basename(entity.path), directory: entity, size: size, modified: stat.modified));
          total += size;
        } on FileSystemException catch (e) {
          log.error('Inspect archive cache entry failed: ${entity.path}', e);
        }
      }
    } on FileSystemException catch (e) {
      log.error('Enforce archive cache limit failed', e);
      return;
    }

    if (total <= maxCacheBytes) {
      return;
    }

    /// Oldest first: reading an archive rewrites its page files, so the
    /// directory's mtime reflects when it was last used.
    entries.sort((a, b) => a.modified.compareTo(b.modified));

    for (final _CacheEntry entry in entries) {
      if (total <= maxCacheBytes) {
        break;
      }
      if (entry.key == keepKey) {
        continue;
      }
      try {
        await entry.directory.delete(recursive: true);
        total -= entry.size;
        log.info('Evicted archive cache to stay under limit: ${entry.key} (${entry.size ~/ (1024 * 1024)} MB)');
      } on FileSystemException catch (e) {
        log.error('Evict archive cache failed: ${entry.key}', e);
      }
    }
  }

  Future<int> _directorySize(Directory directory) async {
    int size = 0;
    await for (final FileSystemEntity entity in directory.list(recursive: true)) {
      if (entity is File) {
        size += await entity.length();
      }
    }
    return size;
  }

  /// Builds the on-disk file name for page [index] keeping the entry's
  /// extension, so image decoders can still infer the format.
  String _pageFileName(int index, ZipEntry entry) {
    final String name = entry.name.replaceAll('\\', '/');
    final String base = p.basenameWithoutExtension(name);
    String ext = p.extension(name).toLowerCase();
    if (ext.isEmpty) {
      ext = '.jpg';
    }
    final String safeBase = base.replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]'), '_');
    return '${index.toString().padLeft(5, '0')}_${safeBase}$ext';
  }
}

LocalArchiveService localArchiveService = LocalArchiveService();

/// One directory of the extraction cache, used by [LocalArchiveService.enforceCacheLimit].
class _CacheEntry {
  final String key;
  final Directory directory;
  final int size;
  final DateTime modified;

  const _CacheEntry({required this.key, required this.directory, required this.size, required this.modified});
}
