import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter/services.dart';
import 'package:win32/win32.dart' as win32;

/// 把一個檔案移到垃圾桶（macOS）／資源回收筒（Windows）。失敗時丟出例外。
///
/// 測試可以注入自己的版本，不碰真正的垃圾桶。
typedef TrashFunction = Future<void> Function(String path);

const _channel = MethodChannel('img_transfer/trash');

/// 預設的移到垃圾桶實作，可到垃圾桶還原。
///
/// - macOS：原生 `NSFileManager.trashItem`（見 MainFlutterWindow.swift）
/// - Windows：`SHFileOperationW` 加 `FOF_ALLOWUNDO`
///
/// 不支援的平台或失敗時丟出例外，不會改成直接刪除。
Future<void> moveToTrash(String path) async {
  if (Platform.isMacOS) {
    await _channel.invokeMethod<void>('trashItem', {'path': path});
    return;
  }
  if (Platform.isWindows) {
    _trashWindows(path);
    return;
  }
  throw UnsupportedError('這個平台不支援移到垃圾桶');
}

void _trashWindows(String path) {
  // pFrom 必須以兩個 \0 結尾
  final from = '${File(path).absolute.path}\u0000'.toNativeUtf16();
  final op = calloc<win32.SHFILEOPSTRUCT>();
  try {
    op.ref
      ..wFunc = win32.FO_DELETE
      ..pFrom = from
      ..fFlags =
          win32.FOF_ALLOWUNDO |
          win32.FOF_NOCONFIRMATION |
          win32.FOF_NOERRORUI |
          win32.FOF_SILENT;
    final result = win32.SHFileOperation(op);
    if (result != 0) {
      throw FileSystemException('移到資源回收筒失敗 (代碼 $result)', path);
    }
    if (op.ref.fAnyOperationsAborted != 0) {
      throw FileSystemException('移到資源回收筒已中止', path);
    }
  } finally {
    malloc.free(from);
    calloc.free(op);
  }
}
