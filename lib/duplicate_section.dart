import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:path/path.dart' as p;

import 'duplicate_finder.dart';
import 'duplicate_provider.dart';
import 'duplicate_tree.dart';
import 'photo_metadata.dart';
import 'transfer_provider.dart';

/// 垃圾桶的叫法（Windows 是資源回收筒）。
String get trashName => Platform.isWindows ? '資源回收筒' : '垃圾桶';

/// 主畫面最下方的「找重複檔案」區塊，預設收合。
class DuplicateSection extends ConsumerWidget {
  const DuplicateSection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final expanded = ref.watch(duplicateSectionExpandedProvider);
    if (!expanded) return const _CollapsedTile();
    return const _ExpandedPanel();
  }
}

class _CollapsedTile extends ConsumerWidget {
  const _CollapsedTile();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final summary = ref.watch(duplicateProvider.select((s) => s.lastSummary));
    return Material(
      color: Colors.white,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(color: Colors.indigo.shade100),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: () =>
            ref.read(duplicateSectionExpandedProvider.notifier).value = true,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          child: Row(
            children: [
              Icon(Icons.copy_all_outlined, color: Colors.blue.shade700),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      '找重複檔案',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    Text(
                      summary == null
                          ? '找出內容完全相同的照片和影片，移到$trashName'
                          : '上次：$summary',
                      style: TextStyle(
                        fontSize: 12,
                        color: Colors.grey.shade700,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              Icon(Icons.expand_more, color: Colors.grey.shade700),
            ],
          ),
        ),
      ),
    );
  }
}

class _ExpandedPanel extends ConsumerWidget {
  const _ExpandedPanel();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(duplicateProvider);
    final notifier = ref.read(duplicateProvider.notifier);
    // 監控、轉移狀態或目標資料夾變了要重新判斷能不能掃
    ref.watch(monitoringProvider);
    ref.watch(queueSizeProvider);
    ref.watch(targetPathProvider);
    final blocked = notifier.scanBlockedReason();
    final result = state.result;
    final rows = visibleRows(state.tree, state.expanded, state.shown);

    return Container(
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: Colors.indigo.shade100),
      ),
      child: Column(
        children: [
          // 標題列
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 6, 6, 6),
            child: Row(
              children: [
                Icon(Icons.copy_all_outlined, color: Colors.blue.shade700),
                const SizedBox(width: 10),
                const Expanded(
                  child: Text(
                    '找重複檔案',
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                  ),
                ),
                if (state.phase == DuplicatePhase.scanning)
                  OutlinedButton(
                    onPressed: notifier.cancelScan,
                    child: const Text('取消掃描'),
                  )
                else
                  OutlinedButton(
                    onPressed: (blocked == null && !state.isBusy)
                        ? () => notifier.startScan()
                        : null,
                    child: Text(result == null ? '開始掃描' : '重新掃描'),
                  ),
                IconButton(
                  tooltip: '收合區塊',
                  icon: const Icon(Icons.expand_less),
                  onPressed: () =>
                      ref
                              .read(duplicateSectionExpandedProvider.notifier)
                              .value =
                          false,
                ),
              ],
            ),
          ),
          const Divider(height: 1),
          Expanded(
            child: CustomScrollView(
              slivers: [
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(14, 10, 14, 6),
                  sliver: SliverList.list(
                    children: [
                      _RootSelector(state: state),
                      if (blocked != null && !state.isBusy) ...[
                        const SizedBox(height: 8),
                        _Notice(text: blocked),
                      ],
                      if (state.phase == DuplicatePhase.scanning &&
                          state.progress != null) ...[
                        const SizedBox(height: 10),
                        _ScanProgressView(progress: state.progress!),
                      ],
                      if (state.phase == DuplicatePhase.deleting &&
                          state.trashProgress != null) ...[
                        const SizedBox(height: 10),
                        _TrashProgressView(progress: state.trashProgress!),
                      ],
                      if (state.lastTrash != null) ...[
                        const SizedBox(height: 10),
                        _TrashReportView(report: state.lastTrash!),
                      ],
                      if (result != null) ...[
                        const SizedBox(height: 10),
                        _ResultHeader(state: state),
                      ],
                    ],
                  ),
                ),
                if (result != null && rows.isNotEmpty)
                  SliverPadding(
                    padding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
                    sliver: SliverList.builder(
                      itemCount: rows.length,
                      itemBuilder: (context, i) =>
                          _TreeRowView(row: rows[i], root: result.root),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _RootSelector extends ConsumerWidget {
  final DuplicateState state;
  const _RootSelector({required this.state});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final notifier = ref.read(duplicateProvider.notifier);
    final root = notifier.effectiveRoot;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '掃描資料夾（預設＝目標資料夾，含子資料夾）',
          style: TextStyle(fontSize: 12, color: Colors.grey.shade700),
        ),
        const SizedBox(height: 4),
        Row(
          children: [
            Expanded(
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: Colors.grey.shade50,
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(color: Colors.grey.shade300),
                ),
                child: Text(
                  root ?? '尚未選擇',
                  style: TextStyle(
                    fontSize: 13,
                    color: root == null ? Colors.grey : Colors.black87,
                  ),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
            const SizedBox(width: 8),
            OutlinedButton(
              onPressed: state.isBusy
                  ? null
                  : () async {
                      final picked = await FilePicker.platform.getDirectoryPath(
                        dialogTitle: '選擇要掃描的資料夾',
                      );
                      if (picked != null) notifier.setScanRoot(picked);
                    },
              child: const Text('選擇'),
            ),
            if (state.scanRoot != null)
              TextButton(
                onPressed: state.isBusy
                    ? null
                    : () => notifier.setScanRoot(null),
                child: const Text('改回目標資料夾'),
              ),
          ],
        ),
      ],
    );
  }
}

class _Notice extends StatelessWidget {
  final String text;
  const _Notice({required this.text});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: Colors.amber.shade50,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: Colors.amber.shade200),
      ),
      child: Text(
        text,
        style: TextStyle(fontSize: 12, color: Colors.brown.shade700),
      ),
    );
  }
}

class _ScanProgressView extends StatelessWidget {
  final ScanProgress progress;
  const _ScanProgressView({required this.progress});

  @override
  Widget build(BuildContext context) {
    final listingDone = progress.stage == ScanStage.hashing;
    final ratio = progress.hashTotal == 0
        ? null
        : progress.hashDone / progress.hashTotal;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                '列出檔案 ${formatCount(progress.listed)}・'
                '索引已有 ${formatCount(progress.alreadyIndexed)}',
                style: const TextStyle(fontSize: 13),
              ),
            ),
            Text(
              listingDone ? '完成' : '進行中…',
              style: TextStyle(
                fontSize: 13,
                color: listingDone ? Colors.green.shade800 : Colors.grey,
              ),
            ),
          ],
        ),
        if (listingDone) ...[
          const SizedBox(height: 4),
          Row(
            children: [
              Expanded(
                child: Text(
                  '比對內容中… ${formatCount(progress.hashDone)} / '
                  '${formatCount(progress.hashTotal)}',
                  style: const TextStyle(fontSize: 13),
                ),
              ),
              if (ratio != null)
                Text(
                  '${(ratio * 100).toStringAsFixed(0)}%',
                  style: TextStyle(fontSize: 13, color: Colors.grey.shade700),
                ),
            ],
          ),
        ],
        const SizedBox(height: 6),
        ClipRRect(
          borderRadius: BorderRadius.circular(4),
          child: LinearProgressIndicator(
            value: listingDone ? (ratio ?? 1) : null,
            minHeight: 6,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          '只算新增或改過的檔案；大小相同才讀開頭結尾，再相同才算完整 SHA-256',
          style: TextStyle(fontSize: 12, color: Colors.grey.shade600),
        ),
      ],
    );
  }
}

class _TrashProgressView extends StatelessWidget {
  final (int, int) progress;
  const _TrashProgressView({required this.progress});

  @override
  Widget build(BuildContext context) {
    final (done, total) = progress;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '移到$trashName中… ${formatCount(done)} / ${formatCount(total)}',
          style: const TextStyle(fontSize: 13),
        ),
        const SizedBox(height: 6),
        LinearProgressIndicator(
          value: total == 0 ? null : done / total,
          minHeight: 6,
        ),
      ],
    );
  }
}

class _TrashReportView extends ConsumerWidget {
  final TrashReport report;
  const _TrashReportView({required this.report});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final skipped = report.skipped;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.green.shade50,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: Colors.green.shade200),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.check_circle_outline, color: Colors.green.shade800),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '已移到$trashName ${formatCount(report.trashed.length)} 份，'
                  '釋放 ${formatBytes(report.freedBytes)}',
                  style: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              IconButton(
                tooltip: '關閉',
                icon: const Icon(Icons.close, size: 18),
                onPressed: () =>
                    ref.read(duplicateProvider.notifier).dismissTrashReport(),
              ),
            ],
          ),
          if (skipped.isNotEmpty) ...[
            const SizedBox(height: 6),
            _Notice(
              text: [
                '${skipped.length} 份跳過：',
                for (final s in skipped.take(50)) '${s.path}（${s.reason}）',
                if (skipped.length > 50) '…另外 ${skipped.length - 50} 份見轉移日誌',
              ].join('\n'),
            ),
          ],
          const SizedBox(height: 4),
          Text(
            '要復原可以到$trashName放回原處。每份都寫進轉移日誌。',
            style: TextStyle(fontSize: 12, color: Colors.grey.shade700),
          ),
        ],
      ),
    );
  }
}

class _ResultHeader extends ConsumerWidget {
  final DuplicateState state;
  const _ResultHeader({required this.state});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final result = state.result!;
    final tree = state.tree;
    final notifier = ref.read(duplicateProvider.notifier);
    final time = DateFormat('MM/dd HH:mm').format(result.finishedAt);
    final newly = result.scanned - result.alreadyIndexed;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '${result.root}・${formatCount(result.scanned)} 個檔案'
          '（索引已有 ${formatCount(result.alreadyIndexed)}，'
          '新增或改過 ${formatCount(newly)}，這次算了 ${formatCount(result.newlyHashed)} 份）・$time',
          style: TextStyle(fontSize: 12, color: Colors.grey.shade700),
        ),
        const SizedBox(height: 10),
        if (tree.totalCount == 0)
          Row(
            children: [
              Icon(Icons.check_circle_outline, color: Colors.green.shade800),
              const SizedBox(width: 8),
              Text(
                '${formatCount(result.scanned)} 個檔案都沒有重複',
                style: const TextStyle(fontSize: 14),
              ),
            ],
          )
        else ...[
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: BoxDecoration(
              color: Colors.blue.shade50,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: Colors.blue.shade100),
            ),
            child: Row(
              children: [
                _Stat(value: '${tree.folderCount} 個', label: '資料夾有重複'),
                const SizedBox(width: 24),
                _Stat(
                  value: '${formatCount(tree.totalCount)} 份',
                  label: '會被刪除',
                ),
                const SizedBox(width: 24),
                _Stat(value: formatBytes(tree.totalBytes), label: '可釋放空間'),
                const Spacer(),
                FilledButton.icon(
                  style: FilledButton.styleFrom(
                    backgroundColor: Colors.red.shade700,
                  ),
                  onPressed: state.isBusy
                      ? null
                      : () => confirmAndTrash(
                          context,
                          ref,
                          title: '全部移到$trashName',
                          items: tree.top.expand((n) => n.allItems).toList(),
                          wholeFolder: false,
                        ),
                  icon: const Icon(Icons.delete_outline, size: 18),
                  label: Text('全部移到$trashName'),
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              const Text('排序', style: TextStyle(fontSize: 13)),
              const SizedBox(width: 8),
              ChoiceChip(
                label: const Text('可省空間'),
                selected: state.sort == FolderSort.bySize,
                onSelected: (_) => notifier.setSort(FolderSort.bySize),
              ),
              const SizedBox(width: 6),
              ChoiceChip(
                label: const Text('路徑'),
                selected: state.sort == FolderSort.byPath,
                onSelected: (_) => notifier.setSort(FolderSort.byPath),
              ),
              const Spacer(),
              TextButton(
                onPressed: state.expanded.isEmpty ? null : notifier.collapseAll,
                child: const Text('全部收合'),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            '點檔案可改成保留那份；同一組一定留 1 份。',
            style: TextStyle(fontSize: 12, color: Colors.grey.shade600),
          ),
          const SizedBox(height: 6),
        ],
      ],
    );
  }
}

class _Stat extends StatelessWidget {
  final String value;
  final String label;
  const _Stat({required this.value, required this.label});

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          value,
          style: TextStyle(
            fontSize: 20,
            fontWeight: FontWeight.w700,
            color: Colors.blue.shade900,
          ),
        ),
        Text(label, style: const TextStyle(fontSize: 12)),
      ],
    );
  }
}

class _TreeRowView extends ConsumerWidget {
  final TreeRow row;
  final String root;
  const _TreeRowView({required this.row, required this.root});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final notifier = ref.read(duplicateProvider.notifier);
    final busy = ref.watch(duplicateProvider.select((s) => s.isBusy));
    final indent = 4.0 + row.depth * 24;
    final node = row.node;
    final border = Border(bottom: BorderSide(color: Colors.grey.shade200));

    switch (row.kind) {
      case TreeRowKind.folder:
        final open = ref.watch(
          duplicateProvider.select((s) => s.expanded.contains(node.key)),
        );
        return Container(
          decoration: BoxDecoration(border: border),
          padding: EdgeInsets.only(left: indent, right: 4),
          constraints: const BoxConstraints(minHeight: 44),
          child: InkWell(
            onTap: () => notifier.toggleFolder(node.key),
            child: Row(
              children: [
                AnimatedRotation(
                  turns: open ? 0.25 : 0,
                  duration: const Duration(milliseconds: 120),
                  child: const Icon(Icons.chevron_right, size: 20),
                ),
                Icon(
                  Icons.folder_outlined,
                  size: 18,
                  color: Colors.blue.shade700,
                ),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    node.name,
                    style: const TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (node.whole) ...[
                  const SizedBox(width: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.amber.shade100,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      '整個資料夾都有別份',
                      style: TextStyle(
                        fontSize: 11,
                        color: Colors.brown.shade700,
                      ),
                    ),
                  ),
                ],
                const Spacer(),
                Text(
                  '${formatCount(node.count)} 份・${formatBytes(node.bytes)}',
                  style: const TextStyle(fontSize: 13),
                ),
                const SizedBox(width: 8),
                OutlinedButton(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: Colors.red.shade700,
                    side: BorderSide(color: Colors.red.shade200),
                    visualDensity: VisualDensity.compact,
                  ),
                  onPressed: busy
                      ? null
                      : () => confirmAndTrash(
                          context,
                          ref,
                          title: '移到$trashName：${_relative(node.path, root)}',
                          items: node.allItems,
                          wholeFolder: node.whole,
                        ),
                  child: Text(
                    '移到$trashName',
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
              ],
            ),
          ),
        );
      case TreeRowKind.file:
        final item = row.item!;
        return Tooltip(
          message: '點一下改成保留這份',
          waitDuration: const Duration(milliseconds: 600),
          child: InkWell(
            onTap: busy ? null : () => notifier.keepThis(item.file.path),
            child: Container(
              decoration: BoxDecoration(
                color: Colors.grey.shade50,
                border: border,
              ),
              padding: EdgeInsets.only(left: indent + 8, right: 8),
              constraints: const BoxConstraints(minHeight: 34),
              child: Row(
                children: [
                  Icon(
                    isVideoPath(item.file.path)
                        ? Icons.videocam_outlined
                        : Icons.image_outlined,
                    size: 18,
                    color: Colors.blueGrey,
                  ),
                  const SizedBox(width: 8),
                  SizedBox(
                    width: 180,
                    child: Text(
                      p.basename(item.file.path),
                      style: const TextStyle(
                        fontSize: 12,
                        fontFamily: 'monospace',
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  Expanded(
                    child: Text(
                      '保留的那份：${_relative(item.keep.path, root)}',
                      style: TextStyle(
                        fontSize: 12,
                        color: Colors.grey.shade700,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    formatBytes(item.file.size),
                    style: const TextStyle(fontSize: 12),
                  ),
                ],
              ),
            ),
          ),
        );
      case TreeRowKind.more:
        return Container(
          decoration: BoxDecoration(color: Colors.grey.shade50, border: border),
          padding: EdgeInsets.only(left: indent),
          alignment: Alignment.centerLeft,
          child: TextButton(
            onPressed: () => notifier.showMore(node.key),
            child: Text(
              '再顯示 $pageSize 份（共 ${formatCount(node.files.length)}）',
              style: const TextStyle(fontSize: 12),
            ),
          ),
        );
    }
  }
}

String _relative(String path, String root) {
  if (p.equals(path, root)) return p.basename(root);
  return p.isWithin(root, path) ? p.relative(path, from: root) : path;
}

/// 先跳確認視窗（份數、可釋放空間），確定後移到垃圾桶。
Future<void> confirmAndTrash(
  BuildContext context,
  WidgetRef ref, {
  required String title,
  required List<DeleteItem> items,
  required bool wholeFolder,
}) async {
  if (items.isEmpty) return;
  var bytes = 0;
  for (final item in items) {
    bytes += item.file.size;
  }
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(title),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '${wholeFolder ? '這個資料夾的 ' : ''}${formatCount(items.length)} 份'
            '在別處都有一份，移到$trashName可釋放 ${formatBytes(bytes)}。\n'
            '要復原可以到$trashName放回原處。',
            style: const TextStyle(height: 1.6),
          ),
          const SizedBox(height: 12),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: Colors.grey.shade100,
              borderRadius: BorderRadius.circular(8),
            ),
            child: const Text(
              '刪除前會再檢查一次，內容變了就跳過',
              style: TextStyle(fontSize: 12),
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(false),
          child: const Text('取消'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: Colors.red.shade700),
          onPressed: () => Navigator.of(ctx).pop(true),
          child: Text('移到$trashName'),
        ),
      ],
    ),
  );
  if (confirmed != true) return;
  await ref.read(duplicateProvider.notifier).trash(items);
}
