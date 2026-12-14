import 'package:is_chat_gpt_driver/src/plan_usage_headers.dart';
import 'package:is_model_vocabulary/is_model_vocabulary.dart';
import 'package:test/test.dart';

void main() {
  test('no rate-limit headers is no report', () {
    expect(planUsageOf({'content-type': 'text/event-stream'}), isNull);
  });

  test('a window of zeros is no report, as Codex reads it', () {
    expect(
      planUsageOf({
        'x-codex-primary-used-percent': '0',
        'x-codex-primary-window-minutes': '0',
      }),
      isNull,
    );
  });

  test('a used percent alone is a window of unknown length', () {
    expect(planUsageOf({'x-codex-primary-used-percent': '3'})!.windows, [
      PlanWindow.of(length: null, used: 0.03, resetsAt: null),
    ]);
  });

  test('over 100 percent is kept as more than all of it', () {
    expect(
      planUsageOf({'x-codex-primary-used-percent': '104.5'})!
          .windows
          .single
          .used,
      1.045,
    );
  });

  test('a window whose used percent is unreadable is dropped', () {
    for (final bad in ['', 'lots', 'NaN', 'Infinity', '-1']) {
      expect(
        planUsageOf({
          'x-codex-primary-used-percent': bad,
          'x-codex-primary-window-minutes': '300',
        }),
        isNull,
        reason: bad,
      );
    }
  });

  test('an unreadable length or reset time is left unsaid', () {
    expect(
      planUsageOf({
        'x-codex-primary-used-percent': '10',
        'x-codex-primary-window-minutes': '-5',
        'x-codex-primary-reset-at': 'soon',
      })!.windows,
      [PlanWindow.of(length: null, used: 0.1, resetsAt: null)],
    );
  });

  test('another limit family is named by its limit-name header', () {
    final usage = planUsageOf({
      'x-codex-primary-used-percent': '10',
      'x-codex-primary-window-minutes': '300',
      'x-codex-bengalfox-primary-used-percent': '80',
      'x-codex-bengalfox-primary-window-minutes': '300',
      'x-codex-bengalfox-limit-name': 'gpt-5.2-codex-sonic',
    })!;
    expect(usage.status, isNull);
    expect(usage.windows, [
      PlanWindow.of(
        length: const Duration(hours: 5),
        used: 0.1,
        resetsAt: null,
      ),
      PlanWindow.of(
        limit: PlanLimitName.parse('gpt-5.2-codex-sonic'),
        length: const Duration(hours: 5),
        used: 0.8,
        resetsAt: null,
      ),
    ]);
  });

  test(
    'a family with no limit-name is named by its id, as Codex spells it',
    () {
      expect(
        planUsageOf({
          'x-codex-secondary-primary-used-percent': '80',
          'x-codex-secondary-primary-window-minutes': '1440',
        })!.windows.single.limit,
        PlanLimitName.parse('codex_secondary'),
      );
    },
  );

  test("the general limit's secondary window is not another family", () {
    final windows = planUsageOf({
      'x-codex-primary-used-percent': '10',
      'x-codex-primary-window-minutes': '300',
      'x-codex-secondary-used-percent': '20',
      'x-codex-secondary-window-minutes': '10080',
    })!.windows;
    expect(windows.map((w) => w.limit), [null, null]);
    expect(windows.map((w) => w.length), [
      const Duration(hours: 5),
      const Duration(days: 7),
    ]);
  });

  test('two windows of one limit and length keep the first', () {
    expect(
      planUsageOf({
        'x-codex-primary-used-percent': '10',
        'x-codex-secondary-used-percent': '20',
      })!.windows,
      [PlanWindow.of(length: null, used: 0.1, resetsAt: null)],
    );
  });
}
