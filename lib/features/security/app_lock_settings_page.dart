import 'dart:async' show unawaited;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/adaptive.dart';
import '../../domain/rules/app_lock_rules.dart';
import '../../platform/biometrics.dart';
import '../common/common.dart';
import '../common/desktop_modal_page.dart';
import 'app_lock_providers.dart';

/// Settings page for configuring App Lock (`docs/modules/app-lock.md` R1, R4, R5):
/// - Enable 4/6-digit salted hashed PIN
/// - Change or disable PIN (requires verifying current PIN)
/// - Toggle OS biometric unlock (`ADR-008`)
/// - Select background lock timeout (`0 / 30 / 60 / 300` seconds)
class AppLockSettingsPage extends ConsumerStatefulWidget {
  const AppLockSettingsPage({super.key});

  @override
  ConsumerState<AppLockSettingsPage> createState() =>
      _AppLockSettingsPageState();
}

class _AppLockSettingsPageState extends ConsumerState<AppLockSettingsPage> {
  final _commandIds = CommandIds();
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final current = ref.read(biometricAvailabilityProvider);
      if (!current.isLoading || current.hasValue) {
        unawaited(ref.read(biometricAvailabilityProvider.notifier).refresh());
      }
    });
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _openEnableDialog() async {
    final result =
        await showTallyAdaptiveSheetOrDialog<({String pin, int length})>(
          context: context,
          builder: (_) => const _SetNewPinDialog(requireCurrentPin: false),
        );
    if (result == null || !mounted) return;

    setState(() => _busy = true);
    try {
      final service = await ref.read(appLockServiceProvider.future);
      final cmdId = _commandIds.forPayload([
        'enable',
        result.length,
        DateTime.now().microsecondsSinceEpoch,
      ]);
      await service.enableAppLock(commandId: cmdId, pin: result.pin);
      _toast('已启用应用安全锁');
    } catch (e) {
      _toast(safeMessage(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _openChangePinDialog(AppLockConfig config) async {
    final result =
        await showTallyAdaptiveSheetOrDialog<
          ({String currentPin, String newPin})
        >(
          context: context,
          builder: (_) => _ChangePinDialog(currentPinLength: config.pinLength),
        );
    if (result == null || !mounted) return;

    setState(() => _busy = true);
    try {
      final service = await ref.read(appLockServiceProvider.future);
      final cmdId = _commandIds.forPayload([
        'change-pin',
        result.newPin.length,
        DateTime.now().microsecondsSinceEpoch,
      ]);
      await service.changePin(
        commandId: cmdId,
        currentPin: result.currentPin,
        newPin: result.newPin,
      );
      _toast('密码已修改');
    } catch (e) {
      _toast(safeMessage(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _openDisableDialog(AppLockConfig config) async {
    final currentPin = await showTallyAdaptiveSheetOrDialog<String>(
      context: context,
      builder: (_) => _VerifyCurrentPinDialog(
        title: '关闭应用安全锁',
        pinLength: config.pinLength,
      ),
    );
    if (currentPin == null || !mounted) return;

    setState(() => _busy = true);
    try {
      final service = await ref.read(appLockServiceProvider.future);
      final cmdId = _commandIds.forPayload([
        'disable',
        DateTime.now().microsecondsSinceEpoch,
      ]);
      await service.disableAppLock(commandId: cmdId, currentPin: currentPin);
      _toast('已关闭应用安全锁');
    } catch (e) {
      _toast(safeMessage(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _toggleBiometric(
    AppLockConfig config,
    BiometricAvailability availability,
    bool value,
  ) async {
    if (_busy || !config.isConfigured) return;
    if (value && !availability.canAuthenticate) {
      _toast(availability.reason);
      return;
    }

    final isLinux = Theme.of(context).platform == TargetPlatform.linux;
    final rootNavigator = isLinux ? Navigator.of(context) : null;

    setState(() => _busy = true);
    try {
      final service = await ref.read(appLockServiceProvider.future);
      if (!mounted) return;
      if (value) {
        final wasLockedBeforeVerify = ref.read(appLockSessionProvider).isLocked;
        var verifyFinished = false;
        var cancelDispatched = false;
        void dispatchCancelOnce() {
          if (verifyFinished || cancelDispatched) return;
          cancelDispatched = true;
          unawaited(
            ref.read(biometricAuthenticatorProvider).cancelAuthentication(),
          );
        }

        DialogRoute<void>? linuxPromptRoute;
        if (isLinux && rootNavigator != null && rootNavigator.mounted) {
          linuxPromptRoute = DialogRoute<void>(
            context: context,
            barrierDismissible: false,
            builder: (dialogContext) => PopScope(
              canPop: true,
              onPopInvokedWithResult: (didPop, _) {
                if (didPop) {
                  dispatchCancelOnce();
                }
              },
              child: Dialog(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 400),
                  child: TallyModalScaffold(
                    title: '开启系统指纹解锁',
                    body: const Text('请触摸指纹识别器以开启快捷解锁'),
                    actions: [
                      TallySoftButton(
                        key: const Key(
                          'app_lock_settings_cancel_biometric_btn',
                        ),
                        onPressed: () {
                          dispatchCancelOnce();
                          Navigator.of(dialogContext).maybePop();
                        },
                        child: const Text('取消'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );
          unawaited(rootNavigator.push(linuxPromptRoute));
        }

        final BiometricAuthResult verify;
        try {
          verify = await ref
              .read(appLockSessionProvider.notifier)
              .verifyBiometricsForSettings(
                title: isLinux ? '请触摸指纹识别器以开启快捷解锁' : '验证生物识别以开启快捷解锁',
                subtitle: '开启后可使用系统指纹或面容解锁帐屿',
                negativeButtonText: '取消',
              );
        } finally {
          verifyFinished = true;
          if (linuxPromptRoute != null &&
              linuxPromptRoute.isActive &&
              rootNavigator != null &&
              rootNavigator.mounted) {
            rootNavigator.removeRoute(linuxPromptRoute);
          }
        }
        if (!verify.isAuthenticated) {
          _toast(verify.message);
          return;
        }
        if (!mounted ||
            (!wasLockedBeforeVerify &&
                ref.read(appLockSessionProvider).isLocked) ||
            !(ref.read(appLockConfigProvider).value?.isConfigured ?? false)) {
          return;
        }
      }
      final cmdId = _commandIds.forPayload([
        'bio-toggle',
        value,
        config.updatedAtMs,
      ]);
      await service.updateLockOptions(
        commandId: cmdId,
        biometricEnabled: value,
      );
      _toast(value ? '已开启生物识别解锁' : '已关闭生物识别解锁');
    } catch (e) {
      _toast(safeMessage(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _selectTimeout(AppLockConfig config, int seconds) async {
    if (_busy || !config.isConfigured || config.timeoutSeconds == seconds) {
      return;
    }
    setState(() => _busy = true);
    try {
      final service = await ref.read(appLockServiceProvider.future);
      final cmdId = _commandIds.forPayload([
        'timeout',
        seconds,
        config.updatedAtMs,
      ]);
      await service.updateLockOptions(
        commandId: cmdId,
        timeoutSeconds: seconds,
      );
    } catch (e) {
      _toast(safeMessage(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _pickTimeout(AppLockConfig config) async {
    final picked = await showTallyOptionSheetOrDialog<int>(
      context: context,
      title: '后台切回锁定延迟',
      selectedValue: config.timeoutSeconds,
      options: [
        for (final s in allowedLockTimeouts)
          TallyOptionItem<int>(
            key: Key('app_lock_timeout_$s'),
            value: s,
            label: lockTimeoutLabel(s),
          ),
      ],
    );
    if (picked == null || !mounted) return;
    await _selectTimeout(config, picked);
  }

  @override
  Widget build(BuildContext context) {
    final configAsync = ref.watch(appLockConfigProvider);
    final bioAsync = ref.watch(biometricAvailabilityProvider);
    final isDesktop = DesktopAdaptive.isDesktop(context);
    final isPopupModal = isCenteredModalPopupRoute(context);

    return DesktopModalEscapeScope(
      enabled: isPopupModal,
      child: Scaffold(
        key: const Key('app_lock_settings_page'),
        appBar: AppBar(
          automaticallyImplyLeading: !isPopupModal,
          scrolledUnderElevation: isDesktop ? 0 : null,
          title: const Text('应用安全锁'),
          actions: buildModalAppBarActions(context, isModal: isPopupModal),
        ),
        body: asyncBody(configAsync, (config) {
          final bio =
              bioAsync.value ??
              const BiometricAvailability(
                status: BiometricAvailabilityStatus.unsupportedPlatform,
                reason: '正在检测设备生物识别支持状态…',
              );

          final desktopHasBiometricHardware =
              bio.status != BiometricAvailabilityStatus.noHardware &&
              bio.status != BiometricAvailabilityStatus.unsupportedPlatform;
          final showBiometricSwitch =
              !isDesktop ||
              desktopHasBiometricHardware ||
              (config.isConfigured && config.biometricEnabled);

          final listView = ListView(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 24),
            children: [
              TallySettingsSection(
                title: '安全锁',
                caption: (showBiometricSwitch && !bio.canAuthenticate)
                    ? bio.reason
                    : null,
                children: [
                  TallySwitchRow(
                    switchKey: const Key('app_lock_enable_switch'),
                    title: '启用数字密码安全锁',
                    value: config.isConfigured,
                    onChanged: _busy
                        ? null
                        : (next) => next
                              ? _openEnableDialog()
                              : _openDisableDialog(config),
                  ),
                  if (showBiometricSwitch)
                    TallySwitchRow(
                      switchKey: const Key('app_lock_biometric_switch'),
                      title: '使用系统生物识别解锁',
                      value: config.isConfigured && config.biometricEnabled,
                      onChanged:
                          (!_busy &&
                              config.isConfigured &&
                              (bio.canAuthenticate || config.biometricEnabled))
                          ? (v) => _toggleBiometric(config, bio, v)
                          : null,
                    ),
                ],
              ),
              const SizedBox(height: 16),
              TallySettingsSection(
                title: '锁定设置',
                children: [
                  TallyValueNavRow(
                    rowKey: const Key('app_lock_timeout_row'),
                    title: '后台切回锁定延迟',
                    value: lockTimeoutLabel(config.timeoutSeconds),
                    valueTone: config.isConfigured
                        ? TallyValueTone.neutral
                        : TallyValueTone.muted,
                    enabled: !_busy && config.isConfigured,
                    onTap: () => _pickTimeout(config),
                  ),
                  if (config.isConfigured) ...[
                    TallyValueNavRow(
                      rowKey: const Key('app_lock_change_pin_tile'),
                      title: '修改数字密码',
                      value: '${config.pinLength} 位',
                      enabled: !_busy,
                      onTap: () => _openChangePinDialog(config),
                    ),
                    TallyActionRow(
                      rowKey: const Key('app_lock_lock_now_button'),
                      title: '立即锁定',
                      enabled: !_busy,
                      onTap: () {
                        ref.read(appLockSessionProvider.notifier).lockNow();
                        _toast('应用已锁定');
                      },
                    ),
                  ],
                ],
              ),
            ],
          );

          if (isDesktop) {
            return Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 800),
                child: listView,
              ),
            );
          }
          return listView;
        }),
      ),
    );
  }
}

class _SetNewPinDialog extends StatefulWidget {
  const _SetNewPinDialog({required this.requireCurrentPin});
  final bool requireCurrentPin;

  @override
  State<_SetNewPinDialog> createState() => _SetNewPinDialogState();
}

class _SetNewPinDialogState extends State<_SetNewPinDialog> {
  int _pinLength = 4;
  final _pinController = TextEditingController();
  final _confirmController = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _pinController.dispose();
    _confirmController.dispose();
    super.dispose();
  }

  void _submit() {
    final pin = _pinController.text.trim();
    final confirmPin = _confirmController.text.trim();
    try {
      validatePinFormat(pin, expectedLength: _pinLength);
    } catch (e) {
      setState(() => _error = safeMessage(e));
      return;
    }
    if (pin != confirmPin) {
      setState(() => _error = '两次输入的密码不一致');
      return;
    }
    Navigator.of(context).pop((pin: pin, length: _pinLength));
  }

  @override
  Widget build(BuildContext context) {
    return TallyModalScaffold(
      title: '设置安全锁密码',
      body: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            width: double.infinity,
            child: SegmentedButton<int>(
              key: const Key('set_pin_length_selector'),
              showSelectedIcon: false,
              segments: const [
                ButtonSegment<int>(
                  value: 4,
                  label: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text('4 位密码', maxLines: 1, softWrap: false),
                  ),
                ),
                ButtonSegment<int>(
                  value: 6,
                  label: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text('6 位密码', maxLines: 1, softWrap: false),
                  ),
                ),
              ],
              selected: <int>{_pinLength},
              onSelectionChanged: (s) => setState(() {
                _pinLength = s.first;
                _pinController.clear();
                _confirmController.clear();
                _error = null;
              }),
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            key: const Key('new_pin_input'),
            controller: _pinController,
            keyboardType: TextInputType.number,
            obscureText: true,
            maxLength: _pinLength,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            decoration: InputDecoration(labelText: '输入 $_pinLength 位数字密码'),
          ),
          const SizedBox(height: 12),
          TextField(
            key: const Key('confirm_pin_input'),
            controller: _confirmController,
            keyboardType: TextInputType.number,
            obscureText: true,
            maxLength: _pinLength,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            decoration: InputDecoration(
              labelText: '再次确认 $_pinLength 位数字密码',
              errorText: _error,
            ),
          ),
        ],
      ),
      actions: [
        TallySoftButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const Key('confirm_set_pin_button'),
          onPressed: _submit,
          child: const Text('保存'),
        ),
      ],
    );
  }
}

class _ChangePinDialog extends StatefulWidget {
  const _ChangePinDialog({required this.currentPinLength});
  final int currentPinLength;

  @override
  State<_ChangePinDialog> createState() => _ChangePinDialogState();
}

class _ChangePinDialogState extends State<_ChangePinDialog> {
  late int _newLength = widget.currentPinLength;
  final _currentController = TextEditingController();
  final _newController = TextEditingController();
  final _confirmController = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _currentController.dispose();
    _newController.dispose();
    _confirmController.dispose();
    super.dispose();
  }

  void _submit() {
    final currentPin = _currentController.text.trim();
    final newPin = _newController.text.trim();
    final confirmPin = _confirmController.text.trim();
    try {
      validatePinFormat(currentPin, expectedLength: widget.currentPinLength);
      validatePinFormat(newPin, expectedLength: _newLength);
    } catch (e) {
      setState(() => _error = safeMessage(e));
      return;
    }
    if (newPin != confirmPin) {
      setState(() => _error = '两次输入的新密码不一致');
      return;
    }
    Navigator.of(context).pop((currentPin: currentPin, newPin: newPin));
  }

  @override
  Widget build(BuildContext context) {
    return TallyModalScaffold(
      title: '修改数字密码',
      body: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            key: const Key('change_current_pin_input'),
            controller: _currentController,
            keyboardType: TextInputType.number,
            obscureText: true,
            maxLength: widget.currentPinLength,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            decoration: InputDecoration(
              labelText: '当前 ${widget.currentPinLength} 位密码',
            ),
          ),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            child: SegmentedButton<int>(
              showSelectedIcon: false,
              segments: const [
                ButtonSegment<int>(
                  value: 4,
                  label: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text('新 4 位', maxLines: 1, softWrap: false),
                  ),
                ),
                ButtonSegment<int>(
                  value: 6,
                  label: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text('新 6 位', maxLines: 1, softWrap: false),
                  ),
                ),
              ],
              selected: <int>{_newLength},
              onSelectionChanged: (s) => setState(() {
                _newLength = s.first;
                _newController.clear();
                _confirmController.clear();
                _error = null;
              }),
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            key: const Key('change_new_pin_input'),
            controller: _newController,
            keyboardType: TextInputType.number,
            obscureText: true,
            maxLength: _newLength,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            decoration: InputDecoration(labelText: '输入新 $_newLength 位密码'),
          ),
          const SizedBox(height: 12),
          TextField(
            key: const Key('change_confirm_pin_input'),
            controller: _confirmController,
            keyboardType: TextInputType.number,
            obscureText: true,
            maxLength: _newLength,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            decoration: InputDecoration(
              labelText: '确认新 $_newLength 位密码',
              errorText: _error,
            ),
          ),
        ],
      ),
      actions: [
        TallySoftButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const Key('confirm_change_pin_button'),
          onPressed: _submit,
          child: const Text('确认修改'),
        ),
      ],
    );
  }
}

class _VerifyCurrentPinDialog extends StatefulWidget {
  const _VerifyCurrentPinDialog({required this.title, required this.pinLength});
  final String title;
  final int pinLength;

  @override
  State<_VerifyCurrentPinDialog> createState() =>
      _VerifyCurrentPinDialogState();
}

class _VerifyCurrentPinDialogState extends State<_VerifyCurrentPinDialog> {
  final _pinController = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _pinController.dispose();
    super.dispose();
  }

  void _submit() {
    final pin = _pinController.text.trim();
    try {
      validatePinFormat(pin, expectedLength: widget.pinLength);
    } catch (e) {
      setState(() => _error = safeMessage(e));
      return;
    }
    Navigator.of(context).pop(pin);
  }

  @override
  Widget build(BuildContext context) {
    return TallyModalScaffold(
      title: widget.title,
      body: TextField(
        key: const Key('verify_current_pin_input'),
        controller: _pinController,
        keyboardType: TextInputType.number,
        obscureText: true,
        maxLength: widget.pinLength,
        inputFormatters: [FilteringTextInputFormatter.digitsOnly],
        decoration: InputDecoration(
          labelText: '请输入当前 ${widget.pinLength} 位密码确认',
          errorText: _error,
        ),
      ),
      actions: [
        TallySoftButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const Key('confirm_verify_pin_button'),
          onPressed: _submit,
          child: const Text('确认'),
        ),
      ],
    );
  }
}
