import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import 'duplicate_finder.dart';
import 'duplicate_tree.dart';
import 'transfer_provider.dart';

const _keyLastSummary = 'duplicate_last_summary';

enum DuplicatePhase { idle, scanning, done, deleting }

class DuplicateState {
  final DuplicatePhase phase;

  /// 使用者改選的掃描資料夾；null 表示用目標資料夾。
  final String? scanRoot;
  final ScanProgress? progress;
  final DuplicateScanResult? result;
  final DuplicateTree tree;
  final FolderSort sort;
  final Set<String> expanded;
  final Map<String, int> shown;

  /// 移到垃圾桶的進度 (done, total)。
  final (int, int)? trashProgress;

  /// 上一次移到垃圾桶的結果（完成畫面用）。
  final TrashReport? lastTrash;

  /// 上次掃描的摘要（收合時顯示）。
  final String? lastSummary;

  const DuplicateState({
    this.phase = DuplicatePhase.idle,
    this.scanRoot,
    this.progress,
    this.result,
    this.tree = DuplicateTree.empty,
    this.sort = FolderSort.bySize,
    this.expanded = const {},
    this.shown = const {},
    this.trashProgress,
    this.lastTrash,
    this.lastSummary,
  });

  bool get isBusy =>
      phase == DuplicatePhase.scanning || phase == DuplicatePhase.deleting;

  DuplicateState copyWith({
    DuplicatePhase? phase,
    Object? scanRoot = _unset,
    Object? progress = _unset,
    Object? result = _unset,
    DuplicateTree? tree,
    FolderSort? sort,
    Set<String>? expanded,
    Map<String, int>? shown,
    Object? trashProgress = _unset,
    Object? lastTrash = _unset,
    Object? lastSummary = _unset,
  }) => DuplicateState(
    phase: phase ?? this.phase,
    scanRoot: scanRoot == _unset ? this.scanRoot : scanRoot as String?,
    progress: progress == _unset ? this.progress : progress as ScanProgress?,
    result: result == _unset ? this.result : result as DuplicateScanResult?,
    tree: tree ?? this.tree,
    sort: sort ?? this.sort,
    expanded: expanded ?? this.expanded,
    shown: shown ?? this.shown,
    trashProgress: trashProgress == _unset
        ? this.trashProgress
        : trashProgress as (int, int)?,
    lastTrash: lastTrash == _unset ? this.lastTrash : lastTrash as TrashReport?,
    lastSummary: lastSummary == _unset
        ? this.lastSummary
        : lastSummary as String?,
  );
}

const _unset = Object();

/// 這次掃描結果累計刪了多少，寫進日誌摘要。
class _SessionTotals {
  int deleted = 0;
  int freed = 0;
  int skipped = 0;
}

class DuplicateNotifier extends StateNotifier<DuplicateState> {
  final Ref _ref;
  CancelToken? _cancel;
  _SessionTotals _totals = _SessionTotals();

  DuplicateNotifier(this._ref)
    : super(
        DuplicateState(
          lastSummary: _ref
              .read(sharedPreferencesProvider)
              .getString(_keyLastSummary),
        ),
      );

  /// 實際要掃的資料夾：使用者改選的，否則是目標資料夾。
  String? get effectiveRoot => state.scanRoot ?? _ref.read(targetPathProvider);

  /// 現在不能掃描的原因；可以掃描時回傳 null。
  String? scanBlockedReason() {
    if (_ref.read(monitoringProvider)) {
      return '監控中時「開始掃描」不能按：先停止監控，避免掃到正在寫入的檔案。';
    }
    if (_ref.read(transferProgressProvider).isTransferring ||
        _ref.read(queueSizeProvider) > 0) {
      return '轉移進行中，等轉移完成再掃描。';
    }
    final root = effectiveRoot;
    if (root == null) return '先選擇掃描資料夾（預設是目標資料夾）。';
    if (!Directory(root).existsSync()) return '掃描資料夾不存在: $root';
    return null;
  }

  void setScanRoot(String? path) {
    if (state.isBusy) return;
    state = state.copyWith(scanRoot: path);
  }

  /// 開始掃描；不能掃描時回傳原因，完成或取消回傳 null。
  Future<String?> startScan() async {
    if (state.isBusy) return '正在處理中';
    final blocked = scanBlockedReason();
    if (blocked != null) return blocked;
    final root = effectiveRoot!;

    final cancel = CancelToken();
    _cancel = cancel;
    _totals = _SessionTotals();
    state = state.copyWith(
      phase: DuplicatePhase.scanning,
      progress: const ScanProgress(stage: ScanStage.listing),
      result: null,
      tree: DuplicateTree.empty,
      expanded: const {},
      shown: const {},
      lastTrash: null,
    );
    _log('開始找重複檔案: $root');

    final finder = DuplicateFinder(_ref.read(hashIndexProvider));
    try {
      final result = await finder.scan(
        root,
        cancel: cancel,
        onLog: _log,
        onProgress: (p) {
          if (mounted) state = state.copyWith(progress: p);
        },
      );
      if (!mounted) return null;
      final tree = buildDuplicateTree(result, state.sort);
      final summary =
          '${DateFormat('MM/dd').format(result.finishedAt)}・'
          '${tree.folderCount} 個資料夾有重複，可省 ${formatBytes(tree.totalBytes)}';
      _ref.read(sharedPreferencesProvider).setString(_keyLastSummary, summary);
      state = state.copyWith(
        phase: DuplicatePhase.done,
        progress: null,
        result: result,
        tree: tree,
        lastSummary: summary,
      );
      _logSummary();
    } on ScanCancelled {
      _log('已取消掃描（已算好的 hash 留在索引，下次接著算）');
      if (mounted) {
        state = state.copyWith(phase: DuplicatePhase.idle, progress: null);
      }
    } catch (e) {
      _log('找重複檔案失敗: $e');
      if (mounted) {
        state = state.copyWith(phase: DuplicatePhase.idle, progress: null);
      }
    } finally {
      if (identical(_cancel, cancel)) _cancel = null;
    }
    return null;
  }

  void cancelScan() => _cancel?.cancel();

  void setSort(FolderSort sort) {
    final result = state.result;
    state = state.copyWith(
      sort: sort,
      tree: result == null ? null : buildDuplicateTree(result, sort),
    );
  }

  void toggleFolder(String key) {
    final expanded = {...state.expanded};
    if (!expanded.remove(key)) expanded.add(key);
    state = state.copyWith(expanded: expanded);
  }

  void collapseAll() => state = state.copyWith(expanded: const {});

  void showMore(String key) {
    final shown = {...state.shown};
    shown[key] = (shown[key] ?? pageSize) + pageSize;
    state = state.copyWith(shown: shown);
  }

  /// 改成保留 [path] 這份，原本保留的那份換成被刪除。
  void keepThis(String path) {
    final result = state.result;
    if (result == null || state.isBusy) return;
    result.setKeep(path);
    state = state.copyWith(tree: buildDuplicateTree(result, state.sort));
  }

  void dismissTrashReport() => state = state.copyWith(lastTrash: null);

  /// 把 [items] 移到垃圾桶，完成後更新結果樹。
  Future<TrashReport?> trash(List<DeleteItem> items) async {
    final result = state.result;
    if (result == null || state.isBusy || items.isEmpty) return null;
    state = state.copyWith(
      phase: DuplicatePhase.deleting,
      trashProgress: (0, items.length),
      lastTrash: null,
    );
    final finder = DuplicateFinder(_ref.read(hashIndexProvider));
    final report = await finder.trashItems(
      items,
      trash: _ref.read(trashFunctionProvider),
      onLog: _log,
      onProgress: (done, total) {
        if (mounted) state = state.copyWith(trashProgress: (done, total));
      },
    );
    result.removeDeleted(report.trashed);
    _totals
      ..deleted += report.trashed.length
      ..freed += report.freedBytes
      ..skipped += report.skipped.length;
    if (mounted) {
      state = state.copyWith(
        phase: DuplicatePhase.done,
        trashProgress: null,
        lastTrash: report,
        tree: buildDuplicateTree(result, state.sort),
      );
    }
    _logSummary();
    return report;
  }

  /// 轉移日誌的摘要：掃描檔數、新算幾份、幾個資料夾有重複、刪除份數、釋放空間、跳過數、耗時。
  void _logSummary() {
    final result = state.result;
    if (result == null) return;
    _log(
      '重複檔案摘要：掃描 ${formatCount(result.scanned)} 檔・'
      '新算 ${formatCount(result.newlyHashed)}・'
      '${state.tree.folderCount} 個資料夾有重複・'
      '刪除 ${formatCount(_totals.deleted)} 份・'
      '釋放 ${formatBytes(_totals.freed)}・'
      '跳過 ${_totals.skipped}・'
      '耗時 ${formatElapsed(result.elapsed)}',
    );
  }

  void _log(String message) {
    final time = DateFormat('HH:mm:ss').format(DateTime.now());
    _ref.read(transferLogsProvider.notifier).add('[$time] $message');
  }

  @override
  void dispose() {
    _cancel?.cancel();
    super.dispose();
  }
}

final duplicateProvider =
    StateNotifierProvider<DuplicateNotifier, DuplicateState>(
      (ref) => DuplicateNotifier(ref),
    );
