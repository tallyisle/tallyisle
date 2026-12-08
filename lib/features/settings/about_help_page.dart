import 'dart:async' show unawaited;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;

import '../../app/adaptive.dart';
import '../../app/app.dart' show appDisplayVersion;
import '../../core/app_version.dart' show appVersionName;
import '../../platform/files.dart';
import '../common/common.dart';
import '../common/desktop_modal_page.dart';

const String kTallyIsleBundledLogoAsset = 'assets/icons/tallyisle-logo.png';
const String tallyIsleFeedbackEmail = 'support@tallyisle.com';
const String tallyIsleFeedbackMailto = 'mailto:support@tallyisle.com';

const List<String> _shortcutMonoFallback = <String>[
  'SF Mono',
  'Menlo',
  'Cascadia Mono',
  'Consolas',
  'JetBrains Mono',
  'DejaVu Sans Mono',
  'Liberation Mono',
  'Noto Sans Mono',
  'PingFang SC',
  'Hiragino Sans GB',
  'Microsoft YaHei',
  'Microsoft YaHei UI',
  'Noto Sans CJK SC',
  'Source Han Sans SC',
  'monospace',
  'sans-serif',
];

/// Offline Help, Feedback & License entries, Local-First Privacy Commitment,
/// Desktop Keyboard Shortcuts reference, and FAQ page.
class AboutHelpPage extends StatelessWidget {
  const AboutHelpPage({super.key, this.fileAccess = const FileAccess()});

  final FileAccess fileAccess;

  Future<void> _copyLink(
    BuildContext context, {
    required String url,
    required String message,
  }) async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    await Clipboard.setData(ClipboardData(text: url));
    messenger
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _openExternalLink(BuildContext context, String url) async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    final isMail = url.startsWith('mailto:');
    final copyText = isMail ? url.substring('mailto:'.length) : url;
    try {
      await fileAccess.openExternalUrl(url);
    } catch (_) {
      await Clipboard.setData(ClipboardData(text: copyText));
      messenger
        ?..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(
              isMail ? '未检测到邮件应用，已复制反馈邮箱：$copyText' : '未检测到可用浏览器，已复制链接：$url',
            ),
          ),
        );
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final isPopupModal = isCenteredModalPopupRoute(context);

    final listView = ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
      children: [
        Card(
          margin: EdgeInsets.zero,
          elevation: 0,
          surfaceTintColor: Colors.transparent,
          clipBehavior: Clip.antiAlias,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(kTallyCardRadius),
          ),
          color: scheme.primaryContainer.withValues(alpha: 0.45),
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: Column(
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(18),
                  child: Image.asset(
                    kTallyIsleBundledLogoAsset,
                    width: 72,
                    height: 72,
                    errorBuilder: (_, _, _) => Container(
                      width: 72,
                      height: 72,
                      color: scheme.primaryContainer,
                      alignment: Alignment.center,
                      child: Icon(
                        Icons.account_balance_wallet_outlined,
                        size: 36,
                        color: scheme.onPrimaryContainer,
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  '帐屿 · TallyIsle',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.headlineSmall?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 6),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: scheme.surface.withValues(alpha: 0.7),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    '版本 $appDisplayVersion',
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: scheme.primary,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  '本地优先、精确到分的个人记账与资产管理工具',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  '基于 Flutter 构建 · 支持 Android / iOS / HarmonyOS / Windows / Linux / macOS 全平台',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 16),
        TallySettingsSection.cards(
          title: '反馈与许可',
          cards: [
            TallySettingsCard(
              children: [
                TallyActionRow(
                  rowKey: const Key('about_feedback_email_tile'),
                  title: '问题反馈与建议',
                  subtitle: tallyIsleFeedbackEmail,
                  trailing: IconButton(
                    key: const Key('about_copy_feedback_email_button'),
                    visualDensity: VisualDensity.compact,
                    tooltip: '复制反馈邮箱',
                    icon: const Icon(Icons.copy_rounded, size: 18),
                    onPressed: () => unawaited(
                      _copyLink(
                        context,
                        url: tallyIsleFeedbackEmail,
                        message: '已复制反馈邮箱',
                      ),
                    ),
                  ),
                  onTap: () => unawaited(
                    _openExternalLink(context, tallyIsleFeedbackMailto),
                  ),
                ),
              ],
            ),
            TallySettingsCard(
              children: [
                TallyValueNavRow(
                  rowKey: const Key('about_licenses_tile'),
                  title: '第三方开源组件与图标许可',
                  onTap: () {
                    showLicensePage(
                      context: context,
                      applicationName: '帐屿 / TallyIsle',
                      applicationVersion: appVersionName,
                      applicationIcon: Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(14),
                          child: Image.asset(
                            kTallyIsleBundledLogoAsset,
                            width: 56,
                            height: 56,
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ],
            ),
          ],
        ),
        if (isDesktop) ...[
          const SizedBox(height: 16),
          TallySettingsSection.cards(
            title: '桌面键盘快捷键',
            cards: [
              _DesktopShortcutsCard(
                primaryMod: DesktopAdaptive.primaryModifierLabel(context),
                altMod: DesktopAdaptive.altModifierLabel(context),
              ),
            ],
          ),
        ],
        const SizedBox(height: 16),
        const TallySettingsSection(
          title: '隐私与数据承诺',
          cardPadding: EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          children: [
            _CommitmentRow(
              title: '纯本地离线存储',
              subtitle: '账本与设置默认保存在本机，不接入官方服务器、不采集隐私；云同步与在线汇率仅在主动配置后按需连接。',
            ),
            SizedBox(height: 10),
            _CommitmentRow(
              title: '本地核心功能完整开放 · 无广告干扰',
              subtitle: '无需注册账号，无广告干扰；多账本、多币种、信用账期、预算统计与备份导出离线完整可用。',
            ),
            SizedBox(height: 10),
            _CommitmentRow(
              title: '精确到分记账',
              subtitle: '全程以整数分计算与存储，避免金额舍入偏差，可随时通过数据体检核对账目。',
            ),
          ],
        ),
        const SizedBox(height: 16),
        const TallySettingsSection(
          title: '常见问题解答',
          children: [
            ExpansionTile(
              shape: Border(),
              collapsedShape: Border(),
              key: Key('faq_cloud_sync_usage_tile'),
              tilePadding: EdgeInsets.symmetric(horizontal: 16),
              title: Text(
                '多端云同步适用于什么场景？可以多台设备同时离线记账吗？',
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w500),
              ),
              childrenPadding: EdgeInsets.fromLTRB(16, 0, 16, 14),
              children: [
                Text(
                  '帐屿多端云同步（WebDAV / S3）采用「整库快照版本接力」机制，适用于「同一时段固定在一台主力设备记账，换用另一台设备前先同步接力」的场景：\n'
                  '1. 标准换机接力：在旧主力设备完成记账并执行一次同步推送（或开启空闲/退出自动同步），再在新设备打开应用拉取最新快照后继续记账。\n'
                  '2. 避免多机并发离线记账：请勿在多台设备离线或未同步状态下同时新增/修改账单，否则双端会产生快照版本分叉冲突。\n'
                  '3. 冲突自动留档：一旦检测到双端均有未同步的新改动，系统不会静默覆盖，会自动将本机完整数据（含图片附件）归档保存为 conflict_*.tally（同时留存于本机与云端备份列表），再由您选择保留版本。',
                ),
              ],
            ),
            ExpansionTile(
              shape: Border(),
              collapsedShape: Border(),
              tilePadding: EdgeInsets.symmetric(horizontal: 16),
              title: Text(
                '信用账户的“授信额度”与当前余额有什么关系？',
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w500),
              ),
              childrenPadding: EdgeInsets.fromLTRB(16, 0, 16, 14),
              children: [
                Text(
                  '信用账户的授信额度仅表示固定信用总额度，不作为期初余额计入欠款。余额为负数表示当前待还欠款，正数表示溢缴款，可用额度 = 授信额度 + 当前余额。',
                ),
              ],
            ),
            ExpansionTile(
              shape: Border(),
              collapsedShape: Border(),
              tilePadding: EdgeInsets.symmetric(horizontal: 16),
              title: Text(
                '“数据体检”的一键修复会改动我的账单流水吗？',
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w500),
              ),
              childrenPadding: EdgeInsets.fromLTRB(16, 0, 16, 14),
              children: [
                Text(
                  '不会。数据体检严格以真实账单流水为准：一键修复仅校准资金账户缓存余额、重算借贷剩余本金与结清状态，并清理已删除记录的孤立标签关联；不会删改任何账单流水，也不会改动信用账户余额或授信额度。',
                ),
              ],
            ),
            ExpansionTile(
              shape: Border(),
              collapsedShape: Border(),
              tilePadding: EdgeInsets.symmetric(horizontal: 16),
              title: Text(
                '忘记应用安全锁数字密码怎么办？',
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w500),
              ),
              childrenPadding: EdgeInsets.fromLTRB(16, 0, 16, 14),
              children: [
                Text(
                  '密码仅加密保存在本机，无云端账号找回通道。若您已开启生物识别，可通过系统指纹或面容进入应用；建议平时定期导出 .tally 本地备份或配置 WebDAV / S3 备份妥善保管。',
                ),
              ],
            ),
            ExpansionTile(
              shape: Border(),
              collapsedShape: Border(),
              tilePadding: EdgeInsets.symmetric(horizontal: 16),
              title: Text(
                '如何备份、导出或迁移我的账本数据？',
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w500),
              ),
              childrenPadding: EdgeInsets.fromLTRB(16, 0, 16, 14),
              children: [
                Text(
                  '移动端可在明细页右上角「同步与备份」按钮或「更多」页顶部快捷卡片一键执行云同步、本地备份与 .tally 另存导出；桌面端与完整配置可在「更多 → 云同步与备份」管理 WebDAV / S3、导出标准表格及导入历史备份文件。',
                ),
              ],
            ),
          ],
        ),
      ],
    );

    return DesktopModalEscapeScope(
      enabled: isPopupModal,
      child: Scaffold(
        appBar: AppBar(
          automaticallyImplyLeading: !isPopupModal,
          scrolledUnderElevation: isDesktop ? 0 : null,
          title: const Text('帮助与关于'),
          actions: buildModalAppBarActions(context, isModal: isPopupModal),
        ),
        body: isDesktop
            ? Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 800),
                  child: listView,
                ),
              )
            : listView,
      ),
    );
  }
}

class _CommitmentRow extends StatelessWidget {
  const _CommitmentRow({required this.title, required this.subtitle});

  final String title;
  final String subtitle;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          title,
          style: theme.textTheme.bodyLarge?.copyWith(
            fontSize: 15,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 2),
        Text(
          subtitle,
          style: theme.textTheme.bodySmall?.copyWith(
            color: scheme.onSurfaceVariant,
            height: 1.4,
          ),
        ),
      ],
    );
  }
}

class _DesktopShortcutsCard extends StatelessWidget {
  const _DesktopShortcutsCard({required this.primaryMod, required this.altMod});

  final String primaryMod;
  final String altMod;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final monoFamily = switch (theme.platform) {
      TargetPlatform.macOS || TargetPlatform.iOS => 'Menlo',
      TargetPlatform.windows => 'Consolas',
      _ => 'DejaVu Sans Mono',
    };
    final items = <({String label, String keys})>[
      (label: '新建记一笔', keys: '$primaryMod + N'),
      (label: '搜索账单', keys: '$primaryMod + F / K'),
      (label: '切换四大主栏目', keys: '$primaryMod + 1 .. 4'),
      (label: '切换账期（明细 / 日历 / 预算 / 统计）', keys: '$altMod + ← / → 或 [ / ]'),
      (label: '回到当期（明细 / 日历 / 预算 / 统计）', keys: 'T'),
      (label: '关闭弹窗 / 清空搜索返回', keys: 'Esc'),
      (label: '应用安全锁解锁', keys: '数字键 0–9 / Backspace'),
    ];

    return TallySettingsCard.child(
      key: const Key('desktop_shortcuts_card'),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: Column(
        children: [
          for (var i = 0; i < items.length; i++) ...[
            if (i > 0) const SizedBox(height: 6),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      items[i].label,
                      style: theme.textTheme.bodyMedium,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: tallyNestedSurfaceColor(scheme),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      items[i].keys,
                      style: theme.textTheme.labelMedium?.copyWith(
                        fontFamily: monoFamily,
                        fontFamilyFallback: _shortcutMonoFallback,
                        color: scheme.onSurface,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}
