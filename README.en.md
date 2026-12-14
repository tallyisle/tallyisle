<div align="center">
  <img src="assets/icons/tallyisle-logo.png" width="76" height="76" alt="TallyIsle Logo" />
  <h1>TallyIsle · 帐屿</h1>
  <p><strong>Local-First Personal Accounting &amp; Asset Management Across All Platforms</strong></p>
  <p>
    <a href="README.md">简体中文</a> | <strong>English</strong>
  </p>
</div>

---

**TallyIsle (帐屿)** is built with Flutter and on-device SQLite, covering daily income and expenses, reimbursements, credit card billing cycles, multi-currency assets, budgets, analytics, and financial plans.

## Why TallyIsle

- **Truly Local-First · No Sign-Up, Zero Ads**: Ledgers and receipt photos stay in an on-device SQLite database by default, with no mandatory account login, no splash or feed ads, and no behavioral telemetry. Includes a local PIN and fingerprint / Face ID / Touch ID lock, with core local features free and available offline.
- **Native Across Mobile & Desktop**: Built natively for **Android, iOS / iPadOS, HarmonyOS, Windows, macOS, and Linux**—tailored for one-handed phone arithmetic entry, customizable sidebar split views on tablets and foldables, and centered modal keyboard blind-typing with window memory on desktops.
- **Full Data Ownership · Zero Cloud Lock-In**: One open data format across every device, backed by `.tally` full local backups (with optional passphrase encryption), self-hosted WebDAV / S3 multi-device sync, and standard spreadsheet import & export.

## Key Features

- **Daily Bookkeeping & Search**: Record expenses (with instant discounts), income, transfers (with fees and cross-currency conversion), linked refunds, partial or batch reimbursements, in-place borrowing/lending and deposit quick entry, advances, and balance adjustments. Includes multiple ledgers with custom monthly start days, two-level categories, tag groups, cross-ledger search, bill calendar (with optional lunar calendar and holiday subtitles), templates, photo attachments, and receipt image export.
- **Assets & Multi-Currency**: Manage funding accounts, credit accounts (individual or shared credit limits, billing and due days, newest-first or FIFO repayment allocation, annual-fee progress, installment usage, and 1-click repayment), and dedicated loan and deposit groups. Features running-balance **Reconciliation Mode**, global and per-account balance masking, auto-matched vector icons for 210+ banks and payment networks, Bank Card Memos, and 157 currencies (offline manual rates or optional online updates preserving historical bill snapshots).
- **Analytics, Budgets & Plans**: Track monthly and annual total, category, and savings budgets (with linked totals and surplus/overspend rollover), custom-range **Special Budgets**, level-1/2 category trends, deduplicated tag stats, Net Worth history, and Annual Reports with offline HD poster export. Automate recurring rules, credit installments (with unposted period adjustments), borrowing, lending & deposits (with refunds and partial or full conversion to expenses), savings plans, fixed deposits, and system-level reminders across all platforms.
- **Smart Bookkeeping & Integrations**: Built-in offline colloquial Chinese quick-fill, dual-mode long-press `+` voice entry, mobile on-device offline OCR, and Android notification/accessibility capture with **Pending Bills** review (trusted merchant auto-posting with undo, card last-4 matching, and custom regex sandbox). Optionally connect custom OCR, speech, or OpenAI / Claude / Gemini endpoints (API keys stay on-device), alongside home widgets / service cards, `tallyisle://` quick links, and an opt-in local MCP server.
- **Backup, Sync & Migration**: Supports unified `.tally` full local backups (with optional passphrase encryption and custom save folders), self-hosted WebDAV / S3 multi-device sync (three-way balance-conserving merge with automatic conflict archiving), native WeChat Pay, Alipay, and standard CSV / Excel / photo-ZIP import & export (with whole-batch undo), plus a companion offline browser data converter for migrating from other bookkeeping apps.

## Build from Source

Prerequisites: **Flutter `3.47.7`** (Dart `3.13.5`); JDK 17 and Android SDK / NDK are required for Android builds.

```bash
# 1. Fetch dependencies, run static analysis, and execute tests
flutter pub get
flutter analyze
flutter test

# 2. Build release artifacts on the corresponding host OS
flutter build apk --release --target-platform android-arm64
flutter build windows --release
flutter build macos --release
flutter build linux --release
flutter build ios --release --no-codesign
```

> On Linux (`x86_64` / `arm64`), you can also run `bash tool/cloud_bootstrap.sh` to bootstrap a self-contained toolchain and run the full verification suite via `bash tool/check.sh`. For full packaging details across all platforms, see `.github/workflows/build.yml` and `.github/workflows/build-ohos.yml`.

## License

TallyIsle source code is available under the [PolyForm Noncommercial License 1.0.0](LICENSE), permitting personal study, research, and other non-commercial uses; commercial use by third parties is strictly prohibited. All commercial licensing and official value-added service rights are reserved by TallyIsle. Bundled vector bank icons are licensed under the MIT License (see **More → Help & About → Third-Party Open Source & Icon Licenses** in the app).
