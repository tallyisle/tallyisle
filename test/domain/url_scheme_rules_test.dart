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

  group('sanitizeExternalLaunchRoute defense-in-depth whitelist (P2-6)', () {
    test(
      'accepts all legitimate notification, reminder, and widget routes',
      () {
        const allowed = <String>[
          '/',
          '/calendar',
          '/record/new',
          '/reminders',
          '/periodic',
          '/assets/1',
          '/assets/999999999',
          '/assets/999999999999999999',
          '/debts/1',
          '/debts/42',
          '/deposits?assetId=1',
          '/deposits?assetId=88',
          '/automation/auto-bill',
          '/automation/auto-bill?tab=drafts',
          '/automation/auto-bill?draftId=1',
          '/automation/auto-bill?draftId=305',
          '/automation/auto-bill?captureId=cap_1762870000000_1_a3f8',
          '/automation/auto-bill?captureId=cap-cold-101%3Asub.2',
          '/automation/smart-bill',
          '/automation/ocr',
          '/record/550e8400-e29b-41d4-a716-446655440000',
          '/record/550e8400-e29b-41d4-a716-446655440000/edit',
          '/record/rec_import_001/edit',
        ];
        for (final route in allowed) {
          expect(
            sanitizeExternalLaunchRoute(route),
            route,
            reason: 'Expected "$route" to be allowed',
          );
          expect(
            sanitizeExternalLaunchRoute('  $route  '),
            route,
            reason: 'Expected padded "$route" to trim and pass',
          );
        }
      },
    );

    test(
      'rejects sensitive settings/backup/MCP routes and malformed inputs',
      () {
        final disallowed = <String?>[
          null,
          '',
          '   ',
          '/settings',
          '/backup',
          '/security',
          '/data-health',
          '/books',
          '/categories',
          '/tags',
          '/currencies',
          '/automation/mcp',
          '/automation/engines',
          '/automation/url-scheme',
          '/workspace?target=/settings',
          '/assets/0',
          '/assets/-1',
          '/assets/01',
          '/assets/1000000000000000000',
          '/assets/1/edit',
          '/debts/0',
          '/debts/abc',
          '/deposits',
          '/deposits?assetId=0',
          '/deposits?assetId=1&extra=2',
          '/automation/auto-bill?draftId=0',
          '/automation/auto-bill?draftId=-2',
          '/automation/auto-bill?draftId=1&evil=1',
          '/automation/auto-bill?captureId=',
          '/automation/auto-bill?captureId=../etc/passwd',
          '/automation/auto-bill?tab=rules',
          '/record/new/edit',
          '/record/.',
          '/record/..',
          '/record/abc/delete',
          '/record/abc?foo=1',
          '//evil.example/record/new',
          'https://evil.example/record/new',
          '/record/new\n/settings',
          '/record/new\x00',
          '/record/${'a' * 260}',
        ];
        for (final bad in disallowed) {
          expect(
            sanitizeExternalLaunchRoute(bad),
            isNull,
            reason: 'Expected "$bad" to be rejected',
          );
        }
      },
    );
  });
}
