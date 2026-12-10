import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart' show databaseProvider;
import '../../core/failure.dart';
import '../../data/db/database.dart';
import '../../data/repo/ledger_queries.dart';
import '../../domain/rules/receipt_diy_rules.dart';
import '../../platform/files.dart';
import '../attachments/attachment_providers.dart'
    show billAttachmentServiceProvider;

export '../../domain/rules/receipt_diy_rules.dart';

typedef ReceiptPngCapturer = Future<Uint8List> Function(GlobalKey boundaryKey);

Future<Uint8List> captureRepaintBoundaryPng(
  GlobalKey boundaryKey, {
  double pixelRatio = 2.0,
  String notReadyMessage = '小票画布尚未就绪，请稍后重试',
  String encodeFailedMessage = '生成小票 PNG 图片失败',
}) async {
  final ctx = boundaryKey.currentContext;
  final renderObject = ctx?.findRenderObject();
  if (renderObject is! RenderRepaintBoundary) {
    throw Failure(FailureCode.storageUnavailable, notReadyMessage);
  }
  final ui.Image image = await renderObject.toImage(pixelRatio: pixelRatio);
  try {
    final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
    if (byteData == null || byteData.lengthInBytes == 0) {
      throw Failure(FailureCode.storageUnavailable, encodeFailedMessage);
    }
    return byteData.buffer.asUint8List(
      byteData.offsetInBytes,
      byteData.lengthInBytes,
    );
  } finally {
    image.dispose();
  }
}

Future<Uint8List> defaultCaptureRepaintBoundaryPng(GlobalKey boundaryKey) =>
    captureRepaintBoundaryPng(boundaryKey);

final receiptFileAccessProvider = Provider<FileAccess>(
  (ref) => const FileAccess(),
);

final receiptPngCapturerProvider = Provider<ReceiptPngCapturer>(
  (ref) => defaultCaptureRepaintBoundaryPng,
);

final annualPosterPngCapturerProvider = Provider<ReceiptPngCapturer>(
  (ref) =>
      (key) => captureRepaintBoundaryPng(
        key,
        pixelRatio: 2.5,
        notReadyMessage: '年度长图画布尚未就绪，请稍后重试',
        encodeFailedMessage: '生成年度长图 PNG 失败',
      ),
);

final diyToolbarConfigProvider = StreamProvider<DiyToolbarConfig>((ref) async* {
  final service = await ref.watch(billAttachmentServiceProvider.future);
  yield* service.watchDiyToolbarConfig();
});

final transferFeeChildProvider = StreamProvider.family<LedgerRecord?, String>((
  ref,
  parentRecordId,
) async* {
  final db = await ref.watch(databaseProvider.future);
  yield* LedgerQueries(db).watchFeeChildOf(parentRecordId);
});
