import 'dart:async';
import 'dart:io';

import 'package:get/get.dart';
import 'package:jhentai/src/extension/list_extension.dart';
import 'package:jhentai/src/service/gallery_download/gallery_download_service.dart';
import 'package:jhentai/src/utils/file_util.dart';
import 'package:path/path.dart';

import '../model/gallery_image.dart';
import '../pages/download/grid/mixin/grid_download_page_service_mixin.dart';
import '../setting/download_setting.dart';
import 'jh_service.dart';
import 'path_service.dart';
import 'log.dart';
import '../widget/loading_state_indicator.dart';
import 'archive_download_service.dart';
import 'local_archive/local_archive_gallery.dart';
import 'local_archive/local_archive_service.dart';

/// Load galleries in download directory but is not downloaded by JHenTai
LocalGalleryService localGalleryService = LocalGalleryService();

class LocalGalleryService extends GetxController with GridBasePageServiceMixin, JHLifeCircleBeanErrorCatch implements JHLifeCircleBean {
  static const String rootPath = '';

  LoadingState loadingState = LoadingState.idle;

  List<LocalGallery> allGalleries = [];
  Map<String, List<LocalGallery>> path2GalleryDir = {};
  Map<String, List<String>> path2SubDir = {};

  /// Comic archives (`.zip` / `.cbz`) found next to gallery directories.
  List<LocalArchiveGallery> allArchives = [];
  Map<String, List<LocalArchiveGallery>> path2ArchiveFile = {};

  Map<int, LocalGallery> gid2EHViewerGallery = {};

  List<String> get rootDirectories => path2SubDir[rootPath] ?? [];

  @override
  Future<void> doInitBean() async {
    Get.put(this, permanent: true);

    await refreshLocalGalleries();
  }

  @override
  Future<void> doAfterBeanReady() async {}

  Future<void> refreshLocalGalleries() {
    if (loadingState == LoadingState.loading) {
      return Future.value();
    }
    loadingState = LoadingState.loading;

    int preCount = allGalleries.length;

    allGalleries.clear();
    path2GalleryDir.clear();
    path2SubDir.clear();
    allArchives.clear();
    path2ArchiveFile.clear();
    update([galleryCountChangedId]);

    DateTime start = DateTime.now();
    return _loadGalleriesFromDisk().whenComplete(() {
      log.info(
        'Refresh local galleries, preCount:$preCount, newCount: ${allGalleries.length}, archiveCount: ${allArchives.length}, timeCost: ${DateTime.now().difference(start).inMilliseconds}ms',
      );
      loadingState = LoadingState.success;
      update([galleryCountChangedId]);
    });
  }

  List<GalleryImage> getGalleryImages(LocalGallery gallery) {
    List<File> imageFiles = Directory(gallery.path).listSync().whereType<File>().where((image) => FileUtil.isImageExtension(image.path)).toList()
      ..sort(FileUtil.naturalCompareFile);

    return imageFiles
        .map(
          (file) => GalleryImage(
            url: '',
            path: relative(file.path, from: pathService.getVisibleDir().path),
            downloadStatus: DownloadStatus.downloaded,
          ),
        )
        .toList();
  }

  void deleteGallery(LocalGallery gallery, String parentPath) {
    log.info('Delete local gallery: ${gallery.title}');

    Directory dir = Directory(gallery.path);

    List<File> allFiles = dir.listSync().whereType<File>().toList();
    List<File> imageFiles = dir.listSync().whereType<File>().where((image) => FileUtil.isImageExtension(image.path)).toList();
    if (allFiles.length == imageFiles.length) {
      dir.delete(recursive: true).catchError((e) {
        log.error('Delete local gallery error!', e);
        log.uploadError(e);
      });
    } else {
      for (File file in imageFiles) {
        file.delete().catchError((e) {
          log.error('Delete local gallery error!', e);
          log.uploadError(e);
        });
      }
    }

    allGalleries.removeWhere((g) => g.title == gallery.title);
    path2GalleryDir[parentPath]?.removeWhere((g) => g.title == gallery.title);

    update([galleryCountChangedId]);
  }

  Future<void> _loadGalleriesFromDisk() {
    List<Future> futures = downloadSetting.extraGalleryScanPath.map((path) => _parseDirectory(Directory(path), true)).toList();

    return Future.wait(futures).onError((error, stackTrace) {
      log.error('_loadGalleriesFromDisk failed, path: ${downloadSetting.extraGalleryScanPath}', error, stackTrace);
      return [];
    }).whenComplete(() {
      allGalleries.sort((a, b) => FileUtil.naturalCompare(a.title, b.title));
      for (List<LocalGallery> dirs in path2GalleryDir.values) {
        dirs.sort((a, b) => FileUtil.naturalCompare(a.title, b.title));
      }
      allArchives.sort((a, b) => FileUtil.naturalCompare(a.title, b.title));
      for (List<LocalArchiveGallery> archives in path2ArchiveFile.values) {
        archives.sort((a, b) => FileUtil.naturalCompare(a.title, b.title));
      }

      /// Covers are extracted asynchronously so scanning never blocks on
      /// decompression. The grid registers its cache eagerly (file exists
      /// check only) and the cover widget fills in once extraction lands.
      _prepareArchiveCovers();
    });
  }

  /// Extracts archive covers / page lists in the background.
  Future<void> _prepareArchiveCovers() async {
    final List<LocalArchiveGallery> archives = List<LocalArchiveGallery>.from(allArchives);
    if (archives.isEmpty) {
      /// No archives left: drop any extraction cache from previously scanned
      /// archives so deleted `.zip` / `.cbz` files do not leak disk space.
      await localArchiveService.pruneCache(const {});
      return;
    }

    final Set<String> validKeys = archives.map((archive) => archive.cacheKey).toSet();
    await localArchiveService.pruneCache(validKeys);

    for (final LocalArchiveGallery archive in archives) {
      try {
        final GalleryImage? cover = await localArchiveService.extractCover(archive);
        if (cover == null) {
          archive.error = 'emptyArchive';
          continue;
        }
        archive.cover = cover;
      } on Object catch (e, s) {
        archive.error = e.toString();
        log.error('Parse local archive failed: ${archive.path}', e, s);
      }

      if (isClosed) {
        return;
      }

      /// Repaint incrementally so covers appear as they are extracted instead
      /// of waiting for the whole (potentially huge) scan to finish.
      update([galleryCountChangedId]);
    }
  }

  /// Removes an archive from the in-memory lists and deletes its file.
  void deleteArchive(LocalArchiveGallery archive, String parentPath) {
    log.info('Delete local archive: ${archive.title}');

    File(archive.path).delete().catchError((e) {
      log.error('Delete local archive error!', e);
      log.uploadError(e);
    });

    localArchiveService.deleteCache(archive);

    allArchives.removeWhere((a) => a.path == archive.path);
    path2ArchiveFile[parentPath]?.removeWhere((a) => a.path == archive.path);

    update([galleryCountChangedId]);
  }

  Future<LocalGalleryParseResult> _parseDirectory(Directory directory, bool isRootDir) {
    Completer<LocalGalleryParseResult> completer = Completer();
    LocalGalleryParseResult result = LocalGalleryParseResult();

    Future<bool> future = directory.exists();

    /// skip if it is JHenTai gallery directory -> metadata file exists
    future = future.then<bool>((success) {
      if (success) {
        return File(join(directory.path, GalleryDownloadService.metadataFileName)).exists().then((value) => !value);
      } else {
        completer.isCompleted ? null : completer.complete(result);
        return false;
      }
    }).catchError((e, stack) {
      completer.isCompleted ? null : completer.completeError(e, stack);
      return false;
    });

    future = future.then<bool>((success) {
      if (success) {
        return File(join(directory.path, ArchiveDownloadService.metadataFileName)).exists().then((value) => !value);
      } else {
        completer.isCompleted ? null : completer.complete(result);
        return false;
      }
    }).catchError((e, stack) {
      completer.isCompleted ? null : completer.completeError(e, stack);
      return false;
    });

    /// recursively list all files in directory
    future = future.then<bool>((success) {
      if (success) {
        List<Future> subFutures = [];
        List<File> images = [];
        List<File> archives = [];
        String parentPath = isRootDir ? rootPath : directory.parent.path;

        directory.list().listen(
          (entity) {
            if (entity is File && FileUtil.isImageExtension(entity.path) && result.isLegalGalleryDir == false) {
              result.isLegalGalleryDir = true;
              images.add(entity);
            } else if (entity is File && LocalArchiveGallery.isArchivePath(entity.path)) {
              result.hasArchive = true;
              archives.add(entity);
            } else if (entity is Directory) {
              subFutures.add(
                _parseDirectory(entity, false).then((subResult) {
                  if (subResult.isLegalGalleryDir || subResult.isLegalNestedGalleryDir || subResult.hasArchive) {
                    result.isLegalNestedGalleryDir = true;
                    (path2SubDir[parentPath] ??= []).addIfNotExists(directory.path);
                    path2SubDir[parentPath]!.sort((a, b) => FileUtil.naturalCompare(basenameWithoutExtension(a), basenameWithoutExtension(b)));
                  }
                }),
              );
            }
          },
          onDone: () {
            if (result.isLegalGalleryDir) {
              images.sort(FileUtil.naturalCompareFile);
              _initGalleryInfoInMemory(directory, images[0], parentPath);
            }

            for (final File archive in archives) {
              _initArchiveInfoInMemory(archive, parentPath);
            }

            Future.wait(subFutures).then((_) {
              completer.isCompleted ? null : completer.complete(result);
            });
          },
          onError: completer.completeError,
        );
      } else {
        completer.isCompleted ? null : completer.complete(result);
      }
      return success;
    }).catchError((e, stack) {
      completer.isCompleted ? null : completer.completeError(e, stack);
      return false;
    });

    return completer.future;
  }

  void _initGalleryInfoInMemory(Directory galleryDir, File coverImage, String parentPath) {
    LocalGallery gallery = LocalGallery(
      title: basename(galleryDir.path),
      path: galleryDir.path,
      cover: GalleryImage(
        url: '',
        path: relative(coverImage.path, from: pathService.getVisibleDir().path),
        downloadStatus: DownloadStatus.downloaded,
      ),
    );

    allGalleries.add(gallery);
    (path2GalleryDir[parentPath] ??= []).add(gallery);
  }

  void _initArchiveInfoInMemory(File archiveFile, String parentPath) {
    final LocalArchiveGallery archive = LocalArchiveGallery(
      title: basenameWithoutExtension(archiveFile.path),
      path: archiveFile.path,
      cover: GalleryImage(
        url: '',
        path: null,
        downloadStatus: DownloadStatus.downloaded,
      ),
    );

    allArchives.add(archive);
    (path2ArchiveFile[parentPath] ??= []).add(archive);
  }
}

class LocalGallery {
  String title;
  String path;
  GalleryImage cover;

  LocalGallery({required this.title, required this.path, required this.cover});
}

class LocalGalleryParseResult {
  /// has images
  bool isLegalGalleryDir = false;

  /// has subDirectory that has images
  bool isLegalNestedGalleryDir = false;

  /// has a comic archive (.zip / .cbz) directly inside
  bool hasArchive = false;
}
