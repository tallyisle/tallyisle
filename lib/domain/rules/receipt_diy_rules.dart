import 'dart:convert';

import '../../core/failure.dart';
import '../../core/money.dart';
import '../ledger/effects.dart';
import '../ledger/record_extra.dart';
import '../ledger/record_relations.dart';
import '../model/codes.dart';

// ---------------------------------------------------------------------------
// docs/modules/batch-and-receipt.md R5: Bill Image Attachment Path & CSV/JSON Rules
// ---------------------------------------------------------------------------

const int maxBillImages = 9;
const int maxAttachmentFileNameLength = 180;

/// Validates a single relative attachment filename under `<support>/attachments/`.
///
/// Strictly rejects empty strings, path traversal (`..`), path separators (`/`
/// or `\`), drive colons (`:`), leading dots, `.tmp` staging suffixes, and
/// ASCII control characters (R5).
String validateAttachmentFileName(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) {
    throw const Failure(FailureCode.validation, '图片附件文件名不能为空');
  }
  if (trimmed.length > maxAttachmentFileNameLength) {
    throw const Failure(FailureCode.validation, '图片附件文件名过长');
  }
  if (trimmed.contains('/') ||
      trimmed.contains(r'\') ||
      trimmed.contains('..') ||
      trimmed.contains(':') ||
      trimmed.startsWith('.')) {
    throw Failure(FailureCode.validation, '非法的图片附件路径：$trimmed');
  }
  if (trimmed.toLowerCase().endsWith('.tmp')) {
    throw Failure(FailureCode.validation, '临时文件不能作为正式图片附件：$trimmed');
  }
  for (final code in trimmed.codeUnits) {
    if (code < 32 || code == 127) {
      throw const Failure(FailureCode.validation, '图片附件文件名包含非法控制字符');
    }
  }
  return trimmed;
}

/// Parses `record.images` (comma-joined string or legacy `[{"fname":...}]` JSON)
/// into up to [maxBillImages] safe relative filenames (R5).
List<String> parseRecordImages(String? raw) {
  if (raw == null) return const <String>[];
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return const <String>[];

  final candidates = <String>[];
  if (trimmed.startsWith('[')) {
    final Object? decoded;
    try {
      decoded = jsonDecode(trimmed);
    } on FormatException {
      throw const Failure(FailureCode.validation, '账单图片字段 JSON 格式损坏');
    }
    if (decoded is! List) {
      throw const Failure(FailureCode.validation, '账单图片字段必须为列表');
    }
    for (final item in decoded) {
      if (item == null) continue;
      if (item is String) {
        if (item.trim().isNotEmpty) candidates.add(item);
      } else if (item is Map) {
        final fname = item['fname'] ?? item['fileName'] ?? item['name'];
        if (fname is String && fname.trim().isNotEmpty) {
          candidates.add(fname);
        } else {
          throw const Failure(FailureCode.validation, '账单图片对象缺少有效文件名');
        }
      } else {
        throw const Failure(FailureCode.validation, '账单图片条目类型无效');
      }
    }
  } else {
    for (final part in trimmed.split(',')) {
      if (part.trim().isNotEmpty) {
        candidates.add(part);
      }
    }
  }

  final seen = <String>{};
  final result = <String>[];
  for (final c in candidates) {
    final safe = validateAttachmentFileName(c);
    if (seen.add(safe)) {
      result.add(safe);
    }
  }
  if (result.length > maxBillImages) {
    throw const Failure(FailureCode.validation, '单笔账单最多添加 9 张图片');
  }
  return List<String>.unmodifiable(result);
}

/// Encodes up to [maxBillImages] validated relative filenames into `record.images`
/// storage format (`null` when empty, comma-joined otherwise) (R5).
String? encodeRecordImages(Iterable<String> fileNames) {
  final seen = <String>{};
  final cleaned = <String>[];
  for (final name in fileNames) {
    final safe = validateAttachmentFileName(name);
    if (seen.add(safe)) {
      cleaned.add(safe);
    }
  }
  if (cleaned.length > maxBillImages) {
    throw const Failure(FailureCode.validation, '单笔账单最多添加 9 张图片');
  }
  return cleaned.isEmpty ? null : cleaned.join(',');
}

/// Collects safe filenames referenced across `record.images`, `record_period.images`,
/// and `installment.images` (ignoring corrupt rows only on explicit lenient scan
/// while keeping any raw token conservative so valid files are never misdeleted).
Set<String> collectReferencedAttachmentNames(
  Iterable<String?> rawImageColumns,
) {
  final referenced = <String>{};
  for (final raw in rawImageColumns) {
    if (raw == null || raw.trim().isEmpty) continue;
    try {
      referenced.addAll(parseRecordImages(raw));
    } on Failure {
      // Conservative fallback: keep any raw comma token so a malformed row with
      // >9 images never causes live files to be treated as orphans.
      for (final token in raw.split(',')) {
        final t = token.trim();
        if (t.isNotEmpty) referenced.add(t);
      }
    }
  }
  return referenced;
}

/// Computes unreferenced attachment filenames present on disk (R5).
List<String> computeOrphanAttachmentNames({
  required Iterable<String> filesOnDisk,
  required Iterable<String?> referencedImageColumns,
}) {
  final referenced = collectReferencedAttachmentNames(referencedImageColumns);
  final orphans = <String>[];
  for (final name in filesOnDisk) {
    final trimmed = name.trim();
    if (trimmed.isEmpty || trimmed.toLowerCase().endsWith('.tmp')) continue;
    if (!referenced.contains(trimmed)) {
      orphans.add(trimmed);
    }
  }
  orphans.sort();
  return orphans;
}

// ---------------------------------------------------------------------------
// docs/modules/batch-and-receipt.md R6: BillLocationInfo (`RecordExtra.raw['loc']`)
// ---------------------------------------------------------------------------

const _corruptLocation = Failure(FailureCode.corruptData, '账单位置信息格式损坏');

double? _parseOptionalCoord(
  Object? raw, {
  required double min,
  required double max,
  required String label,
}) {
  if (raw == null) return null;
  final double? val = switch (raw) {
    num n => n.toDouble(),
    String s when s.trim().isEmpty => null,
    String s => double.tryParse(s.trim()),
    _ => throw _corruptLocation,
  };
  if (val == null) {
    if (raw is String && raw.trim().isNotEmpty) {
      throw Failure(FailureCode.validation, '$label格式无效');
    }
    return null;
  }
  if (!val.isFinite || val < min || val > max) {
    throw Failure(FailureCode.validation, '$label超出有效范围（$min..$max）');
  }
  return val;
}

/// Geographic / place annotation stored in `record.extra_info.loc` (docs/modules/batch-and-receipt.md R6).
final class BillLocationInfo {
  BillLocationInfo({
    String name = '',
    String simpleName = '',
    this.latitude,
    this.longitude,
  }) : name = name.trim(),
       simpleName = simpleName.trim() {
    if (this.name.length > 200 || this.simpleName.length > 100) {
      throw const Failure(FailureCode.validation, '地点名称过长');
    }
    if ((latitude == null) != (longitude == null)) {
      throw const Failure(FailureCode.validation, '经纬度必须同时填写或同时留空');
    }
    if (latitude != null) {
      if (!latitude!.isFinite || latitude! < -90 || latitude! > 90) {
        throw const Failure(FailureCode.validation, '纬度须在 -90 到 90 之间');
      }
    }
    if (longitude != null) {
      if (!longitude!.isFinite || longitude! < -180 || longitude! > 180) {
        throw const Failure(FailureCode.validation, '经度须在 -180 到 180 之间');
      }
    }
  }

  final String name;
  final String simpleName;
  final double? latitude;
  final double? longitude;

  bool get isEmpty =>
      name.isEmpty &&
      simpleName.isEmpty &&
      latitude == null &&
      longitude == null;

  String get displayLabel {
    if (simpleName.isNotEmpty) return simpleName;
    if (name.isNotEmpty) return name;
    if (latitude != null && longitude != null) {
      return '${latitude!.toStringAsFixed(4)}, ${longitude!.toStringAsFixed(4)}';
    }
    return '';
  }

  String? get detailAddress =>
      simpleName.isNotEmpty && name.isNotEmpty && name != simpleName
      ? name
      : null;

  Map<String, Object> toJson() => {
    'name': name,
    'simpleName': simpleName,
    if (latitude != null) 'latitude': latitude!,
    if (longitude != null) 'longitude': longitude!,
  };

  static BillLocationInfo? fromJson(Object? json) {
    if (json == null) return null;
    if (json is! Map) throw _corruptLocation;
    final rawName = json['name'] ?? json['address'] ?? '';
    final rawSimple = json['simpleName'] ?? json['simple_name'] ?? '';
    if (rawName is! String || rawSimple is! String) {
      throw _corruptLocation;
    }
    final lat = _parseOptionalCoord(
      json['latitude'] ?? json['lat'],
      min: -90,
      max: 90,
      label: '纬度',
    );
    final lng = _parseOptionalCoord(
      json['longitude'] ?? json['lng'] ?? json['lon'],
      min: -180,
      max: 180,
      label: '经度',
    );
    if ((lat == null) != (lng == null)) {
      // Tolerate partial legacy coords by dropping unpaired coordinate if text exists.
      if (rawName.trim().isEmpty && rawSimple.trim().isEmpty) {
        return null;
      }
      return BillLocationInfo(name: rawName, simpleName: rawSimple);
    }
    final info = BillLocationInfo(
      name: rawName,
      simpleName: rawSimple,
      latitude: lat,
      longitude: lng,
    );
    return info.isEmpty ? null : info;
  }

  @override
  bool operator ==(Object other) =>
      other is BillLocationInfo &&
      other.name == name &&
      other.simpleName == simpleName &&
      other.latitude == latitude &&
      other.longitude == longitude;

  @override
  int get hashCode => Object.hash(name, simpleName, latitude, longitude);
}

/// Typed `loc` accessor on [RecordExtra] without mutating unknown keys (docs/modules/batch-and-receipt.md R6).
extension RecordExtraLocation on RecordExtra {
  BillLocationInfo? get location => BillLocationInfo.fromJson(raw['loc']);

  set location(BillLocationInfo? value) {
    if (value == null || value.isEmpty) {
      raw.remove('loc');
    } else {
      raw['loc'] = value.toJson();
    }
  }
}

// ---------------------------------------------------------------------------
// docs/modules/batch-and-receipt.md R6: DiyToolbarConfig (`ti_preference` key `record_diy_toolbar`)
// ---------------------------------------------------------------------------

const String prefKeyRecordDiyToolbar = 'record_diy_toolbar';

enum DiyToolbarAction {
  tags('tags', '标签', '为账单绑定一个或多个分类标签'),
  images('images', '图片', '添加最多 9 张小票或实物照片附件'),
  discount('discount', '优惠', '记录立减、红包或满减优惠金额'),
  location('location', '位置', '记录消费地点简称与详细地址'),
  excludeBudget('exclude_budget', '不计入预算', '开启后本笔账单不占用当期预算额度'),
  excludeExIn('exclude_ex_in', '不计入收支', '开启后本笔账单不计入月度/年度收支统计'),
  currency('currency', '多币种', '选择外币录入并按汇率折算入账金额'),
  templates('templates', '模板', '从常用记账模板快速填充账单内容'),
  frequentRemarks(
    'frequent_remarks',
    '常用备注',
    '展示分类常用备注候选条并自动统计备注词频',
    defaultEnabled: false,
  ),
  keypadMultiplyDivide(
    'keypad_mul_div',
    '乘除运算',
    '开启后在记账数字键盘长按 + / − 可输入 × / ÷',
    defaultEnabled: false,
  ),
  autoSelectFirstCategory(
    'auto_select_first_cat',
    '默认选中首个分类',
    '每次进入记一笔或切换类型时，自动选中排在第一位的分类',
    defaultEnabled: false,
  ),
  autoLinkCategoryAccount(
    'auto_link_category_account',
    '分类关联上次账户',
    '选分类时自动带出该分类上一笔的账户',
    defaultEnabled: false,
  );

  const DiyToolbarAction(
    this.key,
    this.label,
    this.description, {
    this.defaultEnabled = true,
  });
  final String key;
  final String label;
  final String description;
  final bool defaultEnabled;

  /// Whether this action renders as a reorderable pill in the record-editor
  /// toolbar (`true` for the 7 draggable toolbar pills; `false` for the 5 fixed
  /// auxiliary switches).
  bool get isSortableToolbarPill => switch (this) {
    DiyToolbarAction.tags ||
    DiyToolbarAction.images ||
    DiyToolbarAction.discount ||
    DiyToolbarAction.location ||
    DiyToolbarAction.excludeBudget ||
    DiyToolbarAction.excludeExIn ||
    DiyToolbarAction.currency => true,
    DiyToolbarAction.templates ||
    DiyToolbarAction.frequentRemarks ||
    DiyToolbarAction.keypadMultiplyDivide ||
    DiyToolbarAction.autoSelectFirstCategory ||
    DiyToolbarAction.autoLinkCategoryAccount => false,
  };

  static DiyToolbarAction? fromKey(String key) {
    for (final a in values) {
      if (a.key == key) return a;
    }
    return null;
  }
}

enum RecordDatePickerStyle {
  calendar('calendar'),
  wheel('wheel');

  const RecordDatePickerStyle(this.key);
  final String key;

  static RecordDatePickerStyle fromKey(Object? raw) => raw == 'wheel'
      ? RecordDatePickerStyle.wheel
      : RecordDatePickerStyle.calendar;
}

enum RecordTimePickerStyle {
  wheel('wheel'),
  dial('dial');

  const RecordTimePickerStyle(this.key);
  final String key;

  static RecordTimePickerStyle fromKey(Object? raw) =>
      raw == 'dial' ? RecordTimePickerStyle.dial : RecordTimePickerStyle.wheel;
}

final class DiyToolbarItem {
  const DiyToolbarItem({required this.action, this.enabled = true});

  final DiyToolbarAction action;
  final bool enabled;

  DiyToolbarItem copyWith({bool? enabled}) =>
      DiyToolbarItem(action: action, enabled: enabled ?? this.enabled);

  Map<String, Object> toJson() => {'key': action.key, 'enabled': enabled};

  @override
  bool operator ==(Object other) =>
      other is DiyToolbarItem &&
      other.action == action &&
      other.enabled == enabled;

  @override
  int get hashCode => Object.hash(action, enabled);
}

/// Customizable order & visibility of record-editor toolbar buttons (docs/modules/batch-and-receipt.md R6).
final class DiyToolbarConfig {
  DiyToolbarConfig._(
    List<DiyToolbarItem> items, {
    this.datePickerStyle = RecordDatePickerStyle.calendar,
    this.timePickerStyle = RecordTimePickerStyle.wheel,
    this.autoSelectDefaultAccount = false,
    int defaultAccountId = noRef,
  }) : defaultAccountId = defaultAccountId > 0 ? defaultAccountId : noRef,
       items = List<DiyToolbarItem>.unmodifiable(items);

  factory DiyToolbarConfig.defaults() => DiyToolbarConfig._(
    [
      for (final action in DiyToolbarAction.values)
        DiyToolbarItem(action: action, enabled: action.defaultEnabled),
    ],
    datePickerStyle: RecordDatePickerStyle.calendar,
    timePickerStyle: RecordTimePickerStyle.wheel,
    autoSelectDefaultAccount: false,
    defaultAccountId: noRef,
  );

  factory DiyToolbarConfig.normalize(
    Iterable<DiyToolbarItem> rawItems, {
    RecordDatePickerStyle datePickerStyle = RecordDatePickerStyle.calendar,
    RecordTimePickerStyle timePickerStyle = RecordTimePickerStyle.wheel,
    bool autoSelectDefaultAccount = false,
    int defaultAccountId = noRef,
  }) {
    final seen = <DiyToolbarAction>{};
    final normalized = <DiyToolbarItem>[];
    for (final item in rawItems) {
      if (seen.add(item.action)) {
        normalized.add(item);
      }
    }
    for (final action in DiyToolbarAction.values) {
      if (seen.add(action)) {
        normalized.add(
          DiyToolbarItem(action: action, enabled: action.defaultEnabled),
        );
      }
    }
    return DiyToolbarConfig._(
      normalized,
      datePickerStyle: datePickerStyle,
      timePickerStyle: timePickerStyle,
      autoSelectDefaultAccount: autoSelectDefaultAccount,
      defaultAccountId: defaultAccountId,
    );
  }

  final List<DiyToolbarItem> items;
  final RecordDatePickerStyle datePickerStyle;
  final RecordTimePickerStyle timePickerStyle;
  final bool autoSelectDefaultAccount;
  final int defaultAccountId;

  List<DiyToolbarAction> get visibleActions => [
    for (final item in items)
      if (item.enabled) item.action,
  ];

  /// The 7 draggable toolbar pill items in their user-configured relative order.
  List<DiyToolbarItem> get sortableItems => List<DiyToolbarItem>.unmodifiable([
    for (final item in items)
      if (item.action.isSortableToolbarPill) item,
  ]);

  /// The 5 fixed auxiliary switches in canonical order (not reorderable).
  List<DiyToolbarItem> get fixedSwitchItems {
    final byAction = <DiyToolbarAction, DiyToolbarItem>{
      for (final item in items)
        if (!item.action.isSortableToolbarPill) item.action: item,
    };
    return List<DiyToolbarItem>.unmodifiable([
      for (final action in DiyToolbarAction.values)
        if (!action.isSortableToolbarPill)
          byAction[action] ??
              DiyToolbarItem(action: action, enabled: action.defaultEnabled),
    ]);
  }

  /// Moves a sortable toolbar pill from [fromIndex] to [toIndex] within
  /// [sortableItems] while preserving all fixed switches and keeping `version: 1`
  /// storage 100% compatible.
  DiyToolbarConfig moveSortableItem(int fromIndex, int toIndex) {
    final sortable = sortableItems.toList();
    if (fromIndex < 0 ||
        fromIndex >= sortable.length ||
        toIndex < 0 ||
        toIndex >= sortable.length) {
      throw const Failure(FailureCode.validation, '工具栏排序位置无效');
    }
    if (fromIndex == toIndex) return this;
    final moved = sortable.removeAt(fromIndex);
    sortable.insert(toIndex, moved);
    return DiyToolbarConfig._(
      <DiyToolbarItem>[...sortable, ...fixedSwitchItems],
      datePickerStyle: datePickerStyle,
      timePickerStyle: timePickerStyle,
      autoSelectDefaultAccount: autoSelectDefaultAccount,
      defaultAccountId: defaultAccountId,
    );
  }

  bool isEnabled(DiyToolbarAction action) =>
      items.firstWhere((e) => e.action == action).enabled;

  DiyToolbarConfig copyWithStyles({
    RecordDatePickerStyle? datePickerStyle,
    RecordTimePickerStyle? timePickerStyle,
  }) => DiyToolbarConfig._(
    items,
    datePickerStyle: datePickerStyle ?? this.datePickerStyle,
    timePickerStyle: timePickerStyle ?? this.timePickerStyle,
    autoSelectDefaultAccount: autoSelectDefaultAccount,
    defaultAccountId: defaultAccountId,
  );

  DiyToolbarConfig copyWithDefaultAccount({
    bool? autoSelectDefaultAccount,
    int? defaultAccountId,
  }) => DiyToolbarConfig._(
    items,
    datePickerStyle: datePickerStyle,
    timePickerStyle: timePickerStyle,
    autoSelectDefaultAccount:
        autoSelectDefaultAccount ?? this.autoSelectDefaultAccount,
    defaultAccountId: defaultAccountId ?? this.defaultAccountId,
  );

  DiyToolbarConfig setEnabled(DiyToolbarAction action, bool enabled) =>
      DiyToolbarConfig._(
        [
          for (final item in items)
            if (item.action == action)
              item.copyWith(enabled: enabled)
            else
              item,
        ],
        datePickerStyle: datePickerStyle,
        timePickerStyle: timePickerStyle,
        autoSelectDefaultAccount: autoSelectDefaultAccount,
        defaultAccountId: defaultAccountId,
      );

  /// Reorders items using `ReorderableListView`'s `(oldIndex, newIndex)` convention.
  DiyToolbarConfig reorderForListView(int oldIndex, int newIndex) {
    if (oldIndex < 0 || oldIndex >= items.length) {
      throw const Failure(FailureCode.validation, '工具栏原序号越界');
    }
    var target = newIndex;
    if (target > oldIndex) target -= 1;
    target = target.clamp(0, items.length - 1);
    return moveItem(oldIndex, target);
  }

  /// Moves item at [fromIndex] directly to [toIndex].
  DiyToolbarConfig moveItem(int fromIndex, int toIndex) {
    if (fromIndex < 0 ||
        fromIndex >= items.length ||
        toIndex < 0 ||
        toIndex >= items.length) {
      throw const Failure(FailureCode.validation, '工具栏排序位置无效');
    }
    if (fromIndex == toIndex) return this;
    final next = items.toList();
    final moved = next.removeAt(fromIndex);
    next.insert(toIndex, moved);
    return DiyToolbarConfig._(
      next,
      datePickerStyle: datePickerStyle,
      timePickerStyle: timePickerStyle,
      autoSelectDefaultAccount: autoSelectDefaultAccount,
      defaultAccountId: defaultAccountId,
    );
  }

  Map<String, Object> toJson() => {
    'version': 1,
    'items': [for (final item in items) item.toJson()],
    'datePickerStyle': datePickerStyle.key,
    'timePickerStyle': timePickerStyle.key,
    'autoSelectDefaultAccount': autoSelectDefaultAccount,
    'defaultAccountId': defaultAccountId,
  };

  String encode() => jsonEncode(toJson());

  static DiyToolbarConfig decode(String? raw) {
    if (raw == null || raw.trim().isEmpty) {
      return DiyToolbarConfig.defaults();
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      return DiyToolbarConfig.defaults();
    }
    final List<Object?>? rawList = switch (decoded) {
      Map m when m['items'] is List => m['items'] as List<Object?>,
      Map m
          when !m.containsKey('items') &&
              (m.containsKey('datePickerStyle') ||
                  m.containsKey('timePickerStyle') ||
                  m.containsKey('autoSelectDefaultAccount') ||
                  m.containsKey('defaultAccountId')) =>
        const <Object?>[],
      List l => l,
      _ => null,
    };
    if (rawList == null) return DiyToolbarConfig.defaults();

    final datePickerStyle = decoded is Map
        ? RecordDatePickerStyle.fromKey(decoded['datePickerStyle'])
        : RecordDatePickerStyle.calendar;
    final timePickerStyle = decoded is Map
        ? RecordTimePickerStyle.fromKey(decoded['timePickerStyle'])
        : RecordTimePickerStyle.wheel;
    final autoSelectDefaultAccount =
        decoded is Map && decoded['autoSelectDefaultAccount'] is bool
        ? decoded['autoSelectDefaultAccount'] as bool
        : false;
    final int rawDefaultAccountId = decoded is Map
        ? switch (decoded['defaultAccountId']) {
            int v => v,
            num n => n.toInt(),
            String s => int.tryParse(s.trim()) ?? noRef,
            _ => noRef,
          }
        : noRef;
    final defaultAccountId = rawDefaultAccountId > 0
        ? rawDefaultAccountId
        : noRef;

    final parsed = <DiyToolbarItem>[];
    for (final entry in rawList) {
      if (entry is Map) {
        final key = entry['key'];
        if (key is! String) continue;
        final action = DiyToolbarAction.fromKey(key.trim());
        if (action == null) continue;
        final enabled = entry['enabled'] is bool
            ? entry['enabled'] as bool
            : action.defaultEnabled;
        parsed.add(DiyToolbarItem(action: action, enabled: enabled));
      } else if (entry is String) {
        final action = DiyToolbarAction.fromKey(entry.trim());
        if (action != null) {
          parsed.add(DiyToolbarItem(action: action, enabled: true));
        }
      }
    }
    return DiyToolbarConfig.normalize(
      parsed,
      datePickerStyle: datePickerStyle,
      timePickerStyle: timePickerStyle,
      autoSelectDefaultAccount: autoSelectDefaultAccount,
      defaultAccountId: defaultAccountId,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! DiyToolbarConfig) return false;
    if (other.datePickerStyle != datePickerStyle ||
        other.timePickerStyle != timePickerStyle ||
        other.autoSelectDefaultAccount != autoSelectDefaultAccount ||
        other.defaultAccountId != defaultAccountId ||
        other.items.length != items.length) {
      return false;
    }
    for (var i = 0; i < items.length; i++) {
      if (other.items[i] != items[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(
    Object.hashAll(items),
    datePickerStyle,
    timePickerStyle,
    autoSelectDefaultAccount,
    defaultAccountId,
  );
}

/// Returns `true` when [asset] is an active (`status == 0`), non-debt
/// (`type != 4`) account visible in [bookId] according to [assetBookBindings].
bool isEligibleBookAccount({
  required ({int id, int type, int status}) asset,
  required int bookId,
  required Map<int, Set<int>> assetBookBindings,
}) {
  if (asset.id <= 0) return false;
  if (asset.status != AssetStatus.active) return false;
  if (asset.type == AssetType.debt) return false;
  final bound = assetBookBindings[asset.id];
  if (bound != null && bound.isNotEmpty && !bound.contains(bookId)) {
    return false;
  }
  return true;
}

/// Resolves the effective default account ID for a new bill in [bookId].
///
/// Returns [noRef] unless [config.autoSelectDefaultAccount] is `true` and
/// [config.defaultAccountId] points to an existing active (`status == 0`)
/// non-debt (`type != 4`) account visible in [bookId].
int resolveEffectiveDefaultAccountId({
  required DiyToolbarConfig config,
  required int bookId,
  required Iterable<({int id, int type, int status})> assets,
  required Map<int, Set<int>> assetBookBindings,
}) {
  if (!config.autoSelectDefaultAccount ||
      config.defaultAccountId == noRef ||
      config.defaultAccountId <= 0) {
    return noRef;
  }
  final targetId = config.defaultAccountId;
  ({int id, int type, int status})? target;
  for (final a in assets) {
    if (a.id == targetId) {
      target = a;
      break;
    }
  }
  if (target == null) return noRef;
  return isEligibleBookAccount(
        asset: target,
        bookId: bookId,
        assetBookBindings: assetBookBindings,
      )
      ? target.id
      : noRef;
}

/// Record types eligible to participate in category-linked last-account lookup
/// (`docs/modules/record-entry.md` R1).
const Set<int> kCategoryLinkedAccountRecordTypes = <int>{
  RecordType.expense,
  RecordType.income,
  RecordType.reimbursable,
  RecordType.advanceIncome,
  RecordType.advanceExpense,
};

/// Minimal record fields needed to derive each category's most recently used
/// funding accounts in a book (`docs/modules/record-entry.md` R1).
typedef CategoryAccountHistoryRecord = ({
  String recordId,
  int type,
  int recordCatId,
  int assetId,
  int fromAssetId,
  BigInt moneyMinor,
  int recordTime,
  int? createDate,
  String? installment,
  String? relInfo,
  String? extraInfo,
});

int _rawCategoryHistoryCandidateAccountId(CategoryAccountHistoryRecord record) {
  if (record.recordCatId <= 0) return noRef;
  if (!kCategoryLinkedAccountRecordTypes.contains(record.type)) return noRef;
  if (record.moneyMinor < BigInt.zero) return noRef;
  final inst = record.installment;
  if (inst != null && inst.trim().isNotEmpty) return noRef;

  final accountId = record.type == RecordType.reimbursable
      ? effectiveReimburseAssetId(record.fromAssetId, record.assetId)
      : record.assetId;
  return accountId > 0 ? accountId : noRef;
}

/// Extracts the funding account ID of [record] if it qualifies as a normal
/// categorized bill for category-linked last-account history, or [noRef] if it
/// must be ignored (no category, non-categorized type, negative standalone
/// refund/clawback bill, no funding account such as deposit deductions,
/// installment-generated bill, refund/reimbursement/fee child, advance
/// settlement child, or corrupt JSON metadata).
int extractCategoryHistoryAccountId(CategoryAccountHistoryRecord record) {
  final accountId = _rawCategoryHistoryCandidateAccountId(record);
  if (accountId == noRef) return noRef;

  final rawRel = record.relInfo;
  if (rawRel != null && rawRel.trim().isNotEmpty) {
    final RecordRelations rel;
    try {
      rel = RecordRelations.parse(rawRel);
    } on Object {
      return noRef;
    }
    final refundOrigin = rel.refunds?.originId;
    if (refundOrigin != null && refundOrigin.trim().isNotEmpty) return noRef;
    final reimburseOrigin = rel.reimbursements?.originId;
    if (reimburseOrigin != null && reimburseOrigin.trim().isNotEmpty) {
      return noRef;
    }
    final feeParent = rel.transferFee?.parentId;
    if (feeParent != null && feeParent.trim().isNotEmpty) return noRef;
  }

  final rawExtra = record.extraInfo;
  if (rawExtra != null && rawExtra.trim().isNotEmpty) {
    final RecordExtra extra;
    try {
      extra = RecordExtra.parse(rawExtra);
    } on Object {
      return noRef;
    }
    final advanceOrigin = extra.raw['adbi_origin_id'];
    if (advanceOrigin is String && advanceOrigin.trim().isNotEmpty) {
      return noRef;
    }
  }

  return accountId;
}

/// Builds a map of `exactCategoryId -> distinctRecentAccountIds` ordered newest
/// first by `(recordTime DESC, createDate DESC, recordId DESC)`
/// (`docs/modules/record-entry.md` R1).
///
/// Deduplicates account IDs per category while preserving first-seen (newest)
/// order so callers can walk backward seamlessly when the newest account has
/// been hidden, settled, deleted, or unbound from the active book.
Map<int, List<int>> buildCategoryRecentAccountIds(
  Iterable<CategoryAccountHistoryRecord> records, {
  bool alreadySorted = false,
}) {
  final Iterable<CategoryAccountHistoryRecord> ordered;
  if (alreadySorted) {
    ordered = records;
  } else {
    final list = records.toList()
      ..sort((a, b) {
        final byTime = b.recordTime.compareTo(a.recordTime);
        if (byTime != 0) return byTime;
        final byCreate = (b.createDate ?? 0).compareTo(a.createDate ?? 0);
        if (byCreate != 0) return byCreate;
        return b.recordId.compareTo(a.recordId);
      });
    ordered = list;
  }

  final byCategory = <int, List<int>>{};
  final seenByCategory = <int, Set<int>>{};
  for (final record in ordered) {
    final candidateId = _rawCategoryHistoryCandidateAccountId(record);
    if (candidateId == noRef) continue;
    final existingSeen = seenByCategory[record.recordCatId];
    if (existingSeen != null && existingSeen.contains(candidateId)) {
      continue;
    }
    final accountId = extractCategoryHistoryAccountId(record);
    if (accountId == noRef) continue;
    (existingSeen ??
            seenByCategory.putIfAbsent(record.recordCatId, () => <int>{}))
        .add(accountId);
    byCategory.putIfAbsent(record.recordCatId, () => <int>[]).add(accountId);
  }

  return Map<int, List<int>>.unmodifiable({
    for (final entry in byCategory.entries)
      entry.key: List<int>.unmodifiable(entry.value),
  });
}

/// Resolves the most recently used eligible account ID for [categoryId] in
/// [bookId] when [config] enables [DiyToolbarAction.autoLinkCategoryAccount]
/// (`docs/modules/record-entry.md` R1).
///
/// Matches [categoryId] strictly (a subcategory with no history does NOT fall
/// back to its parent category). Returns [noRef] when disabled, no exact
/// history exists, or no historical account remains eligible in [bookId].
int resolveCategoryLinkedAccountId({
  required DiyToolbarConfig config,
  required int? categoryId,
  required int bookId,
  required Map<int, List<int>> categoryRecentAccountIds,
  required Iterable<({int id, int type, int status})> assets,
  required Map<int, Set<int>> assetBookBindings,
}) {
  if (!config.isEnabled(DiyToolbarAction.autoLinkCategoryAccount)) {
    return noRef;
  }
  if (categoryId == null || categoryId <= 0) return noRef;
  final candidates = categoryRecentAccountIds[categoryId];
  if (candidates == null || candidates.isEmpty) return noRef;

  final assetById = <int, ({int id, int type, int status})>{
    for (final a in assets) a.id: a,
  };
  for (final candidateId in candidates) {
    final asset = assetById[candidateId];
    if (asset == null) continue;
    if (isEligibleBookAccount(
      asset: asset,
      bookId: bookId,
      assetBookBindings: assetBookBindings,
    )) {
      return asset.id;
    }
  }
  return noRef;
}

// ---------------------------------------------------------------------------
// docs/modules/batch-and-receipt.md R6: Paper Receipt Pure Formatting Model (`RecordReceiptDialog`)
// ---------------------------------------------------------------------------

final class ReceiptLineItem {
  const ReceiptLineItem(this.label, this.value);
  final String label;
  final String value;
}

final class ReceiptViewModel {
  const ReceiptViewModel({
    required this.typeTitle,
    required this.amountText,
    required this.currencyCode,
    required this.serialNo,
    required this.dateTimeText,
    required this.lines,
    required this.remark,
    required this.flags,
    required this.brandStamp,
    required this.suggestedFileName,
  });

  final String typeTitle;
  final String amountText;
  final String currencyCode;
  final String serialNo;
  final String dateTimeText;
  final List<ReceiptLineItem> lines;
  final String remark;
  final List<String> flags;
  final String brandStamp;
  final String suggestedFileName;
}

/// Builds a pure receipt view-model using exact [Money] (`BigInt`) formatting (R6).
ReceiptViewModel buildReceiptViewModel({
  required String recordId,
  required int type,
  required int subType,
  required BigInt moneyMinor,
  BigInt? discountMinor,
  required int recordTimeMs,
  required String bookName,
  required String categoryLabel,
  required String accountLabel,
  String currencyCode = 'CNY',
  String? targetCurrencyCode,
  String? installment,
  String remark = '',
  bool excludeBudget = false,
  bool excludeExIn = false,
  List<String> tagNames = const [],
  RecordExtra? extra,
  RecordRelations? relations,
  BigInt? transferFeeMinor,
  String? transferFeeCurrencyCode,
  bool transferFeeFromTarget = false,
  BigInt? refundedMinor,
  BigInt? reimbursedMinor,
  int attachmentCount = 0,
  bool isDepositDebt = false,
}) {
  final effectiveExtra = extra ?? RecordExtra();
  final code = currencyCode.trim().isEmpty
      ? 'CNY'
      : currencyCode.trim().toUpperCase();

  final isInstallmentBill =
      installment != null && installment.trim().isNotEmpty;
  final isRefund =
      !isInstallmentBill &&
      (type == RecordType.expense || type == RecordType.income) &&
      moneyMinor < BigInt.zero;
  final typeName = isRefund
      ? (type == RecordType.expense ? '支出退款' : '收入冲回')
      : (isDepositDebt && type == RecordType.lendOut
            ? '交押金小票'
            : (isDepositDebt && type == RecordType.collect
                  ? '退押金小票'
                  : '${RecordType.names[type] ?? '账单'}小票'));

  final absAmount = Money.minor(moneyMinor.abs(), code).decimal;
  final String prefix = switch (type) {
    RecordType.expense ||
    RecordType.fee ||
    RecordType.installmentPrincipal when moneyMinor < BigInt.zero => '+',
    RecordType.income when moneyMinor < BigInt.zero => '-',
    RecordType.expense ||
    RecordType.reimbursable ||
    RecordType.fee ||
    RecordType.installmentPrincipal ||
    RecordType.advanceExpense => '-',
    RecordType.income ||
    RecordType.reimburseReceipt ||
    RecordType.depositInterest ||
    RecordType.advanceIncome => '+',
    RecordType.debtInterest ||
    RecordType.reimburseDiff => subType == RecordDirection.income ? '+' : '-',
    RecordType.balanceAdjust => moneyMinor.isNegative ? '-' : '+',
    _ => '',
  };
  final amountText = '$prefix$absAmount';

  final dt = DateTime.fromMillisecondsSinceEpoch(recordTimeMs);
  String two(int v) => v.toString().padLeft(2, '0');
  final dateTimeText =
      '${dt.year}-${two(dt.month)}-${two(dt.day)} ${two(dt.hour)}:${two(dt.minute)}';

  final lines = <ReceiptLineItem>[
    ReceiptLineItem('账本', bookName.trim().isEmpty ? '日常账本' : bookName.trim()),
  ];
  if (requiredCategoryTypeFromReceipt(type) != null ||
      (categoryLabel.trim().isNotEmpty && categoryLabel.trim() != '未分类')) {
    lines.add(
      ReceiptLineItem(
        '分类',
        categoryLabel.trim().isEmpty ? '未分类' : categoryLabel.trim(),
      ),
    );
  }
  if (accountLabel.trim().isNotEmpty) {
    lines.add(ReceiptLineItem('账户', accountLabel.trim()));
  }
  final fx = effectiveExtra.currency;
  final disc = discountMinor != null && discountMinor > BigInt.zero
      ? discountMinor
      : BigInt.zero;
  final isDebtPrincipalBill =
      type == RecordType.borrowIn ||
      type == RecordType.lendOut ||
      type == RecordType.repay ||
      type == RecordType.collect;

  if (type == RecordType.transfer) {
    final resolvedTargetCode =
        (targetCurrencyCode != null && targetCurrencyCode.trim().isNotEmpty)
        ? targetCurrencyCode.trim().toUpperCase()
        : ((fx != null &&
                  fx.isValid &&
                  fx.assetCode != null &&
                  fx.assetCode!.trim().isNotEmpty)
              ? fx.assetCode!.trim().toUpperCase()
              : code);
    final targetMinor = (fx != null && fx.isValid && fx.assetNet != null)
        ? fx.assetNet!
        : (moneyMinor.abs() + disc);
    if (disc > BigInt.zero) {
      final gross = Money.minor(moneyMinor.abs() + disc, code).decimal;
      final discDec = Money.minor(disc, code).decimal;
      lines.add(ReceiptLineItem('应付 / 优惠', '$gross / -$discDec'));
    }
    if (resolvedTargetCode != code) {
      final targetDec = Money.minor(
        targetMinor.abs(),
        resolvedTargetCode,
      ).decimal;
      lines.add(ReceiptLineItem('转入到账', '$resolvedTargetCode $targetDec'));
    } else if (disc > BigInt.zero || moneyMinor == BigInt.zero) {
      final targetDec = Money.minor(
        targetMinor.abs(),
        resolvedTargetCode,
      ).decimal;
      lines.add(ReceiptLineItem('实际到账', '$resolvedTargetCode $targetDec'));
    }
    if (transferFeeMinor != null && transferFeeMinor > BigInt.zero) {
      final feeCode =
          (transferFeeCurrencyCode != null &&
              transferFeeCurrencyCode.trim().isNotEmpty)
          ? transferFeeCurrencyCode.trim().toUpperCase()
          : (transferFeeFromTarget ? resolvedTargetCode : code);
      final feeDec = Money.minor(transferFeeMinor.abs(), feeCode).decimal;
      final sideLabel = transferFeeFromTarget ? '（转入方承担）' : '（转出方承担）';
      lines.add(ReceiptLineItem('手续费', '$feeCode $feeDec$sideLabel'));
    }
  } else if (isDebtPrincipalBill) {
    if (disc > BigInt.zero) {
      final gross = Money.minor(moneyMinor.abs() + disc, code).decimal;
      final discDec = Money.minor(disc, code).decimal;
      lines.add(ReceiptLineItem('应付 / 优惠', '$gross / -$discDec'));
    }
    if (fx != null &&
        fx.isValid &&
        fx.sourceCode.trim().toUpperCase() != code) {
      final debtCode = fx.sourceCode.trim().toUpperCase();
      final debtDec = Money.minor(fx.sourceGross.abs(), debtCode).decimal;
      final label = (type == RecordType.repay || type == RecordType.collect)
          ? '冲抵本金'
          : '借贷本金';
      lines.add(ReceiptLineItem(label, '$debtCode $debtDec'));
    }
  } else {
    final isCrossCurrency =
        fx != null && fx.isValid && fx.sourceCode.trim().toUpperCase() != code;
    if (disc > BigInt.zero) {
      if (isCrossCurrency) {
        if (fx.assetDiscount != null && fx.assetDiscount! > BigInt.zero) {
          final discAsset = fx.assetDiscount!;
          final gross = Money.minor(moneyMinor.abs() + discAsset, code).decimal;
          final discDec = Money.minor(discAsset, code).decimal;
          lines.add(ReceiptLineItem('原价 / 优惠', '$gross / -$discDec'));
        } else {
          final srcCode = fx.sourceCode.trim().toUpperCase();
          final gross = Money.minor(fx.sourceGross.abs(), srcCode).decimal;
          final discDec = Money.minor(disc, srcCode).decimal;
          lines.add(
            ReceiptLineItem('原价 / 优惠', '$srcCode $gross / -$srcCode $discDec'),
          );
        }
      } else {
        final gross = Money.minor(moneyMinor.abs() + disc, code).decimal;
        final discDec = Money.minor(disc, code).decimal;
        lines.add(ReceiptLineItem('原价 / 优惠', '$gross / -$discDec'));
      }
    }

    if (isCrossCurrency) {
      final srcCode = fx.sourceCode.trim().toUpperCase();
      final srcDec = Money.minor(fx.sourceGross.abs(), srcCode).decimal;
      lines.add(ReceiptLineItem('外币原额', '$srcCode $srcDec'));
    }

    if (type == RecordType.expense ||
        type == RecordType.income ||
        type == RecordType.reimbursable) {
      BigInt sumLinksInAccountCode(BillLinks? links) {
        var total = BigInt.zero;
        for (final item in links?.children ?? const <LinkedBill>[]) {
          if (item.assetCode != null &&
              item.assetCode!.trim().toUpperCase() == code &&
              item.assetAmount != null) {
            total += item.assetAmount!.abs();
          } else if (item.baseCode != null &&
              item.baseCode!.trim().toUpperCase() == code &&
              item.baseAmount != null) {
            total += item.baseAmount!.abs();
          } else {
            // `LinkedBill.amount` (`lbm`) is always recorded in the origin bill's
            // account currency (`code`).
            total += item.amount.abs();
          }
        }
        return total;
      }

      final principalInNetCode = moneyMinor.abs();
      final effectiveRefund =
          refundedMinor ?? sumLinksInAccountCode(relations?.refunds);
      final effectiveReimb = type == RecordType.reimbursable
          ? (reimbursedMinor ??
                sumLinksInAccountCode(relations?.reimbursements))
          : BigInt.zero;

      if (effectiveRefund > BigInt.zero) {
        final refDec = Money.minor(effectiveRefund, code).decimal;
        lines.add(ReceiptLineItem('已退款', '$code $refDec'));
      }
      if (type == RecordType.reimbursable && effectiveReimb > BigInt.zero) {
        final reimbDec = Money.minor(effectiveReimb, code).decimal;
        lines.add(ReceiptLineItem('已报销', '$code $reimbDec'));
      }
      final totalDeducted = effectiveRefund + effectiveReimb;
      if (totalDeducted > BigInt.zero) {
        final netAfter = principalInNetCode - totalDeducted;
        if (type == RecordType.income) {
          if (netAfter >= BigInt.zero) {
            final netDec = Money.minor(netAfter, code).decimal;
            lines.add(ReceiptLineItem('实收净额', '$code $netDec'));
          } else {
            final excessDec = Money.minor(-netAfter, code).decimal;
            lines.add(ReceiptLineItem('净冲回', '-$code $excessDec'));
          }
        } else {
          if (netAfter >= BigInt.zero) {
            final netDec = Money.minor(netAfter, code).decimal;
            lines.add(ReceiptLineItem('实付净额', '$code $netDec'));
          } else {
            final excessDec = Money.minor(-netAfter, code).decimal;
            lines.add(ReceiptLineItem('超退/超报结余', '+$code $excessDec'));
          }
        }
      }
    }
  }

  final loc = effectiveExtra.location;
  if (loc != null && !loc.isEmpty) {
    final detail = loc.detailAddress;
    lines.add(
      ReceiptLineItem(
        '地点',
        detail == null ? loc.displayLabel : '${loc.displayLabel}（$detail）',
      ),
    );
  }
  if (tagNames.isNotEmpty) {
    lines.add(ReceiptLineItem('标签', tagNames.map((t) => '#$t').join(' ')));
  }
  if (attachmentCount > 0) {
    lines.add(ReceiptLineItem('图片附件', '$attachmentCount 张'));
  }

  final flags = <String>[if (excludeBudget) '不计入预算', if (excludeExIn) '不计入收支'];

  final compactId = recordId.replaceAll('-', '').toUpperCase();
  final serialSuffix = compactId.length > 8
      ? compactId.substring(0, 8)
      : compactId.padLeft(8, '0');

  return ReceiptViewModel(
    typeTitle: typeName,
    amountText: amountText,
    currencyCode: code,
    serialNo: 'NO.$serialSuffix',
    dateTimeText: dateTimeText,
    lines: lines,
    remark: remark.trim(),
    flags: flags,
    brandStamp: '帐屿 · TallyIsle',
    suggestedFileName: formatReceiptFileName(recordId, dt),
  );
}

int? requiredCategoryTypeFromReceipt(int type) => switch (type) {
  RecordType.expense ||
  RecordType.reimbursable ||
  RecordType.advanceExpense => 0,
  RecordType.income || RecordType.advanceIncome => 1,
  _ => null,
};

String formatReceiptFileName(String recordId, DateTime when) {
  String two(int v) => v.toString().padLeft(2, '0');
  final cleanId = recordId.replaceAll(RegExp(r'[^a-zA-Z0-9]'), '');
  final shortId = cleanId.length > 8 ? cleanId.substring(0, 8) : cleanId;
  final y = when.year.toString().padLeft(4, '0');
  final m = two(when.month);
  final d = two(when.day);
  return 'receipt_${y}${m}${d}_${shortId.isEmpty ? 'bill' : shortId}.png';
}
