import 'dart:convert';

import 'plan_import.dart';

class RouteRevisionPreview {
  RouteRevisionPreview(this.old, this.next) {
    final used = <int>{};
    for (final day in next.days) {
      final key = day.stableKey;
      final same = key == null
          ? old.days.where((source) => _content(source) == _content(day))
          : old.days.where((source) => source.stableKey == key);
      final sameTargets = key == null
          ? next.days
                .where((target) => _content(target) == _content(day))
                .length
          : 1;
      if (same.length == 1 && sameTargets == 1 && used.add(same.first.day)) {
        final source = same.first;
        matches[day.day] = source.day;
        if (_content(source) != _content(day)) changed.add(day.day);
        continue;
      }
      final byTitle = old.days.where(
        (source) => source.title == day.title && !used.contains(source.day),
      );
      if (byTitle.length == 1 &&
          next.days.where((target) => target.title == day.title).length == 1 &&
          !next.days.any(
            (target) =>
                target.day != day.day &&
                _content(target) == _content(byTitle.first),
          )) {
        final source = byTitle.first;
        if (used.add(source.day)) {
          matches[day.day] = source.day;
          changed.add(day.day);
        }
      }
    }
  }

  final PlanVersion old;
  final PlanVersion next;
  final matches = <int, int>{}; // 新学习日 → 原学习日
  final changed = <int>{};

  Iterable<PlanDay> get added =>
      next.days.where((day) => !matches.containsKey(day.day));
  Iterable<PlanDay> get removed =>
      old.days.where((day) => !matches.containsValue(day.day));

  static String todoKey(PlanTodo todo) =>
      jsonEncode([todo.title, todo.category.name, todo.minutes]);
  static String _content(PlanDay day) => jsonEncode([
    day.title,
    day.description,
    day.acceptance,
    day.todos.map(todoKey).toList(),
    day.algorithm,
    day.interview,
    day.milestone,
    day.references,
  ]);
}
