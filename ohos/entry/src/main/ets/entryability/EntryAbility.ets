import AbilityConstant from '@ohos.app.ability.AbilityConstant';
import Want from '@ohos.app.ability.Want';
import { BinaryMessenger, FlutterAbility, FlutterEngine } from '@ohos/flutter_ohos';
import { AutomationBridge } from '../plugins/AutomationBridge';
import { BiometricBridge } from '../plugins/BiometricBridge';
import { FileBridge } from '../plugins/FileBridge';
import { GeneratedPluginRegistrant } from '../plugins/GeneratedPluginRegistrant';
import { ReminderBridge } from '../plugins/ReminderBridge';
import { SpeechBridge } from '../plugins/SpeechBridge';

export default class EntryAbility extends FlutterAbility {
  private fileBridge: FileBridge | null = null;
  private biometricBridge: BiometricBridge | null = null;
  private automationBridge: AutomationBridge | null = null;
  private reminderBridge: ReminderBridge | null = null;
  private speechBridge: SpeechBridge | null = null;

  private ensureAutomationBridge(): AutomationBridge {
    if (this.automationBridge == null) {
      this.automationBridge = new AutomationBridge(this.context);
    }
    return this.automationBridge;
  }

  private ensureReminderBridge(): ReminderBridge {
    if (this.reminderBridge == null) {
      this.reminderBridge = new ReminderBridge(this.context);
    }
    return this.reminderBridge;
  }

  private sanitizeWantForFlutter(want: Want): Want {
    const safeParams: Record<string, Object> = {};
    if (want.parameters != null) {
      const origParams: Record<string, Object> = want.parameters as Record<string, Object>;
      const keys: Array<string> = Object.keys(origParams);
      for (let i: number = 0; i < keys.length; i++) {
        const key: string = keys[i];
        if (key === 'launch_route' || key === 'route' || key === 'open_route') {
          continue;
        }
        safeParams[key] = origParams[key];
      }
      if (origParams['launch_route'] !== undefined) {
        origParams['launch_route'] = '';
      }
      if (origParams['route'] !== undefined) {
        origParams['route'] = '/';
      }
      if (origParams['open_route'] !== undefined) {
        origParams['open_route'] = '';
      }
    }
    if (want.action !== 'ohos.want.action.sendData' && typeof want.uri === 'string' && want.uri.length > 0) {
      want.uri = '';
    }
    const safeWant: Want = {
      bundleName: want.bundleName,
      abilityName: want.abilityName,
      deviceId: want.deviceId,
      uri: '',
      type: want.type,
      flags: want.flags,
      action: want.action,
      parameters: safeParams,
      entities: want.entities,
    };
    return safeWant;
  }

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    const handledDeepLink: boolean = this.ensureAutomationBridge().captureWant(want, false);
    if (!handledDeepLink) {
      this.ensureReminderBridge().captureWant(want, false);
    }
    const safeWant: Want = this.sanitizeWantForFlutter(want);
    super.onCreate(safeWant, launchParam);
  }

  onNewWant(want: Want, launchParams: AbilityConstant.LaunchParam): void {
    const handledDeepLink: boolean = this.ensureAutomationBridge().captureWant(want, true);
    if (!handledDeepLink) {
      this.ensureReminderBridge().captureWant(want, true);
    }
    const safeWant: Want = this.sanitizeWantForFlutter(want);
    super.onNewWant(safeWant, launchParams);
  }

  configureFlutterEngine(flutterEngine: FlutterEngine): void {
    super.configureFlutterEngine(flutterEngine);
    GeneratedPluginRegistrant.registerWith(flutterEngine);

    const messenger: BinaryMessenger = flutterEngine.dartExecutor.getBinaryMessenger();

    if (this.fileBridge == null) {
      this.fileBridge = new FileBridge(this.context);
    }
    this.fileBridge.attach(messenger);

    if (this.biometricBridge == null) {
      this.biometricBridge = new BiometricBridge();
    }
    this.biometricBridge.attach(messenger);

    this.ensureAutomationBridge().attach(messenger);
    this.ensureReminderBridge().attach(messenger);

    if (this.speechBridge == null) {
      this.speechBridge = new SpeechBridge(this.context);
    }
    this.speechBridge.attach(messenger);
  }

  cleanUpFlutterEngine(flutterEngine: FlutterEngine): void {
    if (this.fileBridge != null) {
      this.fileBridge.detach();
    }
    if (this.biometricBridge != null) {
      this.biometricBridge.detach();
    }
    if (this.automationBridge != null) {
      this.automationBridge.detach();
    }
    if (this.reminderBridge != null) {
      this.reminderBridge.detach();
    }
    if (this.speechBridge != null) {
      this.speechBridge.detach();
    }
    super.cleanUpFlutterEngine(flutterEngine);
  }

  onDestroy(): void {
    if (this.fileBridge != null) {
      this.fileBridge.detach();
      this.fileBridge = null;
    }
    if (this.biometricBridge != null) {
      this.biometricBridge.shutdown();
      this.biometricBridge = null;
    }
    if (this.automationBridge != null) {
      this.automationBridge.detach();
      this.automationBridge = null;
    }
    if (this.reminderBridge != null) {
      this.reminderBridge.detach();
      this.reminderBridge = null;
    }
    if (this.speechBridge != null) {
      this.speechBridge.shutdown();
      this.speechBridge = null;
    }
    super.onDestroy();
  }
}
