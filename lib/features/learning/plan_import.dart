import 'dart:convert';

import 'package:crypto/crypto.dart';

/// Todo 类别。闪卡类由卡片数据推导完成状态；编码类分钟数之和是当天编码目标。
enum TodoCategory {
  coding('编码'),
  flashcard('闪卡'),
  reading('资料'),
  algorithm('算法'),
  review('验收'),
  other('其他');

  const TodoCategory(this.label);
  final String label;

  static TodoCategory? parse(String raw) {
    final v = raw.trim().toLowerCase();
    for (final c in TodoCategory.values) {
      if (c.label == raw.trim() || c.name == v) return c;
    }
    return switch (v) {
      'code' => TodoCategory.coding,
      'card' || 'cards' => TodoCategory.flashcard,
      'doc' || 'docs' || '阅读' => TodoCategory.reading,
      '复盘' || '审查' => TodoCategory.review,
      _ => null,
    };
  }
}

class PlanTodo {
  const PlanTodo({required this.id, required this.title, required this.minutes, required this.category});

  final String id;
  final String title;
  final int minutes;
  final TodoCategory category;

  Map<String, Object?> toJson() => {'id': id, 'title': title, 'minutes': minutes, 'category': category.name};

  factory PlanTodo.fromJson(Map<String, Object?> j) => PlanTodo(
        id: j['id'] as String,
        title: j['title'] as String,
        minutes: (j['minutes'] as num).toInt(),
        category: TodoCategory.values.byName(j['category'] as String),
      );
}

class PlanDay {
  const PlanDay({
    required this.day,
    required this.taskId,
    required this.phase,
    required this.title,
    required this.description,
    required this.acceptance,
    required this.todos,
    this.stableKey,
    this.algorithm,
    this.interview,
    this.milestone,
    this.references = const [],
  });

  final int day;
  final String taskId;
  final String? stableKey;
  final String phase;
  final String title;
  final String description;
  final String acceptance;
  final List<PlanTodo> todos;

  /// 当天安排的算法训练题目（无则为 null）。
  final String? algorithm;

  /// 当天安排的模拟面试主题（无则为 null）。
  final String? interview;
  final String? milestone;

  /// 关联资料引用，例如 `riverpod/3.x/pages/concepts/reading.md#watch`。
  final List<String> references;

  int get codingMinutes =>
      todos.where((t) => t.category == TodoCategory.coding).fold(0, (s, t) => s + t.minutes);

  int get totalMinutes => todos.fold(0, (s, t) => s + t.minutes);

  Map<String, Object?> toJson() => {
        'day': day,
        'taskId': taskId,
        if (stableKey != null) 'stableKey': stableKey,
        'phase': phase,
        'title': title,
        'description': description,
        'acceptance': acceptance,
        'todos': [for (final t in todos) t.toJson()],
        'algorithm': algorithm,
        'interview': interview,
        'milestone': milestone,
        'references': references,
      };

  factory PlanDay.fromJson(Map<String, Object?> j) => PlanDay(
        day: (j['day'] as num).toInt(),
        taskId: j['taskId'] as String,
        stableKey: j['stableKey'] as String?,
        phase: j['phase'] as String,
        title: j['title'] as String,
        description: j['description'] as String,
        acceptance: j['acceptance'] as String,
        todos: [for (final t in (j['todos'] as List)) PlanTodo.fromJson((t as Map).cast<String, Object?>())],
        algorithm: j['algorithm'] as String?,
        interview: j['interview'] as String?,
        milestone: j['milestone'] as String?,
        references: [for (final r in (j['references'] as List? ?? const [])) r as String],
      );
}

/// 解析后的路线版本。版本标识由正文内容生成，同一内容在所有端得到同一标识。
class PlanVersion {
  const PlanVersion({
    required this.id,
    required this.title,
    required this.isSample,
    required this.days,
    required this.sourceMarkdown,
    this.sharedReferences = const {},
  });

  final String id;
  final String title;
  final bool isSample;
  final List<PlanDay> days;
  final String sourceMarkdown;
  final Map<String, ({String? libraryId, String? fileId, String? anchor})> sharedReferences;

  int get totalDays => days.length;

  PlanDay? dayAt(int day) => day >= 1 && day <= days.length ? days[day - 1] : null;

  List<PlanDay> get algorithmDays => [for (final d in days) if (d.algorithm != null) d];

  List<PlanDay> get interviewDays => [for (final d in days) if (d.interview != null) d];

  String parsedJson() => jsonEncode({'title': title, 'isSample': isSample, 'days': [for (final d in days) d.toJson()]});

  factory PlanVersion.fromParsedJson(String id, String parsedJson, String sourceMarkdown) {
    final j = (jsonDecode(parsedJson) as Map).cast<String, Object?>();
    return PlanVersion(
      id: id,
      title: j['title'] as String,
      isSample: j['isSample'] as bool? ?? false,
      days: [for (final d in (j['days'] as List)) PlanDay.fromJson((d as Map).cast<String, Object?>())],
      sourceMarkdown: sourceMarkdown,
      sharedReferences: {
        for (final raw in j['shared_references'] as List? ?? const [])
          if (raw is Map && raw['reference'] is String)
            raw['reference'] as String: (
              libraryId: raw['library_id'] as String?,
              fileId: raw['file_id'] as String?,
              anchor: raw['anchor'] as String?,
            ),
      },
    );
  }
}

class PlanImportException implements Exception {
  PlanImportException(this.errors);
  final List<String> errors;

  @override
  String toString() => '路线导入失败：\n${errors.join('\n')}';
}

/// 个人路线与内置测试样例的天数，不限制其他路线的导入。
const int kPlanTotalDays = 168;

final _dayHeading = RegExp(r'^###\s+Day\s*(\d+)\s*(?:[·:：\-|]\s*)?(.*)$', caseSensitive: false);
final _todoLine = RegExp(r'^[-*]\s+(?:\[[ xX]\]\s+)?(.+?)\s*[|｜]\s*(\d+)\s*(?:min|分钟|m)?\s*[|｜]\s*(\S+)\s*$');
final _keyLine = RegExp(r'^(任务标识|验收|算法|面试|里程碑|资料)[:：]\s*(.*)$');
const _sampleMarker = '<!-- learning-plan: sample -->';

/// 计算路线版本标识：规范化换行与首尾空白后取 SHA-256 前 16 位。
String planVersionId(String markdown) {
  final normalized = markdown.replaceAll('\r\n', '\n').trim();
  return 'pv-${sha256.convert(utf8.encode(normalized)).toString().substring(0, 16)}';
}

/// 解析路线 Markdown。格式：
///
/// ```
/// # 计划名称
/// ## 第一阶段 · Java 工程基础
/// ### Day 1 · 核心任务标题
/// 任务描述（可多行）
/// 验收：验收条件
/// - Todo 标题 | 10 | 编码
/// 算法：题目        （可选）
/// 面试：主题        （可选）
/// 里程碑：说明      （可选）
/// 资料：库/版本/页面#章节, ...（可选）
/// ```
///
/// 普通路线按文件中的连续学习日计数；[expectedDays] 可为样例等固定长度路线指定校验值。
PlanVersion parsePlanMarkdown(String markdown, {int? expectedDays}) {
  final errors = <String>[];
  final versionId = planVersionId(markdown);
  final lines = markdown.replaceAll('\r\n', '\n').split('\n');
  String? title;
  String? phase;
  final days = <PlanDay>[];
  final stableKeys = <String>{};

  _DayBuilder? cur;
  void flush() {
    final b = cur;
    if (b == null) return;
    cur = null;
    final where = 'Day ${b.day}';
    if (b.title.isEmpty) errors.add('$where 缺少核心任务标题');
    final desc = b.description.join('\n').trim();
    if (desc.isEmpty) errors.add('$where 缺少任务描述');
    if ((b.acceptance ?? '').trim().isEmpty) errors.add('$where 缺少验收条件');
    if (b.todos.isEmpty) errors.add('$where 没有 Todo');
    final key = b.stableKey;
    if (key != null && (!RegExp(r'^[\w.-]{1,80}$').hasMatch(key) || !stableKeys.add(key))) {
      errors.add('$where 的任务标识无效或重复');
    }
    final taskId = '$versionId-d${b.day}';
    days.add(PlanDay(
      day: b.day,
      taskId: taskId,
      stableKey: key,
      phase: b.phase,
      title: b.title,
      description: desc,
      acceptance: (b.acceptance ?? '').trim(),
      todos: [
        for (var i = 0; i < b.todos.length; i++)
          PlanTodo(id: '$taskId-t${i + 1}', title: b.todos[i].$1, minutes: b.todos[i].$2, category: b.todos[i].$3),
      ],
      algorithm: _blankToNull(b.algorithm),
      interview: _blankToNull(b.interview),
      milestone: _blankToNull(b.milestone),
      references: b.references,
    ));
  }

  for (var i = 0; i < lines.length; i++) {
    final line = lines[i].trim();
    final ln = i + 1;
    if (line.isEmpty || line == _sampleMarker) continue;
    if (line.startsWith('<!--')) continue;
    if (line.startsWith('# ') && !line.startsWith('## ')) {
      flush();
      title ??= line.substring(2).trim();
      continue;
    }
    if (line.startsWith('## ')) {
      flush();
      phase = line.substring(3).trim();
      if (phase.isEmpty) errors.add('第 $ln 行：阶段名称为空');
      continue;
    }
    final dm = _dayHeading.firstMatch(line);
    if (dm != null) {
      flush();
      final day = int.parse(dm.group(1)!);
      if (phase == null || phase.isEmpty) errors.add('第 $ln 行：Day $day 不在任何阶段（## 标题）下');
      cur = _DayBuilder(day, phase ?? '', dm.group(2)!.trim());
      continue;
    }
    final b = cur;
    if (b == null) continue; // 计划前言
    final km = _keyLine.firstMatch(line);
    if (km != null) {
      final v = km.group(2)!.trim();
      switch (km.group(1)) {
        case '任务标识':
          if (b.stableKey != null) errors.add('第 $ln 行重复填写任务标识');
          b.stableKey = v;
        case '验收':
          b.acceptance = v;
        case '算法':
          b.algorithm = v;
        case '面试':
          b.interview = v;
        case '里程碑':
          b.milestone = v;
        case '资料':
          b.references.addAll(v.split(RegExp(r'[,，]')).map((s) => s.trim()).where((s) => s.isNotEmpty));
      }
      continue;
    }
    if (line.startsWith('- ') || line.startsWith('* ')) {
      final tm = _todoLine.firstMatch(line);
      if (tm == null) {
        errors.add('第 $ln 行：Todo 格式应为「- 标题 | 分钟 | 类别」');
        continue;
      }
      final minutes = int.parse(tm.group(2)!);
      final cat = TodoCategory.parse(tm.group(3)!);
      if (minutes <= 0 || minutes > 600) errors.add('第 $ln 行：Todo 分钟数 $minutes 无效');
      if (cat == null) errors.add('第 $ln 行：未知 Todo 类别「${tm.group(3)}」');
      b.todos.add((tm.group(1)!.trim(), minutes, cat ?? TodoCategory.other));
      continue;
    }
    b.description.add(line);
  }
  flush();

  if (title == null || title.isEmpty) errors.add('缺少计划名称（# 标题）');
  if (days.isEmpty) errors.add('没有任何学习日（### Day N）');
  for (var i = 0; i < days.length; i++) {
    if (days[i].day != i + 1) {
      errors.add('学习日编号不连续：第 ${i + 1} 个学习日编号为 Day ${days[i].day}');
      break;
    }
  }
  if (expectedDays != null && days.length != expectedDays) {
    errors.add('学习日数量为 ${days.length}，应为 $expectedDays');
  }
  if (errors.isNotEmpty) throw PlanImportException(errors);

  return PlanVersion(
    id: versionId,
    title: title!,
    isSample: markdown.contains(_sampleMarker),
    days: days,
    sourceMarkdown: markdown,
  );
}

String? _blankToNull(String? s) => s == null || s.trim().isEmpty ? null : s.trim();

class _DayBuilder {
  _DayBuilder(this.day, this.phase, this.title);
  final int day;
  final String phase;
  final String title;
  final description = <String>[];
  String? acceptance;
  String? stableKey;
  String? algorithm;
  String? interview;
  String? milestone;
  final references = <String>[];
  final todos = <(String, int, TodoCategory)>[];
}
