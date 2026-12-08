import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/app/adaptive.dart';
import 'package:tallyisle/domain/rules/template_card_rules.dart';
import 'package:tallyisle/features/common/catalog_icons.dart';
import 'package:tallyisle/features/common/common.dart';
import 'package:tallyisle/features/common/desktop_modal_page.dart';

ThemeData _buildTestTheme({
  required Brightness brightness,
  required TargetPlatform platform,
}) {
  final isDesktop = isDesktopTargetPlatform(platform);
  final scheme = ColorScheme.fromSeed(
    seedColor: const Color(0xFF2E7D6B),
    brightness: brightness,
  );
  return ThemeData(
    useMaterial3: true,
    platform: platform,
    colorScheme: scheme,
    cardTheme: tallyCardTheme(scheme),
    appBarTheme: tallyAppBarTheme(
      scheme,
      fontFamilyFallback: isDesktop ? desktopCjkFontFallback : null,
    ),
  );
}

void _configureViewport(
  WidgetTester tester, {
  required Size size,
  double textScale = 1.0,
}) {
  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = size;
  tester.platformDispatcher.textScaleFactorTestValue = textScale;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
    tester.platformDispatcher.clearTextScaleFactorTestValue();
  });
}

void main() {
  group('Settings UI primitives', () {
    testWidgets(
      'TallySettingsSection renders borderless 16dp cards with 8dp multi-card gap, trailing, caption, and zero dividers',
      (tester) async {
        _configureViewport(tester, size: const Size(390, 844));
        var switchVal = true;

        await tester.pumpWidget(
          MaterialApp(
            theme: _buildTestTheme(
              brightness: Brightness.light,
              platform: TargetPlatform.android,
            ),
            home: Scaffold(
              body: StatefulBuilder(
                builder: (context, setState) => ListView(
                  padding: const EdgeInsets.all(16),
                  children: [
                    TallySettingsSection.cards(
                      title: '云同步',
                      trailing: const Text('已连接'),
                      caption: '单设备主力记账建议开启自动同步。',
                      cards: [
                        TallySettingsCard(
                          key: const Key('card_switches'),
                          children: [
                            TallySwitchRow(
                              rowKey: const Key('row_auto_sync'),
                              switchKey: const Key('sw_auto_sync'),
                              title: '自动多端同步',
                              subtitle: '启动与切入后台时自动同步账本',
                              value: switchVal,
                              onChanged: (v) => setState(() => switchVal = v),
                            ),
                          ],
                        ),
                        TallySettingsCard(
                          key: const Key('card_choices'),
                          children: [
                            TallyValueNavRow(
                              rowKey: const Key('row_idle_sync'),
                              valueKey: const Key('val_idle_sync'),
                              title: '记账静置后同步',
                              value: '5 分钟',
                              onTap: () {},
                            ),
                          ],
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        );

        expect(find.text('云同步'), findsOneWidget);
        expect(find.text('已连接'), findsOneWidget);
        expect(find.text('单设备主力记账建议开启自动同步。'), findsOneWidget);
        expect(find.byType(Divider), findsNothing);

        final firstCardRect = tester.getRect(
          find.byKey(const Key('card_switches')),
        );
        final secondCardRect = tester.getRect(
          find.byKey(const Key('card_choices')),
        );
        expect(secondCardRect.top - firstCardRect.bottom, closeTo(8.0, 0.01));

        // Left labels of TallySwitchRow and TallyValueNavRow align horizontally.
        final switchTitleLeft = tester.getTopLeft(find.text('自动多端同步')).dx;
        final navTitleLeft = tester.getTopLeft(find.text('记账静置后同步')).dx;
        expect(switchTitleLeft, closeTo(navTitleLeft, 0.01));

        // Tapping anywhere on TallySwitchRow toggles value once.
        await tester.tap(find.text('自动多端同步'));
        await tester.pumpAndSettle();
        expect(switchVal, isFalse);

        // Tapping the Switch widget directly toggles value once (no double fire).
        await tester.tap(find.byKey(const Key('sw_auto_sync')));
        await tester.pumpAndSettle();
        expect(switchVal, isTrue);
      },
    );

    testWidgets(
      'TallyValueNavRow tones, color dot, disabled state, and TallyActionRow destructive & chevron-free rules',
      (tester) async {
        _configureViewport(tester, size: const Size(390, 844));
        var tappedNav = 0;
        var tappedDisabled = 0;
        var tappedAction = 0;

        final theme = _buildTestTheme(
          brightness: Brightness.dark,
          platform: TargetPlatform.android,
        );
        final scheme = theme.colorScheme;

        await tester.pumpWidget(
          MaterialApp(
            theme: theme,
            home: Scaffold(
              body: ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  TallySettingsSection(
                    title: '权限与安全',
                    children: [
                      TallyValueNavRow(
                        rowKey: const Key('row_primary'),
                        valueKey: const Key('val_primary'),
                        title: '通知栏监听',
                        value: '已开启',
                        valueTone: TallyValueTone.primary,
                        onTap: () => tappedNav++,
                      ),
                      TallyValueNavRow(
                        rowKey: const Key('row_warning'),
                        valueKey: const Key('val_warning'),
                        title: '无障碍支付识别',
                        value: '去开启',
                        valueTone: TallyValueTone.warning,
                        onTap: () => tappedNav++,
                      ),
                      TallyValueNavRow(
                        rowKey: const Key('row_swatch'),
                        valueKey: const Key('val_swatch'),
                        title: '主题配色',
                        value: '海岛青',
                        valueDotColor: const Color(0xFF2E7D6B),
                        onTap: () => tappedNav++,
                      ),
                      TallyValueNavRow(
                        rowKey: const Key('row_disabled'),
                        valueKey: const Key('val_disabled'),
                        title: '后台切回锁定延迟',
                        subtitle: '启用安全锁后可设置',
                        value: '1 分钟',
                        valueTone: TallyValueTone.muted,
                        enabled: false,
                        onTap: () => tappedDisabled++,
                      ),
                      TallyActionRow(
                        rowKey: const Key('row_lock_now'),
                        title: '立即锁定',
                        onTap: () => tappedAction++,
                      ),
                      TallyActionRow(
                        rowKey: const Key('row_reset'),
                        title: '重置令牌',
                        destructive: true,
                        onTap: () => tappedAction++,
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        );

        final primaryText = tester.widget<Text>(
          find.byKey(const Key('val_primary')),
        );
        final warningText = tester.widget<Text>(
          find.byKey(const Key('val_warning')),
        );
        expect(primaryText.style?.color, equals(scheme.primary));
        expect(warningText.style?.color, equals(scheme.error));

        final destructiveTitle = tester.widget<Text>(find.text('重置令牌'));
        expect(destructiveTitle.style?.color, equals(scheme.error));

        // TallyActionRow never renders a chevron icon.
        expect(
          find.descendant(
            of: find.byKey(const Key('row_lock_now')),
            matching: find.byIcon(Icons.chevron_right_rounded),
          ),
          findsNothing,
        );

        // Zero leading icons: only the 4 TallyValueNavRow chevrons exist.
        expect(find.byType(Icon), findsNWidgets(4));

        await tester.tap(find.byKey(const Key('row_primary')));
        await tester.tap(find.byKey(const Key('row_disabled')));
        await tester.tap(find.byKey(const Key('row_lock_now')));
        await tester.pump();

        expect(tappedNav, 1);
        expect(tappedDisabled, 0);
        expect(tappedAction, 1);
      },
    );

    testWidgets(
      'Zero RenderBox overflow at 320px @ 1.8x textScaler and 360x640 @ 1.2x textScaler',
      (tester) async {
        for (final (size, scale) in const <(Size, double)>[
          (Size(320, 568), 1.8),
          (Size(360, 640), 1.2),
        ]) {
          tester.view.devicePixelRatio = 1.0;
          tester.view.physicalSize = size;
          tester.platformDispatcher.textScaleFactorTestValue = scale;

          await tester.pumpWidget(
            MaterialApp(
              theme: _buildTestTheme(
                brightness: Brightness.light,
                platform: TargetPlatform.android,
              ),
              home: Scaffold(
                body: ListView(
                  padding: const EdgeInsets.all(16),
                  children: [
                    TallySettingsSection(
                      title: '极窄屏幕与超大字号防溢出压力测试分区标题',
                      trailing: TextButton(
                        onPressed: () {},
                        child: const Text('调整顺序'),
                      ),
                      caption: '底部辅助说明文字在极窄屏幕与大字号下自动安全换行不溢出。',
                      children: [
                        TallySwitchRow(
                          title: '长按底部加号触发连续手势语音快速记账功能',
                          subtitle: '开启后按住加号不放直接说话，松手自动解析金额与分类',
                          value: true,
                          onChanged: (_) {},
                        ),
                        TallyValueNavRow(
                          title: '账务到期自动提醒时间与提前通知天数配置',
                          subtitle: '覆盖信用账户还款、定期存款到期、借贷与周期记账',
                          value: '09:00 · 提前 15 天提醒（超长右侧当前值文本省略测试）',
                          valueDotColor: const Color(0xFF2E7D6B),
                          valueTone: TallyValueTone.primary,
                          onTap: () {},
                        ),
                        TallyActionRow(
                          title: '立即锁定当前应用并清除内存解锁会话状态',
                          subtitle: '下次切回前台时需要重新输入数字密码或验证生物识别',
                          trailing: const Text('立即执行'),
                          onTap: () {},
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(
            tester.takeException(),
            isNull,
            reason: 'Overflow detected at viewport $size @ ${scale}x',
          );
        }

        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
        tester.platformDispatcher.clearTextScaleFactorTestValue();
      },
    );

    testWidgets(
      'TallyOptionListPage highlights selected option, renders header/footer, and respects popOnSelect',
      (tester) async {
        _configureViewport(tester, size: const Size(390, 844));
        final stackController = TallyInlineStackController();
        var selectedMode = 'system';

        await tester.pumpWidget(
          MaterialApp(
            theme: _buildTestTheme(
              brightness: Brightness.light,
              platform: TargetPlatform.android,
            ),
            home: StatefulBuilder(
              builder: (outerContext, setState) => TallyInlineStackScaffold(
                controller: stackController,
                rootTitle: '系统与首页设置',
                bodyBuilder: (stackContext) => ListView(
                  padding: const EdgeInsets.all(16),
                  children: [
                    TallySettingsSection(
                      title: '外观与主题',
                      children: [
                        TallyValueNavRow(
                          rowKey: const Key('nav_theme_mode'),
                          valueKey: const Key('val_theme_mode'),
                          title: '深浅色模式',
                          value: selectedMode,
                          onTap: () {
                            TallyInlineStackScope.of(stackContext).push(
                              TallyInlineSubPage(
                                id: 'theme_mode',
                                title: '深浅色模式',
                                builder: (_) => TallyOptionListPage<String>(
                                  header: const Text('顶部自定义头部'),
                                  footer: const Text('底部内嵌色号编辑器占位'),
                                  options: const [
                                    TallyOptionItem(
                                      key: Key('opt_system'),
                                      value: 'system',
                                      label: '跟随系统',
                                      subtitle: '随操作系统深浅色自动切换',
                                    ),
                                    TallyOptionItem(
                                      key: Key('opt_dark'),
                                      value: 'dark',
                                      label: '深色模式',
                                      dotColor: Color(0xFF1F2937),
                                    ),
                                    TallyOptionItem(
                                      key: Key('opt_disabled'),
                                      value: 'disabled',
                                      label: '不可用项',
                                      enabled: false,
                                    ),
                                  ],
                                  selectedValue: selectedMode,
                                  onSelected: (next) {
                                    setState(() => selectedMode = next);
                                  },
                                ),
                              ),
                            );
                          },
                        ),
                        TallyValueNavRow(
                          rowKey: const Key('nav_stay_open'),
                          title: '停留子页模式',
                          value: selectedMode,
                          subPageBuilder: (_) => TallyInlineSubPage(
                            id: 'stay_open_mode',
                            title: '停留子页模式',
                            builder: (_) => TallyOptionListPage<String>(
                              popOnSelect: false,
                              options: const [
                                TallyOptionItem(
                                  key: Key('opt_stay_light'),
                                  value: 'light',
                                  label: '浅色模式',
                                ),
                              ],
                              selectedValue: selectedMode,
                              onSelected: (next) {
                                setState(() => selectedMode = next);
                              },
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.byKey(const Key('nav_theme_mode')));
        await tester.pumpAndSettle();

        expect(stackController.depth, 1);
        expect(find.text('顶部自定义头部'), findsOneWidget);
        expect(find.text('底部内嵌色号编辑器占位'), findsOneWidget);
        expect(
          find.descendant(
            of: find.byKey(const Key('opt_system')),
            matching: find.byIcon(Icons.check_rounded),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byKey(const Key('opt_dark')),
            matching: find.byIcon(Icons.check_rounded),
          ),
          findsNothing,
        );

        // Disabled option does nothing.
        await tester.tap(find.byKey(const Key('opt_disabled')));
        await tester.pumpAndSettle();
        expect(selectedMode, 'system');
        expect(stackController.depth, 1);

        // Selecting enabled option updates state and automatically pops back to root.
        await tester.tap(find.byKey(const Key('opt_dark')));
        await tester.pumpAndSettle();
        expect(selectedMode, 'dark');
        expect(stackController.depth, 0);
        expect(find.text('系统与首页设置'), findsOneWidget);
        expect(
          tester.widget<Text>(find.byKey(const Key('val_theme_mode'))).data,
          'dark',
        );

        // Verify subPageBuilder + popOnSelect: false keeps sub-page open after selection.
        await tester.tap(find.byKey(const Key('nav_stay_open')));
        await tester.pumpAndSettle();
        expect(stackController.depth, 1);
        await tester.tap(find.byKey(const Key('opt_stay_light')));
        await tester.pumpAndSettle();
        expect(selectedMode, 'light');
        expect(stackController.depth, 1);
      },
    );
  });

  group('TallyInlineStackScaffold (Host A)', () {
    testWidgets(
      'Mobile full-screen page preserves root scroll offset across multi-level sub-pages and system back pops sub-pages first',
      (tester) async {
        _configureViewport(tester, size: const Size(390, 844));
        final scrollController = ScrollController();
        addTearDown(scrollController.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: _buildTestTheme(
              brightness: Brightness.light,
              platform: TargetPlatform.android,
            ),
            home: Builder(
              builder: (rootCtx) => Scaffold(
                body: Center(
                  child: FilledButton(
                    key: const Key('open_settings_page'),
                    onPressed: () {
                      Navigator.of(rootCtx).push(
                        MaterialPageRoute<void>(
                          builder: (_) => TallyInlineStackScaffold(
                            scaffoldKey: const Key('test_settings_scaffold'),
                            rootTitle: '系统与首页设置',
                            body: Builder(
                              builder: (innerCtx) => ListView.builder(
                                controller: scrollController,
                                padding: const EdgeInsets.all(16),
                                itemCount: 30,
                                itemBuilder: (_, index) {
                                  if (index == 22) {
                                    return TallySettingsCard(
                                      children: [
                                        TallyValueNavRow(
                                          rowKey: const Key('push_level_1'),
                                          title: '进入第一层子页',
                                          value: '当前值',
                                          onTap: () {
                                            TallyInlineStackScope.of(
                                              innerCtx,
                                            ).push(
                                              TallyInlineSubPage(
                                                id: 'level_1',
                                                title: '第一层子页',
                                                actions: const [
                                                  Icon(
                                                    Icons.refresh,
                                                    key: Key('level_1_action'),
                                                  ),
                                                ],
                                                builder: (subCtx) => Center(
                                                  child: FilledButton(
                                                    key: const Key(
                                                      'push_level_2',
                                                    ),
                                                    onPressed: () {
                                                      TallyInlineStackScope.of(
                                                        subCtx,
                                                      ).push(
                                                        TallyInlineSubPage(
                                                          id: 'level_2',
                                                          title: '第二层子页',
                                                          builder: (_) =>
                                                              const Center(
                                                                child: Text(
                                                                  '第二层内容',
                                                                ),
                                                              ),
                                                        ),
                                                      );
                                                    },
                                                    child: const Text('进入第二层'),
                                                  ),
                                                ),
                                              ),
                                            );
                                          },
                                        ),
                                      ],
                                    );
                                  }
                                  return SizedBox(
                                    height: 56,
                                    child: Text('占位设置项 #$index'),
                                  );
                                },
                              ),
                            ),
                          ),
                        ),
                      );
                    },
                    child: const Text('打开设置'),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.byKey(const Key('open_settings_page')));
        await tester.pumpAndSettle();

        // Mobile full-screen page never renders CloseButton (×).
        expect(find.byType(CloseButton), findsNothing);
        expect(find.byKey(const Key('tally_inline_back_button')), findsNothing);

        // Scroll root list down to reach index 22.
        scrollController.jumpTo(920.0);
        await tester.pumpAndSettle();
        final savedOffset = scrollController.offset;
        expect(savedOffset, greaterThan(600.0));

        // Push level 1 sub-page.
        await tester.tap(find.byKey(const Key('push_level_1')));
        await tester.pumpAndSettle();

        expect(find.text('第一层子页'), findsOneWidget);
        expect(find.byKey(const Key('level_1_action')), findsOneWidget);
        expect(
          find.byKey(const Key('tally_inline_back_button')),
          findsOneWidget,
        );
        expect(find.byType(CloseButton), findsNothing);

        // Push level 2 sub-page.
        await tester.tap(find.byKey(const Key('push_level_2')));
        await tester.pumpAndSettle();
        expect(find.text('第二层子页'), findsOneWidget);
        expect(find.text('第二层内容'), findsOneWidget);

        // System back pops level 2 -> level 1 without closing the route.
        final handledBack1 = await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        expect(handledBack1, isTrue);
        expect(find.text('第一层子页'), findsOneWidget);
        expect(find.byKey(const Key('test_settings_scaffold')), findsOneWidget);

        // Tapping tally_inline_back_button pops level 1 -> root and preserves exact scroll offset.
        await tester.tap(find.byKey(const Key('tally_inline_back_button')));
        await tester.pumpAndSettle();

        expect(find.text('系统与首页设置'), findsOneWidget);
        expect(find.byKey(const Key('tally_inline_back_button')), findsNothing);
        expect(scrollController.offset, closeTo(savedOffset, 0.01));

        // Now at root, system back closes the page route back to home.
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('open_settings_page')), findsOneWidget);
      },
    );

    testWidgets(
      'Desktop centered modal dialog (>=720px) keeps rightmost CloseButton, Esc pops sub-page first, and clicking CloseButton dismisses modal',
      (tester) async {
        _configureViewport(tester, size: const Size(1280, 800));

        await tester.pumpWidget(
          DesktopAdaptiveScope(
            isDesktop: true,
            child: MaterialApp(
              theme: _buildTestTheme(
                brightness: Brightness.light,
                platform: TargetPlatform.linux,
              ),
              home: Builder(
                builder: (homeCtx) => Scaffold(
                  body: Center(
                    child: FilledButton(
                      key: const Key('open_desktop_modal_page'),
                      onPressed: () {
                        pushDesktopModalOrMaterialRoute<void>(
                          homeCtx,
                          child: TallyInlineStackScaffold(
                            scaffoldKey: const Key('desktop_settings_scaffold'),
                            rootTitle: '系统与首页设置',
                            body: Builder(
                              builder: (bodyCtx) => ListView(
                                padding: const EdgeInsets.all(16),
                                children: [
                                  TallySettingsSection(
                                    title: '记账偏好',
                                    children: [
                                      TallyValueNavRow(
                                        rowKey: const Key('push_default_type'),
                                        title: '默认记账类型',
                                        value: '支出',
                                        onTap: () {
                                          TallyInlineStackScope.of(
                                            bodyCtx,
                                          ).push(
                                            TallyInlineSubPage(
                                              id: 'default_type',
                                              title: '默认记账类型',
                                              builder: (_) => const Center(
                                                child: Text('支出或收入单选子页'),
                                              ),
                                            ),
                                          );
                                        },
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                          ),
                        );
                      },
                      child: const Text('打开桌面设置弹窗'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.byKey(const Key('open_desktop_modal_page')));
        await tester.pumpAndSettle();

        // Centered modal dialog at root shows rightmost CloseButton (×) and no left back button.
        expect(find.byType(CloseButton), findsOneWidget);
        expect(find.byKey(const Key('tally_inline_back_button')), findsNothing);

        // Push sub-page inside desktop centered modal.
        await tester.tap(find.byKey(const Key('push_default_type')));
        await tester.pumpAndSettle();

        expect(find.text('默认记账类型'), findsOneWidget);
        expect(find.text('支出或收入单选子页'), findsOneWidget);
        expect(
          find.byKey(const Key('tally_inline_back_button')),
          findsOneWidget,
        );
        expect(find.byType(CloseButton), findsOneWidget);

        // Pressing Esc pops the sub-page FIRST without closing the centered modal dialog.
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('desktop_settings_scaffold')),
          findsOneWidget,
        );
        expect(find.text('系统与首页设置'), findsOneWidget);
        expect(find.byKey(const Key('tally_inline_back_button')), findsNothing);

        // Push sub-page again and verify clicking CloseButton (×) closes the entire modal immediately.
        await tester.tap(find.byKey(const Key('push_default_type')));
        await tester.pumpAndSettle();
        expect(find.text('支出或收入单选子页'), findsOneWidget);

        await tester.tap(find.byType(CloseButton));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('desktop_settings_scaffold')),
          findsNothing,
        );
      },
    );
  });

  group('TallyInlineStackModal (Host B)', () {
    Widget buildStrategyModal({required ScrollController rootScroll}) {
      return TallyInlineStackModal(
        key: const Key('strategy_inline_modal'),
        rootTitle: '同步与备份策略',
        rootScrollController: rootScroll,
        body: Builder(
          builder: (ctx) => Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              for (var i = 0; i < 14; i++)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: TallySettingsCard(
                    children: [
                      TallySwitchRow(
                        title: '策略开关项 #$i',
                        subtitle: '用于验证底部抽屉滚动偏移保留的测试行',
                        value: i.isEven,
                        onChanged: (_) {},
                      ),
                    ],
                  ),
                ),
              TallySettingsSection(
                title: '本地自动备份',
                children: [
                  TallyValueNavRow(
                    rowKey: const Key('modal_push_keep_count'),
                    title: '保留份数',
                    value: '10 份',
                    onTap: () {
                      TallyInlineStackScope.of(ctx).push(
                        TallyInlineSubPage(
                          id: 'keep_count',
                          title: '保留份数',
                          builder: (_) => TallyOptionListPage<int>(
                            options: const [
                              TallyOptionItem(value: 5, label: '5 份'),
                              TallyOptionItem(value: 10, label: '10 份'),
                              TallyOptionItem(value: 20, label: '20 份'),
                            ],
                            selectedValue: 10,
                            onSelected: (_) {},
                          ),
                        ),
                      );
                    },
                  ),
                ],
              ),
            ],
          ),
        ),
      );
    }

    testWidgets(
      'Mobile bottom sheet hides CloseButton, animates height smoothly, preserves root scroll offset, and system back pops sub-page first',
      (tester) async {
        _configureViewport(tester, size: const Size(390, 844));
        final rootScroll = ScrollController();
        addTearDown(rootScroll.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: _buildTestTheme(
              brightness: Brightness.light,
              platform: TargetPlatform.android,
            ),
            home: Builder(
              builder: (ctx) => Scaffold(
                body: Center(
                  child: FilledButton(
                    key: const Key('open_mobile_sheet'),
                    onPressed: () {
                      showTallyAdaptiveSheetOrDialog<void>(
                        context: ctx,
                        builder: (_) =>
                            buildStrategyModal(rootScroll: rootScroll),
                      );
                    },
                    child: const Text('打开移动端策略抽屉'),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.byKey(const Key('open_mobile_sheet')));
        await tester.pumpAndSettle();

        // Mobile bottom sheet NEVER shows CloseButton (×).
        expect(find.byType(CloseButton), findsNothing);
        expect(find.text('同步与备份策略'), findsOneWidget);

        final rootModalHeight = tester
            .getSize(find.byKey(const Key('strategy_inline_modal')))
            .height;

        // Scroll to the bottom of the root modal content.
        rootScroll.jumpTo(rootScroll.position.maxScrollExtent);
        await tester.pumpAndSettle();
        final savedOffset = rootScroll.offset;
        expect(savedOffset, greaterThan(150.0));

        // Push compact 3-item option sub-page.
        await tester.tap(find.byKey(const Key('modal_push_keep_count')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 110));
        expect(tester.takeException(), isNull);
        await tester.pumpAndSettle();

        expect(find.text('保留份数'), findsOneWidget);
        expect(
          find.byKey(const Key('tally_inline_back_button')),
          findsOneWidget,
        );
        expect(find.byType(CloseButton), findsNothing);

        // AnimatedSize shrinks the bottom sheet smoothly to fit the compact sub-page.
        final subPageModalHeight = tester
            .getSize(find.byKey(const Key('strategy_inline_modal')))
            .height;
        expect(subPageModalHeight, lessThan(rootModalHeight));

        // System back pops the sub-page FIRST without closing the bottom sheet.
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('strategy_inline_modal')), findsOneWidget);
        expect(find.text('同步与备份策略'), findsOneWidget);
        expect(rootScroll.offset, closeTo(savedOffset, 0.01));

        // Second system back at root dismisses the bottom sheet.
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('strategy_inline_modal')), findsNothing);
      },
    );

    testWidgets(
      'Desktop centered dialog shows CloseButton and Esc pops sub-page before dismissing dialog',
      (tester) async {
        _configureViewport(tester, size: const Size(1280, 800));
        final rootScroll = ScrollController();
        addTearDown(rootScroll.dispose);

        await tester.pumpWidget(
          DesktopAdaptiveScope(
            isDesktop: true,
            child: MaterialApp(
              theme: _buildTestTheme(
                brightness: Brightness.light,
                platform: TargetPlatform.linux,
              ),
              home: Builder(
                builder: (ctx) => Scaffold(
                  body: Center(
                    child: FilledButton(
                      key: const Key('open_desktop_dialog'),
                      onPressed: () {
                        showTallyAdaptiveSheetOrDialog<void>(
                          context: ctx,
                          builder: (_) =>
                              buildStrategyModal(rootScroll: rootScroll),
                        );
                      },
                      child: const Text('打开桌面端策略弹窗'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.byKey(const Key('open_desktop_dialog')));
        await tester.pumpAndSettle();

        // Desktop dialog shows CloseButton (×) at root.
        expect(find.byType(CloseButton), findsOneWidget);
        expect(find.byKey(const Key('tally_inline_back_button')), findsNothing);

        rootScroll.jumpTo(rootScroll.position.maxScrollExtent);
        await tester.pumpAndSettle();
        final savedOffset = rootScroll.offset;

        // Push sub-page inside desktop dialog.
        await tester.tap(find.byKey(const Key('modal_push_keep_count')));
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('tally_inline_back_button')),
          findsOneWidget,
        );
        expect(find.byType(CloseButton), findsOneWidget);

        // Esc pops sub-page first while keeping dialog open and preserving scroll offset.
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('strategy_inline_modal')), findsOneWidget);
        expect(find.byKey(const Key('tally_inline_back_button')), findsNothing);
        expect(rootScroll.offset, closeTo(savedOffset, 0.01));

        // Second Esc at root closes the desktop dialog.
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('strategy_inline_modal')), findsNothing);
      },
    );
  });

  group('Adaptive option sheet, multi-select, month-day grid & period button', () {
    testWidgets(
      'showTallyOptionSheetOrDialog renders mobile bottom sheet without CloseButton and desktop dialog with CloseButton',
      (tester) async {
        _configureViewport(tester, size: const Size(390, 844));
        String? pickedMobile;

        await tester.pumpWidget(
          MaterialApp(
            theme: _buildTestTheme(
              brightness: Brightness.light,
              platform: TargetPlatform.android,
            ),
            home: Builder(
              builder: (ctx) => Scaffold(
                body: Center(
                  child: FilledButton(
                    key: const Key('open_opt_mobile'),
                    onPressed: () async {
                      pickedMobile = await showTallyOptionSheetOrDialog<String>(
                        context: ctx,
                        title: '选择默认类型',
                        modalKey: const Key('test_opt_modal'),
                        selectedValue: 'expense',
                        options: const [
                          TallyOptionItem(
                            key: Key('opt_exp'),
                            value: 'expense',
                            label: '支出',
                          ),
                          TallyOptionItem(
                            key: Key('opt_inc'),
                            value: 'income',
                            label: '收入',
                          ),
                        ],
                      );
                    },
                    child: const Text('打开单选'),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.byKey(const Key('open_opt_mobile')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('test_opt_modal')), findsOneWidget);
        expect(find.byType(BottomSheet), findsOneWidget);
        expect(find.byType(CloseButton), findsNothing);
        await tester.tap(find.byKey(const Key('opt_inc')));
        await tester.pumpAndSettle();
        expect(pickedMobile, 'income');

        // Desktop dialog shows CloseButton
        tester.view.physicalSize = const Size(1280, 800);
        await tester.pumpWidget(
          DesktopAdaptiveScope(
            isDesktop: true,
            child: MaterialApp(
              theme: _buildTestTheme(
                brightness: Brightness.light,
                platform: TargetPlatform.linux,
              ),
              home: Builder(
                builder: (ctx) => Scaffold(
                  body: Center(
                    child: FilledButton(
                      key: const Key('open_opt_desktop'),
                      onPressed: () => showTallyOptionSheetOrDialog<String>(
                        context: ctx,
                        title: '选择默认类型',
                        modalKey: const Key('test_opt_dialog'),
                        selectedValue: 'expense',
                        options: const [
                          TallyOptionItem(value: 'expense', label: '支出'),
                        ],
                      ),
                      child: const Text('打开桌面单选'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.byKey(const Key('open_opt_desktop')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('test_opt_dialog')), findsOneWidget);
        expect(find.byType(Dialog), findsOneWidget);
        expect(find.byType(CloseButton), findsOneWidget);
        await tester.tap(find.byType(CloseButton));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('test_opt_dialog')), findsNothing);
      },
    );

    testWidgets(
      'TallyMultiSelectField, TallyMonthDayGrid, TallyTopBarPeriodButton, TallyFormTile.subtitleMaxLines, and BankCardVisual.isInstitutionMatched work as specified',
      (tester) async {
        _configureViewport(tester, size: const Size(360, 800));
        var selectedTags = <String>{'t1'};
        var selectedDays = <String>{'1', '15', '-12'};

        final manyOptions = <TallySelectOption<String>>[
          for (var i = 1; i <= 14; i++)
            TallySelectOption<String>(
              value: 't$i',
              label: '#标签$i',
              optionKey: Key('tag_opt_$i'),
            ),
        ];

        await tester.pumpWidget(
          MaterialApp(
            theme: _buildTestTheme(
              brightness: Brightness.light,
              platform: TargetPlatform.android,
            ),
            home: StatefulBuilder(
              builder: (context, setState) => Scaffold(
                appBar: AppBar(
                  title: Row(
                    children: [
                      const Expanded(child: Text('测试页')),
                      TallyTopBarPeriodButton(
                        key: const Key('test_period_btn'),
                        label: '2026年12月',
                        highlighted: true,
                        onTap: () {},
                      ),
                    ],
                  ),
                ),
                body: SingleChildScrollView(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      TallyMultiSelectField<String>(
                        key: const Key('test_multiselect'),
                        label: '标签',
                        options: manyOptions,
                        values: selectedTags,
                        onChanged: (next) =>
                            setState(() => selectedTags = next),
                      ),
                      const SizedBox(height: 12),
                      TallyMonthDayGrid(
                        selectedTokens: selectedDays,
                        dayKeyBuilder: (d) => Key('day_$d'),
                        endOfMonthKey: const Key('day_last'),
                        onToggleToken: (token) => setState(() {
                          if (selectedDays.contains(token)) {
                            selectedDays.remove(token);
                          } else {
                            selectedDays.add(token);
                          }
                        }),
                      ),
                      const SizedBox(height: 12),
                      const TallyFormTile(
                        tileKey: Key('single_line_sub_tile'),
                        title: '银行行标',
                        subtitle: '招商银行（已按名称自动关联）超长副标题不折行测试',
                        subtitleMaxLines: 1,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );

        // 1. TallyTopBarPeriodButton has transparent Material and 15sp w600 primary text.
        final periodMaterial = tester.widget<Material>(
          find
              .descendant(
                of: find.byKey(const Key('test_period_btn')),
                matching: find.byType(Material),
              )
              .first,
        );
        expect(periodMaterial.color, Colors.transparent);
        final periodText = tester.widget<Text>(find.text('2026年12月'));
        expect(periodText.style?.fontSize, 15.0);
        expect(periodText.style?.fontWeight, FontWeight.w600);

        // 2. TallyFormTile(subtitleMaxLines: 1) enforces maxLines: 1 & softWrap: false.
        final subText = tester.widget<Text>(
          find.text('招商银行（已按名称自动关联）超长副标题不折行测试'),
        );
        expect(subText.maxLines, 1);
        expect(subText.softWrap, isFalse);

        // 3. TallyMonthDayGrid renders equal-width 7-column cells + 4-column wide 月末.
        final day1Rect = tester.getRect(find.byKey(const Key('day_1')));
        final day29Rect = tester.getRect(find.byKey(const Key('day_29')));
        final day25Rect = tester.getRect(find.byKey(const Key('day_25')));
        final day28Rect = tester.getRect(find.byKey(const Key('day_28')));
        final endRect = tester.getRect(find.byKey(const Key('day_last')));
        expect(day29Rect.width, closeTo(day1Rect.width, 0.05));
        expect(endRect.left, closeTo(day25Rect.left, 0.05));
        expect(endRect.right, closeTo(day28Rect.right, 0.05));
        await tester.tap(find.byKey(const Key('day_31')));
        await tester.pump();
        expect(selectedDays.contains('31'), isTrue);

        // 4. TallyMultiSelectField summary & auto-search (> 12 options) & 全选 / 清空 / 确定.
        expect(find.text('#标签1'), findsOneWidget);
        await tester.tap(find.byKey(const Key('test_multiselect')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('tally-multiselect-search-input')),
          findsOneWidget,
        );
        await tester.tap(
          find.byKey(const Key('tally-multiselect-select-all-btn')),
        );
        await tester.pump();
        await tester.tap(
          find.byKey(const Key('tally-multiselect-confirm-btn')),
        );
        await tester.pumpAndSettle();
        expect(selectedTags.length, 14);
        expect(find.text('已选 14 项'), findsOneWidget);

        // 5. BankCardVisual.isInstitutionMatched distinguishes true institution match from generic fallback & manual override.
        final unmatchedBlank = resolveBankCardVisual(
          cardName: '',
          cardType: BankCardType.debit,
        );
        final unmatchedGeneric = resolveBankCardVisual(
          cardName: '日常工资卡',
          cardType: BankCardType.debit,
        );
        final matchedBank = resolveBankCardVisual(
          cardName: '招商银行一卡通',
          cardType: BankCardType.debit,
        );
        final manualBank = resolveBankCardVisual(
          cardColorMeta: '#138EAA|icon:wallet',
          cardName: '招商银行一卡通',
          cardType: BankCardType.debit,
        );
        expect(unmatchedBlank.isInstitutionMatched, isFalse);
        expect(unmatchedGeneric.isInstitutionMatched, isFalse);
        expect(matchedBank.isInstitutionMatched, isTrue);
        expect(manualBank.isInstitutionMatched, isFalse);
      },
    );

    testWidgets(
      'TallyThemeShirtIcon inherits IconTheme defaults and respects explicit size/color overrides',
      (tester) async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Column(
                children: const [
                  IconTheme(
                    data: IconThemeData(size: 24, color: Colors.teal),
                    child: TallyThemeShirtIcon(key: Key('shirt_inherited')),
                  ),
                  TallyThemeShirtIcon(
                    key: Key('shirt_explicit'),
                    size: 20,
                    color: Colors.indigo,
                  ),
                ],
              ),
            ),
          ),
        );

        expect(
          tester.getSize(find.byKey(const Key('shirt_inherited'))),
          const Size.square(24),
        );
        expect(
          tester.getSize(find.byKey(const Key('shirt_explicit'))),
          const Size.square(20),
        );
        expect(
          find.descendant(
            of: find.byKey(const Key('shirt_inherited')),
            matching: find.byType(CustomPaint),
          ),
          findsOneWidget,
        );
        expect(find.byIcon(Icons.checkroom_outlined), findsNothing);
      },
    );
  });
}
