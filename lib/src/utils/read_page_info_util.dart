import 'package:collection/collection.dart';

import '../database/database.dart';
import '../enum/config_enum.dart';
import '../model/gallery_image.dart';
import '../model/read_page_info.dart';
import '../service/archive_download_service.dart';
import '../service/gallery_download/gallery_download_service.dart';
import '../service/local_config_service.dart';
import '../service/local_archive/local_archive_gallery.dart';
import '../service/local_archive/local_archive_service.dart';
import '../service/local_gallery_service.dart';
import '../service/read_progress_service.dart';
import '../service/super_resolution_service.dart';
import '../setting/read_setting.dart';
import 'convert_util.dart';

/// Build [ReadPageInfo] for galleries in download page, which can switch to the previous or next gallery in read page.
///
/// [initialIndex] defaults to the read progress recorded before.

Future<ReadPageInfo> buildDownloadedGalleryReadPageInfo(GalleryDownloadInfo gallery, {int? initialIndex}) async {
  initialIndex ??= await readProgressService.getReadProgress(gallery.gid);

  /// Ensure the gallery's image list is resident before entering read
  /// page — ReadPageState's constructor reads [imageAtSync] synchronously
  /// to build the initial snapshot. If images has been evicted (gallery
  /// was fully downloaded), this reloads from DB.
  await gallery.ensureImagesLoaded();

  return ReadPageInfo(
    mode: ReadMode.downloaded,
    gid: gallery.gid,
    token: gallery.token,
    galleryTitle: gallery.title,
    galleryUrl: gallery.galleryUrl,
    initialIndex: initialIndex,
    readProgressRecordStorageKey: gallery.gid.toString(),
    pageCount: gallery.pageCount,
    useSuperResolution: superResolutionService.get(gallery.gid, SuperResolutionType.gallery) != null,
    readDirection: isWebtoonGalleryFromTagString(gallery.tags) ? ReadDirection.top2bottomList : null,
    adjacentGalleryFinder: (bool next) => findAdjacentDownloadedGallery(gallery.gid, next),
  );
}

Future<ReadPageInfo> buildArchiveReadPageInfo(ArchiveDownloadedData archive, {int? initialIndex}) async {
  initialIndex ??= await readProgressService.getReadProgress(archive.gid);

  List<GalleryImage> images = await archiveDownloadService.getUnpackedImages(archive.gid);

  return ReadPageInfo(
    mode: ReadMode.archive,
    gid: archive.gid,
    galleryTitle: archive.title,
    galleryUrl: archive.galleryUrl,
    initialIndex: initialIndex,
    pageCount: images.length,
    isOriginal: archive.isOriginal,
    readProgressRecordStorageKey: archive.gid.toString(),
    images: images,
    useSuperResolution: superResolutionService.get(archive.gid, SuperResolutionType.archive) != null,
    readDirection: isWebtoonGalleryFromTagString(archive.tags) ? ReadDirection.top2bottomList : null,
    adjacentGalleryFinder: (bool next) => findAdjacentArchive(archive.gid, next),
  );
}

Future<ReadPageInfo> buildLocalGalleryReadPageInfo(LocalGallery gallery, {int? initialIndex}) async {
  if (initialIndex == null) {
    String? string = await localConfigService.read(configKey: ConfigEnum.readIndexRecord, subConfigKey: gallery.cover.path!);
    initialIndex = string == null ? 0 : (int.tryParse(string) ?? 0);
  }

  List<GalleryImage> images = localGalleryService.getGalleryImages(gallery);

  return ReadPageInfo(
    mode: ReadMode.local,
    galleryTitle: gallery.title,
    initialIndex: initialIndex,
    pageCount: images.length,
    readProgressRecordStorageKey: gallery.cover.path!,
    images: images,
    useSuperResolution: false,
    adjacentGalleryFinder: (bool next) => findAdjacentLocalGallery(gallery.path, next),
  );
}

/// Builds a read page for a `.zip` / `.cbz` archive.
///
/// Pages are extracted into the archive cache first, then presented exactly
/// like a local gallery so every existing read layout, progress recording and
/// context menu keeps working unchanged.
Future<ReadPageInfo> buildLocalArchiveReadPageInfo(LocalArchiveGallery archive, {int? initialIndex}) async {
  final String storageKey = 'archive:${archive.path}';

  if (initialIndex == null) {
    String? string = await localConfigService.read(configKey: ConfigEnum.readIndexRecord, subConfigKey: storageKey);
    initialIndex = string == null ? 0 : (int.tryParse(string) ?? 0);
  }

  List<GalleryImage> images = await localArchiveService.extractPages(archive);

  return ReadPageInfo(
    mode: ReadMode.local,
    galleryTitle: archive.title,
    initialIndex: initialIndex,
    pageCount: images.length,
    readProgressRecordStorageKey: storageKey,
    images: images,
    useSuperResolution: false,
    adjacentGalleryFinder: (bool next) => findAdjacentLocalGallery(archive.path, next),
  );
}

/// Galleries are ordered as they are displayed in download page: group by group, and continue with the adjacent group at
/// the first or last gallery of a group.
AdjacentGallery? findAdjacentDownloadedGallery(int gid, bool next) {
  Map<String, List<GalleryDownloadInfo>> group2Galleries = galleryDownloadService.galleries.groupListsBy((gallery) => gallery.group);
  List<GalleryDownloadInfo> galleries = [
    for (String group in galleryDownloadService.allGroups) ...?group2Galleries.remove(group),
    ...group2Galleries.values.flattened,
  ];

  GalleryDownloadInfo? adjacent = _findAdjacent(galleries, (gallery) => gallery.gid == gid, next);
  if (adjacent == null) {
    return null;
  }

  return AdjacentGallery(
    title: adjacent.title,
    loadReadPageInfo: () async {
      GalleryDownloadInfo? gallery = galleryDownloadService.galleryDownloadInfos[adjacent.gid];
      return gallery == null ? null : buildDownloadedGalleryReadPageInfo(gallery, initialIndex: 0);
    },
  );
}

/// Same order as [findAdjacentDownloadedGallery], archives which haven't been unpacked are skipped because they can't be read.
AdjacentGallery? findAdjacentArchive(int gid, bool next) {
  Map<String, List<ArchiveDownloadedData>> group2Archives = archiveDownloadService.archives
      .where((archive) => archive.gid == gid || archiveDownloadService.archiveDownloadInfos[archive.gid]?.archiveStatus == ArchiveStatus.completed)
      .groupListsBy((archive) => archiveDownloadService.archiveDownloadInfos[archive.gid]?.group ?? archive.groupName);
  List<ArchiveDownloadedData> archives = [
    for (String group in archiveDownloadService.allGroups) ...?group2Archives.remove(group),
    ...group2Archives.values.flattened,
  ];

  ArchiveDownloadedData? adjacent = _findAdjacent(archives, (archive) => archive.gid == gid, next);
  if (adjacent == null) {
    return null;
  }

  return AdjacentGallery(
    title: adjacent.title,
    loadReadPageInfo: () async {
      ArchiveDownloadedData? archive = archiveDownloadService.archives.firstWhereOrNull((archive) => archive.gid == adjacent.gid);
      if (archive == null || archiveDownloadService.archiveDownloadInfos[archive.gid]?.archiveStatus != ArchiveStatus.completed) {
        return null;
      }
      return buildArchiveReadPageInfo(archive, initialIndex: 0);
    },
  );
}

/// Galleries are ordered as they are displayed in download page: sub directories first, then galleries in the directory themselves.
///
/// Directory galleries and `.zip` / `.cbz` archives share this ordering so that
/// turning past the last page of one continues into the next item in the same
/// folder, regardless of which kind it is.
AdjacentGallery? findAdjacentLocalGallery(String galleryPath, bool next) {
  final _LocalEntryList entries = _collectLocalEntries();

  final int index = entries.paths.indexOf(galleryPath);
  if (index == -1) {
    return null;
  }

  final int adjacentIndex = next ? index + 1 : index - 1;
  if (adjacentIndex < 0 || adjacentIndex >= entries.entries.length) {
    return null;
  }

  final _LocalEntry adjacent = entries.entries[adjacentIndex];
  return AdjacentGallery(
    title: adjacent.title,
    loadReadPageInfo: () async {
      final ReadPageInfo readPageInfo = adjacent.isArchive
          ? await buildLocalArchiveReadPageInfo(adjacent.archive!, initialIndex: 0)
          : await buildLocalGalleryReadPageInfo(adjacent.gallery!, initialIndex: 0);
      return readPageInfo.pageCount == 0 ? null : readPageInfo;
    },
  );
}

class _LocalEntry {
  final String title;
  final String path;
  final LocalGallery? gallery;
  final LocalArchiveGallery? archive;

  const _LocalEntry({required this.title, required this.path, this.gallery, this.archive});

  bool get isArchive => archive != null;
}

class _LocalEntryList {
  final List<_LocalEntry> entries = [];
  final List<String> paths = [];
}

/// Flattens the scanned tree in display order: sub directories first, then the
/// items directly inside the directory.
_LocalEntryList _collectLocalEntries() {
  final _LocalEntryList result = _LocalEntryList();
  final Set<String> visitedDirectories = {};

  void visit(String directory) {
    if (!visitedDirectories.add(directory)) {
      return;
    }
    for (String subDirectory in localGalleryService.path2SubDir[directory] ?? const <String>[]) {
      visit(subDirectory);
    }
    for (LocalGallery gallery in localGalleryService.path2GalleryDir[directory] ?? const <LocalGallery>[]) {
      result.entries.add(_LocalEntry(title: gallery.title, path: gallery.path, gallery: gallery));
      result.paths.add(gallery.path);
    }
    for (LocalArchiveGallery archive in localGalleryService.path2ArchiveFile[directory] ?? const <LocalArchiveGallery>[]) {
      result.entries.add(_LocalEntry(title: archive.title, path: archive.path, archive: archive));
      result.paths.add(archive.path);
    }
  }

  visit(LocalGalleryService.rootPath);
  return result;
}

T? _findAdjacent<T>(List<T> items, bool Function(T) isCurrent, bool next) {
  int index = items.indexWhere(isCurrent);
  if (index == -1) {
    return null;
  }

  int adjacentIndex = next ? index + 1 : index - 1;
  return adjacentIndex < 0 || adjacentIndex >= items.length ? null : items[adjacentIndex];
}
