import 'package:flutter/material.dart';

import '../receipt/diy_toolbar_settings_page.dart';

/// Backward-compatible `/settings` wrapper delegating directly to
/// [DiyToolbarSettingsPage] (`记账偏好`).
class SettingsPage extends StatelessWidget {
  const SettingsPage({super.key});

  @override
  Widget build(BuildContext context) => const DiyToolbarSettingsPage();
}
