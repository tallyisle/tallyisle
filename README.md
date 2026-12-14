<div align="center">
  <img src="assets/icons/tallyisle-logo.png" width="76" height="76" alt="帐屿 TallyIsle Logo" />
  <h1>帐屿 · TallyIsle</h1>
  <p><strong>本地优先的全平台个人记账与资产管理应用</strong></p>
  <p>
    <strong>简体中文</strong> | <a href="README.en.md">English</a>
  </p>
</div>

---

**帐屿（TallyIsle）** 基于 Flutter 与本地 SQLite 构建，覆盖日常收支、报销核销、信用卡账期、多币种资产、预算统计与财务计划。

## 为什么选择帐屿

- **纯本地优先 · 免注册无广告**：账本与账单图片默认保存在设备本机 SQLite 中，无需注册登录，无开屏与信息流广告、无行为遥测；配备数字密码与指纹 / 面容安全锁，本地核心功能免费完整开放。
- **移动与桌面全平台适配**：原生支持 **Android、iOS / iPadOS、HarmonyOS、Windows、macOS、Linux**，兼顾手机单手算式键盘、平板与折叠屏侧栏双栏（可自定义固定常用功能），以及桌面端居中弹窗键盘算式盲打与窗口位置记忆。
- **数据自主可控 · 来去自由**：全平台共用统一开放的数据格式，支持 `.tally` 本地全量备份（可选口令加密）、自备 WebDAV / S3 多端云同步与标准表格导入导出，不绑定专有云服务。

## 功能概览

- **日常记账与检索**：支持支出（含优惠立减）、收入、转账（含手续费与跨币种）、关联退款、分次与批量报销、借贷与押金原地快记、预收/预支结算及余额变更；提供多账本与自定义月起始日、二级分类、多标签、跨账本搜索、账单日历（可选离线农历与节假日）、账单模板、图片附件与小票图片导出。
- **资产与多币种**：涵盖资金账户、信用账户（独立/共享额度、账单日与还款日、倒序或先进先出冲抵、年费达标进度、分期占用与一键还款）以及独立的借入/借出与押金分组；支持逐笔余额「对账模式」、全局与单账户金额隐藏、210+ 银行与支付矢量图标自动匹配、银行卡备忘夹，以及 157 种货币（离线手动或按需在线更新汇率，保留历史账单汇率快照）。
- **统计、预算与计划**：提供月/年总预算与分类/储蓄预算（联动与跨期结转）、自定义区间「专项预算」、一二级分类趋势下钻、标签去重统计、净资产历史趋势，以及可离线导出高清长图的年度报告；配套周期记账、分期管理（支持未入账期次微调）、借贷与押金（支持押金退回与分次转为支出）、存钱计划、定期存款与全平台定时/到期提醒。
- **智能记账与外部联动**：内置离线中文口语速填、长按「+」双模式语音记账、移动端端侧离线识图（OCR）、Android 通知栏/无障碍自动识账与「待确认账单」审核（支持熟店自动入账与撤销、银行卡尾号匹配、自定义正则沙盒）；可按需接入自定义 OCR、语音与 OpenAI / Claude / Gemini 解析（密钥仅存本机），并提供桌面小组件/服务卡片、`tallyisle://` 快捷链接与本地 MCP 服务。
- **备份、同步与迁移**：支持 `.tally` 本地全量备份（可选口令加密与自定义保存目录）、自备 WebDAV / S3 多端云同步（三路账务守恒合并与冲突自动留档），原生支持微信支付、支付宝及标准 CSV / Excel / 带图 `.zip` 账单导入导出（可按批次整批撤销），并配套纯浏览器离线数据转换器方便从其他记账软件迁入。

## 从源码构建

环境要求：**Flutter `3.47.7`**（Dart `3.13.5`）；构建 Android 需配置 JDK 17 与 Android SDK / NDK。

```bash
# 1. 获取依赖并运行静态检查与测试
flutter pub get
flutter analyze
flutter test

# 2. 按目标平台构建 Release 产物（在对应宿主系统执行）
flutter build apk --release --target-platform android-arm64
flutter build windows --release
flutter build macos --release
flutter build linux --release
flutter build ios --release --no-codesign
```

> Linux（`x86_64` / `arm64`）环境下也可直接运行 `bash tool/cloud_bootstrap.sh` 自动初始化独立工具链并执行 `bash tool/check.sh` 全量校验。全平台自动化构建与打包细节可参考 `.github/workflows/build.yml` 与 `.github/workflows/build-ohos.yml`。

## 许可证

本仓库源码按 [PolyForm Noncommercial License 1.0.0](LICENSE) 提供，允许个人学习、研究与其他非商业用途，严禁第三方商业使用；商业授权及官方增值服务的相关权利归 TallyIsle 所有。应用内置的银行矢量图标遵循 MIT 协议，详见应用内「更多 → 帮助与关于 → 第三方开源组件与图标许可」。
