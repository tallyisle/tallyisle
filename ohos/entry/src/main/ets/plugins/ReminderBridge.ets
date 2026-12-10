import {
  Any,
  BinaryMessenger,
  Log,
  MethodCall,
  MethodCallHandler,
  MethodChannel,
  MethodResult,
} from '@ohos/flutter_ohos';
import { BusinessError } from '@ohos.base';
import common from '@ohos.app.ability.common';
import Want from '@ohos.app.ability.Want';
import fs from '@ohos.file.fs';
import notificationManager from '@ohos.notificationManager';
import reminderAgentManager from '@ohos.reminderAgentManager';

const TAG: string = 'TallyIsleReminderBridge';
const CHANNEL_NAME: string = 'com.tallyisle/reminders';
const STORE_FILE_NAME: string = 'reminders_ohos.json';
const EXTRA_LAUNCH_ROUTE: string = 'launch_route';
const DEFAULT_REMINDER_TIP: string = '是时候来记账啦！';
const DEFAULT_LAUNCH_ROUTE: string = '/record/new';
const APP_BUNDLE_NAME: string = 'com.tallyisle.app';
const APP_ABILITY_NAME: string = 'EntryAbility';
const KIND_DAILY: string = 'daily';
const KIND_ONCE: string = 'once';

class PersistedReminderRecord {
  id: number;
  kind: string;
  hour: number;
  minute: number;
  year: number;
  month: number;
  day: number;
  fireAtEpochMs: number;
  title: string;
  body: string;
  route: string;
  osReminderId: number;
  weekdays: Array<number>;

  constructor(
    id: number,
    kind: string,
    hour: number,
    minute: number,
    year: number,
    month: number,
    day: number,
    fireAtEpochMs: number,
    title: string,
    body: string,
    route: string,
    osReminderId: number,
    weekdays: Array<number>
  ) {
    this.id = id;
    this.kind = kind;
    this.hour = hour;
    this.minute = minute;
    this.year = year;
    this.month = month;
    this.day = day;
    this.fireAtEpochMs = fireAtEpochMs;
    this.title = title;
    this.body = body;
    this.route = route;
    this.osReminderId = osReminderId;
    this.weekdays = weekdays;
  }
}

class PersistedStorePayload {
  agentDenied: boolean;
  items: Array<PersistedReminderRecord>;

  constructor(agentDenied: boolean, items: Array<PersistedReminderRecord>) {
    this.agentDenied = agentDenied;
    this.items = items;
  }
}

class LaunchRouteAckCallback implements MethodResult {
  private bridge: ReminderBridge;
  private expectedRoute: string;

  constructor(bridge: ReminderBridge, expectedRoute: string) {
    this.bridge = bridge;
    this.expectedRoute = expectedRoute;
  }

  success = (handled: Any): void => {
    if (handled === true) {
      this.bridge.acknowledgeLaunchRoute(this.expectedRoute);
    }
  };

  error = (_code: string, _msg: string, _details: Any): void => {};

  notImplemented = (): void => {};
}

function clampInt(value: number, minVal: number, maxVal: number): number {
  const truncated: number = Math.trunc(value);
  if (truncated < minVal) {
    return minVal;
  }
  if (truncated > maxVal) {
    return maxVal;
  }
  return truncated;
}

function computeSafeNotificationId(id: number): number {
  const positiveId: number = id < 0 ? 0 : Math.trunc(id);
  if (positiveId >= 1000000) {
    return positiveId % 2000000000;
  }
  return 40000 + positiveId;
}

function isPositiveIntegerDigits(text: string): boolean {
  if (text.length === 0 || text.length > 18) {
    return false;
  }
  const firstCode: number = text.charCodeAt(0);
  if (firstCode < 49 || firstCode > 57) {
    return false;
  }
  for (let i: number = 1; i < text.length; i++) {
    const code: number = text.charCodeAt(i);
    if (code < 48 || code > 57) {
      return false;
    }
  }
  return true;
}

function isSafeCaptureToken(text: string): boolean {
  if (text.length === 0 || text.length > 128) {
    return false;
  }
  for (let i: number = 0; i < text.length; i++) {
    const code: number = text.charCodeAt(i);
    const isDigit: boolean = code >= 48 && code <= 57;
    const isUpper: boolean = code >= 65 && code <= 90;
    const isLower: boolean = code >= 97 && code <= 122;
    const isPunct: boolean =
      code === 45 || // '-'
      code === 46 || // '.'
      code === 95 || // '_'
      code === 58 || // ':'
      code === 37; // '%'
    if (!isDigit && !isUpper && !isLower && !isPunct) {
      return false;
    }
  }
  return true;
}

function isSafeRecordIdToken(text: string): boolean {
  if (text.length === 0 || text.length > 128 || text === 'new') {
    return false;
  }
  for (let i: number = 0; i < text.length; i++) {
    const code: number = text.charCodeAt(i);
    const isDigit: boolean = code >= 48 && code <= 57;
    const isUpper: boolean = code >= 65 && code <= 90;
    const isLower: boolean = code >= 97 && code <= 122;
    const isHyphenOrUnderscore: boolean = code === 45 || code === 95;
    if (!isDigit && !isUpper && !isLower && !isHyphenOrUnderscore) {
      return false;
    }
  }
  return true;
}

function sanitizeExternalLaunchRoute(rawRoute: string): string | null {
  const route: string = rawRoute.trim();
  if (route.length === 0 || route.length > 256) {
    return null;
  }
  if (!route.startsWith('/') || route.startsWith('//')) {
    return null;
  }
  for (let i: number = 0; i < route.length; i++) {
    const code: number = route.charCodeAt(i);
    if (code <= 32 || code === 127) {
      return null;
    }
  }
  if (
    route === '/' ||
    route === '/calendar' ||
    route === '/record/new' ||
    route === '/reminders' ||
    route === '/periodic' ||
    route === '/automation/auto-bill' ||
    route === '/automation/auto-bill?tab=drafts' ||
    route === '/automation/smart-bill' ||
    route === '/automation/ocr'
  ) {
    return route;
  }
  if (route.startsWith('/assets/')) {
    return isPositiveIntegerDigits(route.substring('/assets/'.length)) ? route : null;
  }
  if (route.startsWith('/debts/')) {
    return isPositiveIntegerDigits(route.substring('/debts/'.length)) ? route : null;
  }
  if (route.startsWith('/deposits?assetId=')) {
    return isPositiveIntegerDigits(route.substring('/deposits?assetId='.length)) ? route : null;
  }
  if (route.startsWith('/automation/auto-bill?draftId=')) {
    return isPositiveIntegerDigits(route.substring('/automation/auto-bill?draftId='.length))
      ? route
      : null;
  }
  if (route.startsWith('/automation/auto-bill?captureId=')) {
    return isSafeCaptureToken(route.substring('/automation/auto-bill?captureId='.length))
      ? route
      : null;
  }
  if (route.startsWith('/record/')) {
    const tail: string = route.substring('/record/'.length);
    const idPart: string = tail.endsWith('/edit')
      ? tail.substring(0, tail.length - '/edit'.length)
      : tail;
    return isSafeRecordIdToken(idPart) ? route : null;
  }
  return null;
}

function isAgentPermissionDeniedError(err: BusinessError | null | undefined): boolean {
  if (err == null) {
    return false;
  }
  if (typeof err.code === 'number') {
    return Math.trunc(err.code) === 201;
  }
  const text: string = JSON.stringify(err);
  return text.indexOf('"code":201') >= 0 || text.indexOf('"code":"201"') >= 0;
}

function normalizeWeekdays(raw: Any): Array<number> {
  if (!(raw instanceof Array)) {
    return [1, 2, 3, 4, 5, 6, 7];
  }
  const list: Array<Any> = raw as Array<Any>;
  const seen: Array<boolean> = [false, false, false, false, false, false, false, false];
  for (let i: number = 0; i < list.length; i++) {
    const item: Any = list[i];
    if (typeof item === 'number') {
      const day: number = Math.trunc(item);
      if (day >= 1 && day <= 7) {
        seen[day] = true;
      }
    }
  }
  const out: Array<number> = new Array<number>();
  for (let d: number = 1; d <= 7; d++) {
    if (seen[d]) {
      out.push(d);
    }
  }
  return out.length > 0 ? out : [1, 2, 3, 4, 5, 6, 7];
}

function parseIncomingReminders(rawArg: Any): Array<PersistedReminderRecord> {
  const parsed: Array<PersistedReminderRecord> = new Array<PersistedReminderRecord>();
  if (!(rawArg instanceof Array)) {
    return parsed;
  }
  const items: Array<Any> = rawArg as Array<Any>;
  for (let i: number = 0; i < items.length; i++) {
    const entry: Any = items[i];
    if (entry instanceof Map) {
      const map: Map<Any, Any> = entry as Map<Any, Any>;
      const rawId: Any = map.get('id');
      if (typeof rawId !== 'number') {
        continue;
      }
      const rawKind: Any = map.get('kind');
      const rawHour: Any = map.get('hour');
      const rawMinute: Any = map.get('minute');
      const rawYear: Any = map.get('year');
      const rawMonth: Any = map.get('month');
      const rawDay: Any = map.get('day');
      const rawFireAt: Any = map.get('fireAtEpochMs');
      const rawTitle: Any = map.get('title');
      const rawBody: Any = map.get('body');
      const rawRoute: Any = map.get('route');
      const rawWeekdays: Any = map.get('weekdays');

      const kind: string =
        typeof rawKind === 'string' && rawKind.trim().toLowerCase() === KIND_ONCE
          ? KIND_ONCE
          : KIND_DAILY;
      const hour: number = typeof rawHour === 'number' ? clampInt(rawHour, 0, 23) : 20;
      const minute: number = typeof rawMinute === 'number' ? clampInt(rawMinute, 0, 59) : 0;
      const year: number = typeof rawYear === 'number' ? clampInt(rawYear, 1970, 2100) : 0;
      const month: number = typeof rawMonth === 'number' ? clampInt(rawMonth, 1, 12) : 0;
      const day: number = typeof rawDay === 'number' ? clampInt(rawDay, 1, 31) : 0;
      let fireAtEpochMs: number = typeof rawFireAt === 'number' ? Math.trunc(rawFireAt) : 0;
      if (kind === KIND_ONCE && fireAtEpochMs <= 0 && year > 0 && month > 0 && day > 0) {
        fireAtEpochMs = new Date(year, month - 1, day, hour, minute, 0, 0).getTime();
      }
      const title: string =
        typeof rawTitle === 'string' && rawTitle.trim().length > 0
          ? rawTitle
          : DEFAULT_REMINDER_TIP;
      const body: string = typeof rawBody === 'string' ? rawBody : '';
      const route: string =
        typeof rawRoute === 'string' && rawRoute.trim().length > 0
          ? rawRoute
          : DEFAULT_LAUNCH_ROUTE;
      const weekdays: Array<number> = normalizeWeekdays(rawWeekdays);

      const rec: PersistedReminderRecord = new PersistedReminderRecord(
        Math.trunc(rawId),
        kind,
        hour,
        minute,
        year,
        month,
        day,
        fireAtEpochMs,
        title,
        body,
        route,
        -1,
        weekdays
      );
      parsed.push(rec);
    }
  }
  return parsed;
}

export class ReminderBridge implements MethodCallHandler {
  private context: common.UIAbilityContext;
  private channel: MethodChannel | null = null;
  private pendingLaunchRoute: string | null = null;
  private agentReminderDenied: boolean = false;

  constructor(context: common.UIAbilityContext) {
    this.context = context;
    const initialStore: PersistedStorePayload = this.readStore();
    this.agentReminderDenied = initialStore.agentDenied;
  }

  acknowledgeLaunchRoute(route: string): void {
    if (this.pendingLaunchRoute === route) {
      this.pendingLaunchRoute = null;
    }
  }

  attach(messenger: BinaryMessenger): void {
    this.detach();
    const methodChannel: MethodChannel = new MethodChannel(messenger, CHANNEL_NAME);
    methodChannel.setMethodCallHandler(this);
    this.channel = methodChannel;
  }

  detach(): void {
    if (this.channel != null) {
      this.channel.setMethodCallHandler(null);
      this.channel = null;
    }
  }

  captureWant(want: Want | null, notifyFlutter: boolean): void {
    if (want == null || want.parameters == null) {
      return;
    }
    const params: Record<string, Object> = want.parameters as Record<string, Object>;
    const rawRoute: Object | undefined = params[EXTRA_LAUNCH_ROUTE];
    if (rawRoute !== undefined) {
      params[EXTRA_LAUNCH_ROUTE] = '';
    }
    if (typeof rawRoute !== 'string') {
      return;
    }
    const route: string | null = sanitizeExternalLaunchRoute(rawRoute);
    if (route == null) {
      return;
    }
    this.pendingLaunchRoute = route;

    const activeChannel: MethodChannel | null = this.channel;
    if (notifyFlutter && activeChannel != null) {
      const replyCallback: LaunchRouteAckCallback = new LaunchRouteAckCallback(this, route);
      activeChannel.invokeMethod('onLaunchRoute', route, replyCallback);
    }
  }

  onMethodCall(call: MethodCall, result: MethodResult): void {
    switch (call.method) {
      case 'syncReminders':
        this.handleSyncReminders(call, result);
        break;
      case 'cancelReminder':
        this.handleCancelReminder(call, result);
        break;
      case 'cancelAll':
        this.handleCancelAll(result);
        break;
      case 'areNotificationsEnabled':
        this.handleAreNotificationsEnabled(result);
        break;
      case 'requestPermission':
        this.handleRequestPermission(result);
        break;
      case 'openNotificationSettings':
      case 'openExactAlarmSettings':
      case 'openBatteryOptimizationSettings':
      case 'openAutostartSettings':
        this.handleOpenNotificationSettings(result);
        break;
      case 'getDeliveryDiagnostics':
        this.handleGetDeliveryDiagnostics(result);
        break;
      case 'consumePendingLaunchRoute': {
        const rawPending: string | null = this.pendingLaunchRoute;
        this.pendingLaunchRoute = null;
        const safePending: string | null =
          rawPending == null ? null : sanitizeExternalLaunchRoute(rawPending);
        result.success(safePending);
        break;
      }
      default:
        result.notImplemented();
        break;
    }
  }

  private handleAreNotificationsEnabled(result: MethodResult): void {
    notificationManager.isNotificationEnabled().then((enabled: boolean): void => {
      result.success(enabled);
    }).catch((_err: Error): void => {
      result.success(false);
    });
  }

  private handleGetDeliveryDiagnostics(result: MethodResult): void {
    notificationManager.isNotificationEnabled().then((enabled: boolean): void => {
      const diagnostics: Map<string, boolean> = new Map<string, boolean>();
      diagnostics.set('notificationsEnabled', enabled);
      diagnostics.set('exactAlarmGranted', true);
      diagnostics.set('ignoringBatteryOptimizations', true);
      diagnostics.set('canOpenOemAutostart', false);
      diagnostics.set('isSandboxedLinux', false);
      diagnostics.set('agentReminderDenied', this.agentReminderDenied);
      result.success(diagnostics);
    }).catch((_err: Error): void => {
      const fallbackDiagnostics: Map<string, boolean> = new Map<string, boolean>();
      fallbackDiagnostics.set('notificationsEnabled', false);
      fallbackDiagnostics.set('exactAlarmGranted', true);
      fallbackDiagnostics.set('ignoringBatteryOptimizations', true);
      fallbackDiagnostics.set('canOpenOemAutostart', false);
      fallbackDiagnostics.set('isSandboxedLinux', false);
      fallbackDiagnostics.set('agentReminderDenied', this.agentReminderDenied);
      result.success(fallbackDiagnostics);
    });
  }

  private handleRequestPermission(result: MethodResult): void {
    notificationManager.requestEnableNotification(this.context).then((): void => {
      notificationManager.isNotificationEnabled().then((enabled: boolean): void => {
        result.success(enabled);
      }).catch((_innerErr: Error): void => {
        result.success(false);
      });
    }).catch((_err: Error): void => {
      // requestEnableNotification rejects if already enabled or dismissed; check actual state.
      notificationManager.isNotificationEnabled().then((enabled: boolean): void => {
        result.success(enabled);
      }).catch((_innerErr: Error): void => {
        result.success(false);
      });
    });
  }

  private handleOpenNotificationSettings(result: MethodResult): void {
    notificationManager.openNotificationSettings(this.context).then((): void => {
      result.success(null);
    }).catch((_err: Error): void => {
      const settingsParams: Record<string, Object> = {
        'pushParams': APP_BUNDLE_NAME,
      };
      const fallbackWant: Want = {
        bundleName: 'com.huawei.hmos.settings',
        abilityName: 'com.huawei.hmos.settings.MainAbility',
        uri: 'application_info_entry',
        parameters: settingsParams,
      };
      this.context.startAbility(fallbackWant).then((): void => {
        result.success(null);
      }).catch((fallbackErr: Error): void => {
        Log.e(TAG, 'Failed opening notification settings: ' + JSON.stringify(fallbackErr));
        result.error('SETTINGS_UNAVAILABLE', '无法打开系统通知设置', null);
      });
    });
  }

  private handleSyncReminders(call: MethodCall, result: MethodResult): void {
    const incoming: Array<PersistedReminderRecord> = parseIncomingReminders(
      call.argument('reminders')
    );
    this.syncAsync(incoming).then((): void => {
      result.success(null);
    }).catch((err: Error): void => {
      Log.e(TAG, 'syncReminders failed: ' + JSON.stringify(err));
      result.success(null);
    });
  }

  private handleCancelReminder(call: MethodCall, result: MethodResult): void {
    const idArg: Any = call.argument('id');
    if (typeof idArg !== 'number') {
      result.success(null);
      return;
    }
    const targetId: number = Math.trunc(idArg);
    this.cancelOneAsync(targetId).then((): void => {
      result.success(null);
    }).catch((_err: Error): void => {
      result.success(null);
    });
  }

  private handleCancelAll(result: MethodResult): void {
    this.cancelAllAsync().then((): void => {
      result.success(null);
    }).catch((_err: Error): void => {
      result.success(null);
    });
  }

  private async syncAsync(incoming: Array<PersistedReminderRecord>): Promise<void> {
    const existingPayload: PersistedStorePayload = this.readStore();
    const existing: Array<PersistedReminderRecord> = existingPayload.items;
    try {
      await reminderAgentManager.cancelAllReminders();
    } catch (_ignoreCancelAll) {
      // Ignore if reminder agent permission is unavailable or unsupported;
      // sweeps any orphaned OS reminders left behind by a prior mid-sync process kill.
    }
    for (let i: number = 0; i < existing.length; i++) {
      if (existing[i].osReminderId >= 0) {
        try {
          await reminderAgentManager.cancelReminder(existing[i].osReminderId);
        } catch (_ignoreCancel) {
          // Ignore already-expired or unpermitted reminder cancellations.
        }
      }
    }

    const nowMs: number = Date.now();
    const activeIncoming: Array<PersistedReminderRecord> = new Array<PersistedReminderRecord>();
    let sawPermissionDenied: boolean = false;
    let sawPublishSuccess: boolean = false;

    for (let i: number = 0; i < incoming.length; i++) {
      const item: PersistedReminderRecord = incoming[i];
      if (item.kind === KIND_ONCE) {
        if (item.year <= 0 || item.month <= 0 || item.day <= 0) {
          continue;
        }
        if (item.fireAtEpochMs > 0 && item.fireAtEpochMs <= nowMs) {
          continue;
        }
      }

      const launchParams: Record<string, Object> = {
        'launch_route': item.route,
      };
      const wantAgentInfo: reminderAgentManager.WantAgent = {
        pkgName: APP_BUNDLE_NAME,
        abilityName: APP_ABILITY_NAME,
        parameters: launchParams,
      };

      try {
        let osId: number = -1;
        if (item.kind === KIND_ONCE) {
          const targetDateTime: reminderAgentManager.LocalDateTime = {
            year: item.year,
            month: item.month,
            day: item.day,
            hour: item.hour,
            minute: item.minute,
            second: 0,
          };
          const calReq: reminderAgentManager.ReminderRequestCalendar = {
            reminderType: reminderAgentManager.ReminderType.REMINDER_TYPE_CALENDAR,
            dateTime: targetDateTime,
            title: item.title,
            content: item.body,
            notificationId: computeSafeNotificationId(item.id),
            slotType: notificationManager.SlotType.SOCIAL_COMMUNICATION,
            tapDismissed: true,
            wantAgent: wantAgentInfo,
          };
          osId = await reminderAgentManager.publishReminder(calReq);
        } else {
          const alarmReq: reminderAgentManager.ReminderRequestAlarm = {
            reminderType: reminderAgentManager.ReminderType.REMINDER_TYPE_ALARM,
            hour: item.hour,
            minute: item.minute,
            daysOfWeek: normalizeWeekdays(item.weekdays),
            title: item.title,
            content: item.body,
            notificationId: computeSafeNotificationId(item.id),
            slotType: notificationManager.SlotType.SOCIAL_COMMUNICATION,
            tapDismissed: true,
            wantAgent: wantAgentInfo,
          };
          osId = await reminderAgentManager.publishReminder(alarmReq);
        }
        item.osReminderId = osId;
        sawPublishSuccess = true;
      } catch (pubErr) {
        // Consumer builds without PUBLISH_AGENT_REMINDER ACL receive 201;
        // record status honestly while keeping persisted reminder data intact.
        const bizErr: BusinessError = pubErr as BusinessError;
        if (isAgentPermissionDeniedError(bizErr)) {
          sawPermissionDenied = true;
        }
        Log.w(TAG, 'publishReminder degraded cleanly: ' + JSON.stringify(pubErr));
        item.osReminderId = -1;
      }

      activeIncoming.push(item);
    }

    if (sawPublishSuccess) {
      this.agentReminderDenied = false;
    } else if (sawPermissionDenied) {
      this.agentReminderDenied = true;
    }

    this.writeStore(activeIncoming);
  }

  private async cancelOneAsync(id: number): Promise<void> {
    const existingPayload: PersistedStorePayload = this.readStore();
    const existing: Array<PersistedReminderRecord> = existingPayload.items;
    const remaining: Array<PersistedReminderRecord> = new Array<PersistedReminderRecord>();
    for (let i: number = 0; i < existing.length; i++) {
      if (existing[i].id === id) {
        if (existing[i].osReminderId >= 0) {
          try {
            await reminderAgentManager.cancelReminder(existing[i].osReminderId);
          } catch (_ignoreCancel) {
            // Best-effort OS reminder cancellation.
          }
        }
      } else {
        remaining.push(existing[i]);
      }
    }
    this.writeStore(remaining);
  }

  private async cancelAllAsync(): Promise<void> {
    const existingPayload: PersistedStorePayload = this.readStore();
    const existing: Array<PersistedReminderRecord> = existingPayload.items;
    for (let i: number = 0; i < existing.length; i++) {
      if (existing[i].osReminderId >= 0) {
        try {
          await reminderAgentManager.cancelReminder(existing[i].osReminderId);
        } catch (_ignoreCancel) {
          // Best-effort individual cancellation.
        }
      }
    }
    try {
      await reminderAgentManager.cancelAllReminders();
    } catch (_ignoreCancelAll) {
      // Ignore if reminder agent permission is unavailable.
    }
    this.writeStore(new Array<PersistedReminderRecord>());
  }

  private storeFilePath(): string {
    return this.context.filesDir + '/' + STORE_FILE_NAME;
  }

  private parseRecordArray(rawList: Array<Object>): Array<PersistedReminderRecord> {
    const out: Array<PersistedReminderRecord> = new Array<PersistedReminderRecord>();
    for (let i: number = 0; i < rawList.length; i++) {
      const itemObj: Record<string, Object> = rawList[i] as Record<string, Object>;
      if (itemObj == null || typeof itemObj['id'] !== 'number') {
        continue;
      }
      const idVal: number = Math.trunc(itemObj['id'] as number);
      const kindVal: string =
        typeof itemObj['kind'] === 'string' && (itemObj['kind'] as string) === KIND_ONCE
          ? KIND_ONCE
          : KIND_DAILY;
      const hourVal: number =
        typeof itemObj['hour'] === 'number' ? clampInt(itemObj['hour'] as number, 0, 23) : 20;
      const minVal: number =
        typeof itemObj['minute'] === 'number' ? clampInt(itemObj['minute'] as number, 0, 59) : 0;
      const yearVal: number =
        typeof itemObj['year'] === 'number' ? clampInt(itemObj['year'] as number, 0, 2100) : 0;
      const monthVal: number =
        typeof itemObj['month'] === 'number' ? clampInt(itemObj['month'] as number, 0, 12) : 0;
      const dayVal: number =
        typeof itemObj['day'] === 'number' ? clampInt(itemObj['day'] as number, 0, 31) : 0;
      const fireAtVal: number =
        typeof itemObj['fireAtEpochMs'] === 'number'
          ? Math.trunc(itemObj['fireAtEpochMs'] as number)
          : 0;
      const titleVal: string =
        typeof itemObj['title'] === 'string' ? (itemObj['title'] as string) : DEFAULT_REMINDER_TIP;
      const bodyVal: string =
        typeof itemObj['body'] === 'string' ? (itemObj['body'] as string) : '';
      const routeVal: string =
        typeof itemObj['route'] === 'string'
          ? (itemObj['route'] as string)
          : DEFAULT_LAUNCH_ROUTE;
      const osIdVal: number =
        typeof itemObj['osReminderId'] === 'number'
          ? Math.trunc(itemObj['osReminderId'] as number)
          : -1;
      const weekdaysVal: Array<number> = normalizeWeekdays(itemObj['weekdays']);
      out.push(
        new PersistedReminderRecord(
          idVal,
          kindVal,
          hourVal,
          minVal,
          yearVal,
          monthVal,
          dayVal,
          fireAtVal,
          titleVal,
          bodyVal,
          routeVal,
          osIdVal,
          weekdaysVal
        )
      );
    }
    return out;
  }

  private readStore(): PersistedStorePayload {
    const path: string = this.storeFilePath();
    try {
      if (!fs.accessSync(path)) {
        return new PersistedStorePayload(false, new Array<PersistedReminderRecord>());
      }
      const text: string = fs.readTextSync(path);
      if (!text || text.trim().length === 0) {
        return new PersistedStorePayload(false, new Array<PersistedReminderRecord>());
      }
      const parsedJson: Object = JSON.parse(text);
      if (parsedJson instanceof Array) {
        return new PersistedStorePayload(
          false,
          this.parseRecordArray(parsedJson as Array<Object>)
        );
      }
      const rootObj: Record<string, Object> = parsedJson as Record<string, Object>;
      const denied: boolean =
        rootObj != null && typeof rootObj['agentDenied'] === 'boolean'
          ? (rootObj['agentDenied'] as boolean)
          : false;
      const rawItems: Object | undefined = rootObj != null ? rootObj['items'] : undefined;
      if (rawItems instanceof Array) {
        return new PersistedStorePayload(
          denied,
          this.parseRecordArray(rawItems as Array<Object>)
        );
      }
      return new PersistedStorePayload(denied, new Array<PersistedReminderRecord>());
    } catch (_err) {
      // Ignore corrupted store and start fresh.
    }
    return new PersistedStorePayload(false, new Array<PersistedReminderRecord>());
  }

  private writeStore(records: Array<PersistedReminderRecord>): void {
    const path: string = this.storeFilePath();
    try {
      const payload: PersistedStorePayload = new PersistedStorePayload(
        this.agentReminderDenied,
        records
      );
      const jsonText: string = JSON.stringify(payload);
      const outFile: fs.File = fs.openSync(
        path,
        fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC
      );
      try {
        fs.writeSync(outFile.fd, jsonText);
        fs.fsyncSync(outFile.fd);
      } finally {
        fs.closeSync(outFile);
      }
    } catch (err) {
      Log.e(TAG, 'Failed persisting reminder store: ' + JSON.stringify(err));
    }
  }
}
