import '../../core/failure.dart';
import '../../data/db/database.dart';
import '../../domain/ledger/effects.dart'
    show effectiveBalanceAdjustAssetId, effectiveReimburseAssetId;
import '../../domain/ledger/record_extra.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/asset_overview.dart' show normalizeCurrency;
import '../../domain/rules/batch_edit_rules.dart'
    show isInstallmentGeneratedRecord;
import '../../domain/rules/currency_rates.dart' show baseCurrency;
import '../../domain/rules/debt_rules.dart' show LoanInfo;
import '../common/common.dart';

final class RecordLabel {
  const RecordLabel(this.title, this.subtitle, this.amount);
  final String title;
  final String subtitle;
  final String amount;
}

bool _isDepositDebtAsset(List<Asset> assets, int id) {
  if (id == noRef) return false;
  final hit = assets.where((a) => a.id == id).firstOrNull;
  if (hit == null ||
      hit.type != AssetType.debt ||
      hit.subType != AssetType.debtLend) {
    return false;
  }
  try {
    return LoanInfo.parse(hit.loanInfo).isDeposit;
  } on Failure {
    return false;
  }
}

String assetName(List<Asset> assets, int id) => id == noRef
    ? '无账户'
    : assets.where((a) => a.id == id).firstOrNull?.name ?? '账户已删除';

String categoryName(List<RecordCategory> categories, int id) {
  final cat = categories.where((c) => c.id == id).firstOrNull;
  if (cat == null) return '未分类';
  if (cat.parentCatId != noRef && cat.parentCatId != -1) {
    final parent = categories.where((c) => c.id == cat.parentCatId).firstOrNull;
    if (parent != null) {
      return '${parent.name} · ${cat.name}';
    }
  }
  return cat.name;
}

/// Adds the entered foreign amount ("USD 100.00") when a bill was recorded in
/// another currency than the one it was booked in.
///
/// When [omitRedundantAssetId] is provided (e.g. inside that account's own
/// detail page), single-account records omit repeating that account's name in
/// [RecordLabel.subtitle], while dual-account transfers/loans still display
/// `转出户 → 转入户`.
RecordLabel recordLabel(
  LedgerRecord r,
  List<RecordCategory> categories,
  List<Asset> assets, {
  int? omitRedundantAssetId,
}) {
  CurrencySnapshot? snap;
  try {
    snap = RecordExtra.parse(r.extraInfo).currency;
  } on Object {
    snap = null;
  }
  final bookedCurrency = _resolveBookedCurrency(
    r,
    assets,
    snap,
    omitRedundantAssetId: omitRedundantAssetId,
  );
  final label = _recordLabel(
    r,
    categories,
    assets,
    snap: snap,
    bookedCurrency: bookedCurrency,
    omitRedundantAssetId: omitRedundantAssetId,
  );
  if (snap == null || !snap.isValid || snap.assetCode == null) {
    return label;
  }
  final sc = normalizeCurrency(snap.sourceCode) ?? baseCurrency;
  final ac = normalizeCurrency(snap.assetCode) ?? baseCurrency;
  if (sc == ac) {
    return label;
  }
  final disc = (r.discountMinor != null && r.discountMinor! > BigInt.zero)
      ? r.discountMinor!
      : BigInt.zero;
  final String fx;
  if (r.type == RecordType.transfer) {
    final isTargetPerspective =
        omitRedundantAssetId != null &&
        omitRedundantAssetId != noRef &&
        omitRedundantAssetId == r.toAssetId;
    if (isTargetPerspective) {
      fx = '转出 $sc ${formatMinor(r.moneyMinor.abs())}';
    } else if (disc > BigInt.zero) {
      return label;
    } else if (snap.assetNet != null) {
      fx = '转入 $ac ${formatMinor(snap.assetNet!)}';
    } else {
      return label;
    }
  } else if (r.type == RecordType.repay) {
    if (disc > BigInt.zero &&
        (omitRedundantAssetId == null || omitRedundantAssetId != r.toAssetId)) {
      return label;
    }
    fx = '$sc ${formatMinor(snap.sourceGross.abs())}';
  } else {
    final grossAbs = snap.sourceGross.abs();
    final netSource = grossAbs > disc ? grossAbs - disc : BigInt.zero;
    final signedSource = snap.sourceGross.isNegative ? -netSource : netSource;
    fx = '$sc ${formatMinor(signedSource.abs())}';
  }
  return RecordLabel(
    label.title,
    label.subtitle.isEmpty ? fx : '${label.subtitle} · $fx',
    label.amount,
  );
}

String? _assetCurrencyCode(List<Asset> assets, int id) {
  if (id == noRef) return null;
  final hit = assets.where((a) => a.id == id).firstOrNull;
  return normalizeCurrency(hit?.currency);
}

String _resolveBookedCurrency(
  LedgerRecord r,
  List<Asset> assets,
  CurrencySnapshot? snap, {
  int? omitRedundantAssetId,
}) {
  if (r.type == RecordType.transfer) {
    final isTargetPerspective =
        omitRedundantAssetId != null &&
        omitRedundantAssetId != noRef &&
        omitRedundantAssetId == r.toAssetId;
    if (isTargetPerspective) {
      if (snap != null && snap.isValid && snap.assetCode != null) {
        return normalizeCurrency(snap.assetCode) ?? baseCurrency;
      }
      return _assetCurrencyCode(assets, r.toAssetId) ??
          _assetCurrencyCode(assets, r.fromAssetId) ??
          baseCurrency;
    }
    if (snap != null && snap.isValid) {
      return normalizeCurrency(snap.sourceCode) ?? baseCurrency;
    }
    return _assetCurrencyCode(assets, r.fromAssetId) ?? baseCurrency;
  }
  if (snap != null && snap.isValid) {
    final ac = normalizeCurrency(snap.assetCode);
    if (ac != null) return ac;
  }
  return switch (r.type) {
    RecordType.reimbursable =>
      _assetCurrencyCode(
            assets,
            effectiveReimburseAssetId(r.fromAssetId, r.assetId),
          ) ??
          baseCurrency,
    RecordType.balanceAdjust =>
      _assetCurrencyCode(
            assets,
            effectiveBalanceAdjustAssetId(r.fromAssetId, r.assetId),
          ) ??
          baseCurrency,
    RecordType.borrowIn || RecordType.collect =>
      _assetCurrencyCode(assets, r.toAssetId) ??
          _assetCurrencyCode(assets, r.fromAssetId) ??
          _assetCurrencyCode(assets, r.assetId) ??
          baseCurrency,
    RecordType.lendOut || RecordType.repay =>
      _assetCurrencyCode(assets, r.fromAssetId) ??
          _assetCurrencyCode(assets, r.toAssetId) ??
          _assetCurrencyCode(assets, r.assetId) ??
          baseCurrency,
    RecordType.debtInterest =>
      r.subType == RecordDirection.income
          ? (_assetCurrencyCode(assets, r.toAssetId) ??
                _assetCurrencyCode(assets, r.fromAssetId) ??
                _assetCurrencyCode(assets, r.assetId) ??
                baseCurrency)
          : (_assetCurrencyCode(assets, r.fromAssetId) ??
                _assetCurrencyCode(assets, r.toAssetId) ??
                _assetCurrencyCode(assets, r.assetId) ??
                baseCurrency),
    _ => _assetCurrencyCode(assets, r.assetId) ?? baseCurrency,
  };
}

String _pairAssets(List<Asset> assets, int fromId, int toId) {
  if (fromId != noRef && toId != noRef) {
    return '${assetName(assets, fromId)} → ${assetName(assets, toId)}';
  }
  if (fromId != noRef) return assetName(assets, fromId);
  if (toId != noRef) return assetName(assets, toId);
  return '';
}

String _singleAssetSubtitle(
  List<Asset> assets,
  int id, {
  required bool allowNoAccountLabel,
  int? omitRedundantAssetId,
}) {
  if (omitRedundantAssetId != null && id == omitRedundantAssetId) {
    return '';
  }
  if (id == noRef) {
    return allowNoAccountLabel ? assetName(assets, id) : '';
  }
  return assetName(assets, id);
}

RecordLabel _recordLabel(
  LedgerRecord r,
  List<RecordCategory> categories,
  List<Asset> assets, {
  required CurrencySnapshot? snap,
  required String bookedCurrency,
  int? omitRedundantAssetId,
}) {
  final codePrefix = bookedCurrency == baseCurrency ? '' : '$bookedCurrency ';
  final absAmount = '$codePrefix${formatMinor(r.moneyMinor.abs())}';
  final amount = '$codePrefix${formatMinor(r.moneyMinor)}';
  if ((r.type == RecordType.expense || r.type == RecordType.income) &&
      r.moneyMinor < BigInt.zero) {
    final isInstRounding = isInstallmentGeneratedRecord(r.installment);
    final catTitle = categoryName(categories, r.recordCatId);
    return RecordLabel(
      isInstRounding ? catTitle : '退款 · $catTitle',
      [
        _singleAssetSubtitle(
          assets,
          r.assetId,
          allowNoAccountLabel: false,
          omitRedundantAssetId: omitRedundantAssetId,
        ),
        r.remark,
      ].where((s) => s.isNotEmpty).join(' · '),
      '${r.type == RecordType.expense ? '+' : '-'}$absAmount',
    );
  }
  switch (r.type) {
    case RecordType.expense:
      return RecordLabel(
        categoryName(categories, r.recordCatId),
        [
          _singleAssetSubtitle(
            assets,
            r.assetId,
            allowNoAccountLabel: false,
            omitRedundantAssetId: omitRedundantAssetId,
          ),
          r.remark,
        ].where((s) => s.isNotEmpty).join(' · '),
        '-$amount',
      );
    case RecordType.income:
      return RecordLabel(
        categoryName(categories, r.recordCatId),
        [
          _singleAssetSubtitle(
            assets,
            r.assetId,
            allowNoAccountLabel: false,
            omitRedundantAssetId: omitRedundantAssetId,
          ),
          r.remark,
        ].where((s) => s.isNotEmpty).join(' · '),
        '+$amount',
      );
    case RecordType.transfer:
      final disc = (r.discountMinor != null && r.discountMinor! > BigInt.zero)
          ? r.discountMinor!
          : BigInt.zero;
      final isTargetPerspective =
          omitRedundantAssetId != null &&
          omitRedundantAssetId != noRef &&
          omitRedundantAssetId == r.toAssetId;
      final fromCode =
          (snap != null && snap.isValid
              ? normalizeCurrency(snap.sourceCode)
              : null) ??
          _assetCurrencyCode(assets, r.fromAssetId) ??
          baseCurrency;
      final toCode =
          (snap != null && snap.isValid
              ? normalizeCurrency(snap.assetCode)
              : null) ??
          _assetCurrencyCode(assets, r.toAssetId) ??
          fromCode;
      final targetMinor =
          (snap != null && snap.isValid && snap.assetNet != null)
          ? snap.assetNet!
          : (fromCode == toCode ? r.moneyMinor + disc : r.moneyMinor);
      final displayMinor = isTargetPerspective ? targetMinor : r.moneyMinor;
      final fromPrefix = fromCode == baseCurrency ? '' : '$fromCode ';
      final toPrefix = (toCode == baseCurrency && fromCode == baseCurrency)
          ? ''
          : '$toCode ';
      return RecordLabel(
        '转账',
        [
          '${assetName(assets, r.fromAssetId)} → ${assetName(assets, r.toAssetId)}',
          r.remark,
          if (disc > BigInt.zero) ...[
            '优惠 $fromPrefix${formatMinor(disc)}',
            if (!isTargetPerspective) '到账 $toPrefix${formatMinor(targetMinor)}',
          ],
        ].where((s) => s.isNotEmpty).join(' · '),
        '$codePrefix${formatMinor(displayMinor)}',
      );
    case RecordType.fee:
      return RecordLabel(
        '手续费',
        [
          _singleAssetSubtitle(
            assets,
            r.assetId,
            allowNoAccountLabel: true,
            omitRedundantAssetId: omitRedundantAssetId,
          ),
          r.remark,
        ].where((s) => s.isNotEmpty).join(' · '),
        r.moneyMinor < BigInt.zero ? '+$absAmount' : '-$amount',
      );
    case RecordType.reimbursable:
      final effectiveFrom = effectiveReimburseAssetId(r.fromAssetId, r.assetId);
      return RecordLabel(
        '${categoryName(categories, r.recordCatId)}（报销）',
        [
          _singleAssetSubtitle(
            assets,
            effectiveFrom,
            allowNoAccountLabel: false,
            omitRedundantAssetId: omitRedundantAssetId,
          ),
          r.remark,
        ].where((s) => s.isNotEmpty).join(' · '),
        r.moneyMinor < BigInt.zero ? '+$absAmount' : '-$amount',
      );
    case RecordType.reimburseReceipt:
      return RecordLabel(
        '报销收款',
        [
          _singleAssetSubtitle(
            assets,
            r.assetId,
            allowNoAccountLabel: true,
            omitRedundantAssetId: omitRedundantAssetId,
          ),
          r.remark,
        ].where((s) => s.isNotEmpty).join(' · '),
        '+$amount',
      );
    case RecordType.advanceIncome:
      final settled = RecordExtra.parse(r.extraInfo).advance != null;
      return RecordLabel(
        '${categoryName(categories, r.recordCatId)}（预收·${settled ? '已结算' : '待结算'}）',
        [
          _singleAssetSubtitle(
            assets,
            r.assetId,
            allowNoAccountLabel: false,
            omitRedundantAssetId: omitRedundantAssetId,
          ),
          r.remark,
        ].where((s) => s.isNotEmpty).join(' · '),
        '+$amount',
      );
    case RecordType.advanceExpense:
      final settled = RecordExtra.parse(r.extraInfo).advance != null;
      return RecordLabel(
        '${categoryName(categories, r.recordCatId)}（预支·${settled ? '已结算' : '待结算'}）',
        [
          _singleAssetSubtitle(
            assets,
            r.assetId,
            allowNoAccountLabel: false,
            omitRedundantAssetId: omitRedundantAssetId,
          ),
          r.remark,
        ].where((s) => s.isNotEmpty).join(' · '),
        '-$amount',
      );
    case RecordType.balanceAdjust:
      return RecordLabel(
        '余额调整',
        [
          _singleAssetSubtitle(
            assets,
            effectiveBalanceAdjustAssetId(r.fromAssetId, r.assetId),
            allowNoAccountLabel: false,
            omitRedundantAssetId: omitRedundantAssetId,
          ),
          r.remark,
        ].where((s) => s.isNotEmpty).join(' · '),
        r.moneyMinor < BigInt.zero ? '-$absAmount' : '+$absAmount',
      );
    case RecordType.borrowIn:
    case RecordType.collect:
      return RecordLabel(
        _isDepositDebtAsset(assets, r.fromAssetId)
            ? '退押金'
            : (RecordType.names[r.type] ?? '借贷'),
        [
          _pairAssets(assets, r.fromAssetId, r.toAssetId),
          r.remark,
        ].where((s) => s.isNotEmpty).join(' · '),
        '+$amount',
      );
    case RecordType.lendOut:
      return RecordLabel(
        _isDepositDebtAsset(assets, r.toAssetId)
            ? '交押金'
            : (RecordType.names[r.type] ?? '借贷'),
        [
          _pairAssets(assets, r.fromAssetId, r.toAssetId),
          r.remark,
        ].where((s) => s.isNotEmpty).join(' · '),
        '-$amount',
      );
    case RecordType.repay:
      final repayDisc =
          (r.discountMinor != null && r.discountMinor! > BigInt.zero)
          ? r.discountMinor!
          : BigInt.zero;
      final isDebtPerspective =
          omitRedundantAssetId != null &&
          omitRedundantAssetId != noRef &&
          omitRedundantAssetId == r.toAssetId;
      final debtCode =
          (snap != null && snap.isValid
              ? normalizeCurrency(snap.sourceCode)
              : null) ??
          _assetCurrencyCode(assets, r.toAssetId) ??
          bookedCurrency;
      final repaidMinor = (snap != null && snap.isValid)
          ? snap.sourceGross.abs()
          : (r.moneyMinor.abs() + repayDisc);
      final debtPrefix =
          (debtCode == baseCurrency && bookedCurrency == baseCurrency)
          ? ''
          : '$debtCode ';
      return RecordLabel(
        RecordType.names[r.type] ?? '借贷',
        [
          _pairAssets(assets, r.fromAssetId, r.toAssetId),
          r.remark,
          if (repayDisc > BigInt.zero) ...[
            '优惠 $codePrefix${formatMinor(repayDisc)}',
            if (!isDebtPerspective) '到账 $debtPrefix${formatMinor(repaidMinor)}',
          ],
        ].where((s) => s.isNotEmpty).join(' · '),
        '-$amount',
      );
    case RecordType.debtInterest:
      final isIncome = r.subType == RecordDirection.income;
      return RecordLabel(
        RecordType.names[r.type] ?? '借贷利息',
        [
          _pairAssets(assets, r.fromAssetId, r.toAssetId),
          r.remark,
        ].where((s) => s.isNotEmpty).join(' · '),
        '${isIncome ? '+' : '-'}$amount',
      );
    case RecordType.installmentPrincipal:
      return RecordLabel(
        RecordType.names[r.type] ?? '分期本金',
        [
          _singleAssetSubtitle(
            assets,
            r.assetId,
            allowNoAccountLabel: false,
            omitRedundantAssetId: omitRedundantAssetId,
          ),
          r.remark,
        ].where((s) => s.isNotEmpty).join(' · '),
        r.moneyMinor < BigInt.zero ? '+$absAmount' : '-$amount',
      );
    case RecordType.depositInterest:
      return RecordLabel(
        RecordType.names[r.type] ?? '定存收益',
        [
          _singleAssetSubtitle(
            assets,
            r.assetId,
            allowNoAccountLabel: false,
            omitRedundantAssetId: omitRedundantAssetId,
          ),
          r.remark,
        ].where((s) => s.isNotEmpty).join(' · '),
        '+$amount',
      );
    default:
      return RecordLabel(RecordType.names[r.type] ?? '账单', r.remark, amount);
  }
}
