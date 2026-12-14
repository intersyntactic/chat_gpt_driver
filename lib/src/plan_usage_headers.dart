import 'package:is_model_vocabulary/is_model_vocabulary.dart';

/// The plan usage ChatGPT reported in a reply's headers, or null when it
/// reported none.
///
/// [headers] maps each lower-case header name that came once to its value.
/// Each limit is a family of headers `x-<id>-primary-…` and
/// `x-<id>-secondary-…`, each window giving `used-percent`, `window-minutes`
/// and `reset-at` (epoch seconds); `x-codex-…` is the plan's general limit.
/// The headers say how much is used, not whether a call is let through, so
/// every status is null.
PlanUsage? planUsageOf(Map<String, String> headers) {
  final ids = <String>{
    for (final name in headers.keys)
      if (_familyOf.firstMatch(name) case final m?) m.group(1)!,
  };
  final windows = <PlanWindow>[];
  final seen = <(PlanLimitName?, Duration?)>{};
  for (final id in ids.toList()..sort()) {
    // wire-ok: a header family's id, read once here; `codex` is the general one.
    final limit = id == 'codex' ? null : _limitName(headers, id);
    for (final which in const ['primary', 'secondary']) {
      final window = _window(headers, 'x-$id-$which', limit);
      // Two windows of one limit and length can't both be kept; the first is.
      if (window != null && seen.add((window.limit, window.length))) {
        windows.add(window);
      }
    }
  }
  return windows.isEmpty ? null : PlanUsage.of(status: null, windows: windows);
}

final _familyOf = RegExp(r'^x-(.+)-(?:primary|secondary)-used-percent$');

/// The family's own `limit-name`, else its id as Codex spells a limit id.
PlanLimitName? _limitName(Map<String, String> headers, String id) =>
    PlanLimitName.parse(headers['x-$id-limit-name']?.trim() ?? '') ??
    PlanLimitName.parse(id.replaceAll('-', '_'));

/// One window, or null when its headers are missing, unreadable, or all
/// zero, which is how a window with nothing to report is sent.
PlanWindow? _window(
  Map<String, String> headers,
  String prefix,
  PlanLimitName? limit,
) {
  final percent = double.tryParse(headers['$prefix-used-percent'] ?? '');
  if (percent == null || !percent.isFinite || percent < 0) return null;
  final minutes = switch (int.tryParse(
    headers['$prefix-window-minutes'] ?? '',
  )) {
    final m? when m > 0 => m,
    _ => null,
  };
  final resetsAt = switch (int.tryParse(headers['$prefix-reset-at'] ?? '')) {
    final s? when s > 0 && s <= _maxEpochSeconds =>
      DateTime.fromMillisecondsSinceEpoch(s * 1000, isUtc: true),
    _ => null,
  };
  if (percent == 0 && minutes == null && resetsAt == null) return null;
  return PlanWindow.of(
    limit: limit,
    length: minutes == null ? null : Duration(minutes: minutes),
    used: percent / 100,
    resetsAt: resetsAt,
  );
}

/// The largest epoch time, in seconds, a [DateTime] holds.
const _maxEpochSeconds = 8640000000000;
