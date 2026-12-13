import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/learning_navigation.dart';
import '../../app/linkified_text.dart';
import '../../app/platform_text_menu.dart';
import '../../app/providers.dart';
import '../learning/learning_controller.dart';
import 'backup_import.dart';
import 'models.dart';

/// 闪卡首页：展示今日新卡进度、代码审查追加卡与旧卡到期数，管理卡组/卡片并支持旧 mc00Flash 备份导入。
class FlashcardsPage extends ConsumerStatefulWidget {
  const FlashcardsPage({super.key});

  @override
  ConsumerState<FlashcardsPage> createState() => _FlashcardsPageState();
}

class _FlashcardsPageState extends ConsumerState<FlashcardsPage> {
  String? _selectedDeckId;
  String _search = '';
  static const _pageSize = 40;
  int _page = 0;

  void _selectDeck(String? id) => setState(() {
    _selectedDeckId = id;
    _page = 0;
  });

  Future<void> _showCreateDeckDialog() async {
    final nameCtrl = TextEditingController();
    final descCtrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => ContentDialog(
        title: const Text('新建卡组'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextBox(
              controller: nameCtrl,
              selectionControls: platformTextSelectionControls(),
              magnifierConfiguration: platformTextMagnifierConfiguration(),
              contextMenuBuilder: platformTextContextMenuBuilder,
              placeholder: '卡组名称（如：Java 集合）',
              autofocus: true,
            ),
            const SizedBox(height: 8),
            TextBox(
              controller: descCtrl,
              selectionControls: platformTextSelectionControls(),
              magnifierConfiguration: platformTextMagnifierConfiguration(),
              contextMenuBuilder: platformTextContextMenuBuilder,
              placeholder: '说明（可选）',
            ),
          ],
        ),
        actions: [
          Button(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.of(ctx).pop(true), child: const Text('创建')),
        ],
      ),
    );
    if (mounted && ok == true && nameCtrl.text.trim().isNotEmpty) {
      final deck = ref.read(deckRepositoryProvider).createDeck(nameCtrl.text.trim(), description: descCtrl.text.trim());
      _selectDeck(deck.id);
    }
  }

  Future<void> _showEditCardDialog({String? deckId, Flashcard? existing}) async {
    final deckRepo = ref.read(deckRepositoryProvider);
    final decks = deckRepo.decks();
    var chosenDeck = existing?.deckId ?? deckId ?? decks.firstOrNull?.id;
    final baseVersion = existing == null ? 0 : deckRepo.db.serverVersionOf('card', existing.id);
    String? error;
    final frontCtrl = TextEditingController(text: existing?.front ?? '');
    final backCtrl = TextEditingController(text: existing?.back ?? '');
    final tagsCtrl = TextEditingController(text: existing?.tags.join(', ') ?? '');

    final action = await showDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(builder: (ctx, update) {
        void save(String action) {
          if (!mounted || !ctx.mounted) return;
          if (frontCtrl.text.trim().isEmpty || backCtrl.text.trim().isEmpty) {
            update(() => error = '请填写问题和答案');
            return;
          }
          if (chosenDeck != null && deckRepo.deck(chosenDeck!) == null) {
            update(() => error = '卡组已经删除，请复制输入内容后重新选择卡组');
            return;
          }
          if (existing != null && (deckRepo.db.serverVersionOf('card', existing.id) != baseVersion ||
              deckRepo.card(existing.id)?.sameContent(existing) != true)) {
            update(() => error = '卡片已修改或删除，未覆盖新版本。请复制输入内容后重新打开卡片');
            return;
          }
          chosenDeck ??= deckRepo.createDeck('默认卡组').id;
          deckRepo.saveCard(
            id: existing?.id,
            deckId: chosenDeck!,
            front: frontCtrl.text.trim(),
            back: backCtrl.text.trim(),
            tags: tagsCtrl.text.split(RegExp(r'[,，]')).map((s) => s.trim()).where((s) => s.isNotEmpty).toList(),
          );
          Navigator.of(ctx).pop(action);
        }
        return ContentDialog(
          title: Text(existing == null ? '新建闪卡' : '编辑闪卡'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (error != null) InfoBar(title: Text(error!), severity: InfoBarSeverity.warning, isLong: true),
                const Text('正面（问题）', style: TextStyle(fontSize: 13)),
                const SizedBox(height: 4),
                TextBox(
                  controller: frontCtrl,
                  selectionControls: platformTextSelectionControls(),
                  magnifierConfiguration: platformTextMagnifierConfiguration(),
                  contextMenuBuilder: platformTextContextMenuBuilder,
                  minLines: 2,
                  maxLines: 4,
                  autofocus: true,
                ),
                const SizedBox(height: 8),
                const Text('背面（答案）', style: TextStyle(fontSize: 13)),
                const SizedBox(height: 4),
                TextBox(
                  controller: backCtrl,
                  selectionControls: platformTextSelectionControls(),
                  magnifierConfiguration: platformTextMagnifierConfiguration(),
                  contextMenuBuilder: platformTextContextMenuBuilder,
                  minLines: 3,
                  maxLines: 6,
                ),
                const SizedBox(height: 8),
                const Text('标签（逗号分隔，可选）', style: TextStyle(fontSize: 13)),
                const SizedBox(height: 4),
                TextBox(
                  controller: tagsCtrl,
                  selectionControls: platformTextSelectionControls(),
                  magnifierConfiguration: platformTextMagnifierConfiguration(),
                  contextMenuBuilder: platformTextContextMenuBuilder,
                  placeholder: '如：集合, ArrayList',
                ),
              ],
            ),
          ),
          actions: [
            Button(onPressed: () => Navigator.of(ctx).pop(), child: const Text('取消')),
            if (existing == null)
              Button(onPressed: () => save('save'), child: const Text('仅保存')),
            FilledButton(
              onPressed: () => save(existing == null ? 'save_and_review' : 'save'),
              child: Text(existing == null ? '保存并立即复习' : '保存'),
            ),
          ],
        );
      }),
    );
    if (!mounted || action == null) return;
    ref.read(learningControllerProvider.notifier).refresh();
    if (action == 'save_and_review') {
      ref.read(learningNavProvider.notifier).openReview(deckId: chosenDeck, includeDeckNew: true);
    }
  }

  Future<void> _importBackup() async {
    final res = await FilePicker.pickFiles(
      dialogTitle: '选择 mc00Flash 完整备份 (.json)',
      type: FileType.custom,
      allowedExtensions: const ['json'],
    );
    if (!mounted || res == null || res.files.isEmpty || res.files.single.path == null) return;
    final db = ref.read(learningDatabaseProvider);
    final syncStatus = ref.read(syncStatusProvider);
    try {
      final jsonText = await File(res.files.single.path!).readAsString();
      if (!mounted) return;
      final plan = planBackupImport(db, jsonText);
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => ContentDialog(
          title: const Text('导入 mc00Flash 旧库备份预览'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('目标账号：${syncStatus.isBound ? (syncStatus.accountName ?? syncStatus.accountId) : '本机离线账号'}'),
              const SizedBox(height: 8),
              Text('卡组：${plan.counts['decks']} · 卡片：${plan.counts['cards']} · 排程状态：${plan.counts['reviewStates']}'),
              Text('会话：${plan.counts['sessions']} · 答题历史：${plan.counts['logs']}'),
              const SizedBox(height: 8),
              Text('将新增记录：${plan.newRecords} 条'),
              Text('内容相同跳过：${plan.duplicates} 条'),
              Text('同 ID 内容冲突（保留本机并待处理）：${plan.conflicts.length} 条'),
              if (plan.recomputedLearningKeys > 0)
                Text('按上海学习日重算的学习中卡片：${plan.recomputedLearningKeys} 张'),
            ],
          ),
          actions: [
            Button(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.of(ctx).pop(true), child: const Text('确认导入')),
          ],
        ),
      );
      if (mounted && confirmed == true) {
        final out = commitBackupImport(db, plan);
        ref.read(noticeProvider.notifier).show(
              '导入完成：新增 ${out.inserted} 条，跳过 ${out.duplicates} 条，冲突 ${out.conflicts} 条',
            );
        setState(() {});
      }
    } on BackupFormatException catch (e) {
      ref.read(noticeProvider.notifier).show(e.toString(), isError: true, title: '备份文件校验失败');
    } catch (e) {
      ref.read(noticeProvider.notifier).show('导入备份失败：$e', isError: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final stats = ref.watch(learningControllerProvider.select((s) => s.cardStats));
    final deckRepo = ref.watch(deckRepositoryProvider);
    final decks = deckRepo.decks();
    final counts = deckRepo.cardCounts();
    final cards = deckRepo.cards(deckId: _selectedDeckId, query: _search, offset: _page * _pageSize, limit: _pageSize + 1);
    final hasNext = cards.length > _pageSize;
    final syncStatus = ref.watch(syncStatusProvider);
    final theme = FluentTheme.of(context);
    final pageBg = theme.scaffoldBackgroundColor;
    final muted = theme.resources.textFillColorSecondary;

    final newTotal = stats == null || stats.newTotal == 0 ? kDailyNewCards : stats.newTotal;
    final newLearned = stats?.newLearned ?? 0;
    final extraTotal = stats?.extraTotal ?? 0;
    final extraLearned = stats?.extraLearned ?? 0;
    final oldDue = stats?.oldDue ?? 0;
    final manualNew = stats?.manualNew ?? 0;

    return ColoredBox(
      color: pageBg,
      child: PlatformSelectionArea(
        child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 28),
        children: [
          // 顶部汇总卡片：区分今日新卡、追加卡与旧卡到期
          Card(
            padding: const EdgeInsets.all(16),
            borderRadius: BorderRadius.circular(8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Wrap(
                  spacing: 12,
                  runSpacing: 8,
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('今日闪卡复习', style: theme.typography.subtitle?.copyWith(fontWeight: FontWeight.w700)),
                        const SizedBox(height: 4),
                        Text(
                          '今日新卡：$newLearned / $newTotal${stats?.batchReady == true ? '（已准备）' : '（等待准备）'}'
                          '${extraTotal > 0 ? ' · 追加卡：$extraLearned / $extraTotal' : ''}'
                          '${manualNew > 0 ? ' · 自建待学：$manualNew 张' : ''}'
                          ' · 旧卡到期：$oldDue 张',
                          style: theme.typography.body?.copyWith(fontSize: 13, color: muted),
                        ),
                      ],
                    ),
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        FilledButton(
                          onPressed: () => ref.read(learningNavProvider.notifier).openReview(),
                          child: const Text('开始今日复习'),
                        ),
                        if (syncStatus.isBound && stats?.batchReady != true)
                          Button(
                            onPressed: () => ref.read(syncControllerProvider).retryDailyCards(),
                            child: const Text('获取今日新卡'),
                          ),
                        Button(
                          onPressed: _importBackup,
                          child: const Text('导入旧库备份'),
                        ),
                      ],
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),

          // 卡组列表与操作
          Row(
            children: [
              const Text('卡组', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
              const Spacer(),
              Button(onPressed: _showCreateDeckDialog, child: const Text('新建卡组')),
              const SizedBox(width: 8),
              Button(onPressed: () => _showEditCardDialog(deckId: _selectedDeckId), child: const Text('新建闪卡')),
            ],
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              _DeckChip(
                label: '全部卡片 (${counts.values.fold(0, (a, b) => a + b)})',
                selected: _selectedDeckId == null,
                onTap: () => _selectDeck(null),
              ),
              for (final d in decks)
                _DeckChip(
                  label: '${d.name} (${counts[d.id] ?? 0})',
                  selected: _selectedDeckId == d.id,
                  onTap: () => _selectDeck(d.id),
                  onReview: () => ref.read(learningNavProvider.notifier).openReview(
                        deckId: d.id,
                        includeDeckNew: true,
                      ),
                ),
            ],
          ),
          const SizedBox(height: 12),
          TextBox(
            selectionControls: platformTextSelectionControls(),
            magnifierConfiguration: platformTextMagnifierConfiguration(),
            contextMenuBuilder: platformTextContextMenuBuilder,
            placeholder: '搜索卡片正反面或标签…',
            prefix: const Padding(
              padding: EdgeInsets.only(left: 10),
              child: Icon(FluentIcons.search, size: 14),
            ),
            onChanged: (v) => setState(() {
              _search = v;
              _page = 0;
            }),
          ),
          const SizedBox(height: 12),

          if (_page > 0 || hasNext)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: Wrap(
                spacing: 10,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Button(onPressed: _page == 0 ? null : () => setState(() => _page--), child: const Text('上一页')),
                  Text('第 ${_page + 1} 页'),
                  Button(onPressed: hasNext ? () => setState(() => _page++) : null, child: const Text('下一页')),
                ],
              ),
            ),
          if (cards.isEmpty)
            Card(
              padding: const EdgeInsets.all(24),
              borderRadius: BorderRadius.circular(8),
              child: Center(
                child: Text(
                  _page > 0 ? '本页卡片已移除，请返回上一页' : _search.isNotEmpty ? '没有匹配的卡片' : '暂无闪卡。可以导入 mc00Flash 备份、手动新建卡片，或绑定服务等待每日 04:00 新卡生成。',
                  style: theme.typography.body?.copyWith(fontSize: 13, color: muted),
                  textAlign: TextAlign.center,
                ),
              ),
            )
          else
            for (final c in cards.take(_pageSize))
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Card(
                  padding: const EdgeInsets.all(14),
                  borderRadius: BorderRadius.circular(8),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            LinkifiedText(c.front, style: theme.typography.bodyStrong),
                            const SizedBox(height: 4),
                            LinkifiedText(
                              c.back,
                              maxLines: 3,
                              overflow: TextOverflow.ellipsis,
                              style: theme.typography.body?.copyWith(fontSize: 13, color: muted),
                            ),
                            if (c.tags.isNotEmpty || c.source != 'manual') ...[
                              const SizedBox(height: 6),
                              Wrap(
                                spacing: 6,
                                runSpacing: 4,
                                children: [
                                  if (c.source == 'daily')
                                    Text('每日新卡', style: theme.typography.caption?.copyWith(color: muted)),
                                  if (c.source == 'code_review')
                                    Text('代码审查追加', style: theme.typography.caption?.copyWith(color: muted)),
                                  for (final t in c.tags)
                                    Text('#$t', style: theme.typography.caption?.copyWith(color: muted)),
                                ],
                              ),
                            ],
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      Tooltip(
                        message: '编辑闪卡',
                        child: IconButton(
                          icon: const Icon(FluentIcons.edit, size: 14),
                          onPressed: () => _showEditCardDialog(existing: c),
                        ),
                      ),
                      Tooltip(
                        message: '删除闪卡',
                        child: IconButton(
                          icon: const Icon(FluentIcons.delete, size: 14),
                          onPressed: () {
                            if (deckRepo.card(c.id)?.sameContent(c) != true) {
                              ref.read(noticeProvider.notifier).show('卡片已变化，请重新确认删除');
                              return;
                            }
                            deckRepo.deleteCards([c.id]);
                            setState(() {
                              if (_page > 0 && cards.length == 1) _page--;
                            });
                          },
                        ),
                      ),
                    ],
                  ),
                ),
              ),
        ],
        ),
      ),
    );
  }
}

class _DeckChip extends StatelessWidget {
  const _DeckChip({
    required this.label,
    required this.selected,
    required this.onTap,
    this.onReview,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback? onReview;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        ToggleButton(
          checked: selected,
          onChanged: (_) => onTap(),
          child: Text(label, style: const TextStyle(fontSize: 13)),
        ),
        if (selected && onReview != null) ...[
          const SizedBox(width: 4),
          Tooltip(
            message: '复习该卡组',
            child: IconButton(
              icon: const Icon(FluentIcons.play, size: 12),
              onPressed: onReview,
            ),
          ),
        ],
      ],
    );
  }
}
