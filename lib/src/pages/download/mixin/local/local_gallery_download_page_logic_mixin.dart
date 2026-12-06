import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:get/get.dart';
import 'package:jhentai/src/extension/string_extension.dart';
import 'package:path/path.dart';

import '../../../../config/ui_config.dart';
import '../../../../model/read_page_info.dart';
import '../../../../routes/routes.dart';
import '../../../../service/local_archive/local_archive_gallery.dart';
import '../../../../service/local_gallery_service.dart';
import '../../../../service/log.dart';
import '../../../../service/storage_service.dart';
import '../../../../setting/read_setting.dart';
import '../../../../utils/process_util.dart';
import '../../../../utils/read_page_info_util.dart';
import '../../../../utils/route_util.dart' as route;
import '../../../../utils/toast_util.dart';
import '../../../../widget/eh_alert_dialog.dart';
import '../../../../widget/eh_context_menu.dart';
import '../../../../widget/loading_state_indicator.dart';

mixin LocalGalleryDownloadPageLogicMixin on GetxController {
  final String bodyId = 'bodyId';

  String get currentPath;

  set currentPath(String value);

  bool get isAtRootPath => currentPath == LocalGalleryService.rootPath;

  int computeItemCount() {
    if (isAtRootPath) {
      return localGalleryService.rootDirectories.length;
    }
    return (localGalleryService.path2GalleryDir[currentPath]?.length ?? 0) +
        (localGalleryService.path2ArchiveFile[currentPath]?.length ?? 0) +
        (localGalleryService.path2SubDir[currentPath]?.length ?? 0) +
        1;
  }

  int computeCurrentDirectoryCount() {
    if (isAtRootPath) {
      return localGalleryService.rootDirectories.length;
    }

    return localGalleryService.path2SubDir[currentPath]?.length ?? 0;
  }

  String computeChildPath(int index) {
    if (isAtRootPath) {
      return localGalleryService.rootDirectories[index];
    }

    return localGalleryService.path2SubDir[currentPath]![index];
  }

  Future<void> handleRemoveItem(LocalGallery gallery) async {
    bool? result = await Get.dialog(EHDialog(title: 'deleteLocalGalleryHint'.tr + '?'));
    if (result == true) {
      doRemoveItem(gallery);
    }
  }

  Future<void> handleRemoveArchive(LocalArchiveGallery archive) async {
    bool? result = await Get.dialog(EHDialog(title: 'deleteLocalGalleryHint'.tr + '?'));
    if (result == true) {
      localGalleryService.deleteArchive(archive, currentPath);
    }
  }

  Future<void> doRemoveItem(LocalGallery gallery) async {
    update([bodyId]);
  }

  /// Opens a `.zip` / `.cbz` archive. Pages are extracted into the archive
  /// cache first, so this can throw when the archive is corrupt; the caller
  /// reports the error to the user.
  Future<void> goToArchiveReadPage(LocalArchiveGallery archive) async {
    ReadPageInfo readPageInfo;
    try {
      readPageInfo = await buildLocalArchiveReadPageInfo(archive);
    } on Object catch (e, s) {
      log.error('Open local archive failed: ${archive.path}', e, s);
      toast('${'unreadableArchive'.tr}\n${archive.title}', isShort: false);
      return;
    }

    if (readPageInfo.pageCount == 0) {
      toast('${'emptyArchive'.tr}\n${archive.title}');
      return;
    }

    route.toRoute(Routes.read, arguments: readPageInfo);
  }

  void pushRoute(String dirName) {
    currentPath = join(currentPath, dirName);
    update([bodyId]);
  }

  void backRoute() {
    if (isAtRootPath) {
      return;
    }

    if (localGalleryService.rootDirectories.contains(currentPath)) {
      currentPath = LocalGalleryService.rootPath;
    } else {
      currentPath = Directory(currentPath).parent.path;
    }

    update([bodyId]);
  }

  Future<void> goToReadPage(LocalGallery gallery) async {
    if (readSetting.useThirdPartyViewer.isTrue && readSetting.thirdPartyViewerPath.value != null) {
      openThirdPartyViewer(gallery.path);
    } else {
      route.toRoute(Routes.read, arguments: await buildLocalGalleryReadPageInfo(gallery));
    }
  }

  Future<void> handleRefreshLocalGallery() async {
    if (localGalleryService.loadingState == LoadingState.loading) {
      return;
    }

    int preCount = localGalleryService.allGalleries.length;

    localGalleryService.refreshLocalGalleries().then((_) {
      currentPath = LocalGalleryService.rootPath;
      update([bodyId]);
      toast('${'newGalleryCount'.tr}: ${localGalleryService.allGalleries.length - preCount}');
    });
  }

  void showBottomSheet(LocalGallery gallery, BuildContext context, {Offset? position}) {
    showEHContextMenu(
      context,
      position: position,
      actions: [
        EHContextMenuAction(
          text: 'delete'.tr,
          color: UIConfig.alertColor(context),
          onTap: () => handleRemoveItem(gallery),
        ),
      ],
    );
  }

  String transformDisplayPath(String path) {
    List<String> parts = path.split(separator);
    if (parts.length > 2) {
      return '.../${parts[parts.length - 2]}/${parts[parts.length - 1]}'.breakWord;
    } else {
      return path.breakWord;
    }
  }
}
