import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/core/failure.dart';
import 'package:tallyisle/domain/rules/url_scheme_rules.dart';

void main() {
  group('tallyisle://reminder-open route whitelist & pure UI resolution', () {
    test('defaults omitted route to /record/new', () {
      final bare = parseUrlScheme('tallyisle://reminder-open');
      expect(bare.action, UrlSchemeAction.newBill);
      expect(bare.targetRoute, '/record/new');
      expect(bare.writesDirectly, isFalse);
      expect(
        tryResolvePureUiUrlSchemeRoute('tallyisle://reminder-open'),
        '/record/new',
      );

      final withIdPath = parseUrlScheme('tallyisle://reminder-open/7');
      expect(withIdPath.targetRoute, '/record/new');
      expect(
        tryResolvePureUiUrlSchemeRoute('tallyisle://reminder-open/7'),
        '/record/new',
      );
    });

    test('accepts all six whitelisted internal reminder routes', () {
      const allowedRoutes = <String>[
        '/record/new',
        '/reminders',
        '/periodic',
        '/assets/1',
        '/assets/42',
        '/deposits?assetId=1',
        '/deposits?assetId=98',
        '/debts/1',
        '/debts/15',
      ];

      for (final route in allowedRoutes) {
        expect(validateReminderOpenRoute(route), route);
        final uri =
            'tallyisle://reminder-open?route=${Uri.encodeQueryComponent(route)}';
        final parsed = parseUrlScheme(uri);
        expect(parsed.targetRoute, route);
        expect(parsed.writesDirectly, isFalse);
        expect(tryResolvePureUiUrlSchemeRoute(uri), route);
      }
    });

    test(
      'rejects disallowed, zero/negative ID, or external routes with validation Failure',
      () {
        const invalidRoutes = <String>[
          '',
          '   ',
          '/settings',
          '/backup',
          '/automation/mcp',
          '/assets/0',
          '/assets/-1',
          '/assets/01',
          '/assets/abc',
          '/assets/1/edit',
          '/deposits',
          '/deposits?assetId=0',
          '/deposits?assetId=-3',
          '/deposits?assetId=1&extra=2',
          '/debts/0',
          '/debts/-5',
          '/debts/foo',
          '/record/new?amount=99',
          '//evil.example/assets/1',
          'https://evil.example/record/new',
          '/../assets/1',
        ];

        for (final bad in invalidRoutes) {
          expect(
            () => validateReminderOpenRoute(bad),
            throwsA(
              isA<Failure>().having(
                (f) => f.code,
                'code',
                FailureCode.validation,
              ),
            ),
            reason:
                'Expected validateReminderOpenRoute("$bad") to throw validation Failure',
          );
          final uri =
              'tallyisle://reminder-open?route=${Uri.encodeQueryComponent(bad)}';
          expect(
            () => parseUrlScheme(uri),
            throwsA(
              isA<Failure>().having(
                (f) => f.code,
                'code',
                FailureCode.validation,
              ),
            ),
            reason:
                'Expected parseUrlScheme("$uri") to throw validation Failure',
          );
          expect(tryResolvePureUiUrlSchemeRoute(uri), isNull);
        }
      },
    );
  });
}
