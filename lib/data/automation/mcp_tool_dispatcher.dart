import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../../core/app_version.dart';
import '../../core/failure.dart';
import '../../core/money.dart';
import '../../domain/ledger/effects.dart'
    show effectiveBalanceAdjustAssetId, effectiveReimburseAssetId;
import '../../domain/ledger/record_extra.dart';
import '../../domain/ledger/record_relations.dart';
import '../../domain/model/codes.dart';
import '../../domain/rules/app_settings_rules.dart';
import '../../domain/rules/asset_overview.dart';
import '../../domain/rules/auto_map_rules.dart';
import '../../domain/rules/batch_edit_rules.dart'
    show isAdvanceSettlementChildRecord, isInstallmentGeneratedRecord;
import '../../domain/rules/billing_period.dart';
import '../../domain/rules/budget_rules.dart';
import '../../domain/rules/category_stats.dart';
import '../../domain/rules/currency_rates.dart'
    show baseCurrency, billSnapshot, transferSnapshot;
import '../../domain/rules/debt_rules.dart' show LoanInfo, isDebtVisibleInBook;
import '../../domain/rules/income_expense.dart';
import '../../domain/rules/mcp_rules.dart';
import '../../domain/rules/periodic_records.dart' show PeriodState, PeriodType;
import '../../domain/rules/receipt_diy_rules.dart'
    show BillLocationInfo, parseRecordImages;
import '../../domain/rules/record_keypad_calc.dart' show maxKeypadAmountMinor;
import '../../domain/rules/reconciliation.dart' show BalanceAdjustEditMode;
import '../../domain/rules/reimburse_overview.dart';
import '../../domain/rules/savings_plan.dart'
    show SavingsCycleType, SavingsPlanExtra, SavingsPlanStatus, SavingsPlanType;
import '../../domain/rules/search_filter_rules.dart'
    show resolveRecordPrimaryAssetId;
import '../../domain/rules/tag_stats.dart';
import '../../domain/rules/wish_note_rules.dart' show unsetWishTargetDate;
import '../../platform/auto_bill_bridge.dart';
import '../../platform/files.dart' show CapabilityState;
import '../budget/budget_service.dart';
import '../catalog/catalog_service.dart';
import '../db/database.dart';
import '../db/failures.dart';
import '../ledger/ledger_service.dart';
import '../repo/budget_queries.dart';
import '../repo/ledger_queries.dart';
import '../tools/note_service.dart';
import '../tools/wish_service.dart';
import 'auto_bill_service.dart';
import 'url_scheme_service.dart'
    show matchCategoryByRef, matchFundingAssetByHint, matchFundingAssetByRef;
import 'widget_snapshot_service.dart';

const _uuid = Uuid();

final class _AnonymousWriteEntry {
  const _AnonymousWriteEntry({
    required this.committedAtMs,
    required this.result,
  });

  final int committedAtMs;
  final Map<String, Object?> result;
}

/// Metadata & JSON Schema definition for a single MCP tool (`docs/modules/mcp-server.md` R1..R3).
final class McpToolSpec {
  const McpToolSpec({
    required this.name,
    required this.title,
    required this.description,
    required this.tier,
    required this.inputSchema,
    required this.readOnlyHint,
    required this.destructiveHint,
    required this.idempotentHint,
  });

  final String name;
  final String title;
  final String description;
  final McpToolTier tier;
  final Map<String, Object?> inputSchema;
  final bool readOnlyHint;
  final bool destructiveHint;
  final bool idempotentHint;

  Map<String, Object?> toMcpJson() => <String, Object?>{
    'name': name,
    'description': description,
    'inputSchema': inputSchema,
    'annotations': <String, Object?>{
      'title': title,
      'readOnlyHint': readOnlyHint,
      'destructiveHint': destructiveHint,
      'idempotentHint': idempotentHint,
      'openWorldHint': false,
    },
  };
}

/// Canonical catalog of all 20 MCP tools exposed by TallyIsle (`docs/modules/mcp-server.md` R1..R3).
const List<McpToolSpec> mcpToolCatalog = <McpToolSpec>[
  // ---- Read tools (7) ----
  McpToolSpec(
    name: 'get_overview',
    title: '获取账本与资产收支总览',
    description: '读取当前激活账本、全部账本列表、实时净资产/总资产/总负债（遵循应用内隐私显隐偏好）及当前账期收支概览。',
    tier: McpToolTier.read,
    readOnlyHint: true,
    destructiveHint: false,
    idempotentHint: true,
    inputSchema: <String, Object?>{
      'type': 'object',
      'properties': <String, Object?>{
        'book': <String, Object?>{
          'type': 'string',
          'description': '可选账本 ID 或名称；省略时使用当前激活账本。',
        },
      },
    },
  ),
  McpToolSpec(
    name: 'list_catalog',
    title: '读取分类、账户、标签与币种目录',
    description: '读取指定账本下的一二级收支分类树、可见活跃账户（始终排除已隐藏账户并遵循金额显隐设置）、标签及币种汇率表。',
    tier: McpToolTier.read,
    readOnlyHint: true,
    destructiveHint: false,
    idempotentHint: true,
    inputSchema: <String, Object?>{
      'type': 'object',
      'properties': <String, Object?>{
        'book': <String, Object?>{
          'type': 'string',
          'description': '可选账本 ID 或名称；省略时使用当前激活账本。',
        },
        'include_hidden': <String, Object?>{
          'type': 'boolean',
          'description':
              '是否包含已隐藏分类/标签及已结清账户（默认 false；仅 read_append 与 full_access 允许开启，且永不返回已隐藏账户）。',
        },
      },
    },
  ),
  McpToolSpec(
    name: 'query_records',
    title: '多维检索账单流水',
    description:
        '按账本、起止日期（YYYY-MM-DD 或毫秒时间戳）、账单类型、分类（ID/名称/父>子）、账户、标签、关键词与金额区间进行 SQL 分页查询（单页最多 200 条，默认排除内部报销收款子单）。',
    tier: McpToolTier.read,
    readOnlyHint: true,
    destructiveHint: false,
    idempotentHint: true,
    inputSchema: <String, Object?>{
      'type': 'object',
      'properties': <String, Object?>{
        'book': <String, Object?>{
          'type': 'string',
          'description': '账本 ID 或名称；省略且 all_books=false 时使用当前激活账本。',
        },
        'all_books': <String, Object?>{
          'type': 'boolean',
          'description': '是否跨全部账本检索（默认 false）。',
        },
        'start_date': <String, Object?>{
          'type': 'string',
          'description': '起始日期 YYYY-MM-DD、YYYY-MM-DD HH:mm 或毫秒时间戳字符串。',
        },
        'end_date': <String, Object?>{
          'type': 'string',
          'description':
              '结束日期 YYYY-MM-DD（含当日 23:59:59.999）、YYYY-MM-DD HH:mm 或毫秒时间戳字符串。',
        },
        'type': <String, Object?>{
          'type': 'string',
          'description':
              '账单类型编码或名称（如 expense/支出/0、income/收入/1、transfer/转账/2、reimbursable/报销/3、borrow_in/借入/5、repay/还款/7 等；未知值将报错）。',
        },
        'category': <String, Object?>{
          'type': 'string',
          'description': '分类 ID、名称或 "父分类>子分类" 路径（一级分类自动包含其下子分类）。',
        },
        'asset': <String, Object?>{
          'type': 'string',
          'description': '可见非隐藏账户 ID 或名称（匹配入账、转出或转入账户）。',
        },
        'tag': <String, Object?>{
          'type': 'string',
          'description': '标签 ID 或名称（标签组自动包含子标签）。',
        },
        'keyword': <String, Object?>{
          'type': 'string',
          'description': '按备注、分类名、可见账户名或标签名模糊检索。',
        },
        'min_amount': <String, Object?>{
          'type': 'string',
          'description': '最小本位币折算十进制金额（如 "10.00"）。',
        },
        'max_amount': <String, Object?>{
          'type': 'string',
          'description': '最大本位币折算十进制金额（如 "500.00"）。',
        },
        'limit': <String, Object?>{
          'type': 'integer',
          'description': '返回条数上限（1..200，默认 50）。',
        },
        'offset': <String, Object?>{
          'type': 'integer',
          'description': '分页偏移量（>= 0，默认 0）。',
        },
      },
    },
  ),
  McpToolSpec(
    name: 'get_record_detail',
    title: '获取单笔账单完整详情',
    description: '按 record_id 读取账单完整字段及关联退款记录、报销收款记录、转账手续费子单、多币种汇率快照、标签与位置信息。',
    tier: McpToolTier.read,
    readOnlyHint: true,
    destructiveHint: false,
    idempotentHint: true,
    inputSchema: <String, Object?>{
      'type': 'object',
      'required': <String>['record_id'],
      'properties': <String, Object?>{
        'record_id': <String, Object?>{
          'type': 'string',
          'description': '账单主键 record_id。',
        },
      },
    },
  ),
  McpToolSpec(
    name: 'get_statistics',
    title: '获取区间收支、分类与标签统计',
    description: '计算指定日期区间（缺省为当前账期）的总收入/总支出/结余、一级与二级分类排行及标签统计排行。',
    tier: McpToolTier.read,
    readOnlyHint: true,
    destructiveHint: false,
    idempotentHint: true,
    inputSchema: <String, Object?>{
      'type': 'object',
      'properties': <String, Object?>{
        'book': <String, Object?>{
          'type': 'string',
          'description': '账本 ID 或名称；省略时使用当前激活账本。',
        },
        'all_books': <String, Object?>{
          'type': 'boolean',
          'description': '是否汇总全部账本（默认 false）。',
        },
        'start_date': <String, Object?>{
          'type': 'string',
          'description': '起始日期 YYYY-MM-DD；省略时取当前账期起点。',
        },
        'end_date': <String, Object?>{
          'type': 'string',
          'description': '结束日期 YYYY-MM-DD；省略时取当前账期终点。',
        },
        'include_exclude_budget': <String, Object?>{
          'type': 'boolean',
          'description': '是否包含标记为“不计入预算”的账单（默认 true）。',
        },
      },
    },
  ),
  McpToolSpec(
    name: 'get_budgets',
    title: '获取月度或年度预算执行进度',
    description: '查询指定账本在月度（YYYY-M）或年度（YYYY）的总预算及各分类预算已用、剩余与超支状态。',
    tier: McpToolTier.read,
    readOnlyHint: true,
    destructiveHint: false,
    idempotentHint: true,
    inputSchema: <String, Object?>{
      'type': 'object',
      'properties': <String, Object?>{
        'book': <String, Object?>{
          'type': 'string',
          'description': '账本 ID 或名称；省略时使用当前激活账本。',
        },
        'section': <String, Object?>{
          'type': 'string',
          'description':
              '预算周期标识：月预算传 "YYYY-M"（如 "2026-11"），年预算传 "YYYY"（如 "2026"）。',
        },
      },
    },
  ),
  McpToolSpec(
    name: 'list_plans_and_notes',
    title: '获取待报销、借贷、计划、便签与心愿',
    description:
        '分页汇总读取待报销账单、借入/借出往来、信用卡分期、周期记账规则、全局存钱计划、活跃便签与心愿单（单类默认最多 50 条）。',
    tier: McpToolTier.read,
    readOnlyHint: true,
    destructiveHint: false,
    idempotentHint: true,
    inputSchema: <String, Object?>{
      'type': 'object',
      'properties': <String, Object?>{
        'book': <String, Object?>{
          'type': 'string',
          'description':
              '可选账本 ID 或名称；省略且 all_books=false 时按当前激活账本过滤（存钱计划全局可见）。',
        },
        'all_books': <String, Object?>{
          'type': 'boolean',
          'description': '是否跨全部账本读取（默认 false）。',
        },
        'limit': <String, Object?>{
          'type': 'integer',
          'description': '各分组返回条数上限（1..100，默认 50）。',
        },
        'offset': <String, Object?>{
          'type': 'integer',
          'description': '各分组分页偏移量（>= 0，默认 0）。',
        },
        'include_full_note_content': <String, Object?>{
          'type': 'boolean',
          'description': '是否返回超过 500 字便签的完整正文（默认 false 返回前 500 字摘要）。',
        },
      },
    },
  ),

  // ---- Append tools (5) ----
  McpToolSpec(
    name: 'create_record',
    title: '新建正式账单',
    description:
        '通过 LedgerService 精确入账一笔支出、收入、转账（含可选手续费）、报销、预收或预支，实时更新账户余额并支持幂等 command_id。amount 为优惠后实付/实收净额（与 create_record_draft 语义一致）。',
    tier: McpToolTier.append,
    readOnlyHint: false,
    destructiveHint: false,
    idempotentHint: true,
    inputSchema: <String, Object?>{
      'type': 'object',
      'required': <String>['amount'],
      'properties': <String, Object?>{
        'type': <String, Object?>{
          'type': 'string',
          'description':
              '账单类型：expense(支出,默认) / income(收入) / transfer(转账) / reimbursable(报销) / advance_income(预收) / advance_expense(预支)。',
        },
        'amount': <String, Object?>{
          'type': 'string',
          'description':
              '精确两位小数十进制实付/实收净额或转出金额字符串（如 "35.80"，上限 88888888888.00；若同时传 discount，原价毛额自动按 amount + discount 计算，账户按 amount 净额入账）。',
        },
        'book': <String, Object?>{
          'type': 'string',
          'description': '账本 ID 或名称；省略时使用当前激活账本。',
        },
        'category': <String, Object?>{
          'type': 'string',
          'description': '分类 ID、名称或 "父分类>子分类"（转账无需填写）。',
        },
        'asset': <String, Object?>{
          'type': 'string',
          'description':
              '入账/付款活跃资金或信用账户 ID 或名称（可选，须对目标账本可见；转账请用 from_asset / to_asset）。',
        },
        'from_asset': <String, Object?>{
          'type': 'string',
          'description': '转账转出账户（或报销垫付账户）ID 或名称。',
        },
        'to_asset': <String, Object?>{
          'type': 'string',
          'description': '转账转入账户 ID 或名称。',
        },
        'fee': <String, Object?>{
          'type': 'string',
          'description': '可选转账手续费十进制字符串（仅转账账单有效，如 "1.50"）。',
        },
        'fee_from_target': <String, Object?>{
          'type': 'boolean',
          'description': '手续费是否由转入账户承担（默认 false 由转出账户承担）。',
        },
        'discount': <String, Object?>{
          'type': 'string',
          'description':
              '可选优惠/立减金额十进制字符串（支出/收入/转账有效，>= 0，原价毛额或到账额 = amount + discount <= 88888888888.00；支持 amount 为 "0.00" 的全额立减券）。',
        },
        'remark': <String, Object?>{
          'type': 'string',
          'description': '账单备注（最长 2000 字符）。',
        },
        'record_time': <String, Object?>{
          'type': 'string',
          'description':
              '记账时间（YYYY-MM-DD HH:mm[:ss]、ISO-8601 或 1970–2200 年毫秒时间戳；默认当前时间）。',
        },
        'tags': <String, Object?>{
          'type': 'array',
          'items': <String, Object?>{'type': 'string'},
          'description': '关联标签 ID 或名称数组。',
        },
        'exclude_budget': <String, Object?>{
          'type': 'boolean',
          'description': '是否不计入预算（默认 false）。',
        },
        'exclude_ex_in': <String, Object?>{
          'type': 'boolean',
          'description': '是否不计入收支统计（默认 false）。',
        },
        'command_id': <String, Object?>{
          'type': 'string',
          'description': '可选幂等提交标识（1..128 字符）。',
        },
      },
    },
  ),
  McpToolSpec(
    name: 'create_record_draft',
    title: '创建待确认账单',
    description:
        '将识别或整理的账单写入自动记账“待确认账单”（auto_map KEY_DRAFT），不直接改动账户余额，供用户在应用内人工核对入账。amount 同样为优惠后实付/实收净额（与 create_record 完全一致）。',
    tier: McpToolTier.append,
    readOnlyHint: false,
    destructiveHint: false,
    idempotentHint: true,
    inputSchema: <String, Object?>{
      'type': 'object',
      'required': <String>['amount'],
      'properties': <String, Object?>{
        'type': <String, Object?>{
          'type': 'string',
          'description': '账单类型：expense(默认) / income / transfer。',
        },
        'amount': <String, Object?>{
          'type': 'string',
          'description':
              '精确两位小数十进制实付/实收净额或转账金额字符串（如 "28.50"；若同时传 discount，待确认账单内部原价自动按 amount + discount 存储，确认入账时按 amount 净额扣款，与 create_record 一致）。',
        },
        'discount': <String, Object?>{
          'type': 'string',
          'description':
              '可选优惠/立减金额十进制字符串（支出/收入/转账有效，>= 0，amount + discount <= 88888888888.00）。',
        },
        'book': <String, Object?>{
          'type': 'string',
          'description': '目标账本 ID 或名称。',
        },
        'category': <String, Object?>{
          'type': 'string',
          'description': '预设分类 ID、名称或 "父>子" 提示。',
        },
        'asset': <String, Object?>{
          'type': 'string',
          'description': '预设活跃账户/转出账户 ID 或名称提示。',
        },
        'to_asset': <String, Object?>{
          'type': 'string',
          'description': '转账转入活跃账户 ID 或名称提示。',
        },
        'remark': <String, Object?>{
          'type': 'string',
          'description': '商户或备注说明（最长 500 字符）。',
        },
        'source_app': <String, Object?>{
          'type': 'string',
          'description': '来源标识（默认 "MCP AI"，最长 64 字符）。',
        },
        'record_time': <String, Object?>{
          'type': 'string',
          'description': '发生时间（1970–2200 年范围，默认当前时间）。',
        },
        'command_id': <String, Object?>{
          'type': 'string',
          'description': '可选幂等提交标识（1..128 字符）。',
        },
      },
    },
  ),
  McpToolSpec(
    name: 'create_note',
    title: '新建便签',
    description: '在帐屿便签本中创建一条新便签。',
    tier: McpToolTier.append,
    readOnlyHint: false,
    destructiveHint: false,
    idempotentHint: true,
    inputSchema: <String, Object?>{
      'type': 'object',
      'required': <String>['content'],
      'properties': <String, Object?>{
        'title': <String, Object?>{
          'type': 'string',
          'description': '可选便签标题（最长 100 字符）。',
        },
        'content': <String, Object?>{
          'type': 'string',
          'description': '便签正文内容（最长 20000 字符）。',
        },
        'command_id': <String, Object?>{
          'type': 'string',
          'description': '可选幂等提交标识。',
        },
      },
    },
  ),
  McpToolSpec(
    name: 'create_wish',
    title: '新建心愿单目标',
    description: '在心愿单中创建一个目标心愿（纯目标跟踪，不扣减账户余额）。',
    tier: McpToolTier.append,
    readOnlyHint: false,
    destructiveHint: false,
    idempotentHint: true,
    inputSchema: <String, Object?>{
      'type': 'object',
      'required': <String>['content', 'value'],
      'properties': <String, Object?>{
        'content': <String, Object?>{
          'type': 'string',
          'description': '心愿名称或描述（最长 100 字符）。',
        },
        'value': <String, Object?>{
          'type': 'string',
          'description': '心愿预计金额十进制字符串（如 "2999.00"）。',
        },
        'target_date': <String, Object?>{
          'type': 'string',
          'description': '可选目标实现日期（YYYY-MM-DD 或毫秒时间戳）。',
        },
        'command_id': <String, Object?>{
          'type': 'string',
          'description': '可选幂等提交标识。',
        },
      },
    },
  ),
  McpToolSpec(
    name: 'create_category_or_tag',
    title: '新建分类或标签',
    description: '在指定账本下新建一/二级收支分类，或新建全局标签/标签组（同名项自动幂等返回）。',
    tier: McpToolTier.append,
    readOnlyHint: false,
    destructiveHint: false,
    idempotentHint: true,
    inputSchema: <String, Object?>{
      'type': 'object',
      'required': <String>['kind', 'name'],
      'properties': <String, Object?>{
        'kind': <String, Object?>{
          'type': 'string',
          'enum': <String>['category', 'tag'],
          'description': '创建类型："category"（分类）或 "tag"（标签）。',
        },
        'name': <String, Object?>{
          'type': 'string',
          'description': '分类或标签名称（1..32 字符，分类禁含 >/／-，标签禁含逗号）。',
        },
        'book': <String, Object?>{
          'type': 'string',
          'description': '创建分类时的目标账本 ID 或名称（默认当前账本）。',
        },
        'category_type': <String, Object?>{
          'type': 'string',
          'description': '创建分类时的收支方向：expense(支出,默认) 或 income(收入)。',
        },
        'parent_category': <String, Object?>{
          'type': 'string',
          'description': '创建二级子分类时的一级父分类 ID 或名称。',
        },
        'is_group': <String, Object?>{
          'type': 'boolean',
          'description': '创建标签时是否为父级标签组（默认 false）。',
        },
        'parent_tag': <String, Object?>{
          'type': 'string',
          'description': '创建子标签时的父标签组 ID 或名称。',
        },
        'color': <String, Object?>{
          'type': 'string',
          'description': '可选十六进制颜色（如 "#1E88E5"）。',
        },
        'command_id': <String, Object?>{
          'type': 'string',
          'description': '可选幂等提交标识。',
        },
      },
    },
  ),

  // ---- Full-access tools (8) ----
  McpToolSpec(
    name: 'update_record',
    title: '编辑已有账单',
    description:
        '按 record_id 在单事务内原子修改普通账单的金额（实付/实收净额）、分类、账户、备注、时间或统计开关，或修改独立余额变更（type=4）的有符号非零差额、时间与备注并重算账户余额；自动拦截分期、存钱、定存（含定存关联平账单）、借贷与预收支结算关联单。',
    tier: McpToolTier.full,
    readOnlyHint: false,
    destructiveHint: false,
    idempotentHint: true,
    inputSchema: <String, Object?>{
      'type': 'object',
      'required': <String>['record_id'],
      'properties': <String, Object?>{
        'record_id': <String, Object?>{
          'type': 'string',
          'description': '待修改的账单 record_id。',
        },
        'type': <String, Object?>{'type': 'string'},
        'amount': <String, Object?>{
          'type': 'string',
          'description':
              '修改后的实付/实收净额或转出金额字符串（独立余额变更 type=4 支持带正负号的非零差额，如 "+150.00" 或 "-30.50"；上限 88888888888.00）。',
        },
        'target_amount': <String, Object?>{
          'type': 'string',
          'description': '跨币种转账时的目标转入金额字符串（仅转账账单有效）。',
        },
        'currency': <String, Object?>{
          'type': 'string',
          'description': '可选 3 位大写币种代码（须与目标账户币种一致，用于跨币种换户显式确认）。',
        },
        'book': <String, Object?>{'type': 'string'},
        'category': <String, Object?>{'type': 'string'},
        'asset': <String, Object?>{'type': 'string'},
        'from_asset': <String, Object?>{'type': 'string'},
        'to_asset': <String, Object?>{'type': 'string'},
        'fee': <String, Object?>{
          'type': 'string',
          'description': '转账手续费（仅转账账单有效；传 "0" 或 "0.00" 清空手续费）。',
        },
        'fee_from_target': <String, Object?>{'type': 'boolean'},
        'discount': <String, Object?>{
          'type': 'string',
          'description':
              '优惠/立减金额（支出/收入/转账有效；传 "0" 或 "0.00" 清空优惠；原价毛额或到账额 = amount + discount）。',
        },
        'remark': <String, Object?>{'type': 'string'},
        'record_time': <String, Object?>{'type': 'string'},
        'tags': <String, Object?>{
          'type': 'array',
          'items': <String, Object?>{'type': 'string'},
        },
        'exclude_budget': <String, Object?>{'type': 'boolean'},
        'exclude_ex_in': <String, Object?>{'type': 'boolean'},
        'command_id': <String, Object?>{'type': 'string'},
      },
    },
  ),
  McpToolSpec(
    name: 'record_refund',
    title: '登记账单退款',
    description: '为已有支出、收入或报销账单登记一笔关联退款（校验累计退报不超过原单实付净额，双向绑定原单并回冲账户余额）。',
    tier: McpToolTier.full,
    readOnlyHint: false,
    destructiveHint: false,
    idempotentHint: true,
    inputSchema: <String, Object?>{
      'type': 'object',
      'required': <String>['origin_id', 'amount'],
      'properties': <String, Object?>{
        'origin_id': <String, Object?>{
          'type': 'string',
          'description': '原账单 record_id。',
        },
        'amount': <String, Object?>{
          'type': 'string',
          'description': '退款金额十进制字符串（> 0，累计不超过原单净额）。',
        },
        'asset': <String, Object?>{
          'type': 'string',
          'description': '可选退款入账活跃账户 ID 或名称（省略则默认退回原付款账户）。',
        },
        'record_time': <String, Object?>{
          'type': 'string',
          'description': '退款时间（默认当前时间）。',
        },
        'remark': <String, Object?>{
          'type': 'string',
          'description': '退款备注（最长 2000 字符）。',
        },
        'command_id': <String, Object?>{'type': 'string'},
      },
    },
  ),
  McpToolSpec(
    name: 'record_reimbursement',
    title: '登记报销收款',
    description:
        '为待报销账单（type=3）登记报销到账款（校验累计退报不超过原单净额，生成关联 type=15 报销收款单并增加收款账户余额）。',
    tier: McpToolTier.full,
    readOnlyHint: false,
    destructiveHint: false,
    idempotentHint: true,
    inputSchema: <String, Object?>{
      'type': 'object',
      'required': <String>['origin_id', 'amount'],
      'properties': <String, Object?>{
        'origin_id': <String, Object?>{
          'type': 'string',
          'description': '原报销支出单 record_id（须为 type=3）。',
        },
        'amount': <String, Object?>{
          'type': 'string',
          'description': '本次报销收款金额十进制字符串（> 0，累计不超过原单净额）。',
        },
        'asset': <String, Object?>{
          'type': 'string',
          'description': '报销收款活跃账户 ID 或名称（省略则默认使用原垫付账户）。',
        },
        'record_time': <String, Object?>{
          'type': 'string',
          'description': '收款时间（默认当前时间）。',
        },
        'remark': <String, Object?>{
          'type': 'string',
          'description': '报销收款备注（最长 2000 字符）。',
        },
        'command_id': <String, Object?>{'type': 'string'},
      },
    },
  ),
  McpToolSpec(
    name: 'delete_record',
    title: '删除账单',
    description:
        '按 record_id 删除普通账单及其关联手续费/退款/报销子单并对称回滚账户余额；自动拦截分期、存钱、定存、借贷与预收支结算关联单。',
    tier: McpToolTier.full,
    readOnlyHint: false,
    destructiveHint: true,
    idempotentHint: true,
    inputSchema: <String, Object?>{
      'type': 'object',
      'required': <String>['record_id'],
      'properties': <String, Object?>{
        'record_id': <String, Object?>{
          'type': 'string',
          'description': '待删除账单 record_id。',
        },
        'command_id': <String, Object?>{'type': 'string'},
      },
    },
  ),
  McpToolSpec(
    name: 'update_note',
    title: '修改便签',
    description: '在单事务内更新活跃便签的标题与正文内容。',
    tier: McpToolTier.full,
    readOnlyHint: false,
    destructiveHint: false,
    idempotentHint: true,
    inputSchema: <String, Object?>{
      'type': 'object',
      'required': <String>['id'],
      'properties': <String, Object?>{
        'id': <String, Object?>{'type': 'integer', 'description': '便签整数 ID。'},
        'title': <String, Object?>{'type': 'string'},
        'content': <String, Object?>{'type': 'string'},
        'command_id': <String, Object?>{'type': 'string'},
      },
    },
  ),
  McpToolSpec(
    name: 'trash_note',
    title: '将便签移入回收站',
    description: '将指定活跃便签软删除移入回收站。',
    tier: McpToolTier.full,
    readOnlyHint: false,
    destructiveHint: true,
    idempotentHint: true,
    inputSchema: <String, Object?>{
      'type': 'object',
      'required': <String>['id'],
      'properties': <String, Object?>{
        'id': <String, Object?>{'type': 'integer', 'description': '便签整数 ID。'},
        'command_id': <String, Object?>{'type': 'string'},
      },
    },
  ),
  McpToolSpec(
    name: 'upsert_budget',
    title: '设置或更新总预算/分类预算',
    description:
        '按账本与周期（YYYY-M 月预算或 YYYY 年预算）设置总预算或分类预算，未传 auto_copy/forward 时保留既有配置，支出分类预算之和超总预算时自动联动上调总预算。',
    tier: McpToolTier.full,
    readOnlyHint: false,
    destructiveHint: false,
    idempotentHint: true,
    inputSchema: <String, Object?>{
      'type': 'object',
      'required': <String>['amount'],
      'properties': <String, Object?>{
        'book': <String, Object?>{
          'type': 'string',
          'description': '账本 ID 或名称（默认当前账本）。',
        },
        'section': <String, Object?>{
          'type': 'string',
          'description':
              '预算周期："YYYY-M"（月预算，如 "2026-11"）或 "YYYY"（年预算）；省略时按账本预算模式取当期。',
        },
        'category': <String, Object?>{
          'type': 'string',
          'description': '分类 ID、名称或 "父>子"；省略时设置账本总预算。',
        },
        'budget_type': <String, Object?>{
          'type': 'string',
          'description': '可选类型：total(0) / expense(1) / saving(2)。',
        },
        'amount': <String, Object?>{
          'type': 'string',
          'description': '预算金额十进制字符串（>= 0，如 "3000.00"）。',
        },
        'auto_copy': <String, Object?>{
          'type': 'boolean',
          'description': '是否下期自动复制（省略时保留原值，新建默认 false）。',
        },
        'forward': <String, Object?>{
          'type': 'boolean',
          'description': '是否结余/超支自动结转（开启时自动联动启用 auto_copy）。',
        },
        'command_id': <String, Object?>{'type': 'string'},
      },
    },
  ),
  McpToolSpec(
    name: 'delete_budget',
    title: '删除预算项',
    description: '按 budget_id 物理删除一条已存在的总预算或分类预算记录。',
    tier: McpToolTier.full,
    readOnlyHint: false,
    destructiveHint: true,
    idempotentHint: true,
    inputSchema: <String, Object?>{
      'type': 'object',
      'required': <String>['budget_id'],
      'properties': <String, Object?>{
        'budget_id': <String, Object?>{
          'type': 'integer',
          'description': '预算主键 budget_id。',
        },
        'command_id': <String, Object?>{'type': 'string'},
      },
    },
  ),
];

/// Returns tools visible under [tier].
List<McpToolSpec> mcpToolsForPermissionTier(McpPermissionTier tier) =>
    <McpToolSpec>[
      for (final spec in mcpToolCatalog)
        if (tier.allows(spec.tier)) spec,
    ];

/// Stateless MCP Streamable HTTP JSON-RPC 2.0 dispatcher over [AppDatabase] (`docs/modules/mcp-server.md` R1..R3).
final class McpToolDispatcher {
  McpToolDispatcher(
    this.db, {
    LedgerService? ledgerService,
    AutoBillService? autoBillService,
    NoteService? noteService,
    WishService? wishService,
    BudgetService? budgetService,
    CatalogService? catalogService,
    WidgetSnapshotService? widgetSnapshotService,
    this.shortDedupWindowMs = defaultMcpShortDedupWindowMs,
    this.maxBatchSize = maxMcpBatchSize,
    this.defaultMaxResponseBytes = maxMcpResponseBodyBytes,
    this.mutexWaitTimeout = const Duration(seconds: 15),
  }) : _ledger = ledgerService ?? LedgerService(db),
       _autoBill =
           autoBillService ??
           AutoBillService(
             db,
             ledgerService: ledgerService ?? LedgerService(db),
             bridge: InMemoryAutoBillBridge(),
           ),
       _notes = noteService ?? NoteService(db),
       _wishes = wishService ?? WishService(db),
       _budgets = budgetService ?? BudgetService(db),
       _catalog = catalogService ?? CatalogService(db),
       _widgetService = widgetSnapshotService,
       _queries = LedgerQueries(db),
       _lastObservedReplaceGeneration = db.databaseReplaceGeneration;

  final AppDatabase db;
  final LedgerService _ledger;
  final AutoBillService _autoBill;
  final NoteService _notes;
  final WishService _wishes;
  final BudgetService _budgets;
  final CatalogService _catalog;
  final WidgetSnapshotService? _widgetService;
  final LedgerQueries _queries;
  final int shortDedupWindowMs;
  final int maxBatchSize;
  final int defaultMaxResponseBytes;
  final Duration mutexWaitTimeout;
  int _lastObservedReplaceGeneration;

  final Map<String, _AnonymousWriteEntry> _recentAnonymousWrites =
      <String, _AnonymousWriteEntry>{};

  static final Map<String, McpToolSpec> _specsByName = <String, McpToolSpec>{
    for (final spec in mcpToolCatalog) spec.name: spec,
  };

  /// Parses raw JSON text and dispatches a single JSON-RPC 2.0 message or batch.
  ///
  /// Returns `null` when the incoming message consists solely of JSON-RPC
  /// notifications (e.g. `notifications/initialized`), signaling HTTP `202 Accepted`.
  Future<Object?> dispatchRawJson(
    String rawBody, {
    required McpPermissionTier permissionTier,
    int? maxResponseBytes,
  }) async {
    final effectiveMaxBytes = maxResponseBytes ?? defaultMaxResponseBytes;
    final Object? decoded;
    try {
      validateMcpJsonNestingDepth(rawBody);
      decoded = jsonDecode(rawBody);
    } on FormatException catch (e) {
      return buildJsonRpcError(
        id: null,
        code: JsonRpcErrorCode.parseError,
        message: 'Parse error: ${e.message}',
      );
    } on StackOverflowError {
      return buildJsonRpcError(
        id: null,
        code: JsonRpcErrorCode.parseError,
        message: 'Parse error: JSON nesting depth exceeds limit',
      );
    }

    if (decoded is List) {
      if (decoded.isEmpty) {
        return buildJsonRpcError(
          id: null,
          code: JsonRpcErrorCode.invalidRequest,
          message: 'Invalid Request: empty batch',
        );
      }
      if (decoded.length > maxBatchSize) {
        return buildJsonRpcError(
          id: null,
          code: JsonRpcErrorCode.invalidRequest,
          message:
              'Invalid Request: batch size (${decoded.length}) exceeds maximum of $maxBatchSize',
        );
      }
      final responses = <Map<String, Object?>>[];
      var cumulativeBytes = 2; // '[' and ']'
      for (final item in decoded) {
        final res = await dispatchDecoded(item, permissionTier: permissionTier);
        if (res != null) {
          final itemBytes = utf8.encode(jsonEncode(res)).length + 1;
          cumulativeBytes += itemBytes;
          if (cumulativeBytes > effectiveMaxBytes) {
            return buildJsonRpcError(
              id: null,
              code: JsonRpcErrorCode.responseTooLarge,
              message: '批量响应数据超出安全体积上限，请减少单批请求数或调小分页条数',
            );
          }
          responses.add(res);
        }
      }
      return responses.isEmpty ? null : responses;
    }

    return dispatchDecoded(decoded, permissionTier: permissionTier);
  }

  /// Dispatches a single decoded JSON-RPC 2.0 object.
  Future<Map<String, Object?>?> dispatchDecoded(
    Object? decoded, {
    required McpPermissionTier permissionTier,
  }) async {
    final validated = validateJsonRpcObject(decoded);
    if (validated.droppedNotification) {
      return null;
    }
    if (!validated.isValid) {
      return validated.errorResponse;
    }
    final req = validated.request!;

    if (req.isNotification) {
      return null;
    }

    try {
      switch (req.method) {
        case 'initialize':
          final requestedVersion = req.params['protocolVersion'];
          final negotiated = negotiateMcpProtocolVersion(
            requestedVersion is String ? requestedVersion : null,
          );
          return buildJsonRpcResult(
            id: req.id,
            result: <String, Object?>{
              'protocolVersion': negotiated,
              'capabilities': <String, Object?>{
                'tools': <String, Object?>{'listChanged': false},
                'resources': <String, Object?>{},
              },
              'serverInfo': <String, Object?>{
                'name': 'tallyisle-mcp',
                'version': appVersionName,
              },
            },
          );

        case 'notifications/initialized':
        case 'notifications/cancelled':
          // When mistakenly sent with an `id`, reply with an empty result frame
          // per JSON-RPC 2.0 instead of leaving the client hanging on HTTP 202.
          return buildJsonRpcResult(id: req.id, result: <String, Object?>{});

        case 'ping':
          return buildJsonRpcResult(id: req.id, result: <String, Object?>{});

        case 'tools/list':
          final allowed = mcpToolsForPermissionTier(permissionTier);
          return buildJsonRpcResult(
            id: req.id,
            result: <String, Object?>{
              'tools': <Object>[for (final t in allowed) t.toMcpJson()],
            },
          );

        case 'tools/call':
          return await _handleToolsCall(req, permissionTier: permissionTier);

        case 'resources/list':
          return buildJsonRpcResult(
            id: req.id,
            result: <String, Object?>{'resources': _resourceDefinitions},
          );

        case 'resources/templates/list':
          return buildJsonRpcResult(
            id: req.id,
            result: const <String, Object?>{'resourceTemplates': <Object>[]},
          );

        case 'resources/read':
          return await _handleResourcesRead(req);

        default:
          return buildJsonRpcError(
            id: req.id,
            code: JsonRpcErrorCode.methodNotFound,
            message: 'Method not found: ${req.method}',
          );
      }
    } on Failure catch (f) {
      return buildJsonRpcError(
        id: req.id,
        code: JsonRpcErrorCode.invalidParams,
        message: f.message,
      );
    } catch (_) {
      return buildJsonRpcError(
        id: req.id,
        code: JsonRpcErrorCode.internalError,
        message: 'Internal server error',
      );
    }
  }

  static const List<Map<String, Object?>> _resourceDefinitions =
      <Map<String, Object?>>[
        <String, Object?>{
          'uri': 'tallyisle://overview',
          'name': '帐屿账本与净资产总览',
          'description': '当前激活账本、全部账本列表、实时净资产/总资产/总负债与当期收支概览',
          'mimeType': 'application/json',
        },
        <String, Object?>{
          'uri': 'tallyisle://books',
          'name': '账本列表',
          'description': '全部账本及其月起始日配置与当前激活状态',
          'mimeType': 'application/json',
        },
        <String, Object?>{
          'uri': 'tallyisle://assets',
          'name': '资产与负债账户列表',
          'description': '当前账本可见活跃资金账户、信用账户与借入/借出账户实时余额',
          'mimeType': 'application/json',
        },
      ];

  Future<Map<String, Object?>> _handleResourcesRead(
    ValidatedJsonRpcRequest req,
  ) async {
    final rawUri = req.params['uri'];
    final uri = rawUri is String ? rawUri.trim() : '';
    if (uri.isEmpty) {
      return buildJsonRpcError(
        id: req.id,
        code: JsonRpcErrorCode.invalidParams,
        message: 'Invalid params: uri is required',
      );
    }
    final Map<String, Object?> payload;
    switch (uri) {
      case 'tallyisle://overview':
        payload = await _toolGetOverview(const <String, Object?>{});
      case 'tallyisle://books':
        payload = await _readBooksResource();
      case 'tallyisle://assets':
        payload = await _readAssetsResource();
      default:
        return buildJsonRpcError(
          id: req.id,
          code: JsonRpcErrorCode.invalidParams,
          message: 'Unknown resource URI: $uri',
        );
    }
    return buildJsonRpcResult(
      id: req.id,
      result: <String, Object?>{
        'contents': <Object>[
          <String, Object?>{
            'uri': uri,
            'mimeType': 'application/json',
            'text': jsonEncode(payload),
          },
        ],
      },
    );
  }

  Future<Map<String, Object?>> _handleToolsCall(
    ValidatedJsonRpcRequest req, {
    required McpPermissionTier permissionTier,
  }) async {
    final rawToolName = req.params['name'];
    final toolName = rawToolName is String ? rawToolName.trim() : '';
    if (toolName.isEmpty) {
      return buildJsonRpcError(
        id: req.id,
        code: JsonRpcErrorCode.invalidParams,
        message: 'Invalid params: tool name is required',
      );
    }
    final rawArgs = req.params['arguments'];
    if (rawArgs != null && rawArgs is! Map) {
      return buildJsonRpcError(
        id: req.id,
        code: JsonRpcErrorCode.invalidParams,
        message: 'Invalid params: arguments must be an object',
      );
    }
    final args = rawArgs is Map
        ? <String, Object?>{
            for (final e in rawArgs.entries) '${e.key}': e.value,
          }
        : const <String, Object?>{};

    final spec = _specsByName[toolName];
    if (spec == null) {
      return buildJsonRpcError(
        id: req.id,
        code: JsonRpcErrorCode.invalidParams,
        message: 'Unknown tool: $toolName',
      );
    }

    if (!permissionTier.allows(spec.tier)) {
      final requiredTier = minimumTierForTool(spec.tier);
      return buildJsonRpcResult(
        id: req.id,
        result: _mcpToolErrorResult(
          '权限拒绝：工具 "$toolName" 需要「${requiredTier.label}」权限，'
          '当前服务权限档位为「${permissionTier.label}」。'
          '如需执行该操作，请在帐屿「MCP 服务」页面调高权限档位。',
        ),
      );
    }

    try {
      final Map<String, Object?> data;
      if (spec.tier == McpToolTier.read) {
        data = await _executeReadTool(
          toolName,
          args,
          permissionTier: permissionTier,
        );
      } else {
        data = await _executeMutatingToolExclusively(toolName, args);
        if (const <String>{
          'create_record',
          'create_record_draft',
          'create_category_or_tag',
          'update_record',
          'record_refund',
          'record_reimbursement',
          'delete_record',
          'upsert_budget',
          'delete_budget',
        }.contains(toolName)) {
          await _syncWidgetBestEffort();
        }
      }
      return buildJsonRpcResult(
        id: req.id,
        result: _mcpToolSuccessResult(data),
      );
    } on Failure catch (f) {
      return buildJsonRpcResult(
        id: req.id,
        result: _mcpToolErrorResult(f.message),
      );
    } catch (_) {
      return buildJsonRpcResult(
        id: req.id,
        result: _mcpToolErrorResult('工具执行失败，请检查输入参数格式后重试。'),
      );
    }
  }

  /// Single-pass JSON serialization (`content[0].text` only — eliminates 2x
  /// duplicate `structuredContent` wire and memory overhead).
  Map<String, Object?> _mcpToolSuccessResult(Map<String, Object?> payload) =>
      <String, Object?>{
        'isError': false,
        'content': <Object>[
          <String, Object?>{'type': 'text', 'text': jsonEncode(payload)},
        ],
      };

  Map<String, Object?> _mcpToolErrorResult(String message) => <String, Object?>{
    'isError': true,
    'content': <Object>[
      <String, Object?>{'type': 'text', 'text': message},
    ],
  };

  Future<Map<String, Object?>> _executeReadTool(
    String name,
    Map<String, Object?> args, {
    required McpPermissionTier permissionTier,
  }) => switch (name) {
    'get_overview' => _toolGetOverview(args),
    'list_catalog' => _toolListCatalog(args, permissionTier: permissionTier),
    'query_records' => _toolQueryRecords(args),
    'get_record_detail' => _toolGetRecordDetail(args),
    'get_statistics' => _toolGetStatistics(args),
    'get_budgets' => _toolGetBudgets(args),
    'list_plans_and_notes' => _toolListPlansAndNotes(args),
    _ => Future<Map<String, Object?>>.error(
      Failure(FailureCode.validation, '未知只读工具：$name'),
    ),
  };

  /// Executes all MCP write tools under [AppDatabase.runBackupOrExternalWriteExclusive]
  /// (mutually exclusive with `TallyBackupService` sync/restore and concurrent
  /// MCP writes) and inside a single SQLite transaction with input-level
  /// `command_id` idempotency (independent of `db.nowMs()`) plus short-window
  /// identical-payload deduplication when `command_id` is omitted.
  Future<Map<String, Object?>> _executeMutatingToolExclusively(
    String toolName,
    Map<String, Object?> args,
  ) => db.runBackupOrExternalWriteExclusive(
    waitTimeout: mutexWaitTimeout,
    () async {
      final explicitCmdId = _parseOptionalCommandId(args['command_id']);
      final argsWithoutCmd = <String, Object?>{
        for (final e in args.entries)
          if (e.key != 'command_id') e.key: e.value,
      };
      final canonicalPayload = jsonEncode(<Object?>[
        'mcp-write-v1',
        toolName,
        canonicalizeMcpJsonValue(argsWithoutCmd),
      ]);
      final payloadHash = sha256
          .convert(utf8.encode(canonicalPayload))
          .toString();

      return guardDatabase(
        () => db.transaction(() async {
          final currentReplaceGen = db.databaseReplaceGeneration;
          if (currentReplaceGen != _lastObservedReplaceGeneration) {
            _lastObservedReplaceGeneration = currentReplaceGen;
            _recentAnonymousWrites.clear();
          }
          final nowMs = db.nowMs();
          _pruneExpiredAnonymousWrites(nowMs);
          final activeBookId = await _queries.getCurrentBookId();
          final anonDedupKey = '$activeBookId:$payloadHash';

          if (explicitCmdId != null) {
            final extKey = 'mcp-ext:$explicitCmdId';
            final prev = await (db.select(
              db.writeCommands,
            )..where((t) => t.commandId.equals(extKey))).getSingleOrNull();
            if (prev != null) {
              if (prev.payloadHash != payloadHash) {
                throw const Failure(FailureCode.conflict, '同一提交标识的内容发生变化');
              }
              final decoded = jsonDecode(prev.resultId);
              if (decoded is Map) {
                final stored = <String, Object?>{
                  for (final e in decoded.entries) '${e.key}': e.value,
                };
                if (await _isCachedWriteTargetStillLive(
                  toolName,
                  stored,
                  rejectNewlyHiddenAssets: false,
                )) {
                  return _applyPrivacyToCachedWriteResult(toolName, stored);
                }
              }
            }
          } else if (shortDedupWindowMs > 0 &&
              const <String>{
                'create_record',
                'create_record_draft',
                'create_note',
                'create_wish',
                'record_refund',
                'record_reimbursement',
              }.contains(toolName)) {
            final recent = _recentAnonymousWrites[anonDedupKey];
            if (recent != null &&
                nowMs >= recent.committedAtMs &&
                nowMs - recent.committedAtMs <= shortDedupWindowMs &&
                await _isCachedWriteTargetStillLive(
                  toolName,
                  recent.result,
                  rejectNewlyHiddenAssets: true,
                )) {
              return _applyPrivacyToCachedWriteResult(toolName, recent.result);
            }
          }

          final innerCmdId = explicitCmdId != null
              ? 'mcp-in:${sha256.convert(utf8.encode('$toolName:$explicitCmdId:${_uuid.v4()}')).toString().substring(0, 48)}'
              : 'mcp-auto:${_uuid.v4()}';

          final result = await _dispatchMutatingToolInTx(
            toolName,
            args,
            innerCommandId: innerCmdId,
          );

          if (explicitCmdId != null) {
            final extKey = 'mcp-ext:$explicitCmdId';
            await db
                .into(db.writeCommands)
                .insertOnConflictUpdate(
                  WriteCommandsCompanion.insert(
                    commandId: extKey,
                    payloadHash: payloadHash,
                    resultId: jsonEncode(result),
                    committedAt: db.nowMs(),
                  ),
                );
          } else if (shortDedupWindowMs > 0) {
            if (const <String>{
              'update_record',
              'delete_record',
              'update_note',
              'trash_note',
              'upsert_budget',
              'delete_budget',
            }.contains(toolName)) {
              _recentAnonymousWrites.clear();
            } else {
              _recentAnonymousWrites[anonDedupKey] = _AnonymousWriteEntry(
                committedAtMs: db.nowMs(),
                result: Map<String, Object?>.of(result),
              );
            }
          }

          return result;
        }),
      );
    },
  );

  void _pruneExpiredAnonymousWrites(int nowMs) {
    if (_recentAnonymousWrites.isEmpty) return;
    _recentAnonymousWrites.removeWhere(
      (_, entry) =>
          nowMs < entry.committedAtMs ||
          nowMs - entry.committedAtMs > shortDedupWindowMs,
    );
    while (_recentAnonymousWrites.length > 64) {
      _recentAnonymousWrites.remove(_recentAnonymousWrites.keys.first);
    }
  }

  Future<bool> _hasAnyHiddenAssetOnRecord(LedgerRecord rec) async {
    for (final aid in <int>[rec.assetId, rec.fromAssetId, rec.toAssetId]) {
      if (aid == noRef) continue;
      final a = await _queries.getAsset(aid);
      if (a?.status == AssetStatus.hidden) return true;
    }
    final allAssets = await _queries.getAssets();
    final assetById = <int, Asset>{for (final a in allAssets) a.id: a};
    if (_depositDeductionHostAssetIds(
      rec.recordId,
      assetById,
    ).any((hostId) => assetById[hostId]?.status == AssetStatus.hidden)) {
      return true;
    }
    final rawRel = rec.relInfo;
    if (rawRel != null && rawRel.isNotEmpty) {
      try {
        final rel = RecordRelations.parse(rawRel);
        for (final oid in <String?>[
          rel.refunds?.originId,
          rel.reimbursements?.originId,
        ]) {
          if (oid == null || oid.trim().isEmpty) continue;
          if (_depositDeductionHostAssetIds(oid, assetById).any(
            (originHostId) =>
                assetById[originHostId]?.status == AssetStatus.hidden,
          )) {
            return true;
          }
        }
      } on Failure {
        // Ignore malformed rel_info during hidden-asset cache check.
      }
    }
    return false;
  }

  Future<bool> _isCachedWriteTargetStillLive(
    String toolName,
    Map<String, Object?> cached, {
    required bool rejectNewlyHiddenAssets,
  }) async {
    switch (toolName) {
      case 'create_record':
        final rid = cached['record_id'];
        if (rid is! String || rid.isEmpty) return false;
        final rec = await _queries.getRecord(rid);
        if (rec == null) return false;
        if (rejectNewlyHiddenAssets && await _hasAnyHiddenAssetOnRecord(rec)) {
          return false;
        }
        return true;
      case 'create_record_draft':
        final did = cached['draft_id'];
        if (did is! int) return false;
        final row =
            await (db.select(db.autoMaps)..where(
                  (t) => t.id.equals(did) & t.key.equals(autoMapDraftKey),
                ))
                .getSingleOrNull();
        return row != null;
      case 'create_note':
        final nid = cached['id'];
        if (nid is! int) return false;
        final row = await _notes.getNote(nid);
        return row != null && row.trashTime <= 0;
      case 'create_wish':
        final wid = cached['id'];
        if (wid is! String || wid.isEmpty) return false;
        final row = await (db.select(
          db.wishes,
        )..where((t) => t.id.equals(wid))).getSingleOrNull();
        return row != null;
      case 'record_refund':
        final rfid = cached['refund_record_id'];
        if (rfid is! String || rfid.isEmpty) return false;
        final rec = await _queries.getRecord(rfid);
        if (rec == null) return false;
        if (rejectNewlyHiddenAssets && await _hasAnyHiddenAssetOnRecord(rec)) {
          return false;
        }
        return true;
      case 'record_reimbursement':
        final rbid = cached['receipt_record_id'];
        if (rbid is! String || rbid.isEmpty) return false;
        final rec = await _queries.getRecord(rbid);
        if (rec == null) return false;
        if (rejectNewlyHiddenAssets && await _hasAnyHiddenAssetOnRecord(rec)) {
          return false;
        }
        return true;
      case 'create_category_or_tag':
        if (cached['kind'] == 'category') {
          final cid = cached['id'];
          if (cid is! int) return false;
          final row = await (db.select(
            db.recordCategories,
          )..where((t) => t.id.equals(cid))).getSingleOrNull();
          return row != null;
        }
        if (cached['kind'] == 'tag') {
          final tid = cached['tag_id'];
          if (tid is! String || tid.isEmpty) return false;
          final row = await (db.select(
            db.tags,
          )..where((t) => t.tagId.equals(tid))).getSingleOrNull();
          return row != null;
        }
        return true;
      case 'upsert_budget':
        final bid = cached['budget_id'];
        if (bid is! int) return false;
        final row = await (db.select(
          db.budgets,
        )..where((t) => t.id.equals(bid))).getSingleOrNull();
        return row != null;
      default:
        return true;
    }
  }

  Future<Map<String, Object?>> _applyPrivacyToCachedWriteResult(
    String toolName,
    Map<String, Object?> cached,
  ) async {
    final copy = Map<String, Object?>.of(cached);
    final rawAid = copy['asset_id'];
    if (toolName == 'create_wish') {
      final settings = await _loadAppSettings();
      if (settings.hideAssetMoney && copy.containsKey('value_decimal')) {
        copy['value_minor'] = null;
        copy['value_decimal'] = '***';
        copy['money_hidden'] = true;
      }
      return copy;
    }

    if (toolName == 'create_record' ||
        toolName == 'update_record' ||
        toolName == 'record_refund' ||
        toolName == 'record_reimbursement') {
      final allAssets = await _queries.getAssets();
      final assetById = <int, Asset>{for (final a in allAssets) a.id: a};
      final recIdRaw =
          copy['record_id'] ??
          copy['refund_record_id'] ??
          copy['receipt_record_id'];
      final rec = recIdRaw is String
          ? await _queries.getRecord(recIdRaw)
          : null;
      final originIdRaw = copy['origin_id'];
      final originRec = originIdRaw is String
          ? await _queries.getRecord(originIdRaw)
          : null;

      bool touchesHiddenRecord(LedgerRecord? r) {
        if (r == null) return false;
        if ((r.assetId != noRef &&
                assetById[r.assetId]?.status == AssetStatus.hidden) ||
            (r.fromAssetId != noRef &&
                assetById[r.fromAssetId]?.status == AssetStatus.hidden) ||
            (r.toAssetId != noRef &&
                assetById[r.toAssetId]?.status == AssetStatus.hidden)) {
          return true;
        }
        if (_depositDeductionHostAssetIds(
          r.recordId,
          assetById,
        ).any((hostId) => assetById[hostId]?.status == AssetStatus.hidden)) {
          return true;
        }
        final rawRel = r.relInfo;
        if (rawRel != null && rawRel.isNotEmpty) {
          try {
            final rel = RecordRelations.parse(rawRel);
            for (final oid in <String?>[
              rel.refunds?.originId,
              rel.reimbursements?.originId,
            ]) {
              if (oid == null || oid.trim().isEmpty) continue;
              if (_depositDeductionHostAssetIds(oid, assetById).any(
                (originHostId) =>
                    assetById[originHostId]?.status == AssetStatus.hidden,
              )) {
                return true;
              }
            }
          } on Failure {
            // Ignore malformed rel_info during hidden-asset check.
          }
        }
        return false;
      }

      final touchesHidden =
          (rawAid is int && assetById[rawAid]?.status == AssetStatus.hidden) ||
          touchesHiddenRecord(rec) ||
          touchesHiddenRecord(originRec);
      if (touchesHidden) {
        if (copy.containsKey('asset_id')) copy['asset_id'] = null;
        copy.remove('asset_name');
        copy.remove('asset_balance_minor');
        copy.remove('asset_balance_decimal');
        if (copy.containsKey('money_decimal')) {
          copy['money_minor'] = null;
          copy['money_decimal'] = '***';
        }
        if (copy.containsKey('discount_decimal')) {
          copy['discount_minor'] = null;
          copy['discount_decimal'] = '***';
        }
        if (copy.containsKey('target_money_decimal')) {
          copy['target_money_minor'] = null;
          copy['target_money_decimal'] = '***';
        }
        if (copy.containsKey('amount_decimal')) {
          copy['amount_minor'] = null;
          copy['amount_decimal'] = '***';
        }
        copy['money_hidden'] = true;
        return copy;
      }

      final settings = await _loadAppSettings();
      final displayPrefs = await _loadAssetDisplayPrefs();
      final hideMoney =
          settings.hideAssetMoney ||
          (rawAid is int &&
              displayPrefs.hiddenAmountAssetIds.contains(rawAid)) ||
          (rec != null &&
              _isRecordMoneyMasked(
                rec,
                settings,
                displayPrefs,
                assetById: assetById,
              )) ||
          (originRec != null &&
              _isRecordMoneyMasked(
                originRec,
                settings,
                displayPrefs,
                assetById: assetById,
              ));
      if (hideMoney) {
        if (copy.containsKey('asset_balance_decimal')) {
          copy['asset_balance_minor'] = null;
          copy['asset_balance_decimal'] = '***';
          copy['money_hidden'] = true;
        }
        if (toolName != 'create_record') {
          if (copy.containsKey('money_decimal')) {
            copy['money_minor'] = null;
            copy['money_decimal'] = '***';
            copy['money_hidden'] = true;
          }
          if (copy.containsKey('amount_decimal')) {
            copy['amount_minor'] = null;
            copy['amount_decimal'] = '***';
            copy['money_hidden'] = true;
          }
        }
      }
      return copy;
    }

    if (rawAid is int) {
      final asset = await _queries.getAsset(rawAid);
      if (asset?.status == AssetStatus.hidden) {
        copy['asset_id'] = null;
        copy.remove('asset_balance_minor');
        copy.remove('asset_balance_decimal');
        copy['money_hidden'] = true;
        return copy;
      }
    }
    return copy;
  }

  Future<Map<String, Object?>> _dispatchMutatingToolInTx(
    String name,
    Map<String, Object?> args, {
    required String innerCommandId,
  }) => switch (name) {
    'create_record' => _toolCreateRecordInTx(args, commandId: innerCommandId),
    'create_record_draft' => _toolCreateRecordDraftInTx(
      args,
      commandId: innerCommandId,
    ),
    'create_note' => _toolCreateNoteInTx(args, commandId: innerCommandId),
    'create_wish' => _toolCreateWishInTx(args, commandId: innerCommandId),
    'create_category_or_tag' => _toolCreateCategoryOrTagInTx(
      args,
      commandId: innerCommandId,
    ),
    'update_record' => _toolUpdateRecordInTx(args, commandId: innerCommandId),
    'record_refund' => _toolRecordRefundInTx(args, commandId: innerCommandId),
    'record_reimbursement' => _toolRecordReimbursementInTx(
      args,
      commandId: innerCommandId,
    ),
    'delete_record' => _toolDeleteRecordInTx(args, commandId: innerCommandId),
    'update_note' => _toolUpdateNoteInTx(args, commandId: innerCommandId),
    'trash_note' => _toolTrashNoteInTx(args, commandId: innerCommandId),
    'upsert_budget' => _toolUpsertBudgetInTx(args, commandId: innerCommandId),
    'delete_budget' => _toolDeleteBudgetInTx(args, commandId: innerCommandId),
    _ => Future<Map<String, Object?>>.error(
      Failure(FailureCode.validation, '未知写入工具：$name'),
    ),
  };

  // ===========================================================================
  // Privacy & Settings Helpers
  // ===========================================================================

  Future<AppSettings> _loadAppSettings() async {
    final row = await (db.select(
      db.preferences,
    )..where((t) => t.key.equals(appSettingsPreferenceKey))).getSingleOrNull();
    try {
      return AppSettings.parse(row?.value);
    } on Failure {
      return AppSettings.defaults;
    }
  }

  Future<AssetListDisplayPrefs> _loadAssetDisplayPrefs() async {
    final row =
        await (db.select(db.preferences)
              ..where((t) => t.key.equals(prefKeyAssetListDisplayPrefs)))
            .getSingleOrNull();
    return AssetListDisplayPrefs.parse(row?.value);
  }

  bool _isAssetAmountHidden(
    int? assetId,
    AppSettings settings,
    AssetListDisplayPrefs displayPrefs,
  ) =>
      settings.hideAssetMoney ||
      (assetId != null &&
          assetId > 0 &&
          displayPrefs.hiddenAmountAssetIds.contains(assetId));

  // ===========================================================================
  // Resource Helpers
  // ===========================================================================

  Future<Map<String, Object?>> _readBooksResource() => guardDatabase(() async {
    final activeBookId = await _queries.getCurrentBookId();
    final books = await _queries.getBooks();
    return <String, Object?>{
      'active_book_id': activeBookId,
      'books': <Object>[
        for (final b in books)
          <String, Object?>{
            'id': b.id,
            'name': b.name,
            'start_day': b.startDay,
            'is_active': b.id == activeBookId,
          },
      ],
    };
  });

  Future<Map<String, Object?>> _readAssetsResource() => guardDatabase(() async {
    final settings = await _loadAppSettings();
    final displayPrefs = await _loadAssetDisplayPrefs();
    final targetBook = await _resolveBook(null);
    final activeAssets = await _queries.getAssets(includeArchived: false);
    final links = await _queries.getAssetBooks();
    final visibleAssets = _filterAssetsForBook(
      activeAssets,
      links,
      targetBook.id,
    );
    final currencies = await _queries.getCurrencies();
    final rates = RateTable.usable([
      for (final c in currencies) (code: c.code, rateToAnchor: c.rateToAnchor),
    ]);
    final overviewAccounts = <OverviewAccount>[
      for (final a in visibleAssets)
        OverviewAccount(
          id: a.id,
          type: a.type,
          subType: a.subType,
          balanceMinor: a.balanceMinor,
          isEffectiveAsset: a.isEffectiveAsset,
          status: a.status,
          currency: a.currency,
          creditInfo: a.creditInfo,
        ),
    ];
    final overview = computeAssetOverview(overviewAccounts, rates);
    final hideOverview = shouldMaskAssetOverviewSummary(
      accounts: overviewAccounts,
      hideAssetMoney: settings.hideAssetMoney,
      hideOverviewHeader: displayPrefs.hideOverviewHeader,
      hiddenAmountAssetIds: displayPrefs.hiddenAmountAssetIds,
    );

    return <String, Object?>{
      'book_id': targetBook.id,
      'book_name': targetBook.name,
      'base_currency': baseCurrency,
      'money_hidden': hideOverview,
      'overview': settings.showHomeAssetSummaryBanner
          ? _serializeAssetOverview(overview, hideMoney: hideOverview)
          : null,
      if (!settings.showHomeAssetSummaryBanner) 'asset_summary_hidden': true,
      'accounts': <Object>[
        for (final a in visibleAssets)
          if (a.status == AssetStatus.active)
            _serializeAsset(
              a,
              hideMoney: _isAssetAmountHidden(a.id, settings, displayPrefs),
            ),
      ],
    };
  });

  // ===========================================================================
  // Read Tools (7)
  // ===========================================================================

  Future<Map<String, Object?>> _toolGetOverview(Map<String, Object?> args) =>
      guardDatabase(() async {
        final settings = await _loadAppSettings();
        final displayPrefs = await _loadAssetDisplayPrefs();
        final activeBookId = await _queries.getCurrentBookId();
        final books = await _queries.getBooks();
        final targetBook = await _resolveBook(_optRefStr(args['book'], 'book'));

        final activeAssets = await _queries.getAssets(includeArchived: false);
        final links = await _queries.getAssetBooks();
        final visibleAssets = _filterAssetsForBook(
          activeAssets,
          links,
          targetBook.id,
        );
        final overviewAccounts = <OverviewAccount>[
          for (final a in visibleAssets)
            OverviewAccount(
              id: a.id,
              type: a.type,
              subType: a.subType,
              balanceMinor: a.balanceMinor,
              isEffectiveAsset: a.isEffectiveAsset,
              status: a.status,
              currency: a.currency,
              creditInfo: a.creditInfo,
            ),
        ];
        final hideOverview = shouldMaskAssetOverviewSummary(
          accounts: overviewAccounts,
          hideAssetMoney: settings.hideAssetMoney,
          hideOverviewHeader: displayPrefs.hideOverviewHeader,
          hiddenAmountAssetIds: displayPrefs.hiddenAmountAssetIds,
        );

        Map<String, Object?>? serializedAssetOverview;
        if (settings.showHomeAssetSummaryBanner) {
          final currencies = await _queries.getCurrencies();
          final rates = RateTable.usable([
            for (final c in currencies)
              (code: c.code, rateToAnchor: c.rateToAnchor),
          ]);
          final assetOverview = computeAssetOverview(overviewAccounts, rates);
          serializedAssetOverview = _serializeAssetOverview(
            assetOverview,
            hideMoney: hideOverview,
          );
        }

        final nowDt = DateTime.fromMillisecondsSinceEpoch(db.nowMs()).toLocal();
        final period = BillingPeriod.containing(nowDt, targetBook.startDay);
        final periodRecords = await _queries.getRecords(
          targetBook.id,
          period.startMs,
          period.endMs,
        );
        final ie = aggregateIncomeExpense(
          periodRecords.map(statEntryOf),
          target: baseCurrency,
          scope: StatScope.home,
        );

        final draftCountRow = await db
            .customSelect(
              'SELECT COUNT(*) AS n FROM auto_map WHERE "key" = ?',
              variables: <Variable>[Variable.withString(autoMapDraftKey)],
            )
            .getSingle();
        final pendingDraftCount = draftCountRow.read<int>('n');

        return <String, Object?>{
          'active_book_id': activeBookId,
          'selected_book': <String, Object?>{
            'id': targetBook.id,
            'name': targetBook.name,
            'start_day': targetBook.startDay,
          },
          'books': <Object>[
            for (final b in books)
              <String, Object?>{
                'id': b.id,
                'name': b.name,
                'start_day': b.startDay,
                'is_active': b.id == activeBookId,
              },
          ],
          'asset_overview': serializedAssetOverview,
          if (!settings.showHomeAssetSummaryBanner)
            'asset_summary_hidden': true,
          if (hideOverview) 'money_hidden': true,
          'current_period': <String, Object?>{
            'section': period.monthlySection,
            'start_date': _formatDate(period.start),
            'end_date': _formatDate(period.end),
            'start_ms': period.startMs,
            'end_ms': period.endMs,
            'income_minor': ie.income.toString(),
            'income_decimal': Money.minor(ie.income).decimal,
            'expense_minor': ie.expense.toString(),
            'expense_decimal': Money.minor(ie.expense).decimal,
            'balance_minor': ie.balance.toString(),
            'balance_decimal': Money.minor(ie.balance).decimal,
            'income_count': ie.incomeCount,
            'expense_count': ie.expenseCount,
          },
          'pending_draft_count': pendingDraftCount,
        };
      });

  Future<Map<String, Object?>> _toolListCatalog(
    Map<String, Object?> args, {
    required McpPermissionTier permissionTier,
  }) => guardDatabase(() async {
    final settings = await _loadAppSettings();
    final displayPrefs = await _loadAssetDisplayPrefs();
    final book = await _resolveBook(_optRefStr(args['book'], 'book'));
    final includeHidden =
        _optBool(args['include_hidden'], 'include_hidden') ?? false;
    if (includeHidden && permissionTier == McpPermissionTier.readOnly) {
      throw const Failure(
        FailureCode.validation,
        '当前仅只读权限档位不允许开启 include_hidden 读取已隐藏或已结清目录项',
      );
    }

    final rawCategories = await _queries.getCategories(book.id);

    List<Map<String, Object?>> buildTree(int catType) {
      final typeCats = rawCategories
          .where((c) => c.type == catType)
          .toList(growable: false);
      final parents = typeCats
          .where((c) => c.parentCatId == noRef)
          .toList(growable: false);
      final out = <Map<String, Object?>>[];
      for (final p in parents) {
        final children = <Map<String, Object?>>[
          for (final child in typeCats)
            if (child.parentCatId == p.id && (includeHidden || !child.isHide))
              <String, Object?>{
                'id': child.id,
                'name': child.name,
                'path': '${p.name}>${child.name}',
                'type': child.type,
                'parent_id': p.id,
                'is_hide': child.isHide,
              },
        ];
        if (!includeHidden && p.isHide && children.isEmpty) {
          continue;
        }
        out.add(<String, Object?>{
          'id': p.id,
          'name': p.name,
          'type': p.type,
          'is_hide': p.isHide,
          'children': children,
        });
      }
      return out;
    }

    // Hidden accounts (`status == 1`) are NEVER enumerated in ANY permission tier!
    final candidateAssets = (await _queries.getAssets(
      includeArchived: includeHidden,
    )).where((a) => a.status != AssetStatus.hidden).toList(growable: false);
    final links = await _queries.getAssetBooks();
    final visibleAssets = _filterAssetsForBook(candidateAssets, links, book.id);

    final allTags =
        await (db.select(db.tags)..orderBy([
              (t) => OrderingTerm.asc(t.sort),
              (t) => OrderingTerm.asc(t.tagId),
            ]))
            .get();
    final visibleTags = includeHidden
        ? allTags
        : allTags.where((t) => !t.hidden).toList(growable: false);

    final currencies = await _queries.getCurrencies();

    return <String, Object?>{
      'book': <String, Object?>{
        'id': book.id,
        'name': book.name,
        'start_day': book.startDay,
      },
      'money_hidden':
          settings.hideAssetMoney ||
          visibleAssets.any(
            (a) => displayPrefs.hiddenAmountAssetIds.contains(a.id),
          ),
      'categories': <String, Object?>{
        'expense': buildTree(RecordType.expense),
        'income': buildTree(RecordType.income),
      },
      'accounts': <Object>[
        for (final a in visibleAssets)
          _serializeAsset(
            a,
            hideMoney: _isAssetAmountHidden(a.id, settings, displayPrefs),
          ),
      ],
      'tags': <Object>[
        for (final t in visibleTags)
          <String, Object?>{
            'tag_id': t.tagId,
            'name': t.name,
            'is_group': t.parent == 1,
            'parent_tag_id':
                (t.parentTagId == null ||
                    t.parentTagId!.isEmpty ||
                    t.parentTagId == '-1')
                ? null
                : t.parentTagId,
            'hidden': t.hidden,
            'color': t.color,
          },
      ],
      'currencies': <Object>[
        for (final c in currencies)
          <String, Object?>{
            'code': c.code,
            'name': c.name,
            'symbol': c.symbol,
            'rate_to_anchor': c.rateToAnchor,
            'anchor_code': c.anchorCode,
            'enable': c.enable,
          },
      ],
    };
  });

  Future<Map<String, Object?>> _toolQueryRecords(
    Map<String, Object?> args,
  ) => guardDatabase(() async {
    final allBooks = _optBool(args['all_books'], 'all_books') ?? false;
    final bookArg = _optRefStr(args['book'], 'book');
    final AccountBook? targetBook = allBooks && bookArg == null
        ? null
        : await _resolveBook(bookArg);

    final startMs = _parseFilterDateBound(
      args['start_date'],
      fieldName: 'start_date',
      isEndOfDay: false,
    );
    final endMs = _parseFilterDateBound(
      args['end_date'],
      fieldName: 'end_date',
      isEndOfDay: true,
    );
    if (startMs != null && endMs != null && endMs < startMs) {
      throw const Failure(FailureCode.validation, '结束日期不能早于起始日期');
    }

    final filterType = _parseQueryRecordType(args['type']);
    final minMinor = _parseOptionalMoneyMinor(
      args['min_amount'],
      fieldName: 'min_amount',
    );
    final maxMinor = _parseOptionalMoneyMinor(
      args['max_amount'],
      fieldName: 'max_amount',
    );
    if (minMinor != null && maxMinor != null && minMinor > maxMinor) {
      throw const Failure(FailureCode.validation, '最小金额不能大于最大金额');
    }

    final rawLimit = _optInt(args['limit'], 'limit');
    if (rawLimit != null && rawLimit <= 0) {
      throw const Failure(FailureCode.validation, '分页条数 limit 必须大于 0');
    }
    final limit = (rawLimit ?? 50).clamp(1, 200);
    final offset = _optInt(args['offset'], 'offset') ?? 0;
    if (offset < 0) {
      throw const Failure(FailureCode.validation, '分页偏移量 offset 不能为负数');
    }

    final books = await _queries.getBooks();
    final bookById = <int, AccountBook>{for (final b in books) b.id: b};
    final allCats = await db.select(db.recordCategories).get();
    final catById = <int, RecordCategory>{for (final c in allCats) c.id: c};
    final allAssets = await _queries.getAssets();
    final assetById = <int, Asset>{for (final a in allAssets) a.id: a};
    final hiddenAssetIds = <int>{
      for (final a in allAssets)
        if (a.status == AssetStatus.hidden) a.id,
    };
    final nonHiddenAssets = allAssets
        .where((a) => a.status != AssetStatus.hidden)
        .toList(growable: false);
    final settings = await _loadAppSettings();
    final displayPrefs = await _loadAssetDisplayPrefs();
    final allTags = await db.select(db.tags).get();
    final tagById = <String, Tag>{for (final t in allTags) t.tagId: t};

    Set<int>? allowedCategoryIds;
    final catRef = _optRefStr(args['category'], 'category');
    if (catRef != null) {
      final scopedCats = targetBook == null
          ? allCats
          : allCats
                .where((c) => c.accountBookId == targetBook.id)
                .toList(growable: false);
      allowedCategoryIds = _matchCategoryIdsAcrossScope(scopedCats, catRef);
      if (allowedCategoryIds.isEmpty) {
        return _emptyQueryRecordsPage(limit: limit, offset: offset);
      }
    }

    Set<int>? filterAssetIds;
    final assetRef = _optRefStr(args['asset'], 'asset');
    if (assetRef != null) {
      final links = await _queries.getAssetBooks();
      final candidateAssets = targetBook == null
          ? nonHiddenAssets
          : _filterAssetsForBook(nonHiddenAssets, links, targetBook.id);
      final numId = int.tryParse(assetRef);
      final lower = assetRef.toLowerCase();
      final hits = numId != null
          ? candidateAssets.where((a) => a.id == numId).toList(growable: false)
          : candidateAssets
                .where((a) => a.name.trim().toLowerCase() == lower)
                .toList(growable: false);
      if (hits.isEmpty) {
        return _emptyQueryRecordsPage(limit: limit, offset: offset);
      }
      filterAssetIds = <int>{for (final h in hits) h.id};
    }

    Set<String>? filterTagIds;
    final tagRef = _optRefStr(args['tag'], 'tag');
    if (tagRef != null) {
      final lower = tagRef.toLowerCase();
      final direct = tagById[tagRef];
      final hits = direct != null
          ? <Tag>[if (!direct.hidden) direct]
          : allTags
                .where((t) => !t.hidden && t.name.trim().toLowerCase() == lower)
                .toList(growable: false);
      if (hits.isEmpty) {
        return _emptyQueryRecordsPage(limit: limit, offset: offset);
      }
      filterTagIds = <String>{
        for (final hit in hits) ...<String>[
          hit.tagId,
          if (hit.parent == 1)
            for (final child in allTags)
              if (!child.hidden && child.parentTagId == hit.tagId) child.tagId,
        ],
      };
    }

    final keywordRaw = _optTextStr(
      args['keyword'],
      'keyword',
      maxLength: 200,
      allowNewlines: false,
    );
    final keywordLower = keywordRaw?.toLowerCase();

    // Build parameterized SQL WHERE clauses so filtering & pagination execute
    // directly inside SQLite without loading the whole `record` / `tag_record` tables!
    final sqlClauses = <String>[];
    final sqlVars = <Variable>[];

    if (hiddenAssetIds.isNotEmpty) {
      final sortedHidden = hiddenAssetIds.toList()..sort();
      final ph = List<String>.filled(sortedHidden.length, '?').join(',');
      sqlClauses.add(
        'r.asset_id NOT IN ($ph) AND r.from_asset_id NOT IN ($ph) AND r.to_asset_id NOT IN ($ph)',
      );
      for (var rep = 0; rep < 3; rep++) {
        for (final hid in sortedHidden) {
          sqlVars.add(Variable.withInt(hid));
        }
      }
      final hiddenLinkedIds = await _collectLinkedRecordIdsForAssets(
        sortedHidden,
      );
      if (hiddenLinkedIds.isNotEmpty) {
        final sortedRecIds = hiddenLinkedIds.toList()..sort();
        final recPh = List<String>.filled(sortedRecIds.length, '?').join(',');
        sqlClauses.add('r.record_id NOT IN ($recPh)');
        for (final rid in sortedRecIds) {
          sqlVars.add(Variable.withString(rid));
        }
      }
    }
    final maskedLinkedRecordIds =
        (!settings.hideAssetMoney &&
            displayPrefs.hiddenAmountAssetIds.isNotEmpty)
        ? await _collectLinkedRecordIdsForAssets(
            displayPrefs.hiddenAmountAssetIds.toList()..sort(),
          )
        : const <String>{};

    if (targetBook != null) {
      sqlClauses.add('r.account_book_id = ?');
      sqlVars.add(Variable.withInt(targetBook.id));
    }
    if (startMs != null) {
      sqlClauses.add('r.record_time >= ?');
      sqlVars.add(Variable.withInt(startMs));
    }
    if (endMs != null) {
      sqlClauses.add('r.record_time <= ?');
      sqlVars.add(Variable.withInt(endMs));
    }
    if (filterType != null) {
      sqlClauses.add('r.type = ?');
      sqlVars.add(Variable.withInt(filterType));
    } else {
      // Exclude internal reimbursement receipt child rows (`type = 15`) by default.
      sqlClauses.add('r.type != ?');
      sqlVars.add(Variable.withInt(RecordType.reimburseReceipt));
    }
    if (allowedCategoryIds != null) {
      final sortedIds = allowedCategoryIds.toList()..sort();
      final placeholders = List<String>.filled(sortedIds.length, '?').join(',');
      sqlClauses.add('r.record_cat_id IN ($placeholders)');
      for (final cid in sortedIds) {
        sqlVars.add(Variable.withInt(cid));
      }
    }
    if (filterAssetIds != null) {
      final sortedAids = filterAssetIds.toList()..sort();
      final ph = List<String>.filled(sortedAids.length, '?').join(',');
      sqlClauses.add(
        '(r.asset_id IN ($ph) OR r.from_asset_id IN ($ph) OR r.to_asset_id IN ($ph))',
      );
      for (var rep = 0; rep < 3; rep++) {
        for (final aid in sortedAids) {
          sqlVars.add(Variable.withInt(aid));
        }
      }
    }
    if (filterTagIds != null) {
      final sortedTids = filterTagIds.toList()..sort();
      final ph = List<String>.filled(sortedTids.length, '?').join(',');
      sqlClauses.add(
        'EXISTS (SELECT 1 FROM tag_record tr WHERE tr.record_id = r.record_id AND tr.tag_id IN ($ph))',
      );
      for (final tid in sortedTids) {
        sqlVars.add(Variable.withString(tid));
      }
    }
    if (keywordLower != null && keywordLower.isNotEmpty) {
      final kwSub = <String>["LOWER(r.remark) LIKE ? ESCAPE '\\'"];
      sqlVars.add(Variable.withString('%${_escapeSqlLike(keywordLower)}%'));

      final kwCatIds = <int>[
        for (final c in allCats)
          if (_categoryPathLabel(
            c.id,
            catById,
          ).toLowerCase().contains(keywordLower))
            c.id,
      ];
      if (kwCatIds.isNotEmpty) {
        final ph = List<String>.filled(kwCatIds.length, '?').join(',');
        kwSub.add('r.record_cat_id IN ($ph)');
        for (final cid in kwCatIds) {
          sqlVars.add(Variable.withInt(cid));
        }
      }

      // Only non-hidden accounts participate in keyword matching!
      final kwAssetIds = <int>[
        for (final a in nonHiddenAssets)
          if (a.name.toLowerCase().contains(keywordLower)) a.id,
      ];
      if (kwAssetIds.isNotEmpty) {
        final ph = List<String>.filled(kwAssetIds.length, '?').join(',');
        kwSub.add(
          '(r.asset_id IN ($ph) OR r.from_asset_id IN ($ph) OR r.to_asset_id IN ($ph))',
        );
        for (var rep = 0; rep < 3; rep++) {
          for (final aid in kwAssetIds) {
            sqlVars.add(Variable.withInt(aid));
          }
        }
      }

      final kwTagIds = <String>[
        for (final t in allTags)
          if (!t.hidden && t.name.toLowerCase().contains(keywordLower)) t.tagId,
      ];
      if (kwTagIds.isNotEmpty) {
        final ph = List<String>.filled(kwTagIds.length, '?').join(',');
        kwSub.add(
          'EXISTS (SELECT 1 FROM tag_record tr WHERE tr.record_id = r.record_id AND tr.tag_id IN ($ph))',
        );
        for (final tid in kwTagIds) {
          sqlVars.add(Variable.withString(tid));
        }
      }

      sqlClauses.add('(${kwSub.join(' OR ')})');
    }

    final whereSql = sqlClauses.isEmpty
        ? ''
        : 'WHERE ${sqlClauses.join(' AND ')}';
    const orderSql =
        'ORDER BY r.record_time DESC, r.create_date DESC, r.record_id DESC';

    late final int totalCount;
    late final List<LedgerRecord> page;

    if (minMinor == null && maxMinor == null) {
      final countRow = await db
          .customSelect(
            'SELECT COUNT(*) AS cnt FROM record r $whereSql',
            variables: sqlVars,
          )
          .getSingle();
      totalCount = countRow.read<int>('cnt');
      if (totalCount == 0 || offset >= totalCount) {
        page = const <LedgerRecord>[];
      } else {
        final pageRows = await db
            .customSelect(
              'SELECT r.* FROM record r $whereSql $orderSql LIMIT ? OFFSET ?',
              variables: <Variable>[
                ...sqlVars,
                Variable.withInt(limit),
                Variable.withInt(offset),
              ],
            )
            .get();
        page = <LedgerRecord>[
          for (final row in pageRows) db.records.map(row.data),
        ];
      }
    } else {
      final currencies = await _queries.getCurrencies();
      final filterRates = RateTable.usable([
        for (final c in currencies)
          (code: c.code, rateToAnchor: c.rateToAnchor),
      ]);
      const chunkSize = 500;
      var scanOffset = 0;
      var matchedCount = 0;
      final collected = <LedgerRecord>[];
      while (true) {
        final batchRows = await db
            .customSelect(
              'SELECT r.* FROM record r $whereSql $orderSql LIMIT ? OFFSET ?',
              variables: <Variable>[
                ...sqlVars,
                Variable.withInt(chunkSize),
                Variable.withInt(scanOffset),
              ],
            )
            .get();
        if (batchRows.isEmpty) break;
        for (final rawRow in batchRows) {
          final r = db.records.map(rawRow.data);
          if (_isRecordMoneyMasked(
            r,
            settings,
            displayPrefs,
            assetById: assetById,
            extraMaskedRecordIds: maskedLinkedRecordIds,
          )) {
            continue;
          }
          final absMinor = _baseAbsMinorForFilter(r, assetById, filterRates);
          if (minMinor != null && absMinor < minMinor) continue;
          if (maxMinor != null && absMinor > maxMinor) continue;
          if (matchedCount >= offset && collected.length < limit) {
            collected.add(r);
          }
          matchedCount++;
        }
        if (batchRows.length < chunkSize) break;
        scanOffset += chunkSize;
      }
      totalCount = matchedCount;
      page = collected;
    }

    // Fetch `tag_record` ONLY for the <= 200 records on this page!
    final recordTagMap = <String, List<String>>{};
    if (page.isNotEmpty) {
      final pageIds = <String>[for (final r in page) r.recordId];
      final pageTagLinks = await (db.select(
        db.tagRecords,
      )..where((t) => t.recordId.isIn(pageIds))).get();
      for (final tr in pageTagLinks) {
        if (tagById[tr.tagId]?.hidden == true) continue;
        recordTagMap.putIfAbsent(tr.recordId, () => <String>[]).add(tr.tagId);
      }
    }

    return <String, Object?>{
      'total_count': totalCount,
      'limit': limit,
      'offset': offset,
      'has_more': offset + page.length < totalCount,
      'records': <Object>[
        for (final r in page)
          _serializeRecordSummary(
            r,
            bookById: bookById,
            catById: catById,
            assetById: assetById,
            tagIds: recordTagMap[r.recordId] ?? const <String>[],
            tagById: tagById,
            hideMoney: _isRecordMoneyMasked(
              r,
              settings,
              displayPrefs,
              assetById: assetById,
              extraMaskedRecordIds: maskedLinkedRecordIds,
            ),
          ),
      ],
    };
  });

  Map<String, Object?> _emptyQueryRecordsPage({
    required int limit,
    required int offset,
  }) => <String, Object?>{
    'total_count': 0,
    'limit': limit,
    'offset': offset,
    'has_more': false,
    'records': const <Object>[],
  };

  Set<int> _matchCategoryIdsAcrossScope(
    List<RecordCategory> scopedCats,
    String rawRef,
  ) {
    final trimmed = rawRef.trim();
    if (trimmed.isEmpty) return const <int>{};
    final out = <int>{};

    final numId = int.tryParse(trimmed);
    if (numId != null) {
      for (final c in scopedCats) {
        if (c.id == numId) {
          out.add(c.id);
          if (c.parentCatId == noRef) {
            for (final sub in scopedCats) {
              if (sub.parentCatId == c.id) out.add(sub.id);
            }
          }
        }
      }
      if (out.isNotEmpty) return out;
    }

    final pathMatch = RegExp(r'^(.+?)\s*[>/／\-]\s*(.+)$').firstMatch(trimmed);
    if (pathMatch != null) {
      final parentLower = pathMatch.group(1)!.trim().toLowerCase();
      final childLower = pathMatch.group(2)!.trim().toLowerCase();
      final parentIds = <int>{
        for (final c in scopedCats)
          if (c.parentCatId == noRef &&
              c.name.trim().toLowerCase() == parentLower)
            c.id,
      };
      for (final c in scopedCats) {
        if (parentIds.contains(c.parentCatId) &&
            c.name.trim().toLowerCase() == childLower) {
          out.add(c.id);
        }
      }
      if (out.isNotEmpty) return out;
    }

    final lower = trimmed.toLowerCase();
    for (final c in scopedCats) {
      if (c.name.trim().toLowerCase() == lower) {
        out.add(c.id);
        if (c.parentCatId == noRef) {
          for (final sub in scopedCats) {
            if (sub.parentCatId == c.id) out.add(sub.id);
          }
        }
      }
    }
    return out;
  }

  static String _escapeSqlLike(String input) => input
      .replaceAll(r'\', r'\\')
      .replaceAll('%', r'\%')
      .replaceAll('_', r'\_');

  Future<Map<String, Object?>> _toolGetRecordDetail(
    Map<String, Object?> args,
  ) => guardDatabase(() async {
    final recordId = _reqTextStr(
      args['record_id'],
      'record_id',
      maxLength: 128,
      allowNewlines: false,
    );
    final record = await _queries.getRecord(recordId);
    if (record == null) {
      throw Failure(FailureCode.validation, '找不到账单：$recordId');
    }

    final books = await _queries.getBooks();
    final bookById = <int, AccountBook>{for (final b in books) b.id: b};
    final allCats = await db.select(db.recordCategories).get();
    final catById = <int, RecordCategory>{for (final c in allCats) c.id: c};
    final allAssets = await _queries.getAssets();
    final assetById = <int, Asset>{for (final a in allAssets) a.id: a};
    await _ensureRecordTreeNoHiddenAssets(
      record,
      assetById,
      actionLabel: '读取详情',
    );
    final settings = await _loadAppSettings();
    final displayPrefs = await _loadAssetDisplayPrefs();
    final tagRows = await (db.select(
      db.tagRecords,
    )..where((t) => t.recordId.equals(recordId))).get();
    final allTags = await db.select(db.tags).get();
    final tagById = <String, Tag>{for (final t in allTags) t.tagId: t};

    final extra = RecordExtra.parse(record.extraInfo);
    final rel = RecordRelations.parse(record.relInfo);
    final feeChild = record.type == RecordType.transfer
        ? await _queries.feeChildOf(recordId)
        : null;
    final parentCurrency = _resolveRecordPrimaryCurrency(record, assetById);
    var hideDetailMoney =
        _isRecordMoneyMasked(
          record,
          settings,
          displayPrefs,
          assetById: assetById,
        ) ||
        (feeChild != null &&
            _isRecordMoneyMasked(
              feeChild,
              settings,
              displayPrefs,
              assetById: assetById,
            ));
    if (!hideDetailMoney) {
      final upwardIds = <String>{
        if (rel.refunds?.originId case final oid? when oid.trim().isNotEmpty)
          oid.trim(),
        if (rel.reimbursements?.originId case final oid?
            when oid.trim().isNotEmpty)
          oid.trim(),
        if (rel.transferFee?.parentId case final pid?
            when pid.trim().isNotEmpty)
          pid.trim(),
        if (extra.raw['adbi_origin_id'] case final String aoid
            when aoid.trim().isNotEmpty)
          aoid.trim(),
        if (extra.raw['adbi_settled_id'] case final String asid
            when asid.trim().isNotEmpty)
          asid.trim(),
        if (record.type == RecordType.advanceIncome ||
            record.type == RecordType.advanceExpense)
          ...await findAdvanceSettlementChildIds(db, record.recordId),
      };
      for (final lid in upwardIds) {
        final linkedRec = await _queries.getRecord(lid);
        if (linkedRec != null &&
            _isRecordMoneyMasked(
              linkedRec,
              settings,
              displayPrefs,
              assetById: assetById,
            )) {
          hideDetailMoney = true;
          break;
        }
      }
    }

    final refundDetails = <Map<String, Object?>>[];
    for (final link in rel.refunds?.children ?? const <LinkedBill>[]) {
      final childRec = await _queries.getRecord(link.billId);
      final childAsset = childRec == null ? null : assetById[childRec.assetId];
      final childCurrency = normalizeCurrency(link.assetCode) ?? parentCurrency;
      final hideChildMoney =
          hideDetailMoney ||
          (childRec != null &&
              _isRecordMoneyMasked(childRec, settings, displayPrefs));
      if (hideChildMoney) {
        hideDetailMoney = true;
      }
      refundDetails.add(<String, Object?>{
        'bill_id': link.billId,
        'currency': childCurrency,
        'amount_minor': hideChildMoney ? null : link.amount.toString(),
        'amount_decimal': hideChildMoney
            ? '***'
            : Money.minor(link.amount, childCurrency).decimal,
        if (hideChildMoney) 'money_hidden': true,
        if (childRec != null) ...<String, Object?>{
          'record_time_ms': childRec.recordTime,
          'record_time': _formatEpochMs(childRec.recordTime),
          'asset_id':
              (childRec.assetId == noRef ||
                  childAsset?.status == AssetStatus.hidden)
              ? null
              : childRec.assetId,
          'asset_name': childAsset?.name,
          'remark': childRec.remark,
        },
      });
    }

    final reimburseDetails = <Map<String, Object?>>[];
    for (final link in rel.reimbursements?.children ?? const <LinkedBill>[]) {
      final childRec = await _queries.getRecord(link.billId);
      final childAsset = childRec == null ? null : assetById[childRec.assetId];
      final childCurrency = normalizeCurrency(link.assetCode) ?? parentCurrency;
      final hideChildMoney =
          hideDetailMoney ||
          (childRec != null &&
              _isRecordMoneyMasked(childRec, settings, displayPrefs));
      if (hideChildMoney) {
        hideDetailMoney = true;
      }
      reimburseDetails.add(<String, Object?>{
        'bill_id': link.billId,
        'currency': childCurrency,
        'amount_minor': hideChildMoney ? null : link.amount.toString(),
        'amount_decimal': hideChildMoney
            ? '***'
            : Money.minor(link.amount, childCurrency).decimal,
        if (hideChildMoney) 'money_hidden': true,
        if (childRec != null) ...<String, Object?>{
          'record_time_ms': childRec.recordTime,
          'record_time': _formatEpochMs(childRec.recordTime),
          'asset_id':
              (childRec.assetId == noRef ||
                  childAsset?.status == AssetStatus.hidden)
              ? null
              : childRec.assetId,
          'asset_name': childAsset?.name,
          'remark': childRec.remark,
        },
      });
    }
    if (hideDetailMoney) {
      for (final item in refundDetails) {
        item['amount_minor'] = null;
        item['amount_decimal'] = '***';
        item['money_hidden'] = true;
      }
      for (final item in reimburseDetails) {
        item['amount_minor'] = null;
        item['amount_decimal'] = '***';
        item['money_hidden'] = true;
      }
    }

    BillLocationInfo? loc;
    try {
      loc = BillLocationInfo.fromJson(extra.raw['loc']);
    } on Failure {
      loc = null;
    }
    final snap = extra.currency;
    final adv = extra.advance;
    List<String> images = const <String>[];
    try {
      images = parseRecordImages(record.images);
    } on Failure {
      images = const <String>[];
    }

    final visibleTagIds = <String>[
      for (final tr in tagRows)
        if (tagById[tr.tagId]?.hidden != true) tr.tagId,
    ];

    final summary = _serializeRecordSummary(
      record,
      bookById: bookById,
      catById: catById,
      assetById: assetById,
      tagIds: visibleTagIds,
      tagById: tagById,
      hideMoney: hideDetailMoney,
    );

    return <String, Object?>{
      ...summary,
      'currency_snapshot': hideDetailMoney ? null : snap?.toJson(),
      'advance_info': hideDetailMoney ? null : adv?.toJson(),
      'location': loc?.toJson(),
      'images': images,
      'refund_origin_id': rel.refunds?.originId,
      'refunds': refundDetails,
      'reimburse_origin_id': rel.reimbursements?.originId,
      'reimbursements': reimburseDetails,
      'transfer_fee_child': feeChild == null
          ? null
          : _serializeRecordSummary(
              feeChild,
              bookById: bookById,
              catById: catById,
              assetById: assetById,
              tagIds: const <String>[],
              tagById: tagById,
              hideMoney:
                  hideDetailMoney ||
                  _isRecordMoneyMasked(feeChild, settings, displayPrefs),
            ),
    };
  });

  Future<Map<String, Object?>> _toolGetStatistics(
    Map<String, Object?> args,
  ) => guardDatabase(() async {
    final allBooks = _optBool(args['all_books'], 'all_books') ?? false;
    final includeExcludeBudget =
        _optBool(args['include_exclude_budget'], 'include_exclude_budget') ??
        true;
    final book = await _resolveBook(_optRefStr(args['book'], 'book'));

    final nowDt = DateTime.fromMillisecondsSinceEpoch(db.nowMs()).toLocal();
    final defaultPeriod = BillingPeriod.containing(nowDt, book.startDay);
    final startMs =
        _parseFilterDateBound(
          args['start_date'],
          fieldName: 'start_date',
          isEndOfDay: false,
        ) ??
        defaultPeriod.startMs;
    final endMs =
        _parseFilterDateBound(
          args['end_date'],
          fieldName: 'end_date',
          isEndOfDay: true,
        ) ??
        defaultPeriod.endMs;
    if (endMs < startMs) {
      throw const Failure(FailureCode.validation, '结束日期不能早于起始日期');
    }
    final period = BillingPeriod.custom(
      DateTime.fromMillisecondsSinceEpoch(startMs),
      DateTime.fromMillisecondsSinceEpoch(endMs),
    );

    final q = db.select(db.records)
      ..where((t) {
        Expression<bool> cond =
            t.recordTime.isBetweenValues(startMs, endMs) &
            t.type.equals(RecordType.reimburseReceipt).not() &
            t.type.equals(RecordType.balanceAdjust).not();
        if (!allBooks) {
          cond = cond & t.accountBookId.equals(book.id);
        }
        return cond;
      });
    final rows = await q.get();

    final ie = aggregateIncomeExpense(
      rows.map(statEntryOf),
      target: baseCurrency,
      scope: StatScope(
        includeBalanceAdjust: false,
        honourExcludeExIn: true,
        honourExcludeBudget: !includeExcludeBudget,
      ),
    );

    final catRows = allBooks
        ? await db.select(db.recordCategories).get()
        : await _queries.getCategories(book.id);
    final catMetaMap = <int, CategoryMeta>{
      for (final c in catRows)
        c.id: CategoryMeta(
          id: c.id,
          name: c.name,
          icon: c.icon,
          type: c.type,
          parentCatId: c.parentCatId,
          sort: c.sort,
          accountBookId: c.accountBookId,
        ),
    };

    // Fetch `tag_record` ONLY for the queried window via SQL JOIN instead of full-table scan!
    final recordTagIds = <String, List<String>>{};
    if (rows.isNotEmpty) {
      final tagSql = allBooks
          ? 'SELECT tr.record_id, tr.tag_id FROM tag_record tr '
                'INNER JOIN record r ON r.record_id = tr.record_id '
                'WHERE r.record_time BETWEEN ? AND ? AND r.type NOT IN (4, 15)'
          : 'SELECT tr.record_id, tr.tag_id FROM tag_record tr '
                'INNER JOIN record r ON r.record_id = tr.record_id '
                'WHERE r.account_book_id = ? AND r.record_time BETWEEN ? AND ? AND r.type NOT IN (4, 15)';
      final tagVars = allBooks
          ? <Variable>[Variable.withInt(startMs), Variable.withInt(endMs)]
          : <Variable>[
              Variable.withInt(book.id),
              Variable.withInt(startMs),
              Variable.withInt(endMs),
            ];
      final scopedTagLinks = await db
          .customSelect(tagSql, variables: tagVars)
          .get();
      for (final tr in scopedTagLinks) {
        recordTagIds
            .putIfAbsent(tr.read<String>('record_id'), () => <String>[])
            .add(tr.read<String>('tag_id'));
      }
    }

    final statEntries = <CategoryStatEntry>[
      for (final r in rows)
        CategoryStatEntry(
          recordId: r.recordId,
          accountBookId: r.accountBookId,
          recordTime: r.recordTime,
          type: r.type,
          subType: r.subType,
          moneyMinor: r.moneyMinor,
          discountMinor: r.discountMinor,
          recordCatId: r.recordCatId,
          assetId: r.assetId,
          fromAssetId: r.fromAssetId,
          toAssetId: r.toAssetId,
          currency: RecordExtra.parse(r.extraInfo).currency,
          relations: RecordRelations.parse(r.relInfo),
          installment: r.installment,
          excludeExIn: r.excludeExIn,
          excludeBudget: r.excludeBudget,
          remark: r.remark,
          tagIds: recordTagIds[r.recordId] ?? const <String>[],
          createDate: r.createDate,
        ),
    ];

    final expCatStats = aggregateCategoryStats(
      entries: statEntries,
      categories: catMetaMap,
      period: period,
      dimension: StatDimension.expense,
      now: nowDt,
      includeExcludeBudget: includeExcludeBudget,
      rangeKind: StatRangeKind.custom,
      targetCurrency: baseCurrency,
    );
    final incCatStats = aggregateCategoryStats(
      entries: statEntries,
      categories: catMetaMap,
      period: period,
      dimension: StatDimension.income,
      now: nowDt,
      includeExcludeBudget: includeExcludeBudget,
      rangeKind: StatRangeKind.custom,
      targetCurrency: baseCurrency,
    );

    final tagRows = await db.select(db.tags).get();
    final tagMetas = <TagStatMeta>[
      for (final t in tagRows)
        if (!t.hidden)
          TagStatMeta(
            tagId: t.tagId,
            name: t.name,
            parentId: t.parentTagId,
            isGroup: t.parent == 1,
            color: t.color,
            sort: t.sort,
            hidden: t.hidden,
          ),
    ];
    final expTagRank = computeTagRankings(
      entries: statEntries,
      recordTagIds: recordTagIds,
      tags: tagMetas,
      bucket: StatBucket.expense,
      includeExcludeBudget: includeExcludeBudget,
      targetCurrency: baseCurrency,
    );
    final incTagRank = computeTagRankings(
      entries: statEntries,
      recordTagIds: recordTagIds,
      tags: tagMetas,
      bucket: StatBucket.income,
      includeExcludeBudget: includeExcludeBudget,
      targetCurrency: baseCurrency,
    );

    List<Map<String, Object?>> serializeCatRows(List<CategoryRowItem> list) {
      return <Map<String, Object?>>[
        for (final item in list)
          <String, Object?>{
            'category_id': item.categoryId,
            'name': item.name,
            'money_minor': item.moneyMinor.toString(),
            'decimal': Money.minor(item.moneyMinor).decimal,
            'count': item.count,
            'ratio_basis_points': item.ratioBasisPoints,
            'ratio_text': item.ratioText,
            if (item.children.isNotEmpty)
              'children': <Object>[
                for (final c in item.children)
                  <String, Object?>{
                    'category_id': c.categoryId,
                    'name': c.name,
                    'money_minor': c.moneyMinor.toString(),
                    'decimal': Money.minor(c.moneyMinor).decimal,
                    'count': c.count,
                    'ratio_text': c.ratioText,
                  },
              ],
          },
      ];
    }

    List<Map<String, Object?>> serializeTagRows(List<TagRankingItem> list) {
      return <Map<String, Object?>>[
        for (final item in list)
          <String, Object?>{
            'tag_id': item.tagId,
            'name': item.name,
            'parent_name': item.parentName,
            'money_minor': item.moneyMinor.toString(),
            'decimal': Money.minor(item.moneyMinor).decimal,
            'count': item.count,
            'ratio_basis_points': item.ratioBasisPoints,
            'ratio_text': item.ratioText,
          },
      ];
    }

    return <String, Object?>{
      'scope': allBooks ? 'all_books' : book.name,
      'book_id': allBooks ? null : book.id,
      'start_ms': startMs,
      'end_ms': endMs,
      'start_date': _formatDate(DateTime.fromMillisecondsSinceEpoch(startMs)),
      'end_date': _formatDate(DateTime.fromMillisecondsSinceEpoch(endMs)),
      'summary': <String, Object?>{
        'income_minor': ie.income.toString(),
        'income_decimal': Money.minor(ie.income).decimal,
        'expense_minor': ie.expense.toString(),
        'expense_decimal': Money.minor(ie.expense).decimal,
        'balance_minor': ie.balance.toString(),
        'balance_decimal': Money.minor(ie.balance).decimal,
        'income_count': ie.incomeCount,
        'expense_count': ie.expenseCount,
        'daily_average_expense_minor': expCatStats.dailyAverageMinor.toString(),
        'daily_average_expense_decimal': Money.minor(
          expCatStats.dailyAverageMinor,
        ).decimal,
      },
      'category_stats': <String, Object?>{
        'expense': serializeCatRows(expCatStats.firstLevelRows),
        'income': serializeCatRows(incCatStats.firstLevelRows),
        if (expCatStats.uncategorizedRow != null) ...<String, Object?>{
          'uncategorized_expense_minor': expCatStats
              .uncategorizedRow!
              .moneyMinor
              .toString(),
          'uncategorized_expense_decimal': Money.minor(
            expCatStats.uncategorizedRow!.moneyMinor,
          ).decimal,
        },
        if (incCatStats.uncategorizedRow != null) ...<String, Object?>{
          'uncategorized_income_minor': incCatStats.uncategorizedRow!.moneyMinor
              .toString(),
          'uncategorized_income_decimal': Money.minor(
            incCatStats.uncategorizedRow!.moneyMinor,
          ).decimal,
        },
      },
      'tag_stats': <String, Object?>{
        'expense': serializeTagRows(expTagRank.items),
        'income': serializeTagRows(incTagRank.items),
      },
    };
  });

  Future<Map<String, Object?>> _toolGetBudgets(
    Map<String, Object?> args,
  ) => guardDatabase(() async {
    final book = await _resolveBook(_optRefStr(args['book'], 'book'));
    final rawSection = _optTextStr(
      args['section'],
      'section',
      maxLength: 32,
      allowNewlines: false,
    );
    final (normalizedSection, period, mode) = await _resolveBudgetPeriod(
      book: book,
      rawSection: rawSection,
    );

    final budgetRows =
        await (db.select(db.budgets)
              ..where(
                (t) =>
                    t.bookId.equals(book.id) &
                    t.section.equals(normalizedSection) &
                    t.budgetType.equals(BudgetTypeCode.special).not(),
              )
              ..orderBy([
                (t) => OrderingTerm.asc(t.budgetType),
                (t) => OrderingTerm.asc(t.sort),
                (t) => OrderingTerm.asc(t.id),
              ]))
            .get();

    final periodRecords =
        await (db.select(db.records)..where(
              (t) =>
                  t.accountBookId.equals(book.id) &
                  t.recordTime.isBetweenValues(period.startMs, period.endMs) &
                  t.type.isNotIn(<int>[
                    RecordType.balanceAdjust,
                    RecordType.reimburseReceipt,
                  ]),
            ))
            .get();

    final recordInputs = <BudgetRecordInput>[
      for (final r in periodRecords)
        BudgetRecordInput(
          recordId: r.recordId,
          recordCatId: r.recordCatId,
          entry: statEntryOf(r),
        ),
    ];

    final dbCats = await _queries.getCategories(book.id);
    final catNodes = <BudgetCategoryNode>[
      for (final c in dbCats)
        BudgetCategoryNode(
          id: c.id,
          name: c.name,
          icon: c.icon,
          type: c.type,
          parentCatId: c.parentCatId,
        ),
    ];
    final catNodeById = <int, BudgetCategoryNode>{
      for (final n in catNodes) n.id: n,
    };

    Map<String, Object?> serializeUsage(
      Budget row,
      BudgetUsage usage, {
      String? categoryName,
    }) {
      final extra = BudgetExtra.fromJson(
        row.extraInfo,
        fallbackAmountMinor: row.amountMinor,
      );
      final bp = usage.amountMinor <= BigInt.zero
          ? (usage.displayUsedMinor > BigInt.zero ? 10000 : 0)
          : divideRounded(
              usage.displayUsedMinor * BigInt.from(10000),
              usage.amountMinor,
              RoundingMode.halfUp,
            ).toInt();
      return <String, Object?>{
        'budget_id': row.id,
        'budget_type': row.budgetType,
        'category_id': row.recordCatId == noRef ? null : row.recordCatId,
        'category_name': categoryName,
        'amount_minor': usage.amountMinor.toString(),
        'amount_decimal': Money.minor(usage.amountMinor).decimal,
        'used_minor': usage.displayUsedMinor.toString(),
        'used_decimal': Money.minor(usage.displayUsedMinor).decimal,
        'remaining_minor': usage.remainingMinor.toString(),
        'remaining_decimal': Money.minor(usage.remainingMinor).decimal,
        'is_overspent': usage.isOverspent,
        'usage_basis_points': bp,
        'usage_percent_text': formatBasisPoints(bp),
        'bill_count': usage.billCount,
        'auto_copy': extra.autoCopy,
        'forward': extra.forward,
      };
    }

    Map<String, Object?>? totalMap;
    final catBudgets = <Map<String, Object?>>[];
    for (final row in budgetRows) {
      if (row.budgetType == BudgetTypeCode.total && row.recordCatId == noRef) {
        final usage = computeTotalBudgetUsage(
          amountMinor: row.amountMinor,
          budgetId: row.id,
          records: recordInputs,
        );
        totalMap = serializeUsage(row, usage);
      } else if (row.recordCatId == noRef) {
        // Special / unlinked budget row (`record_cat_id == -1`, `budgetType != 0`):
        // never treat `parentCatId == -1` as a wildcard matching all top-level categories!
        final node = BudgetCategoryNode(
          id: noRef,
          name: '专项预算',
          type: row.budgetType == BudgetTypeCode.savingCategory ? 1 : 0,
          parentCatId: -2,
        );
        final usage = computeCategoryBudgetUsage(
          category: node,
          allCategories: catNodes,
          amountMinor: row.amountMinor,
          budgetId: row.id,
          budgetType: row.budgetType,
          records: recordInputs,
        );
        catBudgets.add(serializeUsage(row, usage, categoryName: node.name));
      } else {
        final node =
            catNodeById[row.recordCatId] ??
            BudgetCategoryNode(
              id: row.recordCatId,
              name: '未知分类',
              type: row.budgetType == BudgetTypeCode.savingCategory ? 1 : 0,
              parentCatId: -2,
            );
        final usage = computeCategoryBudgetUsage(
          category: node,
          allCategories: catNodes,
          amountMinor: row.amountMinor,
          budgetId: row.id,
          budgetType: row.budgetType,
          records: recordInputs,
        );
        catBudgets.add(serializeUsage(row, usage, categoryName: node.name));
      }
    }

    final specialRows =
        await (db.select(db.budgets)
              ..where(
                (t) =>
                    t.bookId.equals(book.id) &
                    t.budgetType.equals(BudgetTypeCode.special),
              )
              ..orderBy([
                (t) => OrderingTerm.asc(t.sort),
                (t) => OrderingTerm.desc(t.createDate),
                (t) => OrderingTerm.desc(t.id),
              ]))
            .get();

    final specialBudgets = <Map<String, Object?>>[];
    if (specialRows.isNotEmpty) {
      final metas = <SpecialBudgetMeta>[
        for (final spRow in specialRows)
          SpecialBudgetMeta.fromBudgetRow(
            extraInfo: spRow.extraInfo,
            remark: spRow.remark,
            section: spRow.section,
          ),
      ];
      int? minStartMs;
      var unboundedStart = false;
      int? maxEndMs;
      var unboundedEnd = false;
      for (final m in metas) {
        final sMs = specialBudgetStartMs(m.startDate);
        if (sMs == null) {
          unboundedStart = true;
        } else if (!unboundedStart &&
            (minStartMs == null || sMs < minStartMs)) {
          minStartMs = sMs;
        }
        final eMs = specialBudgetEndMs(m.endDate);
        if (eMs == null) {
          unboundedEnd = true;
        } else if (!unboundedEnd && (maxEndMs == null || eMs > maxEndMs)) {
          maxEndMs = eMs;
        }
      }
      final effectiveStartMs = unboundedStart ? null : minStartMs;
      final effectiveEndMs = unboundedEnd ? null : maxEndMs;

      final rangeRecords =
          await (db.select(db.records)..where((t) {
                Expression<bool> pred =
                    t.accountBookId.equals(book.id) &
                    t.type.isNotIn(<int>[
                      RecordType.balanceAdjust,
                      RecordType.reimburseReceipt,
                    ]);
                if (effectiveStartMs != null) {
                  pred =
                      pred &
                      t.recordTime.isBiggerOrEqualValue(effectiveStartMs);
                }
                if (effectiveEndMs != null) {
                  pred =
                      pred & t.recordTime.isSmallerOrEqualValue(effectiveEndMs);
                }
                return pred;
              }))
              .get();

      final tagRows = await BudgetQueries(db).getRecordTagIdsForBookRange(
        book.id,
        startMs: effectiveStartMs,
        endMs: effectiveEndMs,
      );
      final dbTags = await db.select(db.tags).get();
      final tagNodes = <BudgetTagNode>[
        for (final t in dbTags)
          BudgetTagNode(
            tagId: t.tagId,
            name: t.name,
            parentTagId: t.parentTagId,
            isGroup: t.parent == 1,
          ),
      ];
      final assets = await _queries.getAssets();
      final assetCurrencyById = <int, String?>{
        for (final a in assets) a.id: a.currency,
      };
      final currencies = await _queries.getCurrencies();
      final rates = RateTable.usable([
        for (final c in currencies)
          (code: c.code, rateToAnchor: c.rateToAnchor),
      ]);
      final specialInputs = <SpecialBudgetRecordInput>[
        for (final r in rangeRecords)
          SpecialBudgetRecordInput(
            recordId: r.recordId,
            recordTimeMs: r.recordTime,
            recordCatId: r.recordCatId,
            tagIds: tagRows[r.recordId] ?? const <String>{},
            entry: statEntryOf(r),
            bookedCurrency:
                assetCurrencyById[resolveRecordPrimaryAssetId(
                  type: r.type,
                  subType: r.subType,
                  assetId: r.assetId,
                  fromAssetId: r.fromAssetId,
                  toAssetId: r.toAssetId,
                )],
          ),
      ];
      final catNamesById = <int, String>{for (final c in dbCats) c.id: c.name};
      final todayKey = formatSpecialBudgetDateKey(
        DateTime.fromMillisecondsSinceEpoch(db.nowMs()).toLocal(),
      );

      for (var i = 0; i < specialRows.length; i++) {
        final spRow = specialRows[i];
        final meta = metas[i];
        final usage = computeSpecialBudgetUsage(
          amountMinor: spRow.amountMinor,
          budgetId: spRow.id,
          startDate: meta.startDate,
          endDate: meta.endDate,
          categoryIds: meta.categoryIds,
          tagIds: meta.tagIds,
          allCategories: catNodes,
          allTags: tagNodes,
          records: specialInputs,
          rates: rates,
        );
        final bp = usage.amountMinor <= BigInt.zero
            ? (usage.displayUsedMinor > BigInt.zero ? 10000 : 0)
            : divideRounded(
                usage.displayUsedMinor * BigInt.from(10000),
                usage.amountMinor,
                RoundingMode.halfUp,
              ).toInt();
        specialBudgets.add(<String, Object?>{
          'budget_id': spRow.id,
          'budget_type': BudgetTypeCode.special,
          'section': spRow.section,
          'name': meta.name,
          'start_date': meta.startDate,
          'end_date': meta.endDate,
          'category_ids': meta.categoryIds,
          'tag_ids': meta.tagIds,
          'archived': meta.archived,
          'is_ended': isSpecialBudgetEnded(meta, todayDateKey: todayKey),
          'scope_summary': formatSpecialBudgetScopeSummary(
            meta: meta,
            categoryNamesById: catNamesById,
            allTags: tagNodes,
          ),
          'remark': spRow.remark,
          'amount_minor': usage.amountMinor.toString(),
          'amount_decimal': Money.minor(usage.amountMinor).decimal,
          'used_minor': usage.displayUsedMinor.toString(),
          'used_decimal': Money.minor(usage.displayUsedMinor).decimal,
          'remaining_minor': usage.remainingMinor.toString(),
          'remaining_decimal': Money.minor(usage.remainingMinor).decimal,
          'is_overspent': usage.isOverspent,
          'usage_basis_points': bp,
          'usage_percent_text': formatBasisPoints(bp),
          'bill_count': usage.billCount,
        });
      }
    }

    return <String, Object?>{
      'book_id': book.id,
      'book_name': book.name,
      'mode': mode.name,
      'section': normalizedSection,
      'period_start_date': _formatDate(period.start),
      'period_end_date': _formatDate(period.end),
      'total_budget': totalMap,
      'category_budgets': catBudgets,
      'special_budgets': specialBudgets,
    };
  });

  Future<Map<String, Object?>> _toolListPlansAndNotes(
    Map<String, Object?> args,
  ) => guardDatabase(() async {
    final settings = await _loadAppSettings();
    final displayPrefs = await _loadAssetDisplayPrefs();
    final maskedAmountAssetIds = displayPrefs.hiddenAmountAssetIds;
    final allBooks = _optBool(args['all_books'], 'all_books') ?? false;
    final book = await _resolveBook(_optRefStr(args['book'], 'book'));
    final rawLimit = _optInt(args['limit'], 'limit');
    if (rawLimit != null && rawLimit <= 0) {
      throw const Failure(FailureCode.validation, '分页条数 limit 必须大于 0');
    }
    final limit = (rawLimit ?? 50).clamp(1, 100);
    final offset = _optInt(args['offset'], 'offset') ?? 0;
    if (offset < 0) {
      throw const Failure(FailureCode.validation, '分页偏移量 offset 不能为负数');
    }
    final includeFullNoteContent =
        _optBool(
          args['include_full_note_content'],
          'include_full_note_content',
        ) ??
        false;
    const notePreviewMaxChars = 500;

    final allAssets = await _queries.getAssets();
    final assetById = <int, Asset>{for (final a in allAssets) a.id: a};
    final hiddenAssetIds = <int>{
      for (final a in allAssets)
        if (a.status == AssetStatus.hidden) a.id,
    };
    final currencies = await _queries.getCurrencies();
    final rates = RateTable.usable([
      for (final c in currencies) (code: c.code, rateToAnchor: c.rateToAnchor),
    ]);

    // 1. Pending reimbursable bills (excluding bills or linked children on hidden accounts)
    final hiddenLinkedForPlans = hiddenAssetIds.isEmpty
        ? const <String>{}
        : await _collectLinkedRecordIdsForAssets(
            hiddenAssetIds.toList()..sort(),
          );
    final maskedLinkedForPlans =
        (!settings.hideAssetMoney && maskedAmountAssetIds.isNotEmpty)
        ? await _collectLinkedRecordIdsForAssets(
            maskedAmountAssetIds.toList()..sort(),
          )
        : const <String>{};
    final reimbQuery = db.select(db.records)
      ..where((t) {
        Expression<bool> cond = t.type.isIn(<int>[
          RecordType.reimbursable,
          RecordType.reimburseReceipt,
        ]);
        if (!allBooks) {
          cond = cond & t.accountBookId.equals(book.id);
        }
        return cond;
      });
    final reimbRows = await reimbQuery.get();
    final reimbBills = <ReimburseBillInput>[];
    final liveReceipts = <String, ReimburseReceiptInput>{};
    for (final r in reimbRows) {
      if (r.type == RecordType.reimbursable) {
        final fundId = effectiveReimburseAssetId(r.fromAssetId, r.assetId);
        if (hiddenAssetIds.contains(fundId) ||
            hiddenLinkedForPlans.contains(r.recordId)) {
          continue;
        }
        reimbBills.add(
          ReimburseBillInput(
            recordId: r.recordId,
            bookId: r.accountBookId,
            moneyMinor: r.moneyMinor,
            recordTime: r.recordTime,
            createDate: r.createDate,
            categoryId: r.recordCatId,
            assetId: r.assetId,
            fromAssetId: r.fromAssetId,
            remark: r.remark,
            relInfo: r.relInfo,
            extraInfo: r.extraInfo,
            fallbackCurrencyCode: assetById[fundId]?.currency,
          ),
        );
      } else if (r.type == RecordType.reimburseReceipt) {
        if (hiddenAssetIds.contains(r.assetId) ||
            hiddenLinkedForPlans.contains(r.recordId)) {
          continue;
        }
        liveReceipts[r.recordId] = ReimburseReceiptInput(
          recordId: r.recordId,
          moneyMinor: r.moneyMinor,
          recordTime: r.recordTime,
          assetId: r.assetId,
          remark: r.remark,
          relInfo: r.relInfo,
          extraInfo: r.extraInfo,
        );
      }
    }
    final reimbOverview = computeReimburseOverview(
      reimbBills,
      liveReceipts: liveReceipts,
      rates: rates,
    );
    final pagedReimbItems = offset >= reimbOverview.pendingItems.length
        ? const <ReimburseBillItem>[]
        : reimbOverview.pendingItems
              .skip(offset)
              .take(limit)
              .toList(growable: false);

    // 2. Debts (`asset.type == 4`, strictly excluding `AssetStatus.hidden`)
    final links = await _queries.getAssetBooks();
    final boundBooks = <int, Set<int>>{};
    for (final l in links) {
      boundBooks.putIfAbsent(l.assetId, () => <int>{}).add(l.bookId);
    }
    final allVisibleDebts = allAssets
        .where(
          (a) =>
              a.type == AssetType.debt &&
              a.status != AssetStatus.hidden &&
              isDebtVisibleInBook(
                boundBookIds: boundBooks[a.id] ?? const <int>{},
                queryBookId: allBooks ? null : book.id,
              ),
        )
        .toList(growable: false);
    final pagedDebts = offset >= allVisibleDebts.length
        ? const <Asset>[]
        : allVisibleDebts.skip(offset).take(limit).toList(growable: false);

    // 3. Installments (excluding hidden accounts)
    final instQuery = db.select(db.installments);
    if (!allBooks) {
      instQuery.where((t) => t.bookId.equals(book.id));
    }
    final allInstallments = (await instQuery.get())
        .where((i) => !hiddenAssetIds.contains(i.assetId))
        .toList(growable: false);
    final pagedInstallments = offset >= allInstallments.length
        ? const <Installment>[]
        : allInstallments.skip(offset).take(limit).toList(growable: false);

    // 4. Periodic rules (excluding hidden accounts)
    final periodQuery = db.select(db.recordPeriods);
    if (!allBooks) {
      periodQuery.where((t) => t.bookId.equals(book.id));
    }
    final allPeriodicRules = (await periodQuery.get())
        .where(
          (p) =>
              !hiddenAssetIds.contains(p.assetId) &&
              !hiddenAssetIds.contains(p.assetId2),
        )
        .toList(growable: false);
    final pagedPeriodicRules = offset >= allPeriodicRules.length
        ? const <RecordPeriod>[]
        : allPeriodicRules.skip(offset).take(limit).toList(growable: false);

    // 5. Savings plans (`docs/modules/savings-plan.md` §2: global across all books; exclude hidden accounts
    // and check historical check-in accounts for masking!)
    final allSavingsCheckInRows = await db
        .select(db.moneySavePlanRecords)
        .get();
    final savingsHistAssetIdsByPlan = <int, Set<int>>{};
    for (final pr in allSavingsCheckInRows) {
      final bucket = savingsHistAssetIdsByPlan.putIfAbsent(
        pr.planId,
        () => <int>{},
      );
      if (pr.fromAssetId > 0) bucket.add(pr.fromAssetId);
      if (pr.toAssetId > 0) bucket.add(pr.toAssetId);
    }
    bool isSavingsPlanMoneyMasked(MoneySavePlan s) {
      if (settings.hideAssetMoney) return true;
      if (s.fromAssetId > 0 &&
          (maskedAmountAssetIds.contains(s.fromAssetId) ||
              hiddenAssetIds.contains(s.fromAssetId))) {
        return true;
      }
      if (s.toAssetId > 0 &&
          (maskedAmountAssetIds.contains(s.toAssetId) ||
              hiddenAssetIds.contains(s.toAssetId))) {
        return true;
      }
      final hist = savingsHistAssetIdsByPlan[s.id];
      if (hist != null &&
          hist.any(
            (aid) =>
                maskedAmountAssetIds.contains(aid) ||
                hiddenAssetIds.contains(aid),
          )) {
        return true;
      }
      return false;
    }

    final allSavingsPlans =
        (await (db.select(db.moneySavePlans)..orderBy([
                  (t) => OrderingTerm.asc(t.sort),
                  (t) => OrderingTerm.desc(t.createDate),
                  (t) => OrderingTerm.desc(t.id),
                ]))
                .get())
            .where(
              (s) =>
                  !hiddenAssetIds.contains(s.fromAssetId) &&
                  !hiddenAssetIds.contains(s.toAssetId),
            )
            .toList(growable: false);
    final pagedSavingsPlans = offset >= allSavingsPlans.length
        ? const <MoneySavePlan>[]
        : allSavingsPlans.skip(offset).take(limit).toList(growable: false);

    // 6. Active notes & Wishes (SQL-paginated!)
    final totalNotesRow = await db
        .customSelect('SELECT COUNT(*) AS n FROM note WHERE trash_time <= 0')
        .getSingle();
    final totalActiveNotes = totalNotesRow.read<int>('n');
    final pagedNotes = totalActiveNotes == 0 || offset >= totalActiveNotes
        ? const <Note>[]
        : await (db.select(db.notes)
                ..where((t) => t.trashTime.isSmallerOrEqualValue(0))
                ..orderBy([
                  (t) => OrderingTerm.desc(t.updateTime),
                  (t) => OrderingTerm.desc(t.createTime),
                  (t) => OrderingTerm.desc(t.id),
                ])
                ..limit(limit, offset: offset))
              .get();

    final totalWishesRow = await db
        .customSelect('SELECT COUNT(*) AS n FROM wish')
        .getSingle();
    final totalWishes = totalWishesRow.read<int>('n');
    final pagedWishes = totalWishes == 0 || offset >= totalWishes
        ? const <Wish>[]
        : await (db.select(db.wishes)
                ..orderBy([
                  (t) => OrderingTerm.asc(t.isRealized),
                  (t) => OrderingTerm.asc(t.sort),
                  (t) => OrderingTerm.desc(t.createDate),
                ])
                ..limit(limit, offset: offset))
              .get();

    final hideReimbSummary =
        settings.hideAssetMoney ||
        displayPrefs.hideOverviewHeader ||
        reimbOverview.pendingItems.any(
          (i) =>
              (i.fundingAssetId > 0 &&
                  maskedAmountAssetIds.contains(i.fundingAssetId)) ||
              maskedLinkedForPlans.contains(i.recordId),
        );
    final anyItemMoneyHidden =
        settings.hideAssetMoney ||
        hideReimbSummary ||
        pagedDebts.any((d) => maskedAmountAssetIds.contains(d.id)) ||
        pagedInstallments.any(
          (inst) =>
              inst.assetId > 0 && maskedAmountAssetIds.contains(inst.assetId),
        ) ||
        pagedPeriodicRules.any(
          (p) =>
              (p.assetId > 0 && maskedAmountAssetIds.contains(p.assetId)) ||
              (p.assetId2 > 0 && maskedAmountAssetIds.contains(p.assetId2)),
        ) ||
        pagedSavingsPlans.any(isSavingsPlanMoneyMasked);

    return <String, Object?>{
      'limit': limit,
      'offset': offset,
      'money_hidden': anyItemMoneyHidden,
      'pending_reimbursements': <String, Object?>{
        'pending_count': reimbOverview.pendingCount,
        'has_more':
            offset + pagedReimbItems.length < reimbOverview.pendingCount,
        'pending_total_minor': hideReimbSummary
            ? null
            : reimbOverview.pendingTotalMinor.toString(),
        'pending_total_decimal': hideReimbSummary
            ? '***'
            : Money.minor(reimbOverview.pendingTotalMinor).decimal,
        if (hideReimbSummary) 'money_hidden': true,
        'items': <Object>[
          for (final item in pagedReimbItems)
            () {
              final hideReimbItem =
                  settings.hideAssetMoney ||
                  (item.fundingAssetId > 0 &&
                      maskedAmountAssetIds.contains(item.fundingAssetId)) ||
                  maskedLinkedForPlans.contains(item.recordId);
              return <String, Object?>{
                'record_id': item.recordId,
                'book_id': item.bookId,
                'currency': item.currencyCode,
                'origin_minor': hideReimbItem
                    ? null
                    : item.originMinor.toString(),
                'origin_decimal': hideReimbItem
                    ? '***'
                    : Money.minor(item.originMinor, item.currencyCode).decimal,
                'reimbursed_minor': hideReimbItem
                    ? null
                    : item.reimbursedMinor.toString(),
                'reimbursed_decimal': hideReimbItem
                    ? '***'
                    : Money.minor(
                        item.reimbursedMinor,
                        item.currencyCode,
                      ).decimal,
                'remaining_minor': hideReimbItem
                    ? null
                    : item.remainingMinor.toString(),
                'remaining_decimal': hideReimbItem
                    ? '***'
                    : Money.minor(
                        item.remainingMinor,
                        item.currencyCode,
                      ).decimal,
                if (hideReimbItem) 'money_hidden': true,
                'remark': item.remark,
                'record_time': _formatEpochMs(item.recordTime),
              };
            }(),
        ],
      },
      'debts_total_count': allVisibleDebts.length,
      'debts_has_more': offset + pagedDebts.length < allVisibleDebts.length,
      'debts': <Object>[
        for (final d in pagedDebts)
          () {
            final code = normalizeCurrency(d.currency) ?? baseCurrency;
            final hideDebt =
                settings.hideAssetMoney || maskedAmountAssetIds.contains(d.id);
            var isDeposit = false;
            var convertedMinor = BigInt.zero;
            if (d.subType == AssetType.debtLend &&
                d.loanInfo != null &&
                d.loanInfo!.trim().isNotEmpty) {
              try {
                final info = LoanInfo.parse(d.loanInfo);
                if (info.isDeposit) {
                  isDeposit = true;
                  convertedMinor = info.totalConvertedMinor;
                }
              } on Failure {
                isDeposit = false;
              }
            }
            return <String, Object?>{
              'id': d.id,
              'name': d.name,
              'direction': isDeposit
                  ? '押金'
                  : (d.subType == AssetType.debtBorrow ? '借入' : '借出'),
              'is_deposit': isDeposit,
              'status': d.status == AssetStatus.settled ? 'settled' : 'active',
              'currency': code,
              'balance_minor': hideDebt ? null : d.balanceMinor.toString(),
              'balance_decimal': hideDebt
                  ? '***'
                  : Money.minor(d.balanceMinor, code).decimal,
              if (isDeposit) ...<String, Object?>{
                'converted_expense_minor': hideDebt
                    ? null
                    : convertedMinor.toString(),
                'converted_expense_decimal': hideDebt
                    ? '***'
                    : Money.minor(convertedMinor, code).decimal,
              },
              if (hideDebt) 'money_hidden': true,
              'remark': d.remark,
            };
          }(),
      ],
      'installments_total_count': allInstallments.length,
      'installments_has_more':
          offset + pagedInstallments.length < allInstallments.length,
      'installments': <Object>[
        for (final inst in pagedInstallments)
          () {
            final instCurrency =
                normalizeCurrency(assetById[inst.assetId]?.currency) ??
                baseCurrency;
            final hideInst =
                settings.hideAssetMoney ||
                (inst.assetId > 0 &&
                    maskedAmountAssetIds.contains(inst.assetId));
            return <String, Object?>{
              'id': inst.id,
              'name': inst.name,
              'book_id': inst.bookId,
              'asset_id': inst.assetId,
              'currency': instCurrency,
              'principal_minor': hideInst
                  ? null
                  : inst.principalMinor.toString(),
              'principal_decimal': hideInst
                  ? '***'
                  : Money.minor(inst.principalMinor, instCurrency).decimal,
              'charge_minor': hideInst ? null : inst.chargeMinor.toString(),
              'charge_decimal': hideInst
                  ? '***'
                  : Money.minor(inst.chargeMinor, instCurrency).decimal,
              if (hideInst) 'money_hidden': true,
              'periods': inst.periods,
              'next_period': inst.nextPeriod,
              'next_period_date': _formatEpochMs(inst.nextPeriodDate),
            };
          }(),
      ],
      'periodic_rules_total_count': allPeriodicRules.length,
      'periodic_rules_has_more':
          offset + pagedPeriodicRules.length < allPeriodicRules.length,
      'periodic_rules': <Object>[
        for (final p in pagedPeriodicRules)
          () {
            final pCurrency =
                normalizeCurrency(assetById[p.assetId]?.currency) ??
                baseCurrency;
            final hidePeriodic =
                settings.hideAssetMoney ||
                (p.assetId > 0 && maskedAmountAssetIds.contains(p.assetId)) ||
                (p.assetId2 > 0 && maskedAmountAssetIds.contains(p.assetId2));
            return <String, Object?>{
              'id': p.id,
              'book_id': p.bookId,
              'record_type': p.recordType,
              'record_type_name': RecordType.names[p.recordType] ?? '账单',
              'currency': pCurrency,
              'money_minor': hidePeriodic ? null : p.moneyMinor.toString(),
              'money_decimal': hidePeriodic
                  ? '***'
                  : Money.minor(p.moneyMinor, pCurrency).decimal,
              if (hidePeriodic) 'money_hidden': true,
              'period_type':
                  PeriodType.labels[p.periodType] ?? '${p.periodType}',
              'state': PeriodState.labels[p.state] ?? '${p.state}',
              'remark': p.remark,
            };
          }(),
      ],
      'savings_plans_total_count': allSavingsPlans.length,
      'savings_plans_has_more':
          offset + pagedSavingsPlans.length < allSavingsPlans.length,
      'savings_plans': <Object>[
        for (final s in pagedSavingsPlans)
          () {
            final fallbackCurr =
                normalizeCurrency(assetById[s.toAssetId]?.currency) ??
                normalizeCurrency(assetById[s.fromAssetId]?.currency) ??
                baseCurrency;
            final sCurrency = SavingsPlanExtra.parse(
              s.extraInfo,
              base: fallbackCurr,
            ).currency;
            final hideSavings = isSavingsPlanMoneyMasked(s);
            return <String, Object?>{
              'id': s.id,
              'name': s.name,
              'plan_type': SavingsPlanType.labelOf(s.planType),
              'cycle_type': SavingsCycleType.labelOf(s.cycleType),
              'status': s.status == SavingsPlanStatus.archived
                  ? 'archived'
                  : 'active',
              'currency': sCurrency,
              'plan_money_minor': hideSavings
                  ? null
                  : s.planMoneyMinor.toString(),
              'plan_money_decimal': hideSavings
                  ? '***'
                  : Money.minor(s.planMoneyMinor, sCurrency).decimal,
              'saved_money_minor': hideSavings
                  ? null
                  : s.savedMoneyMinor.toString(),
              'saved_money_decimal': hideSavings
                  ? '***'
                  : Money.minor(s.savedMoneyMinor, sCurrency).decimal,
              if (hideSavings) 'money_hidden': true,
            };
          }(),
      ],
      'active_notes_total_count': totalActiveNotes,
      'active_notes_has_more': offset + pagedNotes.length < totalActiveNotes,
      'active_notes': <Object>[
        for (final n in pagedNotes)
          () {
            final shouldTruncate =
                !includeFullNoteContent &&
                n.content.length > notePreviewMaxChars;
            final preview = shouldTruncate
                ? '${n.content.substring(0, notePreviewMaxChars)}…'
                : n.content;
            return <String, Object?>{
              'id': n.id,
              'title': n.title,
              'content': preview,
              'content_length': n.content.length,
              if (shouldTruncate) 'content_truncated': true,
              'update_time_ms': n.updateTime,
              'update_time': _formatEpochMs(n.updateTime),
            };
          }(),
      ],
      'wishes_total_count': totalWishes,
      'wishes_has_more': offset + pagedWishes.length < totalWishes,
      'wishes': <Object>[
        for (final w in pagedWishes)
          <String, Object?>{
            'id': w.id,
            'content': w.content,
            'value_minor': settings.hideAssetMoney
                ? null
                : w.valueMinor.toString(),
            'value_decimal': settings.hideAssetMoney
                ? '***'
                : Money.minor(w.valueMinor).decimal,
            if (settings.hideAssetMoney) 'money_hidden': true,
            'is_realized': w.isRealized,
            'target_date_ms': w.targetDate > 0 ? w.targetDate : null,
          },
      ],
    };
  });

  // ===========================================================================
  // Append Tools (5) — Executed Inside Single Exclusive SQLite Transaction
  // ===========================================================================

  Future<Map<String, Object?>> _toolCreateRecordInTx(
    Map<String, Object?> args, {
    required String commandId,
  }) async {
    final settings = await _loadAppSettings();
    final displayPrefs = await _loadAssetDisplayPrefs();
    final recordType = _parseCreateRecordType(args['type']);
    final book = await _resolveBook(_optRefStr(args['book'], 'book'));

    final assets = await _queries.getAssets();
    final links = await _queries.getAssetBooks();

    final Asset? primaryAsset;
    final Asset? secondaryAsset;
    if (recordType == RecordType.transfer) {
      final fromRef = _optRefStr(
        args['from_asset'] ?? args['asset'],
        'from_asset',
      );
      final toRef = _optRefStr(args['to_asset'], 'to_asset');
      if (fromRef == null || toRef == null) {
        throw const Failure(FailureCode.validation, '转账必须提供有效的转出账户与转入账户');
      }
      primaryAsset = _matchRequiredAsset(
        assets: assets,
        links: links,
        bookId: book.id,
        rawRef: fromRef,
        label: '转出账户',
      );
      secondaryAsset = _matchRequiredAsset(
        assets: assets,
        links: links,
        bookId: book.id,
        rawRef: toRef,
        label: '转入账户',
      );
      if (primaryAsset.id == secondaryAsset.id) {
        throw const Failure(FailureCode.validation, '转出和转入账户不能相同');
      }
    } else {
      final assetRef = _optRefStr(args['asset'] ?? args['from_asset'], 'asset');
      primaryAsset = assetRef == null
          ? null
          : _matchRequiredAsset(
              assets: assets,
              links: links,
              bookId: book.id,
              rawRef: assetRef,
              label: '账户',
            );
      secondaryAsset = null;
    }

    final primaryCurrency =
        normalizeCurrency(primaryAsset?.currency) ?? baseCurrency;
    final money = _parseStrictMoney(
      args['amount'],
      fieldName: 'amount',
      currency: primaryCurrency,
    );

    final discountRaw = _optMoneyInputStr(args['discount'], 'discount');
    final parsedDiscount = discountRaw == null
        ? null
        : _parseStrictMoney(
            discountRaw,
            fieldName: 'discount',
            currency: primaryCurrency,
          );
    if (parsedDiscount != null &&
        !parsedDiscount.isZero &&
        recordType != RecordType.expense &&
        recordType != RecordType.income &&
        recordType != RecordType.transfer) {
      throw const Failure(FailureCode.validation, '仅支出、收入或转账账单支持设置优惠金额');
    }
    final discount = (parsedDiscount != null && !parsedDiscount.isZero)
        ? parsedDiscount
        : null;
    if (recordType == RecordType.expense ||
        recordType == RecordType.income ||
        recordType == RecordType.transfer) {
      final discUnits = discount?.units ?? BigInt.zero;
      if (money.units + discUnits <= BigInt.zero) {
        throw const Failure(FailureCode.validation, '金额须大于 0');
      }
      if (money.storageMinor + (discount?.storageMinor ?? BigInt.zero) >
          maxKeypadAmountMinor) {
        throw const Failure(FailureCode.validation, '金额不能超过 88888888888.00');
      }
    } else if (money.units <= BigInt.zero) {
      throw const Failure(FailureCode.validation, '金额须大于 0');
    }

    final feeFromTarget =
        _optBool(args['fee_from_target'], 'fee_from_target') ?? false;
    final feeRaw = _optMoneyInputStr(args['fee'], 'fee');
    final feeCurrency = feeFromTarget
        ? (normalizeCurrency(secondaryAsset?.currency) ?? baseCurrency)
        : primaryCurrency;
    final parsedFee = feeRaw == null
        ? null
        : _parseStrictMoney(feeRaw, fieldName: 'fee', currency: feeCurrency);
    if (parsedFee != null &&
        !parsedFee.isZero &&
        recordType != RecordType.transfer) {
      throw const Failure(FailureCode.validation, '仅转账账单支持设置手续费');
    }
    final fee =
        (recordType == RecordType.transfer &&
            parsedFee != null &&
            !parsedFee.isZero)
        ? parsedFee
        : null;

    final categoryId = await _resolveCategoryForWrite(
      book: book,
      recordType: recordType,
      categoryRef: _optRefStr(args['category'], 'category'),
    );
    final tagIds = await _resolveTagRefs(args['tags']);
    final remark =
        _optTextStr(
          args['remark'],
          'remark',
          maxLength: 2000,
          allowNewlines: true,
        ) ??
        '';
    final recordTimeMs = _parseTimestampOrNow(
      args['record_time'],
      fieldName: 'record_time',
    );
    final extra = await _buildWriteCurrencyExtra(
      recordType: recordType,
      netMoney: money,
      discount: discount,
      primaryAsset: primaryAsset,
      secondaryAsset: secondaryAsset,
      explicitPrimaryCurrency: primaryCurrency,
      fee: fee,
      feeCurrency: feeCurrency,
    );

    final draft = RecordDraft(
      type: recordType,
      money: money,
      bookId: book.id,
      recordTime: recordTimeMs,
      categoryId: categoryId,
      assetId:
          (recordType == RecordType.transfer ||
              recordType == RecordType.reimbursable)
          ? noRef
          : (primaryAsset?.id ?? noRef),
      fromAssetId: recordType == RecordType.transfer
          ? primaryAsset!.id
          : (recordType == RecordType.reimbursable
                ? (primaryAsset?.id ?? noRef)
                : noRef),
      toAssetId: recordType == RecordType.transfer ? secondaryAsset!.id : noRef,
      remark: remark,
      excludeBudget:
          _optBool(args['exclude_budget'], 'exclude_budget') ?? false,
      excludeExIn: _optBool(args['exclude_ex_in'], 'exclude_ex_in') ?? false,
      discount: discount,
      extra: extra,
      fee: fee,
      feeFromTarget: feeFromTarget,
      tagIds: tagIds,
    );

    final recordId = await _ledger.saveRecord(
      commandId: commandId,
      draft: draft,
    );
    final saved = await _queries.getRecord(recordId);
    if (saved == null) {
      throw const Failure(FailureCode.conflict, '账单写入失败，请重试');
    }
    final refreshedPrimary = primaryAsset == null
        ? null
        : await _queries.getAsset(primaryAsset.id);

    final savedSnap = RecordExtra.parse(saved.extraInfo).currency;
    final createTargetCurrency = recordType == RecordType.transfer
        ? (normalizeCurrency(savedSnap?.assetCode) ??
              normalizeCurrency(secondaryAsset?.currency) ??
              primaryCurrency)
        : null;
    final createTargetMinor = recordType == RecordType.transfer
        ? (savedSnap?.assetNet ??
              (saved.moneyMinor +
                  (saved.discountMinor != null &&
                          saved.discountMinor! > BigInt.zero
                      ? saved.discountMinor!
                      : BigInt.zero)))
        : null;

    return <String, Object?>{
      'record_id': recordId,
      'book_id': book.id,
      'book_name': book.name,
      'type': recordType,
      'type_name': RecordType.names[recordType],
      'money_minor': saved.moneyMinor.toString(),
      'money_decimal': Money.minor(saved.moneyMinor, primaryCurrency).decimal,
      if (saved.discountMinor != null) ...<String, Object?>{
        'discount_minor': saved.discountMinor.toString(),
        'discount_decimal': Money.minor(
          saved.discountMinor!,
          primaryCurrency,
        ).decimal,
      },
      'currency': primaryCurrency,
      if (createTargetCurrency != null &&
          createTargetMinor != null &&
          (createTargetCurrency != primaryCurrency ||
              createTargetMinor != saved.moneyMinor)) ...<String, Object?>{
        'target_currency': createTargetCurrency,
        'target_money_minor': createTargetMinor.toString(),
        'target_money_decimal': Money.minor(
          createTargetMinor,
          createTargetCurrency,
        ).decimal,
      },
      if (refreshedPrimary != null) ...<String, Object?>{
        'asset_id': refreshedPrimary.id,
        'asset_name': refreshedPrimary.name,
        'asset_balance_minor':
            _isAssetAmountHidden(refreshedPrimary.id, settings, displayPrefs)
            ? null
            : refreshedPrimary.balanceMinor.toString(),
        'asset_balance_decimal':
            _isAssetAmountHidden(refreshedPrimary.id, settings, displayPrefs)
            ? '***'
            : Money.minor(
                refreshedPrimary.balanceMinor,
                primaryCurrency,
              ).decimal,
        if (_isAssetAmountHidden(refreshedPrimary.id, settings, displayPrefs))
          'money_hidden': true,
      },
    };
  }

  Future<Map<String, Object?>> _toolCreateRecordDraftInTx(
    Map<String, Object?> args, {
    required String commandId,
  }) async {
    final recordType = _parseCreateRecordType(args['type']);
    if (recordType != RecordType.expense &&
        recordType != RecordType.income &&
        recordType != RecordType.transfer) {
      throw const Failure(
        FailureCode.validation,
        '待确认账单仅支持支出(expense)、收入(income)或转账(transfer)',
      );
    }

    final book = await _resolveBook(_optRefStr(args['book'], 'book'));
    final catRef = _optRefStr(args['category'], 'category', maxLength: 100);
    int? resolvedCatId;
    if (catRef != null && recordType != RecordType.transfer) {
      final cats = await _queries.getCategories(book.id);
      final dirCats = cats
          .where((c) => c.type == recordType)
          .toList(growable: false);
      resolvedCatId = matchCategoryByRef(dirCats, catRef)?.id;
    }

    final assets = await _queries.getAssets();
    final links = await _queries.getAssetBooks();
    final assetRef = _optRefStr(
      args['asset'] ?? args['from_asset'],
      'asset',
      maxLength: 100,
    );
    final toAssetRef = _optRefStr(args['to_asset'], 'to_asset', maxLength: 100);

    if (assetRef != null) {
      _rejectIfExactForbiddenAsset(
        assets: assets,
        links: links,
        bookId: book.id,
        rawRef: assetRef,
        label: recordType == RecordType.transfer ? '转出账户' : '账户',
      );
    }
    if (toAssetRef != null) {
      _rejectIfExactForbiddenAsset(
        assets: assets,
        links: links,
        bookId: book.id,
        rawRef: toAssetRef,
        label: '转入账户',
      );
    }

    final resolvedAsset = assetRef == null
        ? null
        : (matchFundingAssetByRef(
                assets: assets,
                links: links,
                bookId: book.id,
                rawRef: assetRef,
              ) ??
              matchFundingAssetByHint(
                assets: assets,
                links: links,
                bookId: book.id,
                rawHint: assetRef,
              ));
    final resolvedToAsset =
        (recordType == RecordType.transfer && toAssetRef != null)
        ? (matchFundingAssetByRef(
                assets: assets,
                links: links,
                bookId: book.id,
                rawRef: toAssetRef,
              ) ??
              matchFundingAssetByHint(
                assets: assets,
                links: links,
                bookId: book.id,
                rawHint: toAssetRef,
              ))
        : null;

    if (recordType == RecordType.transfer &&
        resolvedAsset != null &&
        resolvedToAsset != null &&
        resolvedAsset.id == resolvedToAsset.id) {
      throw const Failure(FailureCode.validation, '转出和转入账户不能相同');
    }

    final primaryCurrency =
        normalizeCurrency(resolvedAsset?.currency) ?? baseCurrency;
    final secondaryCurrency =
        normalizeCurrency(resolvedToAsset?.currency) ?? baseCurrency;

    final money = _parseStrictMoney(
      args['amount'],
      fieldName: 'amount',
      currency: primaryCurrency,
    );
    final discountRaw = _optMoneyInputStr(args['discount'], 'discount');
    final discount = discountRaw == null
        ? null
        : _parseStrictMoney(
            discountRaw,
            fieldName: 'discount',
            currency: primaryCurrency,
          );
    if (money.units <= BigInt.zero &&
        (discount == null || discount.units <= BigInt.zero)) {
      throw const Failure(FailureCode.validation, '待确认账单金额须大于 0');
    }
    final grossMoney =
        (discount != null &&
            !discount.isZero &&
            (recordType == RecordType.expense ||
                recordType == RecordType.income ||
                recordType == RecordType.transfer))
        ? money + discount
        : money;
    if (grossMoney.units <= BigInt.zero) {
      throw const Failure(FailureCode.validation, '待确认账单金额须大于 0');
    }
    if (grossMoney.storageMinor > maxKeypadAmountMinor) {
      throw const Failure(FailureCode.validation, '待确认账单金额不能超过 88888888888.00');
    }

    if (primaryCurrency != baseCurrency ||
        (recordType == RecordType.transfer &&
            secondaryCurrency != baseCurrency)) {
      final currencies = await _queries.getCurrencies();
      final rates = RateTable.usable([
        for (final c in currencies)
          (code: c.code, rateToAnchor: c.rateToAnchor),
      ]);
      if (primaryCurrency != baseCurrency) {
        rates.requireValidRate(primaryCurrency);
      }
      if (recordType == RecordType.transfer) {
        if (secondaryCurrency != baseCurrency) {
          rates.requireValidRate(secondaryCurrency);
        }
        if (primaryCurrency != secondaryCurrency &&
            grossMoney.storageMinor > BigInt.zero) {
          final converted = rates.convertStrict(
            grossMoney.storageMinor,
            primaryCurrency,
            secondaryCurrency,
          );
          if (converted <= BigInt.zero) {
            throw const Failure(
              FailureCode.validation,
              '跨币种折算后入账金额过小（0.00），请调整金额或汇率',
            );
          }
          if (converted > maxKeypadAmountMinor) {
            throw const Failure(FailureCode.validation, '折算后目标金额超出上限');
          }
        }
      } else {
        if (money.storageMinor > BigInt.zero) {
          rates.convertStrict(
            money.storageMinor,
            primaryCurrency,
            baseCurrency,
          );
        }
        if (grossMoney.storageMinor > BigInt.zero) {
          rates.convertStrict(
            grossMoney.storageMinor,
            primaryCurrency,
            baseCurrency,
          );
        }
      }
    }

    final remark = _optTextStr(
      args['remark'],
      'remark',
      maxLength: 500,
      allowNewlines: true,
    );
    final sourceApp =
        _optTextStr(
          args['source_app'],
          'source_app',
          maxLength: 64,
          allowNewlines: false,
        ) ??
        'MCP AI';
    final recordTimeMs = _parseTimestampOrNow(
      args['record_time'],
      fieldName: 'record_time',
    );

    final draft = AutoBillDraft(
      recordType: recordType,
      money: grossMoney,
      discount: discount != null && !discount.isZero ? discount : null,
      recordTimeMs: recordTimeMs,
      sourceApp: sourceApp,
      remarks: remark == null ? const <String>[] : <String>[remark],
      accountHint1: assetRef,
      accountHint2: toAssetRef,
      categoryHint: catRef,
      bookId: book.id,
      categoryId: resolvedCatId,
      assetId: resolvedAsset?.id,
      toAssetId: resolvedToAsset?.id,
    );

    final draftId = await _autoBill.saveDraft(
      commandId: commandId,
      draft: draft,
    );
    return <String, Object?>{
      'draft_id': draftId,
      'status': 'pending_confirmation',
      'book_id': book.id,
      'type': recordType,
      'currency': primaryCurrency,
      'money_minor': grossMoney.storageMinor.toString(),
      'money_decimal': grossMoney.decimal,
      'net_money_minor': money.storageMinor.toString(),
      'net_money_decimal': money.decimal,
      'remark': remark ?? '',
    };
  }

  void _rejectIfExactForbiddenAsset({
    required List<Asset> assets,
    required List<AssetBook> links,
    required int bookId,
    required String rawRef,
    required String label,
  }) {
    final trimmed = rawRef.trim();
    final numId = int.tryParse(trimmed);
    final lower = trimmed.toLowerCase();
    final exact = numId != null
        ? assets.where((a) => a.id == numId).firstOrNull
        : assets.where((a) => a.name.trim().toLowerCase() == lower).firstOrNull;
    if (exact == null) return;
    if (exact.type == AssetType.debt) {
      throw Failure(FailureCode.validation, '不能选择借贷账户作为$label');
    }
    if (exact.status == AssetStatus.hidden) {
      throw Failure(FailureCode.validation, '所选$label已隐藏或不可用：$trimmed');
    }
    if (exact.status == AssetStatus.settled) {
      throw Failure(FailureCode.validation, '所选$label已结清，请更换账户');
    }
    final bound = <int>{
      for (final l in links)
        if (l.assetId == exact.id) l.bookId,
    };
    if (bound.isNotEmpty && !bound.contains(bookId)) {
      throw Failure(FailureCode.validation, '所选$label未绑定到当前账本');
    }
  }

  Future<Map<String, Object?>> _toolCreateNoteInTx(
    Map<String, Object?> args, {
    required String commandId,
  }) async {
    final content = _reqTextStr(
      args['content'],
      'content',
      maxLength: 20000,
      allowNewlines: true,
    );
    final title = _optTextStr(
      args['title'],
      'title',
      maxLength: 100,
      allowNewlines: false,
    );
    final id = await _notes.createNote(
      commandId: commandId,
      title: title,
      content: content,
    );
    return <String, Object?>{'id': id, 'title': title, 'content': content};
  }

  Future<Map<String, Object?>> _toolCreateWishInTx(
    Map<String, Object?> args, {
    required String commandId,
  }) async {
    final content = _reqTextStr(
      args['content'],
      'content',
      maxLength: 100,
      allowNewlines: false,
    );
    final value = _parseStrictMoney(args['value'], fieldName: 'value');
    final targetDateRaw = args['target_date'];
    final targetDate =
        (targetDateRaw == null ||
            (targetDateRaw is String && targetDateRaw.trim().isEmpty))
        ? unsetWishTargetDate
        : _parseTimestampOrNow(targetDateRaw, fieldName: 'target_date');
    final id = await _wishes.createWish(
      commandId: commandId,
      content: content,
      value: value,
      targetDate: targetDate,
    );
    final settings = await _loadAppSettings();
    final hideMoney = settings.hideAssetMoney;
    return <String, Object?>{
      'id': id,
      'content': content,
      'value_minor': hideMoney ? null : value.storageMinor.toString(),
      'value_decimal': hideMoney ? '***' : value.decimal,
      if (hideMoney) 'money_hidden': true,
    };
  }

  Future<Map<String, Object?>> _toolCreateCategoryOrTagInTx(
    Map<String, Object?> args, {
    required String commandId,
  }) async {
    final kind = _reqTextStr(
      args['kind'],
      'kind',
      maxLength: 32,
      allowNewlines: false,
    ).toLowerCase();
    final rawName = _reqRawString(args['name'], 'name');
    final color = validateMcpHexColor(
      _optTextStr(args['color'], 'color', maxLength: 16, allowNewlines: false),
    );

    if (kind == 'category') {
      final name = validateMcpCategoryName(rawName);
      final book = await _resolveBook(_optRefStr(args['book'], 'book'));
      final catTypeRaw = _optTextStr(
        args['category_type'],
        'category_type',
        maxLength: 32,
        allowNewlines: false,
      )?.toLowerCase();
      final int catType;
      if (catTypeRaw == null ||
          catTypeRaw == 'expense' ||
          catTypeRaw == '支出' ||
          catTypeRaw == '0') {
        catType = RecordType.expense;
      } else if (catTypeRaw == 'income' ||
          catTypeRaw == '收入' ||
          catTypeRaw == '1') {
        catType = RecordType.income;
      } else {
        throw Failure(FailureCode.validation, '无效的分类方向参数：$catTypeRaw');
      }

      var parentCatId = noRef;
      final parentRef = _optRefStr(args['parent_category'], 'parent_category');
      final cats = await _queries.getCategories(book.id);
      if (parentRef != null) {
        final parents = cats
            .where((c) => c.type == catType && c.parentCatId == noRef)
            .toList(growable: false);
        final matchedParent = matchCategoryByRef(parents, parentRef);
        if (matchedParent == null) {
          throw Failure(FailureCode.validation, '找不到一级父分类：$parentRef');
        }
        parentCatId = matchedParent.id;
      }

      // Natural same-name idempotency within `(book, catType, parentCatId)`:
      final nameLower = name.toLowerCase();
      final existingSame = cats
          .where(
            (c) =>
                c.type == catType &&
                c.parentCatId == parentCatId &&
                c.name.trim().toLowerCase() == nameLower,
          )
          .firstOrNull;
      if (existingSame != null) {
        return <String, Object?>{
          'kind': 'category',
          'id': existingSame.id,
          'book_id': book.id,
          'name': existingSame.name,
          'category_type': catType,
          'parent_id': parentCatId == noRef ? null : parentCatId,
          'already_existed': true,
        };
      }

      final id = await _catalog.createCategory(
        commandId: commandId,
        accountBookId: book.id,
        name: name,
        type: catType,
        parentCatId: parentCatId,
        colorFill: color,
      );
      return <String, Object?>{
        'kind': 'category',
        'id': id,
        'book_id': book.id,
        'name': name,
        'category_type': catType,
        'parent_id': parentCatId == noRef ? null : parentCatId,
      };
    }

    if (kind == 'tag') {
      final name = validateMcpTagName(rawName);
      final isGroup = _optBool(args['is_group'], 'is_group') ?? false;
      final allTags = await db.select(db.tags).get();
      String? parentTagId;
      final parentTagRef = _optRefStr(args['parent_tag'], 'parent_tag');
      if (parentTagRef != null && !isGroup) {
        final lower = parentTagRef.toLowerCase();
        final parentHit =
            allTags.where((t) => t.tagId == parentTagRef).firstOrNull ??
            allTags
                .where(
                  (t) => t.parent == 1 && t.name.trim().toLowerCase() == lower,
                )
                .firstOrNull;
        if (parentHit == null) {
          throw Failure(FailureCode.validation, '找不到父标签组：$parentTagRef');
        }
        parentTagId = parentHit.tagId;
      }

      final nameLower = name.toLowerCase();
      final wantParentFlag = isGroup ? 1 : 0;
      final existingTag = allTags
          .where(
            (t) =>
                t.parent == wantParentFlag &&
                (t.parentTagId ?? '') == (parentTagId ?? '') &&
                t.name.trim().toLowerCase() == nameLower,
          )
          .firstOrNull;
      if (existingTag != null) {
        return <String, Object?>{
          'kind': 'tag',
          'tag_id': existingTag.tagId,
          'name': existingTag.name,
          'is_group': isGroup,
          'parent_tag_id': parentTagId,
          'already_existed': true,
        };
      }

      final tagId = await _catalog.createTag(
        commandId: commandId,
        name: name,
        isGroup: isGroup,
        parentTagId: parentTagId,
        color: color,
      );
      return <String, Object?>{
        'kind': 'tag',
        'tag_id': tagId,
        'name': name,
        'is_group': isGroup,
        'parent_tag_id': parentTagId,
      };
    }

    throw Failure(
      FailureCode.validation,
      'kind 参数须为 "category" 或 "tag"，收到：$kind',
    );
  }

  // ===========================================================================
  // Full-Access Tools (8) — Executed Inside Single Exclusive SQLite Transaction
  // ===========================================================================

  static const Set<int> _editableRecordTypes = <int>{
    RecordType.expense,
    RecordType.income,
    RecordType.transfer,
    RecordType.reimbursable,
    RecordType.advanceIncome,
    RecordType.advanceExpense,
  };

  Future<void> _ensureRecordNotPlanLocked(
    LedgerRecord record, {
    required String actionLabel,
    bool allowSettledAdvanceOrigin = false,
  }) async {
    if (isInstallmentGeneratedRecord(record.installment) ||
        record.type == RecordType.billInstallment ||
        record.type == RecordType.installmentPrincipal) {
      throw Failure(
        FailureCode.validation,
        '分期生成的账单不支持通过 MCP 直接$actionLabel，请前往分期详情管理',
      );
    }
    final extra = RecordExtra.parse(record.extraInfo);
    if (isAdvanceSettlementChildRecord(extra)) {
      throw Failure(
        FailureCode.validation,
        '预收/预支结算生成的子单不支持通过 MCP 直接$actionLabel',
      );
    }
    if (!allowSettledAdvanceOrigin &&
        (record.type == RecordType.advanceIncome ||
            record.type == RecordType.advanceExpense)) {
      final childIds = await findAdvanceSettlementChildIds(db, record.recordId);
      if (extra.advance != null || childIds.isNotEmpty) {
        throw Failure(
          FailureCode.validation,
          '已结算或部分结算的预收/预支账单不支持通过 MCP 直接$actionLabel',
        );
      }
    }
    if (await findSavingsPlanIdForRecord(db, record.recordId) != null) {
      throw Failure(
        FailureCode.validation,
        '存钱计划生成的打卡转账单不支持通过 MCP 直接$actionLabel，请前往存钱计划管理',
      );
    }
    if (await findFixedDepositHostForRecord(db, record.recordId) != null ||
        record.type == RecordType.depositInterest) {
      throw Failure(
        FailureCode.validation,
        '定期存款关联账单不支持通过 MCP 直接$actionLabel，请前往定期存款管理',
      );
    }
  }

  void _ensureNoHiddenAssetReferenced(
    Iterable<int> assetIds,
    Map<int, Asset> assetById, {
    required String actionLabel,
  }) {
    for (final id in assetIds) {
      if (id == noRef) continue;
      if (assetById[id]?.status == AssetStatus.hidden) {
        throw Failure(
          FailureCode.validation,
          '该账单关联已隐藏账户，禁止通过 MCP $actionLabel',
        );
      }
    }
  }

  Future<void> _ensureRecordTreeNoHiddenAssets(
    LedgerRecord record,
    Map<int, Asset> assetById, {
    required String actionLabel,
  }) async {
    final referencedAssetIds = <int>{
      record.assetId,
      record.fromAssetId,
      record.toAssetId,
      ..._depositDeductionHostAssetIds(record.recordId, assetById),
    };

    final rel = RecordRelations.parse(record.relInfo);
    final childLinks = <LinkedBill>[
      ...?rel.refunds?.children,
      ...?rel.reimbursements?.children,
    ];
    for (final link in childLinks) {
      if (link.billId.trim().isNotEmpty) {
        final child = await _queries.getRecord(link.billId.trim());
        if (child != null) {
          referencedAssetIds
            ..add(child.assetId)
            ..add(child.fromAssetId)
            ..add(child.toAssetId);
        }
      }
    }

    final originIds = <String>{
      if (rel.refunds?.originId != null &&
          rel.refunds!.originId!.trim().isNotEmpty)
        rel.refunds!.originId!.trim(),
      if (rel.reimbursements?.originId != null &&
          rel.reimbursements!.originId!.trim().isNotEmpty)
        rel.reimbursements!.originId!.trim(),
    };
    for (final originId in originIds) {
      referencedAssetIds.addAll(
        _depositDeductionHostAssetIds(originId, assetById),
      );
      final origin = await _queries.getRecord(originId);
      if (origin != null) {
        referencedAssetIds
          ..add(origin.assetId)
          ..add(origin.fromAssetId)
          ..add(origin.toAssetId);
      }
    }

    if (record.type == RecordType.transfer) {
      final feeChild = await _queries.feeChildOf(record.recordId);
      if (feeChild != null) {
        referencedAssetIds
          ..add(feeChild.assetId)
          ..add(feeChild.fromAssetId)
          ..add(feeChild.toAssetId);
      }
    } else if (record.type == RecordType.fee) {
      final feeParentId = rel.transferFee?.parentId.trim();
      if (feeParentId != null && feeParentId.isNotEmpty) {
        final parent = await _queries.getRecord(feeParentId);
        if (parent != null) {
          referencedAssetIds
            ..add(parent.assetId)
            ..add(parent.fromAssetId)
            ..add(parent.toAssetId);
        }
      }
    }

    final extra = RecordExtra.parse(record.extraInfo);
    final adbiOriginRaw = extra.raw['adbi_origin_id'];
    if (adbiOriginRaw is String && adbiOriginRaw.trim().isNotEmpty) {
      final advOrigin = await _queries.getRecord(adbiOriginRaw.trim());
      if (advOrigin != null) {
        referencedAssetIds
          ..add(advOrigin.assetId)
          ..add(advOrigin.fromAssetId)
          ..add(advOrigin.toAssetId);
      }
    }
    if (record.type == RecordType.advanceIncome ||
        record.type == RecordType.advanceExpense) {
      final advChildIds = <String>{
        ...await findAdvanceSettlementChildIds(db, record.recordId),
        if (extra.raw['adbi_settled_id'] is String &&
            (extra.raw['adbi_settled_id'] as String).trim().isNotEmpty)
          (extra.raw['adbi_settled_id'] as String).trim(),
      };
      for (final cid in advChildIds) {
        final advChild = await _queries.getRecord(cid);
        if (advChild != null) {
          referencedAssetIds
            ..add(advChild.assetId)
            ..add(advChild.fromAssetId)
            ..add(advChild.toAssetId);
        }
      }
    }

    _ensureNoHiddenAssetReferenced(
      referencedAssetIds,
      assetById,
      actionLabel: actionLabel,
    );
  }

  Future<Map<String, Object?>> _toolUpdateRecordInTx(
    Map<String, Object?> args, {
    required String commandId,
  }) async {
    final recordId = _reqTextStr(
      args['record_id'],
      'record_id',
      maxLength: 128,
      allowNewlines: false,
    );
    final existing = await _queries.getRecord(recordId);
    if (existing == null) {
      throw Failure(FailureCode.validation, '找不到待编辑的账单：$recordId');
    }
    if (existing.type == RecordType.balanceAdjust) {
      return _toolUpdateBalanceAdjustInTx(
        existing: existing,
        args: args,
        commandId: commandId,
      );
    }
    if (!_editableRecordTypes.contains(existing.type)) {
      throw Failure(
        FailureCode.validation,
        '${RecordType.names[existing.type] ?? existing.type}记录不支持通过普通改单修改',
      );
    }
    final existingRel = RecordRelations.parse(existing.relInfo);
    if ((existingRel.refunds?.originId?.trim().isNotEmpty ?? false) ||
        (existingRel.reimbursements?.originId?.trim().isNotEmpty ?? false)) {
      throw const Failure(
        FailureCode.validation,
        '退款或报销关联子单不支持通过普通改单修改，请删除后在原账单重新登记',
      );
    }
    if (existing.moneyMinor < BigInt.zero) {
      throw const Failure(FailureCode.validation, '导入的负额冲减账单不支持编辑，请删除后重记');
    }
    await _ensureRecordNotPlanLocked(existing, actionLabel: '修改');

    final assets = await _queries.getAssets();
    final assetById = <int, Asset>{for (final a in assets) a.id: a};
    final links = await _queries.getAssetBooks();

    await _ensureRecordTreeNoHiddenAssets(
      existing,
      assetById,
      actionLabel: '修改',
    );

    final nextType = args.containsKey('type') && args['type'] != null
        ? _parseCreateRecordType(args['type'])
        : existing.type;
    final bookArg = _optRefStr(args['book'], 'book');
    final book = args.containsKey('book') && bookArg != null
        ? await _resolveBook(bookArg)
        : (await _queries.getBook(existing.accountBookId) ??
              await _resolveBook(null));

    int nextAssetId = existing.assetId;
    int nextFromAssetId = existing.fromAssetId;
    int nextToAssetId = existing.toAssetId;

    if (nextType == RecordType.transfer) {
      nextAssetId = noRef;
      final explicitFrom = _optRefStr(
        args['from_asset'] ?? args['asset'],
        'from_asset',
      );
      if (explicitFrom != null) {
        nextFromAssetId = _matchRequiredAsset(
          assets: assets,
          links: links,
          bookId: book.id,
          rawRef: explicitFrom,
          label: '转出账户',
        ).id;
      } else if (existing.type != RecordType.transfer) {
        nextFromAssetId = existing.type == RecordType.reimbursable
            ? effectiveReimburseAssetId(existing.fromAssetId, existing.assetId)
            : existing.assetId;
      }
      final explicitTo = _optRefStr(args['to_asset'], 'to_asset');
      if (explicitTo != null) {
        nextToAssetId = _matchRequiredAsset(
          assets: assets,
          links: links,
          bookId: book.id,
          rawRef: explicitTo,
          label: '转入账户',
        ).id;
      }
    } else if (nextType == RecordType.reimbursable) {
      nextAssetId = noRef;
      nextToAssetId = noRef;
      final explicitFrom = _optRefStr(
        args['from_asset'] ?? args['asset'],
        'from_asset',
      );
      if (explicitFrom != null) {
        nextFromAssetId = _matchRequiredAsset(
          assets: assets,
          links: links,
          bookId: book.id,
          rawRef: explicitFrom,
          label: '垫付账户',
        ).id;
      } else if (existing.type == RecordType.reimbursable) {
        nextFromAssetId = effectiveReimburseAssetId(
          existing.fromAssetId,
          existing.assetId,
        );
      } else if (existing.type == RecordType.transfer) {
        nextFromAssetId = existing.fromAssetId != noRef
            ? existing.fromAssetId
            : existing.toAssetId;
      } else if (existing.assetId != noRef) {
        nextFromAssetId = existing.assetId;
      }
    } else {
      // Expense / Income / Advance: fix Bug 4 (inherit `fromAssetId` when
      // converting from transfer or reimbursable, and accept `asset ?? from_asset`).
      nextFromAssetId = noRef;
      nextToAssetId = noRef;
      final explicitAsset = _optRefStr(
        args['asset'] ?? args['from_asset'],
        'asset',
      );
      if (explicitAsset != null) {
        nextAssetId = _matchRequiredAsset(
          assets: assets,
          links: links,
          bookId: book.id,
          rawRef: explicitAsset,
          label: '账户',
        ).id;
      } else if (existing.type == RecordType.reimbursable) {
        final effectiveFrom = effectiveReimburseAssetId(
          existing.fromAssetId,
          existing.assetId,
        );
        if (effectiveFrom != noRef) {
          nextAssetId = effectiveFrom;
        }
      } else if (existing.type == RecordType.transfer) {
        nextAssetId = existing.fromAssetId != noRef
            ? existing.fromAssetId
            : existing.toAssetId;
      }
    }

    // Enforce `asset_book` visibility whenever moving across books OR mutating
    // balance on an account that was later unbound from `book.id`.
    final visibleInTargetBook = _filterAssetsForBook(
      assets,
      links,
      book.id,
    ).map((a) => a.id).toSet();
    final existingFeeAny = existing.type == RecordType.transfer
        ? await _queries.feeChildOf(recordId)
        : null;
    final mutatesBalanceOrAccount =
        args.containsKey('amount') ||
        args.containsKey('target_amount') ||
        args.containsKey('discount') ||
        args.containsKey('fee') ||
        args.containsKey('fee_from_target') ||
        nextType != existing.type ||
        nextAssetId != existing.assetId ||
        nextFromAssetId != existing.fromAssetId ||
        nextToAssetId != existing.toAssetId;
    if (mutatesBalanceOrAccount) {
      for (final aid in <int>[
        existing.assetId,
        existing.fromAssetId,
        existing.toAssetId,
        if (existingFeeAny != null) existingFeeAny.assetId,
        nextAssetId,
        nextFromAssetId,
        nextToAssetId,
      ]) {
        if (aid != noRef && assetById[aid]?.status == AssetStatus.settled) {
          throw Failure(
            FailureCode.validation,
            '已结清账户“${assetById[aid]?.name ?? aid}”的历史账单禁止修改金额、优惠、手续费、类型或换绑账户',
          );
        }
      }
    }
    final mutatesBalanceFields =
        args.containsKey('amount') ||
        args.containsKey('target_amount') ||
        args.containsKey('discount') ||
        args.containsKey('fee') ||
        args.containsKey('fee_from_target') ||
        nextType != existing.type ||
        book.id != existing.accountBookId;
    if (mutatesBalanceFields) {
      for (final aid in <int>[nextAssetId, nextFromAssetId, nextToAssetId]) {
        if (aid != noRef && !visibleInTargetBook.contains(aid)) {
          throw Failure(
            FailureCode.validation,
            '账户“${assetById[aid]?.name ?? aid}”未绑定到账本“${book.name}”，禁止跨账本扣减或入账',
          );
        }
      }
    }
    if (book.id != existing.accountBookId) {
      final childLinks = <LinkedBill>[
        ...?existingRel.refunds?.children,
        ...?existingRel.reimbursements?.children,
      ];
      for (final link in childLinks) {
        if (link.billId.trim().isEmpty) continue;
        final child = await _queries.getRecord(link.billId.trim());
        if (child == null) continue;
        for (final aid in <int>[
          child.assetId,
          child.fromAssetId,
          child.toAssetId,
        ]) {
          if (aid != noRef && !visibleInTargetBook.contains(aid)) {
            throw Failure(
              FailureCode.validation,
              '关联退款或报销子单使用的账户“${assetById[aid]?.name ?? aid}”未绑定到账本“${book.name}”，禁止跨账本移动',
            );
          }
        }
      }
    }

    final existingExtra = RecordExtra.parse(existing.extraInfo);
    final existingSnap =
        (existingExtra.currency != null && existingExtra.currency!.isValid)
        ? existingExtra.currency
        : null;

    final primaryAsset =
        nextType == RecordType.transfer || nextType == RecordType.reimbursable
        ? assetById[nextFromAssetId]
        : assetById[nextAssetId];
    final secondaryAsset = nextType == RecordType.transfer
        ? assetById[nextToAssetId]
        : null;

    // Bug 2 fix: Accountless foreign-currency bill (`primaryAsset == null` with
    // `existingSnap`) retains its stored foreign currency instead of degrading to CNY!
    final primaryCurrency = primaryAsset != null
        ? (normalizeCurrency(primaryAsset.currency) ?? baseCurrency)
        : (existing.type != RecordType.transfer && existingSnap != null
              ? (normalizeCurrency(existingSnap.assetCode) ??
                    normalizeCurrency(existingSnap.sourceCode) ??
                    baseCurrency)
              : baseCurrency);
    final secondaryCurrencyForUpdate = nextType == RecordType.transfer
        ? (normalizeCurrency(secondaryAsset?.currency) ?? baseCurrency)
        : null;

    if (args.containsKey('currency') && args['currency'] != null) {
      final rawCurr = _reqRawString(args['currency'], 'currency');
      final explicitCurr = normalizeCurrency(rawCurr);
      if (explicitCurr == null) {
        throw Failure(
          FailureCode.validation,
          'INVALID_ARGUMENT: 无效的币种代码：$rawCurr',
        );
      }
      if (explicitCurr != primaryCurrency) {
        throw Failure(
          FailureCode.validation,
          'INVALID_ARGUMENT: 参数 currency ($explicitCurr) 与目标账户币种 ($primaryCurrency) 不一致',
        );
      }
    }

    final hasExplicitTargetAmount =
        args.containsKey('target_amount') && args['target_amount'] != null;
    if (hasExplicitTargetAmount && nextType != RecordType.transfer) {
      throw const Failure(
        FailureCode.validation,
        'INVALID_ARGUMENT: 参数 target_amount 仅适用于转账账单',
      );
    }
    final Money? explicitTargetMoney = hasExplicitTargetAmount
        ? _parseStrictMoney(
            args['target_amount'],
            fieldName: 'target_amount',
            currency: secondaryCurrencyForUpdate!,
          )
        : null;

    final oldPrimaryCurrency = _resolveRecordPrimaryCurrency(
      existing,
      assetById,
    );
    final oldTargetCurrency = existing.type == RecordType.transfer
        ? (normalizeCurrency(existingSnap?.assetCode) ??
              normalizeCurrency(assetById[existing.toAssetId]?.currency) ??
              oldPrimaryCurrency)
        : null;

    final oldFundId = existing.type == RecordType.reimbursable
        ? effectiveReimburseAssetId(existing.fromAssetId, existing.assetId)
        : existing.assetId;
    final newFundId = nextType == RecordType.reimbursable
        ? nextFromAssetId
        : nextAssetId;
    final oldSnapSource = normalizeCurrency(existingSnap?.sourceCode);
    final oldSnapAsset = normalizeCurrency(existingSnap?.assetCode);
    final isCrossCurrencySourceBill =
        existing.type != RecordType.transfer &&
        existingSnap != null &&
        oldSnapSource != null &&
        oldSnapAsset != null &&
        oldSnapSource != oldSnapAsset;
    final hasExplicitAmount =
        args.containsKey('amount') && args['amount'] != null;
    final hasExistingPositiveDiscount =
        existing.discountMinor != null && existing.discountMinor! > BigInt.zero;

    // [P0-01] Guard against silent re-denomination (`moneyMinor` copied verbatim
    // onto a different currency code) when changing accounts across currencies!
    if (nextType == RecordType.transfer) {
      if (primaryCurrency != oldPrimaryCurrency) {
        if (!hasExplicitAmount) {
          throw Failure(
            FailureCode.validation,
            'INVALID_ARGUMENT: 转出账户币种已由 $oldPrimaryCurrency 变更为 $primaryCurrency，请显式传入新币种下的 amount（及 currency: "$primaryCurrency"）',
          );
        }
        if (hasExistingPositiveDiscount && !args.containsKey('discount')) {
          throw Failure(
            FailureCode.validation,
            'INVALID_ARGUMENT: 转出账户币种已由 $oldPrimaryCurrency 变更为 $primaryCurrency 且原账单含优惠金额，请显式传入新币种下的 discount（或传 "0" 清空）',
          );
        }
      }
      final prevToCurr = oldTargetCurrency ?? oldPrimaryCurrency;
      if (secondaryCurrencyForUpdate != prevToCurr &&
          !hasExplicitAmount &&
          explicitTargetMoney == null) {
        throw Failure(
          FailureCode.validation,
          'INVALID_ARGUMENT: 转入账户币种已由 $prevToCurr 变更为 $secondaryCurrencyForUpdate，请显式传入 amount 或 target_amount 以确认跨币种转账金额',
        );
      }
    } else if (!isCrossCurrencySourceBill) {
      if (primaryCurrency != oldPrimaryCurrency) {
        if (!hasExplicitAmount) {
          throw Failure(
            FailureCode.validation,
            'INVALID_ARGUMENT: 账户币种已由 $oldPrimaryCurrency 变更为 $primaryCurrency，请显式传入新币种下的 amount（及 currency: "$primaryCurrency"）',
          );
        }
        if ((nextType == RecordType.expense || nextType == RecordType.income) &&
            hasExistingPositiveDiscount &&
            !args.containsKey('discount')) {
          throw Failure(
            FailureCode.validation,
            'INVALID_ARGUMENT: 账户币种已由 $oldPrimaryCurrency 变更为 $primaryCurrency 且原账单含优惠金额，请显式传入新币种下的 discount（或传 "0" 清空）',
          );
        }
      }
    } else if (primaryCurrency != oldSnapAsset && !hasExplicitAmount) {
      if (args.containsKey('discount')) {
        throw Failure(
          FailureCode.validation,
          'INVALID_ARGUMENT: 跨币种账单更换账户币种（$oldSnapAsset -> $primaryCurrency）并同时修改优惠金额时，请显式传入新币种下的 amount',
        );
      }
      if (hasExistingPositiveDiscount &&
          nextType != RecordType.expense &&
          nextType != RecordType.income) {
        throw Failure(
          FailureCode.validation,
          'INVALID_ARGUMENT: 含优惠金额的跨币种账单更换账户币种（$oldSnapAsset -> $primaryCurrency）并切换账单类型时，请显式传入新币种下的 amount',
        );
      }
    }

    final Money? explicitDiscount;
    if (args.containsKey('discount')) {
      final dStr = _optMoneyInputStr(args['discount'], 'discount');
      if (dStr == null || dStr == '0' || dStr == '0.00') {
        explicitDiscount = null;
      } else {
        final parsedDisc = _parseStrictMoney(
          dStr,
          fieldName: 'discount',
          currency: primaryCurrency,
        );
        if (!parsedDisc.isZero &&
            nextType != RecordType.expense &&
            nextType != RecordType.income &&
            nextType != RecordType.transfer) {
          throw const Failure(FailureCode.validation, '仅支出、收入或转账账单支持设置优惠金额');
        }
        explicitDiscount = parsedDisc.isZero ? null : parsedDisc;
      }
    } else {
      explicitDiscount = null;
    }

    // Bug 1 fix: Preserve FX snapshot when switching between two accounts of
    // the SAME currency (`primaryCurrency == oldSnapAsset`, e.g. two CNY cards
    // on a `$100 USD -> ¥720 CNY` bill) without editing amount or discount!
    final preserveSameCurrencySnap =
        nextType != RecordType.transfer &&
        existing.type != RecordType.transfer &&
        existingSnap != null &&
        !hasExplicitAmount &&
        !args.containsKey('discount') &&
        ((nextType == RecordType.expense || nextType == RecordType.income) ||
            existing.discountMinor == null ||
            existing.discountMinor! <= BigInt.zero) &&
        (oldFundId == newFundId ||
            (isCrossCurrencySourceBill && primaryCurrency == oldSnapAsset));

    // [P0-01] When an explicit cross-currency source bill (`sc != oldAc`, e.g.
    // `$100 USD -> ¥720 CNY`) swaps its target card to a DIFFERENT currency
    // (`primaryCurrency != oldSnapAsset`, e.g. `EUR` or `USD`) without explicit
    // `amount`/`discount`, preserve `(sc, sm)` and recompute `billSnapshot`!
    final rebindCrossCurrencyTargetCard =
        isCrossCurrencySourceBill &&
        nextType != RecordType.transfer &&
        !hasExplicitAmount &&
        !args.containsKey('discount') &&
        primaryCurrency != oldSnapAsset;

    RateTable? lazyRates;
    Future<RateTable> ensureRates() async {
      if (lazyRates != null) return lazyRates!;
      final currencies = await _queries.getCurrencies();
      return lazyRates = RateTable.usable([
        for (final c in currencies)
          (code: c.code, rateToAnchor: c.rateToAnchor),
      ]);
    }

    final Money money;
    if (hasExplicitAmount) {
      money = _parseStrictMoney(
        args['amount'],
        fieldName: 'amount',
        currency: primaryCurrency,
      );
    } else if (preserveSameCurrencySnap || !isCrossCurrencySourceBill) {
      money = Money.minor(existing.moneyMinor, primaryCurrency);
    } else if (rebindCrossCurrencyTargetCard) {
      final srcGross = existingSnap.sourceGross;
      final srcDisc =
          ((nextType == RecordType.expense || nextType == RecordType.income) &&
              hasExistingPositiveDiscount)
          ? existing.discountMinor!
          : BigInt.zero;
      final netSourceMinor = srcGross > srcDisc
          ? srcGross - srcDisc
          : BigInt.zero;
      if (oldSnapSource == primaryCurrency) {
        money = Money.minor(netSourceMinor, primaryCurrency);
      } else {
        final rates = await ensureRates();
        rates.requireValidRate(oldSnapSource);
        rates.requireValidRate(primaryCurrency);
        final convertedAmt = netSourceMinor <= BigInt.zero
            ? BigInt.zero
            : rates.convertStrict(
                netSourceMinor,
                oldSnapSource,
                primaryCurrency,
              );
        if (convertedAmt > maxKeypadAmountMinor) {
          throw const Failure(
            FailureCode.validation,
            '折算后金额不能超过 88888888888.00',
          );
        }
        money = Money.minor(convertedAmt, primaryCurrency);
      }
    } else {
      final oldAssetNet = existingSnap.assetNet ?? existing.moneyMinor;
      if (oldSnapAsset == primaryCurrency) {
        money = Money.minor(oldAssetNet, primaryCurrency);
      } else {
        final rates = await ensureRates();
        rates.requireValidRate(oldSnapAsset);
        rates.requireValidRate(primaryCurrency);
        final convertedAmt = oldAssetNet <= BigInt.zero
            ? BigInt.zero
            : rates.convertStrict(oldAssetNet, oldSnapAsset, primaryCurrency);
        if (convertedAmt > maxKeypadAmountMinor) {
          throw const Failure(
            FailureCode.validation,
            '折算后金额不能超过 88888888888.00',
          );
        }
        money = Money.minor(convertedAmt, primaryCurrency);
      }
    }

    final Money? discount;
    if (args.containsKey('discount')) {
      discount = explicitDiscount;
    } else if (nextType != RecordType.expense &&
        nextType != RecordType.income &&
        nextType != RecordType.transfer) {
      discount = null;
    } else if (existing.discountMinor == null ||
        existing.discountMinor! <= BigInt.zero) {
      discount = null;
    } else if (preserveSameCurrencySnap || rebindCrossCurrencyTargetCard) {
      discount = Money.minor(
        existing.discountMinor!,
        oldSnapSource ?? primaryCurrency,
      );
    } else if (isCrossCurrencySourceBill && oldSnapSource != primaryCurrency) {
      // Converting a cross-currency bill's amount or target account currency
      // without specifying `discount`: translate the old source-currency
      // discount into `primaryCurrency` so `discount_minor` never mixes USD/EUR/CNY!
      if (primaryCurrency == oldSnapAsset &&
          existingSnap.assetDiscount != null &&
          existingSnap.assetDiscount! > BigInt.zero) {
        discount = Money.minor(existingSnap.assetDiscount!, primaryCurrency);
      } else {
        final rates = await ensureRates();
        rates.requireValidRate(oldSnapSource);
        rates.requireValidRate(primaryCurrency);
        final convertedDisc = rates.convertStrict(
          existing.discountMinor!,
          oldSnapSource,
          primaryCurrency,
          requirePositiveWhenNonZero: false,
        );
        discount = convertedDisc > BigInt.zero
            ? Money.minor(convertedDisc, primaryCurrency)
            : null;
      }
    } else {
      discount = Money.minor(existing.discountMinor!, primaryCurrency);
    }

    if (nextType == RecordType.expense ||
        nextType == RecordType.income ||
        nextType == RecordType.transfer) {
      if (!preserveSameCurrencySnap && !rebindCrossCurrencyTargetCard) {
        final discMinor = discount?.storageMinor ?? BigInt.zero;
        if (money.storageMinor + discMinor <= BigInt.zero) {
          throw const Failure(FailureCode.validation, '金额须大于 0');
        }
        if (money.storageMinor + discMinor > maxKeypadAmountMinor) {
          throw const Failure(FailureCode.validation, '金额不能超过 88888888888.00');
        }
      } else if (rebindCrossCurrencyTargetCard) {
        if (existingSnap.sourceGross <= BigInt.zero) {
          throw const Failure(FailureCode.validation, '金额须大于 0');
        }
        if (existingSnap.sourceGross > maxKeypadAmountMinor ||
            money.storageMinor > maxKeypadAmountMinor) {
          throw const Failure(FailureCode.validation, '金额不能超过 88888888888.00');
        }
      }
    } else if (money.units <= BigInt.zero) {
      throw const Failure(FailureCode.validation, '金额须大于 0');
    }

    final existingFee = nextType == RecordType.transfer ? existingFeeAny : null;
    final oldFeeFromTarget = existingRel.transferFee?.feeFromTarget ?? false;
    final oldFeeAssetId = existingFee != null
        ? existingFee.assetId
        : (oldFeeFromTarget ? existing.toAssetId : existing.fromAssetId);
    final oldFeeCurrency = existingFee != null
        ? _resolveRecordPrimaryCurrency(existingFee, assetById)
        : (oldFeeAssetId != noRef
              ? (normalizeCurrency(assetById[oldFeeAssetId]?.currency) ??
                    baseCurrency)
              : oldPrimaryCurrency);
    final feeFromTarget =
        _optBool(args['fee_from_target'], 'fee_from_target') ??
        oldFeeFromTarget;
    final feeCurrency = feeFromTarget
        ? (normalizeCurrency(secondaryAsset?.currency) ?? baseCurrency)
        : primaryCurrency;
    if (nextType == RecordType.transfer &&
        existingFee != null &&
        existingFee.moneyMinor > BigInt.zero &&
        feeCurrency != oldFeeCurrency &&
        !args.containsKey('fee')) {
      throw Failure(
        FailureCode.validation,
        'INVALID_ARGUMENT: 手续费承担账户币种已由 $oldFeeCurrency 变更为 $feeCurrency，请显式传入新币种下的 fee（或传 "0" 清空）',
      );
    }
    final Money? fee;
    if (nextType != RecordType.transfer) {
      if (args.containsKey('fee')) {
        final fStr = _optMoneyInputStr(args['fee'], 'fee');
        final parsedNonTransferFee = fStr == null
            ? null
            : _parseStrictMoney(
                fStr,
                fieldName: 'fee',
                currency: primaryCurrency,
              );
        if (parsedNonTransferFee != null && !parsedNonTransferFee.isZero) {
          throw const Failure(FailureCode.validation, '仅转账账单支持设置手续费');
        }
      }
      fee = null;
    } else if (args.containsKey('fee')) {
      final fStr = _optMoneyInputStr(args['fee'], 'fee');
      final parsedFee = fStr == null
          ? null
          : _parseStrictMoney(fStr, fieldName: 'fee', currency: feeCurrency);
      fee = (parsedFee == null || parsedFee.isZero) ? null : parsedFee;
    } else {
      fee = existingFee == null
          ? null
          : Money.minor(existingFee.moneyMinor, feeCurrency);
    }

    // Bug 5 fix: When moving a bill across books without an explicit `category`,
    // map by the original category's `parent>child` path / name instead of
    // silently overwriting with the target book's first category ("餐饮")!
    final explicitCatRef = _optRefStr(args['category'], 'category');
    final int categoryId;
    if (nextType == RecordType.transfer) {
      categoryId = noRef;
    } else if (explicitCatRef != null) {
      categoryId = await _resolveCategoryForWrite(
        book: book,
        recordType: nextType,
        categoryRef: explicitCatRef,
      );
    } else if (existing.accountBookId != book.id &&
        existing.recordCatId != noRef) {
      categoryId = await _resolveCrossBookCategoryByName(
        oldCategoryId: existing.recordCatId,
        targetBook: book,
        recordType: nextType,
      );
    } else if (existing.recordCatId == noRef || existing.type != nextType) {
      final wantCatType =
          (nextType == RecordType.income ||
              nextType == RecordType.advanceIncome)
          ? RecordType.income
          : RecordType.expense;
      final existingCat = existing.recordCatId == noRef
          ? null
          : await (db.select(db.recordCategories)
                  ..where((t) => t.id.equals(existing.recordCatId)))
                .getSingleOrNull();
      if (existingCat != null &&
          existingCat.accountBookId == book.id &&
          existingCat.type == wantCatType) {
        categoryId = existingCat.id;
      } else {
        categoryId = await _resolveCategoryForWrite(
          book: book,
          recordType: nextType,
          categoryRef: null,
        );
      }
    } else {
      categoryId = existing.recordCatId;
    }

    final List<String> tagIds;
    if (args.containsKey('tags')) {
      tagIds = await _resolveTagRefs(args['tags']);
    } else {
      final existingTags = await (db.select(
        db.tagRecords,
      )..where((t) => t.recordId.equals(recordId))).get();
      tagIds = <String>[for (final t in existingTags) t.tagId];
    }

    final recordTimeMs =
        args.containsKey('record_time') && args['record_time'] != null
        ? _parseTimestampOrNow(args['record_time'], fieldName: 'record_time')
        : existing.recordTime;
    final String remark;
    if (args.containsKey('remark')) {
      if (args['remark'] == null) {
        remark = '';
      } else {
        remark = validateMcpSafeText(
          _reqRawString(args['remark'], 'remark'),
          fieldName: 'remark',
          maxLength: 2000,
          allowEmpty: true,
          allowNewlines: true,
        );
      }
    } else {
      remark = existing.remark;
    }
    final excludeBudget =
        _optBool(args['exclude_budget'], 'exclude_budget') ??
        existing.excludeBudget;
    final excludeExIn =
        _optBool(args['exclude_ex_in'], 'exclude_ex_in') ??
        existing.excludeExIn;

    if (nextType == RecordType.transfer) {
      final secondaryCurrency =
          normalizeCurrency(secondaryAsset?.currency) ?? baseCurrency;
      final nextDiscMinor = discount?.storageMinor ?? BigInt.zero;
      final prevDiscMinor =
          (existing.discountMinor != null &&
              existing.discountMinor! > BigInt.zero)
          ? existing.discountMinor!
          : BigInt.zero;
      if (primaryCurrency == baseCurrency &&
          secondaryCurrency == baseCurrency &&
          nextDiscMinor <= BigInt.zero &&
          explicitTargetMoney == null) {
        existingExtra.currency = null;
      } else if (explicitTargetMoney == null &&
          existing.type == RecordType.transfer &&
          existing.fromAssetId == nextFromAssetId &&
          existing.toAssetId == nextToAssetId &&
          money.storageMinor == existing.moneyMinor &&
          nextDiscMinor == prevDiscMinor &&
          existingSnap != null &&
          normalizeCurrency(existingSnap.sourceCode) == primaryCurrency &&
          normalizeCurrency(existingSnap.assetCode) == secondaryCurrency) {
        // Preserve historical snapshot (including custom cross-currency rate
        // and same-currency transfer discount snapshot) on non-monetary edits.
      } else {
        final freshExtra = await _buildWriteCurrencyExtra(
          recordType: nextType,
          netMoney: money,
          discount: discount,
          primaryAsset: primaryAsset,
          secondaryAsset: secondaryAsset,
          explicitPrimaryCurrency: primaryCurrency,
          fee: fee,
          feeCurrency: feeCurrency,
          explicitTargetMoney: explicitTargetMoney,
        );
        existingExtra.currency = freshExtra.currency;
      }
    } else if (rebindCrossCurrencyTargetCard) {
      final rates = await ensureRates();
      final srcDisc = discount?.storageMinor;
      existingExtra.currency = billSnapshot(
        source: oldSnapSource,
        sourceMinor: existingSnap.sourceGross,
        account: primaryCurrency,
        assetMinor: money.storageMinor,
        discountMinor: srcDisc != null && srcDisc > BigInt.zero
            ? srcDisc
            : null,
        rates: rates,
        strict: true,
      );
    } else if (!preserveSameCurrencySnap) {
      final freshExtra = await _buildWriteCurrencyExtra(
        recordType: nextType,
        netMoney: money,
        discount: discount,
        primaryAsset: primaryAsset,
        secondaryAsset: null,
        explicitPrimaryCurrency: primaryCurrency,
      );
      existingExtra.currency = freshExtra.currency;
    }

    final hasLinkedRefunds = existingRel.refunds?.children.isNotEmpty == true;
    final hasLinkedReimbursements =
        existingRel.reimbursements?.children.isNotEmpty == true;
    if (hasLinkedRefunds || hasLinkedReimbursements) {
      if (nextType != existing.type) {
        throw const Failure(FailureCode.validation, '已关联退款或报销的账单不能修改类型');
      }
      final originFundId = existing.type == RecordType.reimbursable
          ? effectiveReimburseAssetId(existing.fromAssetId, existing.assetId)
          : existing.assetId;
      final originCurrency =
          normalizeCurrency(existingSnap?.assetCode) ??
          (originFundId != noRef
              ? normalizeCurrency(assetById[originFundId]?.currency)
              : null) ??
          normalizeCurrency(existingSnap?.sourceCode) ??
          baseCurrency;
      final finalSnap = existingExtra.currency;
      final nextAc = normalizeCurrency(finalSnap?.assetCode) ?? primaryCurrency;
      if (originCurrency != nextAc) {
        throw Failure(
          FailureCode.validation,
          '已关联退款或报销的账单不能切换币种（当前为 $originCurrency）',
        );
      }
      final alreadySettled = await _existingCumulativeRefundAndReimburseMinor(
        existing,
        originCurrency,
      );
      final oldNetMinor =
          (existingSnap != null &&
              existingSnap.isValid &&
              existingSnap.assetNet != null &&
              normalizeCurrency(existingSnap.assetCode) == originCurrency)
          ? existingSnap.assetNet!.abs()
          : existing.moneyMinor.abs();
      final minAllowedNet = oldNetMinor < alreadySettled
          ? oldNetMinor
          : alreadySettled;
      final newNetMinor =
          (finalSnap != null &&
              finalSnap.isValid &&
              finalSnap.assetNet != null &&
              normalizeCurrency(finalSnap.assetCode) == originCurrency)
          ? finalSnap.assetNet!.abs()
          : money.storageMinor.abs();
      if (newNetMinor < minAllowedNet) {
        final settingsForErr = await _loadAppSettings();
        final prefsForErr = await _loadAssetDisplayPrefs();
        final maskMinErr = _isRecordMoneyMasked(
          existing,
          settingsForErr,
          prefsForErr,
          assetById: assetById,
        );
        final minLabel = maskMinErr
            ? '***'
            : Money.minor(minAllowedNet, originCurrency).decimal;
        throw Failure(FailureCode.validation, '账单金额不能小于累计已退款与已报销金额（$minLabel）');
      }
    }

    final draft = RecordDraft(
      type: nextType,
      subType: existing.subType,
      money: money,
      bookId: book.id,
      recordTime: recordTimeMs,
      categoryId: categoryId,
      assetId: nextAssetId,
      fromAssetId: nextFromAssetId,
      toAssetId: nextToAssetId,
      remark: remark,
      excludeBudget: excludeBudget,
      excludeExIn: excludeExIn,
      discount: discount,
      extra: existingExtra,
      relations: existingRel,
      fee: fee,
      feeFromTarget: feeFromTarget,
      tagIds: tagIds,
    );

    await _ledger.saveRecord(
      commandId: commandId,
      recordId: recordId,
      draft: draft,
    );
    final updated = await _queries.getRecord(recordId);
    final savedCurrency = updated != null
        ? _resolveRecordPrimaryCurrency(updated, assetById)
        : primaryCurrency;
    final settings = await _loadAppSettings();
    final displayPrefs = await _loadAssetDisplayPrefs();
    final maskedLinkedForUpdate =
        (!settings.hideAssetMoney &&
            displayPrefs.hiddenAmountAssetIds.isNotEmpty)
        ? await _collectLinkedRecordIdsForAssets(
            displayPrefs.hiddenAmountAssetIds.toList()..sort(),
          )
        : const <String>{};
    final hideUpdateMoney =
        settings.hideAssetMoney ||
        (updated != null &&
            _isRecordMoneyMasked(
              updated,
              settings,
              displayPrefs,
              assetById: assetById,
              extraMaskedRecordIds: maskedLinkedForUpdate,
            ));
    return <String, Object?>{
      'record_id': recordId,
      'updated': true,
      'currency': savedCurrency,
      'money_minor': hideUpdateMoney
          ? null
          : (updated?.moneyMinor ?? money.storageMinor).toString(),
      'money_decimal': hideUpdateMoney
          ? '***'
          : Money.minor(
              updated?.moneyMinor ?? money.storageMinor,
              savedCurrency,
            ).decimal,
      if (hideUpdateMoney) 'money_hidden': true,
      'remark': updated?.remark ?? remark,
    };
  }

  Future<Map<String, Object?>> _toolUpdateBalanceAdjustInTx({
    required LedgerRecord existing,
    required Map<String, Object?> args,
    required String commandId,
  }) async {
    await _ensureRecordNotPlanLocked(existing, actionLabel: '修改');

    final assets = await _queries.getAssets();
    final assetById = <int, Asset>{for (final a in assets) a.id: a};
    final links = await _queries.getAssetBooks();

    await _ensureRecordTreeNoHiddenAssets(
      existing,
      assetById,
      actionLabel: '修改',
    );

    final targetAssetId = effectiveBalanceAdjustAssetId(
      existing.fromAssetId,
      existing.assetId,
    );
    final targetAsset = targetAssetId == noRef
        ? null
        : assetById[targetAssetId];
    if (targetAsset == null) {
      throw const Failure(FailureCode.validation, '余额变更记录缺少有效关联账户');
    }
    if (targetAsset.type == AssetType.debt) {
      throw const Failure(FailureCode.validation, '借贷账户不支持余额变更编辑');
    }

    if (args.containsKey('type') && args['type'] != null) {
      final parsedType = _parseQueryRecordType(args['type']);
      if (parsedType != RecordType.balanceAdjust) {
        throw const Failure(FailureCode.validation, '余额变更记录不支持修改账单类型');
      }
    }

    if (_optRefStr(args['category'], 'category') != null) {
      throw const Failure(FailureCode.validation, '余额变更记录不支持设置分类');
    }
    if (_optRefStr(args['to_asset'], 'to_asset') != null) {
      throw const Failure(FailureCode.validation, '余额变更记录不支持设置转入账户');
    }
    if (_optMoneyInputStr(args['target_amount'], 'target_amount') != null) {
      throw const Failure(FailureCode.validation, '余额变更记录不支持 target_amount 参数');
    }
    if (args['fee_from_target'] != null) {
      throw const Failure(FailureCode.validation, '余额变更记录不支持手续费参数');
    }
    final discRaw = _optMoneyInputStr(args['discount'], 'discount');
    if (discRaw != null &&
        _parseStrictMoney(discRaw, fieldName: 'discount').storageMinor >
            BigInt.zero) {
      throw const Failure(FailureCode.validation, '余额变更记录不支持设置优惠');
    }
    final feeRaw = _optMoneyInputStr(args['fee'], 'fee');
    if (feeRaw != null &&
        _parseStrictMoney(feeRaw, fieldName: 'fee').storageMinor >
            BigInt.zero) {
      throw const Failure(FailureCode.validation, '余额变更记录不支持设置手续费');
    }

    for (final field in const <String>['asset', 'from_asset']) {
      final explicitRef = _optRefStr(args[field], field);
      if (explicitRef != null &&
          explicitRef != '${targetAsset.id}' &&
          explicitRef != targetAsset.name) {
        throw const Failure(FailureCode.validation, '余额变更记录不支持更换所属账户');
      }
    }

    final bookArg = _optRefStr(args['book'], 'book');
    final book = args.containsKey('book') && bookArg != null
        ? await _resolveBook(bookArg)
        : (await _queries.getBook(existing.accountBookId) ??
              await _resolveBook(null));
    final visibleInTargetBook = _filterAssetsForBook(
      assets,
      links,
      book.id,
    ).map((a) => a.id).toSet();

    final hasAmountArg = args.containsKey('amount') && args['amount'] != null;
    if (hasAmountArg && targetAsset.status == AssetStatus.settled) {
      throw Failure(
        FailureCode.validation,
        '已结清账户“${targetAsset.name}”的历史余额变更记录禁止修改金额',
      );
    }
    if ((hasAmountArg || book.id != existing.accountBookId) &&
        !visibleInTargetBook.contains(targetAssetId)) {
      throw Failure(
        FailureCode.validation,
        '账户“${targetAsset.name}”未绑定到账本“${book.name}”，禁止跨账本扣减或入账',
      );
    }

    final primaryCurrency =
        normalizeCurrency(targetAsset.currency) ?? baseCurrency;
    if (args.containsKey('currency') && args['currency'] != null) {
      final rawCurr = _reqRawString(args['currency'], 'currency');
      final explicitCurr = normalizeCurrency(rawCurr);
      if (explicitCurr == null) {
        throw Failure(
          FailureCode.validation,
          'INVALID_ARGUMENT: 无效的币种代码：$rawCurr',
        );
      }
      if (explicitCurr != primaryCurrency) {
        throw Failure(
          FailureCode.validation,
          'INVALID_ARGUMENT: 参数 currency ($explicitCurr) 与目标账户币种 ($primaryCurrency) 不一致',
        );
      }
    }

    final signedMoney = hasAmountArg
        ? _parseSignedNonZeroMoney(
            args['amount'],
            fieldName: 'amount',
            currency: primaryCurrency,
          )
        : Money.minor(existing.moneyMinor, primaryCurrency);

    final List<String>? tagIds = args.containsKey('tags')
        ? await _resolveTagRefs(args['tags'])
        : null;
    final recordTimeMs =
        args.containsKey('record_time') && args['record_time'] != null
        ? _parseTimestampOrNow(args['record_time'], fieldName: 'record_time')
        : existing.recordTime;
    final String remark;
    if (args.containsKey('remark')) {
      if (args['remark'] == null) {
        remark = '';
      } else {
        remark = validateMcpSafeText(
          _reqRawString(args['remark'], 'remark'),
          fieldName: 'remark',
          maxLength: 2000,
          allowEmpty: true,
          allowNewlines: true,
        );
      }
    } else {
      remark = existing.remark;
    }
    final excludeBudget = _optBool(args['exclude_budget'], 'exclude_budget');
    final excludeExIn = _optBool(args['exclude_ex_in'], 'exclude_ex_in');

    await _ledger.updateBalanceAdjustment(
      commandId: commandId,
      recordId: existing.recordId,
      mode: BalanceAdjustEditMode.signedDelta,
      signedDelta: signedMoney,
      recordTime: recordTimeMs,
      remark: remark,
      bookId: book.id,
      tagIds: tagIds,
      excludeBudget: excludeBudget,
      excludeExIn: excludeExIn,
    );

    final updated = await _queries.getRecord(existing.recordId);
    final savedCurrency = updated != null
        ? _resolveRecordPrimaryCurrency(updated, assetById)
        : primaryCurrency;
    final settings = await _loadAppSettings();
    final displayPrefs = await _loadAssetDisplayPrefs();
    final hideUpdateMoney =
        settings.hideAssetMoney ||
        (updated != null &&
            _isRecordMoneyMasked(
              updated,
              settings,
              displayPrefs,
              assetById: assetById,
            ));
    return <String, Object?>{
      'record_id': existing.recordId,
      'updated': true,
      'currency': savedCurrency,
      'money_minor': hideUpdateMoney
          ? null
          : (updated?.moneyMinor ?? signedMoney.storageMinor).toString(),
      'money_decimal': hideUpdateMoney
          ? '***'
          : Money.minor(
              updated?.moneyMinor ?? signedMoney.storageMinor,
              savedCurrency,
            ).decimal,
      if (hideUpdateMoney) 'money_hidden': true,
      'remark': updated?.remark ?? remark,
    };
  }

  Future<int> _resolveCrossBookCategoryByName({
    required int oldCategoryId,
    required AccountBook targetBook,
    required int recordType,
  }) async {
    final oldCat = await (db.select(
      db.recordCategories,
    )..where((t) => t.id.equals(oldCategoryId))).getSingleOrNull();
    if (oldCat == null) {
      return _resolveCategoryForWrite(
        book: targetBook,
        recordType: recordType,
        categoryRef: null,
      );
    }
    RecordCategory? oldParent;
    if (oldCat.parentCatId != noRef) {
      oldParent = await (db.select(
        db.recordCategories,
      )..where((t) => t.id.equals(oldCat.parentCatId))).getSingleOrNull();
    }
    final wantCatType =
        (recordType == RecordType.income ||
            recordType == RecordType.advanceIncome)
        ? RecordType.income
        : RecordType.expense;
    final targetCats =
        await (db.select(db.recordCategories)
              ..where(
                (t) =>
                    t.accountBookId.equals(targetBook.id) &
                    t.type.equals(wantCatType),
              )
              ..orderBy([
                (t) => OrderingTerm.asc(t.sort),
                (t) => OrderingTerm.asc(t.id),
              ]))
            .get();

    final oldPath = oldParent != null
        ? '${oldParent.name}>${oldCat.name}'
        : oldCat.name;
    final matched =
        matchCategoryByRef(targetCats, oldPath) ??
        (oldParent != null
            ? matchCategoryByRef(targetCats, oldCat.name)
            : null);
    if (matched == null) {
      throw Failure(
        FailureCode.validation,
        '目标账本“${targetBook.name}”中不存在同名分类“$oldPath”，请显式指定 category 参数',
      );
    }
    return matched.id;
  }

  Future<BigInt> _existingCumulativeRefundAndReimburseMinor(
    LedgerRecord origin,
    String originAssetCurrency,
  ) async {
    final rel = RecordRelations.parse(origin.relInfo);
    var sum = BigInt.zero;
    for (final link in rel.refunds?.children ?? const <LinkedBill>[]) {
      final live = await _queries.getRecord(link.billId);
      if (live == null) continue;
      final amt =
          (normalizeCurrency(link.assetCode) == originAssetCurrency &&
              link.assetAmount != null)
          ? link.assetAmount!.abs()
          : link.amount.abs();
      sum += amt;
    }
    for (final link in rel.reimbursements?.children ?? const <LinkedBill>[]) {
      final live = await _queries.getRecord(link.billId);
      if (live == null) continue;
      final amt =
          (normalizeCurrency(link.assetCode) == originAssetCurrency &&
              link.assetAmount != null)
          ? link.assetAmount!.abs()
          : link.amount.abs();
      sum += amt;
    }
    return sum;
  }

  Future<Map<String, Object?>> _toolRecordRefundInTx(
    Map<String, Object?> args, {
    required String commandId,
  }) async {
    final originId = _reqTextStr(
      args['origin_id'],
      'origin_id',
      maxLength: 128,
      allowNewlines: false,
    );
    final origin = await _queries.getRecord(originId);
    if (origin == null) {
      throw Failure(FailureCode.validation, '找不到原账单：$originId');
    }
    if (origin.moneyMinor <= BigInt.zero) {
      throw const Failure(FailureCode.validation, '负额冲减账单不支持添加退款');
    }
    await _ensureRecordNotPlanLocked(origin, actionLabel: '添加退款');

    final assets = await _queries.getAssets();
    final assetById = <int, Asset>{for (final a in assets) a.id: a};
    final links = await _queries.getAssetBooks();
    await _ensureRecordTreeNoHiddenAssets(
      origin,
      assetById,
      actionLabel: '添加退款',
    );

    final assetRef = _optRefStr(args['asset'], 'asset');
    final int targetAssetId;
    if (assetRef != null) {
      targetAssetId = _matchRequiredAsset(
        assets: assets,
        links: links,
        bookId: origin.accountBookId,
        rawRef: assetRef,
        label: '退款账户',
      ).id;
    } else {
      targetAssetId = origin.type == RecordType.reimbursable
          ? effectiveReimburseAssetId(origin.fromAssetId, origin.assetId)
          : origin.assetId;
    }

    final targetAsset = targetAssetId == noRef
        ? null
        : assetById[targetAssetId];
    final originFundId = origin.type == RecordType.reimbursable
        ? effectiveReimburseAssetId(origin.fromAssetId, origin.assetId)
        : origin.assetId;
    final originSnap = RecordExtra.parse(origin.extraInfo).currency;
    final originCurrency =
        normalizeCurrency(originSnap?.assetCode) ??
        (originFundId != noRef
            ? normalizeCurrency(assetById[originFundId]?.currency)
            : null) ??
        normalizeCurrency(originSnap?.sourceCode) ??
        baseCurrency;
    if (targetAsset != null) {
      final targetCurrency =
          normalizeCurrency(targetAsset.currency) ?? baseCurrency;
      if (targetCurrency != originCurrency) {
        throw Failure(
          FailureCode.validation,
          '退款账户币种（$targetCurrency）须与原账单账户币种（$originCurrency）一致',
        );
      }
    }
    final currency = originCurrency;
    final amount = _parseStrictMoney(
      args['amount'],
      fieldName: 'amount',
      currency: currency,
    );
    if (amount.units <= BigInt.zero) {
      throw const Failure(FailureCode.validation, '退款金额须大于 0');
    }

    final originNetMinor =
        (originSnap != null &&
            originSnap.isValid &&
            originSnap.assetNet != null)
        ? originSnap.assetNet!.abs()
        : origin.moneyMinor.abs();
    final alreadySettled = await _existingCumulativeRefundAndReimburseMinor(
      origin,
      currency,
    );
    final settings = await _loadAppSettings();
    final displayPrefs = await _loadAssetDisplayPrefs();
    final hideRefundMoney =
        _isRecordMoneyMasked(
          origin,
          settings,
          displayPrefs,
          assetById: assetById,
        ) ||
        (targetAssetId != noRef &&
            displayPrefs.hiddenAmountAssetIds.contains(targetAssetId));
    if (alreadySettled + amount.storageMinor > originNetMinor) {
      final remaining = originNetMinor > alreadySettled
          ? originNetMinor - alreadySettled
          : BigInt.zero;
      final remLabel = hideRefundMoney
          ? '***'
          : Money.minor(remaining, currency).decimal;
      throw Failure(
        FailureCode.validation,
        '累计退款与报销金额不能超过原账单实付金额（当前剩余可退额度：$remLabel）',
      );
    }

    final recordTime = _parseTimestampOrNow(
      args['record_time'],
      fieldName: 'record_time',
    );
    final remark =
        _optTextStr(
          args['remark'],
          'remark',
          maxLength: 2000,
          allowNewlines: true,
        ) ??
        '';

    final refundRecordId = await _ledger.addRefund(
      commandId: commandId,
      originId: originId,
      amount: amount,
      assetId: targetAssetId,
      recordTime: recordTime,
      remark: remark,
    );
    return <String, Object?>{
      'refund_record_id': refundRecordId,
      'origin_id': originId,
      'currency': currency,
      'amount_minor': hideRefundMoney ? null : amount.storageMinor.toString(),
      'amount_decimal': hideRefundMoney ? '***' : amount.decimal,
      if (hideRefundMoney) 'money_hidden': true,
      'asset_id': targetAssetId == noRef ? null : targetAssetId,
    };
  }

  Future<Map<String, Object?>> _toolRecordReimbursementInTx(
    Map<String, Object?> args, {
    required String commandId,
  }) async {
    final originId = _reqTextStr(
      args['origin_id'],
      'origin_id',
      maxLength: 128,
      allowNewlines: false,
    );
    final origin = await _queries.getRecord(originId);
    if (origin == null) {
      throw Failure(FailureCode.validation, '找不到原报销账单：$originId');
    }
    if (origin.type != RecordType.reimbursable) {
      throw const Failure(FailureCode.validation, '只有报销账单可以登记报销收款');
    }
    await _ensureRecordNotPlanLocked(origin, actionLabel: '登记报销');

    final assets = await _queries.getAssets();
    final assetById = <int, Asset>{for (final a in assets) a.id: a};
    final links = await _queries.getAssetBooks();
    await _ensureRecordTreeNoHiddenAssets(
      origin,
      assetById,
      actionLabel: '登记报销',
    );

    final assetRef = _optRefStr(args['asset'], 'asset');
    final int targetAssetId;
    if (assetRef != null) {
      targetAssetId = _matchRequiredAsset(
        assets: assets,
        links: links,
        bookId: origin.accountBookId,
        rawRef: assetRef,
        label: '报销收款账户',
      ).id;
    } else {
      targetAssetId = effectiveReimburseAssetId(
        origin.fromAssetId,
        origin.assetId,
      );
    }

    final targetAsset = targetAssetId == noRef
        ? null
        : assetById[targetAssetId];
    final originFundId = origin.type == RecordType.reimbursable
        ? effectiveReimburseAssetId(origin.fromAssetId, origin.assetId)
        : origin.assetId;
    final originSnap = RecordExtra.parse(origin.extraInfo).currency;
    final originCurrency =
        normalizeCurrency(originSnap?.assetCode) ??
        (originFundId != noRef
            ? normalizeCurrency(assetById[originFundId]?.currency)
            : null) ??
        normalizeCurrency(originSnap?.sourceCode) ??
        baseCurrency;
    if (targetAsset != null) {
      final targetCurrency =
          normalizeCurrency(targetAsset.currency) ?? baseCurrency;
      if (targetCurrency != originCurrency) {
        throw Failure(
          FailureCode.validation,
          '报销入账账户币种（$targetCurrency）须与原账单账户币种（$originCurrency）一致',
        );
      }
    }
    final currency = originCurrency;
    final amount = _parseStrictMoney(
      args['amount'],
      fieldName: 'amount',
      currency: currency,
    );
    if (amount.units <= BigInt.zero) {
      throw const Failure(FailureCode.validation, '报销金额须大于 0');
    }

    final originNetMinor =
        (originSnap != null &&
            originSnap.isValid &&
            originSnap.assetNet != null)
        ? originSnap.assetNet!.abs()
        : origin.moneyMinor.abs();
    final alreadySettled = await _existingCumulativeRefundAndReimburseMinor(
      origin,
      currency,
    );
    final settings = await _loadAppSettings();
    final displayPrefs = await _loadAssetDisplayPrefs();
    final hideReimbMoney =
        _isRecordMoneyMasked(
          origin,
          settings,
          displayPrefs,
          assetById: assetById,
        ) ||
        (targetAssetId != noRef &&
            displayPrefs.hiddenAmountAssetIds.contains(targetAssetId));
    if (alreadySettled + amount.storageMinor > originNetMinor) {
      final remaining = originNetMinor > alreadySettled
          ? originNetMinor - alreadySettled
          : BigInt.zero;
      final remLabel = hideReimbMoney
          ? '***'
          : Money.minor(remaining, currency).decimal;
      throw Failure(
        FailureCode.validation,
        '累计报销与退款金额不能超过原报销单金额（当前剩余待报额度：$remLabel）',
      );
    }

    final recordTime = _parseTimestampOrNow(
      args['record_time'],
      fieldName: 'record_time',
    );
    final remark =
        _optTextStr(
          args['remark'],
          'remark',
          maxLength: 2000,
          allowNewlines: true,
        ) ??
        '';

    final receiptRecordId = await _ledger.addReimbursement(
      commandId: commandId,
      originId: originId,
      amount: amount,
      assetId: targetAssetId,
      recordTime: recordTime,
      remark: remark,
    );
    return <String, Object?>{
      'receipt_record_id': receiptRecordId,
      'origin_id': originId,
      'currency': currency,
      'amount_minor': hideReimbMoney ? null : amount.storageMinor.toString(),
      'amount_decimal': hideReimbMoney ? '***' : amount.decimal,
      if (hideReimbMoney) 'money_hidden': true,
      'asset_id': targetAssetId == noRef ? null : targetAssetId,
    };
  }

  Future<Map<String, Object?>> _toolDeleteRecordInTx(
    Map<String, Object?> args, {
    required String commandId,
  }) async {
    final recordId = _reqTextStr(
      args['record_id'],
      'record_id',
      maxLength: 128,
      allowNewlines: false,
    );
    final existing = await _queries.getRecord(recordId);
    if (existing == null) {
      throw Failure(FailureCode.validation, '找不到待删除的账单：$recordId');
    }

    await _ensureRecordNotPlanLocked(
      existing,
      actionLabel: '删除',
      allowSettledAdvanceOrigin: true,
    );
    if (const <int>{
      RecordType.borrowIn,
      RecordType.lendOut,
      RecordType.repay,
      RecordType.collect,
      RecordType.debtInterest,
    }.contains(existing.type)) {
      throw const Failure(
        FailureCode.validation,
        '借贷关联账单不支持通过 MCP 直接删除，请前往借贷详情管理',
      );
    }
    if (existing.type == RecordType.fee) {
      final feeLink = RecordRelations.parse(existing.relInfo).transferFee;
      if (feeLink != null && feeLink.parentId.trim().isNotEmpty) {
        throw const Failure(
          FailureCode.validation,
          '转账关联手续费子单不支持单独删除，请编辑或删除原转账单',
        );
      }
    }

    final assets = await _queries.getAssets();
    final assetById = <int, Asset>{for (final a in assets) a.id: a};
    await _ensureRecordTreeNoHiddenAssets(
      existing,
      assetById,
      actionLabel: '删除',
    );

    await _ledger.deleteRecord(commandId: commandId, recordId: recordId);
    return <String, Object?>{'record_id': recordId, 'deleted': true};
  }

  Future<Map<String, Object?>> _toolUpdateNoteInTx(
    Map<String, Object?> args, {
    required String commandId,
  }) async {
    final id = _reqInt(args['id'], 'id');
    final hasTitle = args.containsKey('title');
    final hasContent = args.containsKey('content');
    if (!hasTitle && !hasContent) {
      throw const Failure(
        FailureCode.validation,
        '请至少提供 title 或 content 之一进行修改',
      );
    }
    // Read inside the active SQLite transaction to eliminate Lost Updates!
    final existing = await (db.select(
      db.notes,
    )..where((t) => t.id.equals(id))).getSingleOrNull();
    if (existing == null || existing.trashTime > 0) {
      throw const Failure(FailureCode.validation, '便签不存在或不在活跃列表中');
    }
    final title = hasTitle
        ? _optTextStr(
            args['title'],
            'title',
            maxLength: 100,
            allowNewlines: false,
          )
        : existing.title;
    final content = hasContent
        ? _reqTextStr(
            args['content'],
            'content',
            maxLength: 20000,
            allowNewlines: true,
          )
        : existing.content;
    await _notes.updateNote(
      commandId: commandId,
      id: id,
      title: title,
      content: content,
    );
    return <String, Object?>{'id': id, 'updated': true};
  }

  Future<Map<String, Object?>> _toolTrashNoteInTx(
    Map<String, Object?> args, {
    required String commandId,
  }) async {
    final id = _reqInt(args['id'], 'id');
    final existing = await (db.select(
      db.notes,
    )..where((t) => t.id.equals(id))).getSingleOrNull();
    if (existing == null || existing.trashTime > 0) {
      throw const Failure(FailureCode.validation, '便签不存在或已移入回收站');
    }
    await _notes.moveToTrash(commandId: commandId, id: id);
    return <String, Object?>{'id': id, 'trashed': true};
  }

  Future<Map<String, Object?>> _toolUpsertBudgetInTx(
    Map<String, Object?> args, {
    required String commandId,
  }) async {
    final book = await _resolveBook(_optRefStr(args['book'], 'book'));
    final (normalizedSection, _, _) = await _resolveBudgetPeriod(
      book: book,
      rawSection: _optTextStr(
        args['section'],
        'section',
        maxLength: 32,
        allowNewlines: false,
      ),
    );
    final amount = _parseStrictMoney(args['amount'], fieldName: 'amount');
    final explicitAutoCopy = _optBool(args['auto_copy'], 'auto_copy');
    final explicitForward = _optBool(args['forward'], 'forward');
    if (explicitForward == true && explicitAutoCopy == false) {
      throw const Failure(
        FailureCode.validation,
        '开启结余自动结转（forward=true）时必须同时开启自动复制（auto_copy=true）',
      );
    }

    final catRef = _optRefStr(args['category'], 'category');
    final typeHint = _optTextStr(
      args['budget_type'],
      'budget_type',
      maxLength: 32,
      allowNewlines: false,
    )?.toLowerCase();
    if (typeHint != null &&
        !const <String>{
          'total',
          '0',
          'expense',
          '1',
          'saving',
          '2',
        }.contains(typeHint)) {
      throw Failure(FailureCode.validation, '无效的预算类型参数：$typeHint');
    }

    (bool, bool) resolveFlags(Budget? existingRow) {
      final prevExtra = existingRow == null
          ? null
          : BudgetExtra.fromJson(
              existingRow.extraInfo,
              fallbackAmountMinor: existingRow.amountMinor,
            );
      var nextForward = explicitForward ?? prevExtra?.forward ?? false;
      var nextAutoCopy = explicitAutoCopy ?? prevExtra?.autoCopy ?? false;
      if (explicitAutoCopy == false && explicitForward == null) {
        nextForward = false;
      }
      if (nextForward) {
        nextAutoCopy = true;
      }
      return (nextAutoCopy, nextForward);
    }

    if (catRef == null &&
        (typeHint == null || typeHint == 'total' || typeHint == '0')) {
      final existingTotal =
          await (db.select(db.budgets)..where(
                (t) =>
                    t.bookId.equals(book.id) &
                    t.section.equals(normalizedSection) &
                    t.budgetType.equals(BudgetTypeCode.total) &
                    t.recordCatId.equals(noRef),
              ))
              .getSingleOrNull();
      final (autoCopy, forward) = resolveFlags(existingTotal);
      final budgetId = await _budgets.upsertTotalBudget(
        commandId: commandId,
        bookId: book.id,
        section: normalizedSection,
        amountMinor: amount.storageMinor,
        autoCopy: autoCopy,
        forward: forward,
      );
      return <String, Object?>{
        'budget_id': budgetId,
        'book_id': book.id,
        'section': normalizedSection,
        'budget_type': BudgetTypeCode.total,
        'amount_minor': amount.storageMinor.toString(),
        'amount_decimal': amount.decimal,
        'auto_copy': autoCopy,
        'forward': forward,
      };
    }

    if (catRef == null) {
      throw const Failure(FailureCode.validation, '设置分类预算时必须指定 category');
    }
    if (typeHint == 'total' || typeHint == '0') {
      throw const Failure(
        FailureCode.validation,
        '指定了 category 时不能将 budget_type 设为 total(0)',
      );
    }

    final cats = await _queries.getCategories(book.id);
    final matchedCat = matchCategoryByRef(cats, catRef);
    if (matchedCat == null) {
      throw Failure(FailureCode.validation, '在账本“${book.name}”中找不到分类：$catRef');
    }

    final int budgetType;
    if (typeHint == 'saving' || typeHint == '2') {
      if (matchedCat.type != RecordType.income) {
        throw Failure(
          FailureCode.validation,
          '支出分类“${matchedCat.name}”不能设置为储蓄/收入预算',
        );
      }
      budgetType = BudgetTypeCode.savingCategory;
    } else if (typeHint == 'expense' || typeHint == '1') {
      if (matchedCat.type != RecordType.expense) {
        throw Failure(
          FailureCode.validation,
          '收入分类“${matchedCat.name}”不能设置为支出预算',
        );
      }
      budgetType = BudgetTypeCode.expenseCategory;
    } else {
      budgetType = matchedCat.type == RecordType.income
          ? BudgetTypeCode.savingCategory
          : BudgetTypeCode.expenseCategory;
    }

    final existingCatBudget =
        await (db.select(db.budgets)..where(
              (t) =>
                  t.bookId.equals(book.id) &
                  t.section.equals(normalizedSection) &
                  t.budgetType.equals(budgetType) &
                  t.recordCatId.equals(matchedCat.id),
            ))
            .getSingleOrNull();
    final (autoCopy, forward) = resolveFlags(existingCatBudget);

    final budgetId = await _budgets.upsertCategoryBudget(
      commandId: commandId,
      bookId: book.id,
      section: normalizedSection,
      categoryId: matchedCat.id,
      budgetType: budgetType,
      amountMinor: amount.storageMinor,
      autoCopy: autoCopy,
      forward: forward,
    );
    return <String, Object?>{
      'budget_id': budgetId,
      'book_id': book.id,
      'section': normalizedSection,
      'budget_type': budgetType,
      'category_id': matchedCat.id,
      'category_name': matchedCat.name,
      'amount_minor': amount.storageMinor.toString(),
      'amount_decimal': amount.decimal,
      'auto_copy': autoCopy,
      'forward': forward,
    };
  }

  Future<Map<String, Object?>> _toolDeleteBudgetInTx(
    Map<String, Object?> args, {
    required String commandId,
  }) async {
    final budgetId = _reqInt(args['budget_id'], 'budget_id');
    final existing = await (db.select(
      db.budgets,
    )..where((t) => t.id.equals(budgetId))).getSingleOrNull();
    if (existing == null) {
      throw Failure(FailureCode.validation, '找不到待删除的预算项：$budgetId');
    }
    await _budgets.deleteBudget(commandId: commandId, budgetId: budgetId);
    return <String, Object?>{'budget_id': budgetId, 'deleted': true};
  }

  // ===========================================================================
  // Internal Resolution & Formatting Helpers
  // ===========================================================================

  Future<AccountBook> _resolveBook(String? rawRef) async {
    final books = await _queries.getBooks();
    if (books.isEmpty) {
      throw const Failure(FailureCode.validation, '当前尚无可用账本');
    }
    if (rawRef != null && rawRef.trim().isNotEmpty) {
      final trimmed = rawRef.trim();
      final numId = int.tryParse(trimmed);
      if (numId != null) {
        final byId = books.where((b) => b.id == numId).firstOrNull;
        if (byId != null) return byId;
      }
      final lower = trimmed.toLowerCase();
      final byName = books
          .where((b) => b.name.trim().toLowerCase() == lower)
          .firstOrNull;
      if (byName != null) return byName;
      throw Failure(FailureCode.validation, '找不到账本：$trimmed');
    }
    final activeId = await _queries.getCurrentBookId();
    return books.where((b) => b.id == activeId).firstOrNull ?? books.first;
  }

  List<Asset> _filterAssetsForBook(
    List<Asset> assets,
    List<AssetBook> links,
    int bookId,
  ) {
    final bound = <int, Set<int>>{};
    for (final l in links) {
      bound.putIfAbsent(l.assetId, () => <int>{}).add(l.bookId);
    }
    return <Asset>[
      for (final a in assets)
        if (a.type == AssetType.debt
            ? isDebtVisibleInBook(
                boundBookIds: bound[a.id] ?? const <int>{},
                queryBookId: bookId,
              )
            : (bound[a.id] == null || bound[a.id]!.contains(bookId)))
          a,
    ];
  }

  Asset _matchRequiredAsset({
    required List<Asset> assets,
    required List<AssetBook> links,
    required int bookId,
    required String rawRef,
    required String label,
  }) {
    final matched = matchFundingAssetByRef(
      assets: assets,
      links: links,
      bookId: bookId,
      rawRef: rawRef,
    );
    if (matched == null) {
      throw Failure(FailureCode.validation, '找不到可用$label：$rawRef');
    }
    return matched;
  }

  Future<int> _resolveCategoryForWrite({
    required AccountBook book,
    required int recordType,
    required String? categoryRef,
  }) async {
    if (recordType == RecordType.transfer) return noRef;
    final wantCatType =
        (recordType == RecordType.income ||
            recordType == RecordType.advanceIncome)
        ? RecordType.income
        : RecordType.expense;
    final cats =
        await (db.select(db.recordCategories)
              ..where(
                (t) =>
                    t.accountBookId.equals(book.id) &
                    t.type.equals(wantCatType),
              )
              ..orderBy([
                (t) => OrderingTerm.asc(t.sort),
                (t) => OrderingTerm.asc(t.id),
              ]))
            .get();
    if (categoryRef != null && categoryRef.trim().isNotEmpty) {
      final matched = matchCategoryByRef(cats, categoryRef);
      if (matched == null) {
        throw Failure(
          FailureCode.validation,
          '在账本“${book.name}”中找不到分类：$categoryRef',
        );
      }
      return matched.id;
    }
    final fallback =
        cats.where((c) => !c.isHide).firstOrNull ?? cats.firstOrNull;
    if (fallback == null) {
      throw Failure(FailureCode.validation, '账本“${book.name}”下暂无可用分类');
    }
    return fallback.id;
  }

  Future<List<String>> _resolveTagRefs(Object? rawTags) async {
    if (rawTags == null) return const <String>[];
    final refs = <String>[];
    if (rawTags is List) {
      if (rawTags.length > 50) {
        throw const Failure(FailureCode.validation, '单笔账单关联标签数量不能超过 50 个');
      }
      for (final item in rawTags) {
        if (item == null) continue;
        if (item is! String) {
          throw const Failure(FailureCode.validation, 'tags 数组元素必须为字符串');
        }
        final clean = validateMcpSafeText(
          item,
          fieldName: 'tags',
          maxLength: 64,
          allowEmpty: true,
          allowNewlines: false,
        );
        if (clean.isNotEmpty) refs.add(clean);
      }
    } else if (rawTags is String) {
      final cleanRaw = validateMcpSafeText(
        rawTags,
        fieldName: 'tags',
        maxLength: 512,
        allowEmpty: true,
        allowNewlines: false,
      );
      for (final part in cleanRaw.split(',')) {
        if (part.trim().isNotEmpty) refs.add(part.trim());
      }
    } else {
      throw const Failure(FailureCode.validation, '参数 tags 必须为字符串数组');
    }
    if (refs.isEmpty) return const <String>[];
    final allTags = await db.select(db.tags).get();
    final out = <String>[];
    for (final ref in refs) {
      final lower = ref.toLowerCase();
      final hit =
          allTags.where((t) => t.tagId == ref).firstOrNull ??
          allTags
              .where((t) => !t.hidden && t.name.trim().toLowerCase() == lower)
              .firstOrNull ??
          allTags
              .where((t) => t.name.trim().toLowerCase() == lower)
              .firstOrNull;
      if (hit == null) {
        throw Failure(FailureCode.validation, '找不到标签：$ref');
      }
      if (hit.parent == 1) {
        throw Failure(
          FailureCode.validation,
          '不能直接绑定标签组“${hit.name}”，请选择具体子标签',
        );
      }
      if (!out.contains(hit.tagId)) {
        out.add(hit.tagId);
      }
    }
    return out;
  }

  Future<RecordExtra> _buildWriteCurrencyExtra({
    required int recordType,
    required Money netMoney,
    required Money? discount,
    required Asset? primaryAsset,
    required Asset? secondaryAsset,
    required String explicitPrimaryCurrency,
    Money? fee,
    String? feeCurrency,
    Money? explicitTargetMoney,
  }) async {
    final extra = RecordExtra();
    final primaryCurrency =
        normalizeCurrency(primaryAsset?.currency) ?? explicitPrimaryCurrency;
    final secondaryCurrency =
        normalizeCurrency(secondaryAsset?.currency) ?? baseCurrency;

    if (recordType == RecordType.transfer) {
      final discMinor = discount != null && discount.storageMinor > BigInt.zero
          ? discount.storageMinor
          : BigInt.zero;
      final grossOutMinor = netMoney.storageMinor + discMinor;
      if (explicitTargetMoney != null && primaryCurrency == secondaryCurrency) {
        if (explicitTargetMoney.storageMinor != grossOutMinor) {
          throw const Failure(
            FailureCode.validation,
            'INVALID_ARGUMENT: 同币种转账 target_amount 须等于转出净额加优惠金额',
          );
        }
      }
      if (primaryCurrency == baseCurrency &&
          secondaryCurrency == baseCurrency &&
          discMinor <= BigInt.zero) {
        return extra;
      }
      final currencies = await _queries.getCurrencies();
      final rates = RateTable.usable([
        for (final c in currencies)
          (code: c.code, rateToAnchor: c.rateToAnchor),
      ]);
      if (primaryCurrency != baseCurrency) {
        rates.requireValidRate(primaryCurrency);
      }
      if (secondaryCurrency != baseCurrency) {
        rates.requireValidRate(secondaryCurrency);
      }
      if (fee != null &&
          fee.storageMinor > BigInt.zero &&
          feeCurrency != null &&
          feeCurrency != baseCurrency) {
        rates.convertStrict(fee.storageMinor, feeCurrency, baseCurrency);
      }
      final convertedMinor = explicitTargetMoney != null
          ? explicitTargetMoney.storageMinor
          : (primaryCurrency == secondaryCurrency
                ? grossOutMinor
                : rates.convertStrict(
                    grossOutMinor,
                    primaryCurrency,
                    secondaryCurrency,
                  ));
      if (grossOutMinor > BigInt.zero && convertedMinor <= BigInt.zero) {
        throw const Failure(
          FailureCode.validation,
          '跨币种折算后入账金额过小（0.00），请调整金额或汇率',
        );
      }
      if (convertedMinor > maxKeypadAmountMinor) {
        throw const Failure(FailureCode.validation, '折算后目标金额超出上限');
      }
      extra.currency = transferSnapshot(
        source: primaryCurrency,
        actualOutMinor: netMoney.storageMinor,
        target: secondaryCurrency,
        targetInMinor: convertedMinor,
        discountMinor: discMinor,
        rates: rates,
        strict: true,
      );
      return extra;
    }

    if (primaryCurrency != baseCurrency) {
      final currencies = await _queries.getCurrencies();
      final rates = RateTable.usable([
        for (final c in currencies)
          (code: c.code, rateToAnchor: c.rateToAnchor),
      ]);
      rates.requireValidRate(primaryCurrency);
      if (netMoney.storageMinor > BigInt.zero) {
        rates.convertStrict(
          netMoney.storageMinor,
          primaryCurrency,
          baseCurrency,
        );
      }
      final discMinor =
          (recordType == RecordType.expense ||
                  recordType == RecordType.income) &&
              discount != null &&
              discount.storageMinor > BigInt.zero
          ? discount.storageMinor
          : null;
      final grossMinor = netMoney.storageMinor + (discMinor ?? BigInt.zero);
      extra.currency = billSnapshot(
        source: primaryCurrency,
        sourceMinor: grossMinor,
        account: primaryCurrency,
        assetMinor: netMoney.storageMinor,
        discountMinor: discMinor,
        rates: rates,
        strict: true,
      );
    }
    return extra;
  }

  Future<(String, BillingPeriod, BudgetMode)> _resolveBudgetPeriod({
    required AccountBook book,
    required String? rawSection,
  }) async {
    if (rawSection != null && rawSection.trim().isNotEmpty) {
      final trimmed = rawSection.trim();
      final monthMatch = RegExp(r'^(\d{4})-(\d{1,2})$').firstMatch(trimmed);
      if (monthMatch != null) {
        final y = int.parse(monthMatch.group(1)!);
        final m = int.parse(monthMatch.group(2)!);
        if (y < 1970 || y > 2200 || m < 1 || m > 12) {
          throw Failure(FailureCode.validation, '无效的预算月份：$trimmed');
        }
        final period = BillingPeriod.starting(y, m, book.startDay);
        return (period.monthlySection, period, BudgetMode.monthly);
      }
      final yearMatch = RegExp(r'^(\d{4})$').firstMatch(trimmed);
      if (yearMatch != null) {
        final y = int.parse(yearMatch.group(1)!);
        if (y < 1970 || y > 2200) {
          throw Failure(FailureCode.validation, '无效的预算年份：$trimmed');
        }
        final period = BillingPeriod.year(y, book.startDay);
        return (period.yearlySection, period, BudgetMode.yearly);
      }
      throw Failure(
        FailureCode.validation,
        '预算周期格式须为 "YYYY-M"（月度）或 "YYYY"（年度），收到：$trimmed',
      );
    }

    final modePref = await (db.select(
      db.preferences,
    )..where((t) => t.key.equals('budget_mode_${book.id}'))).getSingleOrNull();
    final mode = BudgetMode.fromInt(int.tryParse(modePref?.value ?? ''));
    final nowDt = DateTime.fromMillisecondsSinceEpoch(db.nowMs()).toLocal();
    if (mode == BudgetMode.yearly) {
      final period = BillingPeriod.containingYear(nowDt, book.startDay);
      return (period.yearlySection, period, BudgetMode.yearly);
    }
    final period = BillingPeriod.containing(nowDt, book.startDay);
    return (period.monthlySection, period, BudgetMode.monthly);
  }

  Map<String, Object?> _serializeAssetOverview(
    AssetOverview overview, {
    required bool hideMoney,
  }) {
    if (hideMoney) {
      return <String, Object?>{
        'currency': baseCurrency,
        'money_hidden': true,
        'net_worth_minor': null,
        'net_worth_decimal': '***',
        'total_assets_minor': null,
        'total_assets_decimal': '***',
        'total_liabilities_minor': null,
        'total_liabilities_decimal': '***',
        'uncredited_installment_minor': null,
        'uncredited_installment_decimal': '***',
        'missing_rates': overview.missingRates.toList()..sort(),
      };
    }
    return <String, Object?>{
      'currency': baseCurrency,
      'net_worth_minor': overview.netAsset.toString(),
      'net_worth_decimal': Money.minor(overview.netAsset).decimal,
      'total_assets_minor': overview.totalAsset.toString(),
      'total_assets_decimal': Money.minor(overview.totalAsset).decimal,
      'total_liabilities_minor': overview.totalLiabilities.toString(),
      'total_liabilities_decimal': Money.minor(
        overview.totalLiabilities,
      ).decimal,
      'uncredited_installment_minor': overview.totalInstallment.toString(),
      'uncredited_installment_decimal': Money.minor(
        overview.totalInstallment,
      ).decimal,
      'missing_rates': overview.missingRates.toList()..sort(),
    };
  }

  Map<String, Object?> _serializeAsset(Asset a, {required bool hideMoney}) {
    final code = normalizeCurrency(a.currency) ?? baseCurrency;
    final categoryKind = switch (a.type) {
      AssetType.credit => 'credit',
      AssetType.debt =>
        a.subType == AssetType.debtBorrow ? 'debt_borrow' : 'debt_lend',
      _ => 'funding',
    };
    final counted = a.type == AssetType.debt
        ? a.isEffectiveAsset == 0
        : a.isEffectiveAsset == 1;
    final statusName = switch (a.status) {
      AssetStatus.hidden => 'hidden',
      AssetStatus.settled => 'settled',
      _ => 'active',
    };
    final uncreditedInst = a.type == AssetType.credit
        ? uncreditedInstallment(a.creditInfo)
        : null;
    var isDepositDebt = false;
    if (a.type == AssetType.debt &&
        a.subType == AssetType.debtLend &&
        a.loanInfo != null &&
        a.loanInfo!.trim().isNotEmpty) {
      try {
        isDepositDebt = LoanInfo.parse(a.loanInfo).isDeposit;
      } on Failure {
        isDepositDebt = false;
      }
    }
    return <String, Object?>{
      'id': a.id,
      'name': a.name,
      'kind': categoryKind,
      if (a.type == AssetType.debt) 'is_deposit': isDepositDebt,
      'type': a.type,
      'sub_type': a.subType,
      'status': statusName,
      'currency': code,
      if (hideMoney) 'money_hidden': true,
      'balance_minor': hideMoney ? null : a.balanceMinor.toString(),
      'decimal': hideMoney ? '***' : Money.minor(a.balanceMinor, code).decimal,
      'balance_decimal': hideMoney
          ? '***'
          : Money.minor(a.balanceMinor, code).decimal,
      if (a.type == AssetType.credit) ...<String, Object?>{
        'credit_limit_minor': hideMoney ? null : a.initMoneyMinor.toString(),
        'credit_limit_decimal': hideMoney
            ? '***'
            : Money.minor(a.initMoneyMinor, code).decimal,
        'uncredited_installment_minor': hideMoney
            ? null
            : uncreditedInst!.toString(),
        'uncredited_installment_decimal': hideMoney
            ? '***'
            : Money.minor(uncreditedInst!, code).decimal,
      },
      'counted_in_net_worth': counted,
      'group_name': a.groupName,
      'remark': a.remark,
    };
  }

  /// Resolves the exact currency in which `r.moneyMinor` is denominated across
  /// all 18 `RecordType`s (`effects.dart` / `ledger-catalog.md` §1).
  String _resolveRecordPrimaryCurrency(
    LedgerRecord r,
    Map<int, Asset> assetById,
  ) {
    final rawSnap = RecordExtra.parse(r.extraInfo).currency;
    final snap = (rawSnap != null && rawSnap.isValid) ? rawSnap : null;

    switch (r.type) {
      case RecordType.transfer:
        // Transfer `moneyMinor` is denominated in the outgoing source currency!
        return normalizeCurrency(snap?.sourceCode) ??
            normalizeCurrency(assetById[r.fromAssetId]?.currency) ??
            normalizeCurrency(snap?.assetCode) ??
            baseCurrency;

      case RecordType.reimbursable:
        final aid = effectiveReimburseAssetId(r.fromAssetId, r.assetId);
        return normalizeCurrency(snap?.assetCode) ??
            normalizeCurrency(assetById[aid]?.currency) ??
            normalizeCurrency(snap?.sourceCode) ??
            baseCurrency;

      case RecordType.balanceAdjust:
        final aid = r.fromAssetId != noRef ? r.fromAssetId : r.assetId;
        return normalizeCurrency(snap?.assetCode) ??
            normalizeCurrency(snap?.sourceCode) ??
            normalizeCurrency(assetById[aid]?.currency) ??
            baseCurrency;

      case RecordType.borrowIn:
      case RecordType.collect:
        // `moneyMinor` on debt principal bills is denominated in the funding
        // account currency (`snap.assetCode` / `toAssetId`).
        return normalizeCurrency(snap?.assetCode) ??
            (r.toAssetId != noRef
                ? normalizeCurrency(assetById[r.toAssetId]?.currency)
                : null) ??
            normalizeCurrency(snap?.sourceCode) ??
            (r.fromAssetId != noRef
                ? normalizeCurrency(assetById[r.fromAssetId]?.currency)
                : null) ??
            (r.assetId != noRef
                ? normalizeCurrency(assetById[r.assetId]?.currency)
                : null) ??
            baseCurrency;

      case RecordType.lendOut:
      case RecordType.repay:
        // `moneyMinor` and `discountMinor` are denominated in the funding
        // account currency (`snap.assetCode` / `fromAssetId`).
        return normalizeCurrency(snap?.assetCode) ??
            (r.fromAssetId != noRef
                ? normalizeCurrency(assetById[r.fromAssetId]?.currency)
                : null) ??
            normalizeCurrency(snap?.sourceCode) ??
            (r.toAssetId != noRef
                ? normalizeCurrency(assetById[r.toAssetId]?.currency)
                : null) ??
            (r.assetId != noRef
                ? normalizeCurrency(assetById[r.assetId]?.currency)
                : null) ??
            baseCurrency;

      case RecordType.debtInterest:
        final aid = r.subType == RecordDirection.income
            ? (r.toAssetId != noRef ? r.toAssetId : r.fromAssetId)
            : (r.fromAssetId != noRef ? r.fromAssetId : r.toAssetId);
        final effAid = aid != noRef ? aid : r.assetId;
        return normalizeCurrency(snap?.assetCode) ??
            normalizeCurrency(snap?.sourceCode) ??
            normalizeCurrency(assetById[effAid]?.currency) ??
            baseCurrency;

      default:
        return normalizeCurrency(snap?.assetCode) ??
            normalizeCurrency(assetById[r.assetId]?.currency) ??
            normalizeCurrency(snap?.sourceCode) ??
            baseCurrency;
    }
  }

  List<int> _depositDeductionHostAssetIds(
    String recordId,
    Map<int, Asset>? assetById,
  ) {
    final trimmed = recordId.trim();
    if (assetById == null || trimmed.isEmpty) return const <int>[];
    final hostIds = <int>[];
    for (final a in assetById.values) {
      if (a.type != AssetType.debt) continue;
      final raw = a.loanInfo;
      if (raw == null || raw.isEmpty) continue;
      try {
        if (LoanInfo.parse(raw).referencesDeductionRecord(trimmed)) {
          hostIds.add(a.id);
        }
      } on Failure {
        continue;
      }
    }
    return hostIds;
  }

  bool _isRecordMoneyMasked(
    LedgerRecord r,
    AppSettings settings,
    AssetListDisplayPrefs displayPrefs, {
    Map<int, Asset>? assetById,
    Set<String> extraMaskedRecordIds = const <String>{},
  }) {
    if (settings.hideAssetMoney) return true;
    if (extraMaskedRecordIds.contains(r.recordId)) return true;
    final hiddenIds = displayPrefs.hiddenAmountAssetIds;
    bool isMaskedAsset(int aid) {
      if (aid == noRef) return false;
      if (hiddenIds.contains(aid)) return true;
      if (assetById != null && assetById[aid]?.status == AssetStatus.hidden) {
        return true;
      }
      return false;
    }

    if (isMaskedAsset(r.assetId) ||
        isMaskedAsset(r.fromAssetId) ||
        isMaskedAsset(r.toAssetId)) {
      return true;
    }
    if (assetById != null) {
      if (_depositDeductionHostAssetIds(
        r.recordId,
        assetById,
      ).any(isMaskedAsset)) {
        return true;
      }
      final rawRel = r.relInfo;
      if (rawRel != null && rawRel.isNotEmpty) {
        try {
          final rel = RecordRelations.parse(rawRel);
          final rfOrigin = rel.refunds?.originId;
          if (rfOrigin != null &&
              _depositDeductionHostAssetIds(
                rfOrigin,
                assetById,
              ).any(isMaskedAsset)) {
            return true;
          }
          final riOrigin = rel.reimbursements?.originId;
          if (riOrigin != null &&
              _depositDeductionHostAssetIds(
                riOrigin,
                assetById,
              ).any(isMaskedAsset)) {
            return true;
          }
        } on Failure {
          // Ignore malformed rel_info during fallback masking check.
        }
      }
    }
    return false;
  }

  Future<Set<String>> _collectLinkedRecordIdsForAssets(
    List<int> sortedAssetIds,
  ) async {
    if (sortedAssetIds.isEmpty) return const <String>{};
    final ph = List<String>.filled(sortedAssetIds.length, '?').join(',');
    final vars = <Variable>[
      for (var rep = 0; rep < 3; rep++)
        for (final aid in sortedAssetIds) Variable.withInt(aid),
    ];
    final rows = await db
        .customSelect(
          'SELECT record_id, type, rel_info, extra_info FROM record '
          'WHERE asset_id IN ($ph) OR from_asset_id IN ($ph) OR to_asset_id IN ($ph)',
          variables: vars,
        )
        .get();
    final out = <String>{};
    final advanceOriginIds = <String>{};
    final transferParentIds = <String>{};
    for (final row in rows) {
      final recId = row.read<String>('record_id');
      final recType = row.read<int>('type');
      out.add(recId);
      if (recType == RecordType.advanceIncome ||
          recType == RecordType.advanceExpense) {
        advanceOriginIds.add(recId);
      } else if (recType == RecordType.transfer) {
        transferParentIds.add(recId);
      }
      final rawRel = row.read<String?>('rel_info');
      if (rawRel != null && rawRel.isNotEmpty) {
        try {
          final rel = RecordRelations.parse(rawRel);
          if (rel.refunds?.originId case final oid?
              when oid.trim().isNotEmpty) {
            out.add(oid.trim());
          }
          if (rel.reimbursements?.originId case final oid?
              when oid.trim().isNotEmpty) {
            out.add(oid.trim());
          }
          if (rel.transferFee?.parentId case final pid?
              when pid.trim().isNotEmpty) {
            out.add(pid.trim());
          }
          for (final c in rel.refunds?.children ?? const <LinkedBill>[]) {
            if (c.billId.trim().isNotEmpty) out.add(c.billId.trim());
          }
          for (final c
              in rel.reimbursements?.children ?? const <LinkedBill>[]) {
            if (c.billId.trim().isNotEmpty) out.add(c.billId.trim());
          }
        } on Failure {}
      }
      final rawExtra = row.read<String?>('extra_info');
      if (rawExtra != null && rawExtra.isNotEmpty) {
        try {
          final extra = RecordExtra.parse(rawExtra);
          final adbiOrigin = extra.raw['adbi_origin_id'];
          if (adbiOrigin is String && adbiOrigin.trim().isNotEmpty) {
            out.add(adbiOrigin.trim());
          }
          final adbiSettled = extra.raw['adbi_settled_id'];
          if (adbiSettled is String && adbiSettled.trim().isNotEmpty) {
            out.add(adbiSettled.trim());
          }
        } on Failure {}
      }
    }
    for (final oid in advanceOriginIds) {
      final advChildren = await findAdvanceSettlementChildIds(db, oid);
      out.addAll(advChildren);
    }
    final debtRows = await db
        .customSelect(
          'SELECT loan_info FROM asset WHERE type = ? AND id IN ($ph) '
          "AND loan_info IS NOT NULL AND TRIM(loan_info) != ''",
          variables: [
            Variable.withInt(AssetType.debt),
            for (final aid in sortedAssetIds) Variable.withInt(aid),
          ],
        )
        .get();
    final dedIds = <String>{};
    for (final dRow in debtRows) {
      try {
        final allDedIds = LoanInfo.parse(
          dRow.read<String?>('loan_info'),
        ).allDeductionRecordIds;
        for (final dedRid in allDedIds) {
          if (dedRid.isNotEmpty) {
            dedIds.add(dedRid);
            out.add(dedRid);
          }
        }
      } on Failure {}
    }
    if (dedIds.isNotEmpty) {
      final dedRecRows = await (db.select(
        db.records,
      )..where((t) => t.recordId.isIn(dedIds))).get();
      for (final dedRec in dedRecRows) {
        final rawRel = dedRec.relInfo;
        if (rawRel == null || rawRel.isEmpty) continue;
        try {
          final rel = RecordRelations.parse(rawRel);
          for (final c in rel.refunds?.children ?? const <LinkedBill>[]) {
            if (c.billId.trim().isNotEmpty) out.add(c.billId.trim());
          }
          for (final c
              in rel.reimbursements?.children ?? const <LinkedBill>[]) {
            if (c.billId.trim().isNotEmpty) out.add(c.billId.trim());
          }
        } on Failure {}
      }
    }
    for (final pid in transferParentIds) {
      final feeChild = await _queries.feeChildOf(pid);
      if (feeChild != null) out.add(feeChild.recordId);
    }
    return out;
  }

  Map<String, Object?> _serializeRecordSummary(
    LedgerRecord r, {
    required Map<int, AccountBook> bookById,
    required Map<int, RecordCategory> catById,
    required Map<int, Asset> assetById,
    required List<String> tagIds,
    required Map<String, Tag> tagById,
    bool hideMoney = false,
  }) {
    final rawSnap = RecordExtra.parse(r.extraInfo).currency;
    final snap = (rawSnap != null && rawSnap.isValid) ? rawSnap : null;
    final currency = _resolveRecordPrimaryCurrency(r, assetById);
    final discountCurrency =
        (r.type == RecordType.transfer || r.type == RecordType.repay)
        ? currency
        : (normalizeCurrency(snap?.sourceCode) ?? currency);
    final targetCurrency = r.type == RecordType.transfer
        ? (normalizeCurrency(snap?.assetCode) ??
              normalizeCurrency(assetById[r.toAssetId]?.currency) ??
              currency)
        : null;
    final targetMinor = r.type == RecordType.transfer
        ? (snap?.assetNet ??
              (r.moneyMinor +
                  (r.discountMinor != null && r.discountMinor! > BigInt.zero
                      ? r.discountMinor!
                      : BigInt.zero)))
        : null;

    final assetObj = r.assetId == noRef ? null : assetById[r.assetId];
    final fromObj = r.fromAssetId == noRef ? null : assetById[r.fromAssetId];
    final toObj = r.toAssetId == noRef ? null : assetById[r.toAssetId];

    return <String, Object?>{
      'record_id': r.recordId,
      'book_id': r.accountBookId,
      'book_name': bookById[r.accountBookId]?.name,
      'type': r.type,
      'type_name': RecordType.names[r.type] ?? '${r.type}',
      if (hideMoney) 'money_hidden': true,
      'money_minor': hideMoney ? null : r.moneyMinor.toString(),
      'decimal': hideMoney
          ? '***'
          : Money.minor(r.moneyMinor, currency).decimal,
      'money_decimal': hideMoney
          ? '***'
          : Money.minor(r.moneyMinor, currency).decimal,
      'discount_minor': hideMoney ? null : r.discountMinor?.toString(),
      'discount_decimal': r.discountMinor == null
          ? null
          : (hideMoney
                ? '***'
                : Money.minor(r.discountMinor!, discountCurrency).decimal),
      if (r.discountMinor != null && discountCurrency != currency)
        'discount_currency': discountCurrency,
      'currency': currency,
      if (targetCurrency != null &&
          targetMinor != null &&
          (targetCurrency != currency ||
              targetMinor != r.moneyMinor)) ...<String, Object?>{
        'target_currency': targetCurrency,
        'target_money_minor': hideMoney ? null : targetMinor.toString(),
        'target_money_decimal': hideMoney
            ? '***'
            : Money.minor(targetMinor, targetCurrency).decimal,
      },
      'category_id': r.recordCatId == noRef ? null : r.recordCatId,
      'category_name': r.recordCatId == noRef
          ? null
          : _categoryPathLabel(r.recordCatId, catById),
      'asset_id': (r.assetId == noRef || assetObj?.status == AssetStatus.hidden)
          ? null
          : r.assetId,
      'asset_name': assetObj?.name,
      'from_asset_id':
          (r.fromAssetId == noRef || fromObj?.status == AssetStatus.hidden)
          ? null
          : r.fromAssetId,
      'from_asset_name': fromObj?.name,
      'to_asset_id':
          (r.toAssetId == noRef || toObj?.status == AssetStatus.hidden)
          ? null
          : r.toAssetId,
      'to_asset_name': toObj?.name,
      'record_time_ms': r.recordTime,
      'record_time': _formatEpochMs(r.recordTime),
      'remark': r.remark,
      'exclude_budget': r.excludeBudget,
      'exclude_ex_in': r.excludeExIn,
      'tags': <Object>[
        for (final tid in tagIds)
          <String, Object?>{'tag_id': tid, 'name': tagById[tid]?.name ?? tid},
      ],
    };
  }

  String _categoryPathLabel(int catId, Map<int, RecordCategory> catById) {
    final cat = catById[catId];
    if (cat == null) return '';
    if (cat.parentCatId != noRef) {
      final parent = catById[cat.parentCatId];
      if (parent != null) return '${parent.name}>${cat.name}';
    }
    return cat.name;
  }

  String? _parseOptionalCommandId(Object? raw) {
    if (raw == null) return null;
    if (raw is! String) {
      throw const Failure(FailureCode.validation, '参数 command_id 必须为字符串');
    }
    final cleaned = validateMcpSafeText(
      raw,
      fieldName: 'command_id',
      maxLength: 128,
      allowEmpty: true,
      allowNewlines: false,
    );
    return cleaned.isEmpty ? null : cleaned;
  }

  Future<void> _syncWidgetBestEffort() async {
    try {
      final explicit = _widgetService;
      if (explicit != null) {
        await explicit.syncToPlatform();
        return;
      }
      final fallback = WidgetSnapshotService(db);
      if (fallback.capability.state == CapabilityState.available) {
        await fallback.syncToPlatform();
      }
    } on Object {
      // Widget refresh is best-effort.
    }
  }

  BigInt _baseAbsMinorForFilter(
    LedgerRecord r,
    Map<int, Asset> assetById,
    RateTable rates,
  ) {
    final snap = RecordExtra.parse(r.extraInfo).currency;
    if (snap != null && snap.isValid && snap.baseAmount != null) {
      return snap.baseAmount!.abs();
    }
    final code = _resolveRecordPrimaryCurrency(r, assetById);
    if (code == baseCurrency || !rates.hasValidPositiveRate(code)) {
      return r.moneyMinor.abs();
    }
    return rates.convert(r.moneyMinor.abs(), code, baseCurrency);
  }

  Money _parseStrictMoney(
    Object? raw, {
    required String fieldName,
    String currency = baseCurrency,
  }) {
    if (raw == null) {
      throw Failure(FailureCode.validation, '缺少金额参数：$fieldName');
    }
    if (raw is! String && raw is! int && raw is! double) {
      throw Failure(FailureCode.validation, '金额参数 $fieldName 格式无效');
    }
    if (raw is double && !raw.isFinite) {
      throw Failure(FailureCode.validation, '金额参数 $fieldName 格式无效');
    }
    final text = validateMcpSafeText(
      '$raw',
      fieldName: fieldName,
      maxLength: 32,
      allowEmpty: false,
      allowNewlines: false,
    ).replaceAll(',', '');
    final parsed = Money.parse(text, currency: currency);
    if (parsed.isNegative) {
      throw Failure(FailureCode.validation, '金额参数 $fieldName 不能为负数');
    }
    if (parsed.storageMinor > maxKeypadAmountMinor) {
      throw Failure(
        FailureCode.validation,
        '金额参数 $fieldName 不能超过 88888888888.00',
      );
    }
    return parsed;
  }

  Money _parseSignedNonZeroMoney(
    Object? raw, {
    required String fieldName,
    String currency = baseCurrency,
  }) {
    if (raw == null) {
      throw Failure(FailureCode.validation, '缺少金额参数：$fieldName');
    }
    final rawText = _optMoneyInputStr(raw, fieldName);
    if (rawText == null) {
      throw Failure(FailureCode.validation, '缺少金额参数：$fieldName');
    }
    var text = rawText.trim().replaceAll(',', '');
    if (text.startsWith('+')) {
      text = text.substring(1).trim();
      if (text.isEmpty || text.startsWith('+') || text.startsWith('-')) {
        throw Failure(FailureCode.validation, '金额参数 $fieldName 格式无效');
      }
    }
    final parsed = Money.parse(text, currency: currency);
    if (parsed.storageMinor == BigInt.zero) {
      throw const Failure(FailureCode.validation, '变更差额不能为 0，若无需此次平账可直接删除该记录');
    }
    if (parsed.storageMinor.abs() > maxKeypadAmountMinor) {
      throw Failure(
        FailureCode.validation,
        '金额参数 $fieldName 不能超过 88888888888.00',
      );
    }
    return parsed;
  }

  BigInt? _parseOptionalMoneyMinor(Object? raw, {required String fieldName}) {
    final s = _optMoneyInputStr(raw, fieldName);
    if (s == null) return null;
    final parsed = _parseStrictMoney(s, fieldName: fieldName);
    return parsed.storageMinor;
  }

  String? _optMoneyInputStr(Object? raw, String fieldName) {
    if (raw == null) return null;
    if (raw is int) return '$raw';
    if (raw is double && raw.isFinite) return '$raw';
    if (raw is String) {
      final clean = validateMcpSafeText(
        raw,
        fieldName: fieldName,
        maxLength: 32,
        allowEmpty: true,
        allowNewlines: false,
      );
      return clean.isEmpty ? null : clean;
    }
    throw Failure(FailureCode.validation, '金额参数 $fieldName 格式无效');
  }

  int _parseCreateRecordType(Object? raw) {
    if (raw == null) return RecordType.expense;
    final s = _optRefStr(raw, 'type');
    if (s == null) return RecordType.expense;
    final parsed = _parseQueryRecordType(s);
    if (parsed == null || !_editableRecordTypes.contains(parsed)) {
      throw Failure(FailureCode.validation, '不支持创建或编辑该账单类型：$s');
    }
    return parsed;
  }

  /// Parses all 18 `RecordType`s and rejects unknown non-empty filter values!
  int? _parseQueryRecordType(Object? raw) {
    if (raw == null) return null;
    final s = _optRefStr(raw, 'type');
    if (s == null) return null;
    final lower = s.toLowerCase();
    final numCode = int.tryParse(lower);
    if (numCode != null) {
      if (RecordType.names.containsKey(numCode)) return numCode;
      throw Failure(FailureCode.validation, '无效的账单类型编码：$s');
    }
    final mapped = switch (lower) {
      'expense' || '支出' => RecordType.expense,
      'income' || '收入' => RecordType.income,
      'transfer' || '转账' => RecordType.transfer,
      'reimbursable' ||
      'reimburse' ||
      '报销' ||
      '报销支出' => RecordType.reimbursable,
      'balance_adjust' ||
      'balanceadjust' ||
      '余额变更' ||
      '平账' => RecordType.balanceAdjust,
      'borrow_in' || 'borrowin' || '借入' => RecordType.borrowIn,
      'lend_out' || 'lendout' || '借出' => RecordType.lendOut,
      'repay' || '还款' => RecordType.repay,
      'collect' || '收款' => RecordType.collect,
      'advance_income' || 'advanceincome' || '预收' => RecordType.advanceIncome,
      'debt_interest' || 'debtinterest' || '借贷利息' => RecordType.debtInterest,
      'reimburse_diff' || 'reimbursediff' || '报销差额' => RecordType.reimburseDiff,
      'fee' || '手续费' => RecordType.fee,
      'bill_installment' ||
      'billinstallment' ||
      '账单分期' => RecordType.billInstallment,
      'installment_principal' ||
      'installmentprincipal' ||
      '分期本金' => RecordType.installmentPrincipal,
      'reimburse_receipt' ||
      'reimbursereceipt' ||
      '报销收款' => RecordType.reimburseReceipt,
      'advance_expense' ||
      'advanceexpense' ||
      '预支' => RecordType.advanceExpense,
      'deposit_interest' ||
      'depositinterest' ||
      '定存收益' => RecordType.depositInterest,
      _ => null,
    };
    if (mapped == null) {
      throw Failure(FailureCode.validation, '未知的账单类型参数：$s');
    }
    return mapped;
  }

  int _normalizeNumericEpochInput(int raw, {required String fieldName}) {
    if (raw < 0) {
      throw Failure(FailureCode.validation, '时间参数 $fieldName 不能为负数');
    }
    // 10-digit Unix seconds (`1973-03-03` .. `5138-11-16`, or `0` for `1970-01-01`)
    final int ms;
    if (raw == 0) {
      ms = 0;
    } else if (raw >= 100000000 && raw < 100000000000) {
      ms = raw * 1000;
    } else if (raw >= 100000000000) {
      ms = raw;
    } else {
      throw Failure(
        FailureCode.validation,
        '时间参数 $fieldName 格式无效（请传毫秒时间戳或 YYYY-MM-DD 日期）',
      );
    }
    return validateMcpEpochMs(ms, fieldName: fieldName);
  }

  int _parseTimestampOrNow(Object? raw, {String fieldName = 'record_time'}) {
    if (raw == null) return db.nowMs();
    if (raw is int) {
      return _normalizeNumericEpochInput(raw, fieldName: fieldName);
    }
    if (raw is! String) {
      throw Failure(FailureCode.validation, '时间参数 $fieldName 格式无效');
    }
    final s = validateMcpSafeText(
      raw,
      fieldName: fieldName,
      maxLength: 64,
      allowEmpty: true,
      allowNewlines: false,
    );
    if (s.isEmpty) return db.nowMs();
    if (RegExp(r'^-?\d+$').hasMatch(s)) {
      final n = int.tryParse(s);
      if (n == null) {
        throw Failure(FailureCode.validation, '时间参数 $fieldName 超出有效范围');
      }
      return _normalizeNumericEpochInput(n, fieldName: fieldName);
    }
    final dateOnly = RegExp(r'^(\d{4})-(\d{1,2})-(\d{1,2})$').firstMatch(s);
    if (dateOnly != null) {
      return buildStrictLocalDateTime(
        year: int.parse(dateOnly.group(1)!),
        month: int.parse(dateOnly.group(2)!),
        day: int.parse(dateOnly.group(3)!),
        rawText: s,
      ).millisecondsSinceEpoch;
    }
    final localDt = RegExp(
      r'^(\d{4})-(\d{1,2})-(\d{1,2})[ T](\d{1,2}):(\d{2})(?::(\d{2}))?$',
    ).firstMatch(s);
    if (localDt != null) {
      return buildStrictLocalDateTime(
        year: int.parse(localDt.group(1)!),
        month: int.parse(localDt.group(2)!),
        day: int.parse(localDt.group(3)!),
        hour: int.parse(localDt.group(4)!),
        minute: int.parse(localDt.group(5)!),
        second: localDt.group(6) == null ? 0 : int.parse(localDt.group(6)!),
        rawText: s,
      ).millisecondsSinceEpoch;
    }
    // Validate calendar prefix on ISO-8601 strings so `2026-02-30T12:00:00Z` is rejected!
    final isoPrefix = RegExp(r'^(\d{4})-(\d{2})-(\d{2})[Tt ]').firstMatch(s);
    if (isoPrefix != null) {
      buildStrictLocalDateTime(
        year: int.parse(isoPrefix.group(1)!),
        month: int.parse(isoPrefix.group(2)!),
        day: int.parse(isoPrefix.group(3)!),
        rawText: s,
      );
    }
    final iso = DateTime.tryParse(s);
    if (iso != null) {
      return validateMcpEpochMs(
        iso.toLocal().millisecondsSinceEpoch,
        fieldName: fieldName,
      );
    }
    throw Failure(FailureCode.validation, '无法解析时间参数：$s');
  }

  int? _parseFilterDateBound(
    Object? raw, {
    required String fieldName,
    required bool isEndOfDay,
  }) {
    if (raw == null) return null;
    if (raw is int) {
      return _normalizeNumericEpochInput(raw, fieldName: fieldName);
    }
    if (raw is! String) {
      throw Failure(FailureCode.validation, '日期参数 $fieldName 格式无效');
    }
    final s = validateMcpSafeText(
      raw,
      fieldName: fieldName,
      maxLength: 64,
      allowEmpty: true,
      allowNewlines: false,
    );
    if (s.isEmpty) return null;
    if (RegExp(r'^-?\d+$').hasMatch(s)) {
      final n = int.tryParse(s);
      if (n == null) {
        throw Failure(FailureCode.validation, '日期参数 $fieldName 超出有效范围');
      }
      return _normalizeNumericEpochInput(n, fieldName: fieldName);
    }
    final dateOnly = RegExp(r'^(\d{4})-(\d{1,2})-(\d{1,2})$').firstMatch(s);
    if (dateOnly != null) {
      final y = int.parse(dateOnly.group(1)!);
      final m = int.parse(dateOnly.group(2)!);
      final d = int.parse(dateOnly.group(3)!);
      return isEndOfDay
          ? buildStrictLocalDateTime(
              year: y,
              month: m,
              day: d,
              hour: 23,
              minute: 59,
              second: 59,
              millisecond: 999,
              rawText: s,
            ).millisecondsSinceEpoch
          : buildStrictLocalDateTime(
              year: y,
              month: m,
              day: d,
              rawText: s,
            ).millisecondsSinceEpoch;
    }
    return _parseTimestampOrNow(s, fieldName: fieldName);
  }

  String _reqRawString(Object? v, String fieldName) {
    if (v == null) {
      throw Failure(FailureCode.validation, '缺少必填参数：$fieldName');
    }
    if (v is! String) {
      throw Failure(FailureCode.validation, '参数 $fieldName 必须为字符串');
    }
    return v;
  }

  String? _optTextStr(
    Object? v,
    String fieldName, {
    required int maxLength,
    required bool allowNewlines,
  }) {
    if (v == null) return null;
    if (v is! String) {
      throw Failure(FailureCode.validation, '参数 $fieldName 必须为字符串');
    }
    final cleaned = validateMcpSafeText(
      v,
      fieldName: fieldName,
      maxLength: maxLength,
      allowEmpty: true,
      allowNewlines: allowNewlines,
    );
    return cleaned.isEmpty ? null : cleaned;
  }

  String _reqTextStr(
    Object? v,
    String fieldName, {
    required int maxLength,
    required bool allowNewlines,
  }) {
    final s = _optTextStr(
      v,
      fieldName,
      maxLength: maxLength,
      allowNewlines: allowNewlines,
    );
    if (s == null) {
      throw Failure(FailureCode.validation, '缺少必填参数：$fieldName');
    }
    return s;
  }

  /// Parses an optional ID-or-name reference (accepts `String` or `int`,
  /// rejecting `double`, `bool`, `List`, and `Map`!).
  String? _optRefStr(Object? v, String fieldName, {int maxLength = 256}) {
    if (v == null) return null;
    if (v is int) return '$v';
    if (v is! String) {
      throw Failure(FailureCode.validation, '参数 $fieldName 必须为字符串或整数标识');
    }
    final cleaned = validateMcpSafeText(
      v,
      fieldName: fieldName,
      maxLength: maxLength,
      allowEmpty: true,
      allowNewlines: false,
    );
    return cleaned.isEmpty ? null : cleaned;
  }

  /// Strictly parses an optional integer, rejecting floats (`3.9`), booleans,
  /// objects, and non-numeric strings instead of silently truncating!
  int? _optInt(Object? v, String fieldName) {
    if (v == null) return null;
    if (v is int) return v;
    if (v is String) {
      final trimmed = v.trim();
      if (trimmed.isEmpty) return null;
      if (RegExp(r'^-?\d+$').hasMatch(trimmed)) {
        final parsed = int.tryParse(trimmed);
        if (parsed != null) return parsed;
      }
      throw Failure(FailureCode.validation, '参数 $fieldName 必须为整数');
    }
    throw Failure(FailureCode.validation, '参数 $fieldName 必须为整数');
  }

  int _reqInt(Object? v, String name) {
    final parsed = _optInt(v, name);
    if (parsed == null) {
      throw Failure(FailureCode.validation, '参数 $name 必须为整数');
    }
    return parsed;
  }

  bool? _optBool(Object? v, String fieldName) {
    if (v == null) return null;
    if (v is bool) return v;
    if (v is int && (v == 0 || v == 1)) return v == 1;
    if (v is String) {
      final lower = v.trim().toLowerCase();
      if (lower.isEmpty) return null;
      if (lower == 'true' || lower == '1') return true;
      if (lower == 'false' || lower == '0') return false;
    }
    throw Failure(FailureCode.validation, '参数 $fieldName 必须为布尔值');
  }

  static String _two(int n) => n.toString().padLeft(2, '0');
  static String _formatDate(DateTime d) =>
      '${d.year}-${_two(d.month)}-${_two(d.day)}';
  static String _formatEpochMs(int ms) {
    final clamped = ms.clamp(-maxDartDateTimeEpochMs, maxDartDateTimeEpochMs);
    final d = DateTime.fromMillisecondsSinceEpoch(clamped).toLocal();
    return '${_formatDate(d)} ${_two(d.hour)}:${_two(d.minute)}';
  }
}
