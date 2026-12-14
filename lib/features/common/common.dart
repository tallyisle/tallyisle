import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../app/providers.dart';
import '../../core/failure.dart';
import '../../core/money.dart';
import '../../domain/rules/asset_overview.dart' show AssetListDisplayPrefs;
import 'tally_button.dart';
import 'tally_sheet_or_dialog.dart';

export '../records/record_datetime_dialog.dart';
export 'tally_account_picker.dart';
export 'tally_button.dart';
export 'tally_card.dart';
export 'tally_empty_state.dart';
export 'tally_form_fields.dart';
export 'tally_settings_ui.dart';
export 'tally_sheet_or_dialog.dart';

const _uuid = Uuid();

String safeMessage(Object error) =>
    error is Failure ? error.message : '操作未完成，请重试。';

/// "1234.50" from minor units.
String formatMinor(BigInt minor) => Money.minor(minor).decimal;

/// Formats signed minor units with currency symbol before magnitude (`¥12.34`
/// or `-¥12.34`), preventing `¥-12.34` sign inversion.
String formatCurrencyMinor(BigInt minor, [String symbol = '¥']) =>
    minor.isNegative
    ? '-$symbol${formatMinor(-minor)}'
    : '$symbol${formatMinor(minor)}';

/// Safely watches global `hideAssetMoney` without instantiating
/// [databaseProvider] in mock-only widget tests.
bool watchHideAssetMoney(WidgetRef ref) {
  if (!ref.exists(databaseProvider) && !ref.exists(appSettingsProvider)) {
    return false;
  }
  return ref.watch(
    appSettingsProvider.select((v) => v.value?.hideAssetMoney ?? false),
  );
}

/// Safely watches [AssetListDisplayPrefs] without instantiating
/// [databaseProvider] in mock-only widget tests.
AssetListDisplayPrefs watchAssetListDisplayPrefs(WidgetRef ref) {
  if (!ref.exists(databaseProvider) &&
      !ref.exists(assetListDisplayPrefsProvider)) {
    return AssetListDisplayPrefs.defaults;
  }
  return ref.watch(assetListDisplayPrefsProvider).value ??
      AssetListDisplayPrefs.defaults;
}

/// Returns `true` when [assetId] must be masked as `'***'` under either global
/// `hideAssetMoney` or per-account `hiddenAmountAssetIds`.
bool watchIsAssetAmountHidden(WidgetRef ref, int? assetId) {
  if (watchHideAssetMoney(ref)) return true;
  if (assetId == null || assetId <= 0) return false;
  return watchAssetListDisplayPrefs(ref).hiddenAmountAssetIds.contains(assetId);
}

/// Non-watching counterpart of [watchHideAssetMoney] for `initState` and
/// event callbacks outside `build()`.
bool readHideAssetMoney(WidgetRef ref) {
  if (!ref.exists(databaseProvider) && !ref.exists(appSettingsProvider)) {
    return false;
  }
  return ref.read(appSettingsProvider).value?.hideAssetMoney ?? false;
}

/// Non-watching counterpart of [watchAssetListDisplayPrefs] for `initState`
/// and event callbacks outside `build()`.
AssetListDisplayPrefs readAssetListDisplayPrefs(WidgetRef ref) {
  if (!ref.exists(databaseProvider) &&
      !ref.exists(assetListDisplayPrefsProvider)) {
    return AssetListDisplayPrefs.defaults;
  }
  return ref.read(assetListDisplayPrefsProvider).value ??
      AssetListDisplayPrefs.defaults;
}

/// Non-watching counterpart of [watchIsAssetAmountHidden] for `initState` and
/// event callbacks outside `build()`.
bool readIsAssetAmountHidden(WidgetRef ref, int? assetId) {
  if (readHideAssetMoney(ref)) return true;
  if (assetId == null || assetId <= 0) return false;
  return readAssetListDisplayPrefs(ref).hiddenAmountAssetIds.contains(assetId);
}

/// Keeps the same command id while the submitted payload is unchanged, so a
/// retried submit is idempotent and an edited form gets a new id (ADR-009).
final class CommandIds {
  String? _payload;
  String? _id;
  String forPayload(Object? payload) {
    final text = jsonEncode(payload);
    if (text != _payload || _id == null) {
      _payload = text;
      _id = _uuid.v4();
    }
    return _id!;
  }
}

class ErrorView extends ConsumerWidget {
  const ErrorView(this.error, {super.key});
  final Object error;
  @override
  Widget build(BuildContext context, WidgetRef ref) => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(safeMessage(error), textAlign: TextAlign.center),
          const SizedBox(height: 16),
          TallySoftButton(
            onPressed: () => ref.invalidate(databaseProvider),
            child: const Text('重试'),
          ),
        ],
      ),
    ),
  );
}

class Loading extends StatelessWidget {
  const Loading({super.key});
  @override
  Widget build(BuildContext context) =>
      const Center(child: CircularProgressIndicator());
}

/// Renders an AsyncValue with shared loading/error views.
Widget asyncBody<T>(AsyncValue<T> value, Widget Function(T data) data) =>
    value.when(
      data: data,
      loading: () => const Loading(),
      error: (e, _) => ErrorView(e),
    );

Future<bool> confirm(
  BuildContext context, {
  required String title,
  String? message,
  String ok = '确定',
}) => showTallyConfirmSheetOrDialog(
  context,
  title: title,
  message: message ?? '',
  okLabel: ok,
);

String two(int v) => v.toString().padLeft(2, '0');
String formatDate(DateTime d) => '${d.year}-${two(d.month)}-${two(d.day)}';
String formatDateTime(DateTime d) =>
    '${formatDate(d)} ${two(d.hour)}:${two(d.minute)}';
