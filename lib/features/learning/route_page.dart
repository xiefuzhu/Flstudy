import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/learning_navigation.dart';
import '../../app/providers.dart';
import '../../core/learning_day.dart';
import '../ai/ai_controller.dart';
import '../library/sharing_dialog.dart';
import 'learning_ai_client.dart';
import 'learning_controller.dart';
import 'postpone_rules.dart';
import 'route_revision.dart';
import 'plan_import.dart';

/// 路线页：导入学习路线，按阶段查看原计划与实际验收状态；后续课程只可预览。
class RoutePage extends ConsumerStatefulWidget {
  const RoutePage({super.key});

  @override
  ConsumerState<RoutePage> createState() => _RoutePageState();
}

class _RoutePageState extends ConsumerState<RoutePage> {
  String _selectedPhase = '';
  int? _expandedDay;

  Future<void> _importFromFile() async {
    final res = await FilePicker.pickFiles(
      dialogTitle: '选择学习路线 Markdown',
      type: FileType.custom,
      allowedExtensions: const ['md', 'markdown', 'txt'],
    );
    if (res == null || res.files.isEmpty) return;
    final path = res.files.single.path;
    if (path == null) return;
    try {
      final text = await File(path).readAsString();
      if (!mounted) return;
      final plan = ref.read(learningControllerProvider.notifier).importAndSelectPlan(text);
      ref.read(noticeProvider.notifier).show('已导入路线「${plan.title}」（${plan.totalDays} 天）');
    } on PlanImportException catch (e) {
      ref.read(noticeProvider.notifier).show(e.toString(), isError: true, title: '路线校验未通过');
    } catch (e) {
      ref.read(noticeProvider.notifier).show('导入失败：$e', isError: true);
    }
  }

  Future<void> _importRevision(PlanVersion active, String instanceId) async {
    final picked = await FilePicker.pickFiles(dialogTitle: '选择修订版 Markdown', type: FileType.custom, allowedExtensions: const ['md', 'markdown', 'txt']);
    final path = picked?.files.single.path;
    if (path == null || !mounted) return;
    try {
      final next = parsePlanMarkdown(await File(path).readAsString());
      if (!mounted) return;
      final preview = RouteRevisionPreview(active, next);
      final checked = <int>{};
      final manual = <int, int>{};
      String? advice;
      var advising = false;
      final sync = ref.read(syncControllerProvider);
      final confirmed = await showDialog<bool>(context: context, builder: (ctx) => StatefulBuilder(
        builder: (ctx, update) => ContentDialog(
          title: Text('预览 ${next.title}'),
          content: SizedBox(width: 520, height: 400, child: ListView(children: [
            const Text('内容相同的任务会继承进度。勾选后，改动任务也可继承验收；原结果和原路线仍可查阅。'),
            const SizedBox(height: 6),
            for (final entry in preview.matches.entries)
              if (preview.changed.contains(entry.key))
                Checkbox(checked: checked.contains(entry.key),
                  onChanged: (value) => update(() { if (value == true) { checked.add(entry.key); } else { checked.remove(entry.key); } }),
                  content: Text('改动 · Day ${entry.value} → Day ${entry.key} · ${next.dayAt(entry.key)!.title}'))
              else if (entry.key != entry.value)
                Text('移动 · Day ${entry.value} → Day ${entry.key} · ${next.dayAt(entry.key)!.title}'),
            for (final day in preview.added) ...[
              Text('新增 · Day ${day.day} · ${day.title}'),
              if (preview.removed.isNotEmpty)
                ComboBox<int>(
                  value: manual[day.day] ?? 0,
                  items: [
                    const ComboBoxItem(value: 0, child: Text('作为新任务')),
                    for (final original in preview.removed)
                      if (manual[day.day] == original.day || !manual.containsValue(original.day))
                        ComboBoxItem(value: original.day, child: Text('继承 Day ${original.day} · ${original.title}')),
                  ],
                  onChanged: (value) => update(() {
                    if (value == null || value == 0) { manual.remove(day.day); } else { manual[day.day] = value; }
                  }),
                ),
            ],
            for (final day in preview.removed)
              if (!manual.containsValue(day.day)) Text('删除或待对应 · Day ${day.day} · ${day.title}'),
            if (advice != null) Padding(padding: const EdgeInsets.only(top: 8), child: SelectableText(advice!)),
          ])),
          actions: [
            if (sync.status.isBound && (preview.changed.isNotEmpty || (preview.added.isNotEmpty && preview.removed.isNotEmpty)))
              Button(
                onPressed: advising ? null : () async {
                  update(() => advising = true);
                  try {
                    final reply = await sync.askAssistant(kind: AssistantKind.explain,
                      question: '请比较新旧任务标题和验收条件，为拆分、合并或改动的任务建议对应关系。仅给建议，不替用户确认。',
                      context: {
                        'old_tasks': [for (final day in active.days.take(60)) {'day': day.day, 'title': day.title, 'acceptance': day.acceptance}],
                        'new_tasks': [for (final day in next.days.take(60)) {'day': day.day, 'title': day.title, 'acceptance': day.acceptance}],
                      });
                    if (ctx.mounted) update(() => advice = reply);
                  } catch (error) {
                    if (ctx.mounted) update(() => advice = '暂时无法取得建议：$error');
                  } finally {
                    if (ctx.mounted) update(() => advising = false);
                  }
                },
                child: Text(advising ? '正在获取建议…' : '获取 AI 对应建议'),
              ),
            Button(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.of(ctx).pop(true), child: const Text('确认修订')),
          ],
        ),
      ));
      if (confirmed != true || !mounted) return;
      preview.matches.addAll(manual);
      preview.changed.addAll(manual.keys);
      checked.addAll(manual.keys);
      ref.read(learningRepositoryProvider).applyRevision(preview, instanceId, checked);
      ref.read(noticeProvider.notifier).show('已切换到修订版，旧验收记录已保留');
    } catch (error) {
      if (mounted) ref.read(noticeProvider.notifier).show('$error', isError: true);
    }
  }

  Future<void> _showRoutePicker(LearningState st) async {
    final ctl = ref.read(learningControllerProvider.notifier);
    final picked = await showDialog<({String versionId, String? instanceId, bool startNew})>(
      context: context,
      builder: (ctx) => ContentDialog(
        title: const Text('切换学习路线'),
        content: SizedBox(
          width: 440,
          height: 340,
          child: ListView(
            children: [
              for (final v in st.versions) ...[
                Text('${v.title}${v.isSample ? '（样例）' : ''}', style: const TextStyle(fontWeight: FontWeight.w600)),
                const SizedBox(height: 4),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final i in ctl.routeInstances(v.id))
                      Button(
                        onPressed: i.instanceId == st.selection?.instanceId ? null : () => Navigator.of(ctx).pop((versionId: v.id, instanceId: i.instanceId, startNew: false)),
                        child: Text('${i.instanceId == st.selection?.instanceId ? '当前' : '继续'} ${formatDayKey(i.startDayKey)}'),
                      ),
                    if (ctl.hasLegacyProgress(v.id) && !ctl.routeInstances(v.id).any((i) => i.isLegacy))
                      Button(
                        onPressed: () => Navigator.of(ctx).pop((versionId: v.id, instanceId: 'legacy-${v.id}', startNew: false)),
                        child: const Text('继续旧进度（原开始日未知）'),
                      ),
                    Button(
                      onPressed: () => Navigator.of(ctx).pop((versionId: v.id, instanceId: null, startNew: true)),
                      child: Text(ctl.routeHasProgress(v.id) ? '新开始（保留旧进度）' : '新开始'),
                    ),
                  ],
                ),
                const SizedBox(height: 14),
              ],
            ],
          ),
        ),
        actions: [Button(onPressed: () => Navigator.of(ctx).pop(), child: const Text('关闭'))],
      ),
    );
    if (picked == null || !mounted) return;
    final current = ref.read(learningControllerProvider);
    ref.read(learningControllerProvider.notifier).selectPlanVersion(picked.versionId, current.todayKey,
        startNew: picked.startNew, instanceId: picked.instanceId);
    setState(() {
      _selectedPhase = '';
      _expandedDay = null;
    });
  }

  Future<void> _showStartDateDialog(LearningState st) async {
    final sel = st.selection;
    if (sel == null) return;
    final ctrl = TextEditingController(text: formatDayKey(sel.startDayKey));
    final picked = await showDialog<int>(
      context: context,
      builder: (ctx) {
        String? err;
        return StatefulBuilder(
          builder: (ctx, setState) => ContentDialog(
            title: const Text('设置路线开始日（上海学习日）'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text('输入格式：YYYY-MM-DD（每天 04:00 换日）', style: TextStyle(fontSize: 13)),
                const SizedBox(height: 8),
                TextBox(controller: ctrl, placeholder: '2026-12-01'),
                if (err != null) ...[
                  const SizedBox(height: 6),
                  Text(err!, style: TextStyle(fontSize: 12, color: Colors.red)),
                ],
              ],
            ),
            actions: [
              Button(onPressed: () => Navigator.of(ctx).pop(), child: const Text('取消')),
              FilledButton(
                onPressed: () {
                  final m = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$').firstMatch(ctrl.text.trim());
                  if (m == null) {
                    setState(() => err = '请按 YYYY-MM-DD 格式输入');
                    return;
                  }
                  final y = int.parse(m.group(1)!);
                  final mo = int.parse(m.group(2)!);
                  final d = int.parse(m.group(3)!);
                  final date = DateTime.utc(y, mo, d);
                  if (y < 1000 || date.year != y || date.month != mo || date.day != d) {
                    setState(() => err = '日期无效');
                    return;
                  }
                  Navigator.of(ctx).pop(y * 10000 + mo * 100 + d);
                },
                child: const Text('保存'),
              ),
            ],
          ),
        );
      },
    );
    if (picked != null && mounted) {
      ref.read(learningControllerProvider.notifier).updateStartDay(sel.instanceId, picked);
    }
  }

  @override
  Widget build(BuildContext context) {
    final st = ref.watch(learningControllerProvider);
    final ctl = ref.read(learningControllerProvider.notifier);
    final theme = FluentTheme.of(context);
    final dark = theme.brightness == Brightness.dark;
    final pageBg = dark ? const Color(0xFF1B1C1F) : const Color(0xFFF7F8FA);
    final cardBg = dark ? const Color(0xFF26282C) : const Color(0xFFFFFFFF);
    final border = dark ? const Color(0xFF383B42) : const Color(0xFFE5E7EB);
    final muted = dark ? const Color(0xFF9CA3AF) : const Color(0xFF6B7280);

    final plan = st.plan;
    final progress = st.progress;

    final phases = <String>[];
    if (plan != null) {
      for (final d in plan.days) {
        if (!phases.contains(d.phase)) phases.add(d.phase);
      }
    }
    final activePhase = phases.contains(_selectedPhase)
        ? _selectedPhase
        : (st.currentDay?.phase ?? (phases.isNotEmpty ? phases.first : ''));

    final days = plan == null
        ? const <PlanDay>[]
        : (activePhase.isEmpty ? plan.days : plan.days.where((d) => d.phase == activePhase).toList());

    return ColoredBox(
      color: pageBg,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
            decoration: BoxDecoration(
              color: cardBg,
              border: Border(bottom: BorderSide(color: border)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Wrap(
                  spacing: 10,
                  runSpacing: 8,
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              plan?.title ?? '学习路线',
                              style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
                            ),
                            if (plan?.isSample == true) ...[
                              const SizedBox(width: 8),
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                decoration: BoxDecoration(
                                  color: dark ? const Color(0xFF374151) : const Color(0xFFEFF6FF),
                                  borderRadius: BorderRadius.circular(6),
                                ),
                                child: Text(
                                  '测试样例',
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: dark ? const Color(0xFF93C5FD) : const Color(0xFF1D4ED8),
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                        if (progress != null && plan != null)
                          Text(
                            '开始 ${formatDayKey(progress.startDayKey)} · 预计结束 ${formatDayKey(progress.endDayKey)} · '
                            '已验收 ${st.acceptedDays.length}/${plan.totalDays} 天 · 累计推迟 ${progress.postponesUsed} 天（连续 ${progress.consecutivePostpones}/$kMaxPostponeDays）'
                            '${progress.paused ? ' · 已暂停' : ''}',
                            style: TextStyle(fontSize: 12.5, color: muted),
                          ),
                      ],
                    ),
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        FilledButton(
                          onPressed: _importFromFile,
                          child: const Text('导入 Markdown'),
                        ),
                        Button(
                          onPressed: () {
                            ref.read(aiControllerProvider.notifier).openWithDraft(
                                  plan == null
                                      ? '请帮我生成并导入一条学习路线：'
                                      : '请帮我查看或调整当前学习路线「${plan.title}」：',
                                );
                          },
                          child: Text(plan == null ? 'AI 对话生成路线' : 'AI 调整路线'),
                        ),
                         if (plan != null && ref.watch(syncStatusProvider).isBound)
                           Button(onPressed: () => showShareComposer(context, ref, routeVersion: plan.id), child: const Text('分享路线')),
                         if (plan != null && st.selection != null)
                           Button(onPressed: () => _importRevision(plan, st.selection!.instanceId), child: const Text('预览路线修订')),
                        if (st.versions.isNotEmpty)
                          Button(onPressed: () => _showRoutePicker(st), child: const Text('选择路线 / 实例')),
                        if (st.selection != null) ...[
                          Button(
                            onPressed: () => _showStartDateDialog(st),
                            child: const Text('修改开始日'),
                          ),
                          Button(
                            onPressed: () => ctl.setRoutePaused(!(progress?.paused ?? false)),
                            child: Text(progress?.paused == true ? '恢复学习' : '暂停学习'),
                          ),
                        ],
                      ],
                    ),
                  ],
                ),
                if (ctl.unassignedPostpones > 0)
                  Text('有 ${ctl.unassignedPostpones} 条旧推迟记录未确认路线归属，原始记录已保留。',
                      style: TextStyle(fontSize: 12, color: muted)),
                if (phases.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        for (final ph in phases)
                          Padding(
                            padding: const EdgeInsets.only(right: 6),
                            child: ph == activePhase
                                ? FilledButton(
                                    style: const ButtonStyle(
                                      padding: WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 10, vertical: 5)),
                                    ),
                                    onPressed: () => setState(() => _selectedPhase = ph),
                                    child: Text(ph, style: const TextStyle(fontSize: 12.5)),
                                  )
                                : Button(
                                    style: const ButtonStyle(
                                      padding: WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 10, vertical: 5)),
                                    ),
                                    onPressed: () => setState(() => _selectedPhase = ph),
                                    child: Text(ph, style: const TextStyle(fontSize: 12.5)),
                                  ),
                          ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),
          Expanded(
            child: plan == null
                ? Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 440),
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            const Text(
                              '当前尚未载入学习路线',
                              textAlign: TextAlign.center,
                              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                            ),
                            const SizedBox(height: 8),
                            Text(
                              '你可以直接在对话里让学习 Agent 按你的目标生成或导入路线，也可以导入本地 Markdown 路线文件。',
                              textAlign: TextAlign.center,
                              style: TextStyle(fontSize: 13, height: 1.5, color: muted),
                            ),
                            const SizedBox(height: 16),
                            FilledButton(
                              onPressed: () {
                                ref.read(aiControllerProvider.notifier).openWithDraft(
                                      '请帮我生成并导入一条学习路线（告诉我你的学习主题、阶段目标与每天可用时长即可）：',
                                    );
                              },
                              child: const Text('用 AI 对话生成或导入路线'),
                            ),
                            const SizedBox(height: 8),
                            Button(
                              onPressed: _importFromFile,
                              child: const Text('导入本地 Markdown 文件'),
                            ),
                          ],
                        ),
                      ),
                    ),
                  )
                : ListView.separated(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
                    itemCount: days.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 8),
                    itemBuilder: (context, idx) {
                      final d = days[idx];
                      final accepted = st.acceptedDays.contains(d.day);
                      final isActual = progress?.actualDay == d.day;
                      final isFuture = progress != null && d.day > progress.plannedDay;
                      final isBehind = progress != null && !accepted && d.day < progress.plannedDay;
                      final expanded = _expandedDay == d.day;
                      final scheduledKey = progress?.dayKeyOfPlanDay(d.day);

                      final statusLabel = accepted
                          ? '已验收'
                          : isActual
                              ? '当前任务'
                              : isBehind
                                  ? '待补验收'
                                  : isFuture
                                      ? '后续预览'
                                      : '待完成';
                      final statusColor = accepted
                          ? const Color(0xFF16A34A)
                          : (isActual || isBehind)
                              ? const Color(0xFFD97706)
                              : muted;

                      return Container(
                        decoration: BoxDecoration(
                          color: cardBg,
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(
                            color: isActual ? theme.accentColor.defaultBrushFor(theme.brightness) : border,
                          ),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onTap: () => setState(() => _expandedDay = expanded ? null : d.day),
                              child: Padding(
                                padding: const EdgeInsets.all(14),
                                child: Row(
                                  children: [
                                    Container(
                                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                                      decoration: BoxDecoration(
                                        color: dark ? const Color(0xFF1F2125) : const Color(0xFFF3F4F6),
                                        borderRadius: BorderRadius.circular(8),
                                      ),
                                      child: Text(
                                        'Day ${d.day}',
                                        style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
                                      ),
                                    ),
                                    const SizedBox(width: 10),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            d.title,
                                            style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600),
                                          ),
                                          const SizedBox(height: 2),
                                          Wrap(
                                            spacing: 8,
                                            children: [
                                              if (scheduledKey != null)
                                                Text(formatDayKey(scheduledKey), style: TextStyle(fontSize: 12, color: muted)),
                                              Text('${d.totalMinutes} min', style: TextStyle(fontSize: 12, color: muted)),
                                              if (d.algorithm != null)
                                                Text('算法：${d.algorithm}', style: TextStyle(fontSize: 12, color: muted)),
                                              if (d.interview != null)
                                                Text('面试：${d.interview}', style: TextStyle(fontSize: 12, color: muted)),
                                            ],
                                          ),
                                        ],
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    Text(statusLabel, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: statusColor)),
                                    const SizedBox(width: 4),
                                    Icon(expanded ? FluentIcons.chevron_up : FluentIcons.chevron_down, size: 12, color: muted),
                                  ],
                                ),
                              ),
                            ),
                            if (expanded)
                              Container(
                                padding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Container(height: 1, color: border),
                                    const SizedBox(height: 10),
                                    Text(d.description, style: const TextStyle(fontSize: 13.5, height: 1.5)),
                                    const SizedBox(height: 8),
                                    Text('验收条件：${d.acceptance}', style: TextStyle(fontSize: 12.5, color: muted)),
                                    const SizedBox(height: 8),
                                    for (final t in d.todos)
                                      Padding(
                                        padding: const EdgeInsets.symmetric(vertical: 2),
                                        child: Text(
                                          '- ${t.title}（${t.minutes} min · ${t.category.label}）',
                                          style: const TextStyle(fontSize: 13),
                                        ),
                                      ),
                                    if (d.references.isNotEmpty) ...[
                                      const SizedBox(height: 8),
                                      Wrap(
                                        spacing: 6,
                                        runSpacing: 6,
                                        children: [
                                          for (final r in d.references)
                                            Button(
                                              onPressed: plan.sharedReferences.containsKey(r) && plan.sharedReferences[r]?.fileId == null
                                                  ? null : () => openLearningReference(ref, r, plan: plan),
                                              child: Text(
                                                plan.sharedReferences.containsKey(r) && plan.sharedReferences[r]?.fileId == null
                                                    ? '$r · 未随路线共享' : r,
                                                style: const TextStyle(fontSize: 12),
                                              ),
                                            ),
                                        ],
                                      ),
                                    ],
                                    if (isFuture) ...[
                                      const SizedBox(height: 8),
                                      Text('后续课程仅支持预览，不能提前验收。', style: TextStyle(fontSize: 12, color: muted)),
                                    ],
                                  ],
                                ),
                              ),
                          ],
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}
