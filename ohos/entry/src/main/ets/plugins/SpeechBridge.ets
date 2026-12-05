import {
  Any,
  BinaryMessenger,
  Log,
  MethodCall,
  MethodCallHandler,
  MethodChannel,
  MethodResult,
} from '@ohos/flutter_ohos';
import common from '@ohos.app.ability.common';
import {
  abilityAccessCtrl,
  bundleManager,
  PermissionRequestResult,
  Permissions,
} from '@kit.AbilityKit';
import { audio } from '@kit.AudioKit';
import { speechRecognizer } from '@kit.CoreSpeechKit';

const TAG: string = 'TallyIsleSpeechBridge';
const CHANNEL_NAME: string = 'com.tallyisle/speech';
const SPEECH_SYSCAP: string = 'SystemCapability.AI.SpeechRecognizer';
const SAMPLE_RATE_HZ: number = 16000;
const MAX_PCM_BYTES: number = SAMPLE_RATE_HZ * 2 * 60;
const MIC_PERMISSION: Permissions = 'ohos.permission.MICROPHONE';

class CoreSpeechListener implements speechRecognizer.RecognitionListener {
  private bridge: SpeechBridge;

  constructor(bridge: SpeechBridge) {
    this.bridge = bridge;
  }

  onStart(_sessionId: string, _eventMessage: string): void {}

  onEvent(_sessionId: string, _eventCode: number, _eventMessage: string): void {}

  onResult(
    _sessionId: string,
    result: speechRecognizer.SpeechRecognitionResult
  ): void {
    this.bridge.handleCoreSpeechResult(result.result, result.isFinal);
  }

  onComplete(_sessionId: string, _eventMessage: string): void {
    this.bridge.handleCoreSpeechComplete();
  }

  onError(_sessionId: string, errorCode: number, errorMessage: string): void {
    this.bridge.handleCoreSpeechError(errorCode, errorMessage);
  }
}

function writeUint32LE(buf: Uint8Array, offset: number, value: number): void {
  buf[offset] = value & 0xff;
  buf[offset + 1] = (value >>> 8) & 0xff;
  buf[offset + 2] = (value >>> 16) & 0xff;
  buf[offset + 3] = (value >>> 24) & 0xff;
}

function writeUint16LE(buf: Uint8Array, offset: number, value: number): void {
  buf[offset] = value & 0xff;
  buf[offset + 1] = (value >>> 8) & 0xff;
}

function wrapPcmChunksAsWav(chunks: Array<Uint8Array>, totalBytes: number): Uint8Array {
  const wav: Uint8Array = new Uint8Array(44 + totalBytes);
  // 'RIFF'
  wav[0] = 0x52;
  wav[1] = 0x49;
  wav[2] = 0x46;
  wav[3] = 0x46;
  writeUint32LE(wav, 4, 36 + totalBytes);
  // 'WAVEfmt '
  wav[8] = 0x57;
  wav[9] = 0x41;
  wav[10] = 0x56;
  wav[11] = 0x45;
  wav[12] = 0x66;
  wav[13] = 0x6d;
  wav[14] = 0x74;
  wav[15] = 0x20;
  writeUint32LE(wav, 16, 16);
  writeUint16LE(wav, 20, 1); // PCM
  writeUint16LE(wav, 22, 1); // Mono
  writeUint32LE(wav, 24, SAMPLE_RATE_HZ);
  writeUint32LE(wav, 28, SAMPLE_RATE_HZ * 2);
  writeUint16LE(wav, 32, 2);
  writeUint16LE(wav, 34, 16);
  // 'data'
  wav[36] = 0x64;
  wav[37] = 0x61;
  wav[38] = 0x74;
  wav[39] = 0x61;
  writeUint32LE(wav, 40, totalBytes);

  let cursor: number = 44;
  for (let i: number = 0; i < chunks.length; i++) {
    const part: Uint8Array = chunks[i];
    wav.set(part, cursor);
    cursor += part.byteLength;
  }
  return wav;
}

export class SpeechBridge implements MethodCallHandler {
  private context: common.UIAbilityContext;
  private channel: MethodChannel | null = null;

  private sttEngine: speechRecognizer.SpeechRecognitionEngine | null = null;
  private sttSessionId: string = '';
  private sttActive: boolean = false;
  private lastTranscript: string = '';

  private capturer: audio.AudioCapturer | null = null;
  private pcmChunks: Array<Uint8Array> = [];
  private pcmByteLength: number = 0;
  private wavRecording: boolean = false;
  private sessionGen: number = 0;

  constructor(context: common.UIAbilityContext) {
    this.context = context;
  }

  attach(messenger: BinaryMessenger): void {
    this.detach();
    const mc: MethodChannel = new MethodChannel(messenger, CHANNEL_NAME);
    mc.setMethodCallHandler(this);
    this.channel = mc;
  }

  detach(): void {
    this.sessionGen += 1;
    if (this.channel != null) {
      this.channel.setMethodCallHandler(null);
      this.channel = null;
    }
    this.cancelListeningSync(false);
    this.cancelWavSync(false);
  }

  shutdown(): void {
    this.detach();
  }

  onMethodCall(call: MethodCall, result: MethodResult): void {
    const method: string = call.method;
    if (method === 'getCapability') {
      this.handleGetCapability(result);
    } else if (method === 'startListening') {
      const rawLocale: Any = call.argument('locale');
      const locale: string =
        typeof rawLocale === 'string' && rawLocale.trim().length > 0
          ? rawLocale.trim()
          : 'zh-CN';
      this.handleStartListening(locale, result);
    } else if (method === 'stopListening') {
      this.handleStopListening(result);
    } else if (method === 'cancelListening') {
      this.cancelListeningSync();
      result.success(null);
    } else if (method === 'getWavCaptureCapability') {
      this.handleGetWavCapability(result);
    } else if (method === 'startWavRecording') {
      this.handleStartWavRecording(result);
    } else if (method === 'stopWavRecording') {
      this.handleStopWavRecording(result);
    } else if (method === 'cancelWavRecording') {
      this.cancelWavSync();
      result.success(null);
    } else {
      result.notImplemented();
    }
  }

  private async checkMicPermission(): Promise<boolean> {
    try {
      const atManager: abilityAccessCtrl.AtManager = abilityAccessCtrl.createAtManager();
      const bundleInfo: bundleManager.BundleInfo =
        await bundleManager.getBundleInfoForSelf(
          bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION
        );
      const tokenId: number = bundleInfo.appInfo.accessTokenId;
      const status: abilityAccessCtrl.GrantStatus =
        atManager.checkAccessTokenSync(tokenId, MIC_PERMISSION);
      return status === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED;
    } catch (_err) {
      return false;
    }
  }

  private async ensureMicPermission(): Promise<boolean> {
    if (await this.checkMicPermission()) {
      return true;
    }
    try {
      const atManager: abilityAccessCtrl.AtManager = abilityAccessCtrl.createAtManager();
      const perms: Array<Permissions> = [MIC_PERMISSION];
      const reqRes: PermissionRequestResult =
        await atManager.requestPermissionsFromUser(this.context, perms);
      return reqRes.authResults.length > 0 && reqRes.authResults[0] === 0;
    } catch (_err) {
      return false;
    }
  }

  private async handleGetCapability(result: MethodResult): Promise<void> {
    const syscapSupported: boolean = canIUse(SPEECH_SYSCAP);
    const granted: boolean = await this.checkMicPermission();
    const map: Map<string, Any> = new Map<string, Any>();
    map.set('supported', syscapSupported);
    map.set('permissionGranted', granted);
    map.set('offlineAvailable', syscapSupported);
    map.set(
      'statusLabel',
      !syscapSupported
        ? '当前设备不支持端侧语音引擎，可配置自定义语音接口'
        : granted
          ? '端侧语音识别就绪'
          : '需要授予麦克风权限'
    );
    result.success(map);
  }

  private async handleGetWavCapability(result: MethodResult): Promise<void> {
    const granted: boolean = await this.checkMicPermission();
    const map: Map<string, Any> = new Map<string, Any>();
    map.set('supported', true);
    map.set('permissionGranted', granted);
    map.set('statusLabel', granted ? '麦克风录音就绪' : '需要授予麦克风权限');
    result.success(map);
  }

  private async handleStartListening(
    locale: string,
    result: MethodResult
  ): Promise<void> {
    if (!canIUse(SPEECH_SYSCAP)) {
      result.error(
        'UNSUPPORTED',
        '当前设备不支持端侧语音识别，请在识别设置中切换自定义语音接口',
        null
      );
      return;
    }
    const myGen: number = ++this.sessionGen;
    const granted: boolean = await this.ensureMicPermission();
    if (myGen !== this.sessionGen) {
      result.success(false);
      return;
    }
    if (!granted) {
      result.error('PERMISSION_DENIED', '未获得麦克风权限，请在系统设置中授权', null);
      return;
    }

    this.cancelWavSync(false);
    this.cancelListeningSync(false);

    try {
      const extraInit: Record<string, Object> = {
        'locate': 'CN',
        'recognizerMode': 'short',
      };
      const initParams: speechRecognizer.CreateEngineParams = {
        language: locale,
        online: 1,
        extraParams: extraInit,
      };
      const engine: speechRecognizer.SpeechRecognitionEngine =
        await speechRecognizer.createEngine(initParams);
      if (myGen !== this.sessionGen) {
        try {
          engine.shutdown();
        } catch (_err) {
        }
        result.success(false);
        return;
      }
      const sessionId: string = `ti_${Date.now()}`;
      this.sttEngine = engine;
      this.sttSessionId = sessionId;
      this.lastTranscript = '';
      this.sttActive = true;

      engine.setListener(new CoreSpeechListener(this));
      const audioInfo: speechRecognizer.AudioInfo = {
        audioType: 'pcm',
        sampleRate: SAMPLE_RATE_HZ,
        soundChannel: 1,
        sampleBit: 16,
      };
      const startExtra: Record<string, Object> = {
        'recognitionMode': 0,
        'maxAudioDuration': 60000,
      };
      const startParams: speechRecognizer.StartParams = {
        sessionId: sessionId,
        audioInfo: audioInfo,
        extraParams: startExtra,
      };
      engine.startListening(startParams);
      result.success(true);
    } catch (_err) {
      this.cancelListeningSync(false);
      Log.w(TAG, 'CoreSpeechKit engine unavailable on current device/emulator');
      result.error(
        'UNSUPPORTED',
        '当前设备或模拟器未提供端侧语音识别服务，可在识别设置中配置自定义语音接口',
        null
      );
    }
  }

  private handleStopListening(result: MethodResult): void {
    const engine: speechRecognizer.SpeechRecognitionEngine | null = this.sttEngine;
    const sid: string = this.sttSessionId;
    if (engine != null && sid.length > 0) {
      try {
        engine.finish(sid);
      } catch (_err) {
        // Ignore finish race.
      }
    }
    result.success(null);
  }

  handleCoreSpeechResult(text: string, isFinal: boolean): void {
    if (!this.sttActive) {
      return;
    }
    const trimmed: string = text.trim();
    if (trimmed.length > 0) {
      this.lastTranscript = trimmed;
      const payload: Map<string, Any> = new Map<string, Any>();
      payload.set('text', trimmed);
      this.channel?.invokeMethod('onSpeechPartial', payload);
    }
    if (isFinal) {
      this.sttActive = false;
      const finalMap: Map<string, Any> = new Map<string, Any>();
      finalMap.set('text', this.lastTranscript);
      this.channel?.invokeMethod('onSpeechFinal', finalMap);
      this.shutdownSttEngine();
    }
  }

  handleCoreSpeechComplete(): void {
    if (!this.sttActive) {
      return;
    }
    this.sttActive = false;
    const finalMap: Map<string, Any> = new Map<string, Any>();
    finalMap.set('text', this.lastTranscript);
    this.channel?.invokeMethod('onSpeechFinal', finalMap);
    this.shutdownSttEngine();
  }

  handleCoreSpeechError(errorCode: number, errorMessage: string): void {
    if (!this.sttActive) {
      return;
    }
    this.sttActive = false;
    const fallback: string = this.lastTranscript;
    this.shutdownSttEngine();
    if (fallback.length > 0) {
      const finalMap: Map<string, Any> = new Map<string, Any>();
      finalMap.set('text', fallback);
      this.channel?.invokeMethod('onSpeechFinal', finalMap);
      return;
    }
    const errMap: Map<string, Any> = new Map<string, Any>();
    errMap.set('code', `OHOS_SPEECH_${errorCode}`);
    errMap.set(
      'message',
      errorMessage.trim().length > 0 ? errorMessage.trim() : '未识别到清晰语音，请重试'
    );
    this.channel?.invokeMethod('onSpeechError', errMap);
  }

  private cancelListeningSync(bumpGen: boolean = true): void {
    if (bumpGen) {
      this.sessionGen += 1;
    }
    this.sttActive = false;
    this.lastTranscript = '';
    const engine: speechRecognizer.SpeechRecognitionEngine | null = this.sttEngine;
    const sid: string = this.sttSessionId;
    if (engine != null && sid.length > 0) {
      try {
        engine.cancel(sid);
      } catch (_err) {
        // Ignore cancel race.
      }
    }
    this.shutdownSttEngine();
  }

  private shutdownSttEngine(): void {
    const engine: speechRecognizer.SpeechRecognitionEngine | null = this.sttEngine;
    this.sttEngine = null;
    this.sttSessionId = '';
    if (engine != null) {
      try {
        engine.shutdown();
      } catch (_err) {
        // Ignore shutdown error.
      }
    }
  }

  private async handleStartWavRecording(result: MethodResult): Promise<void> {
    const myGen: number = ++this.sessionGen;
    const granted: boolean = await this.ensureMicPermission();
    if (myGen !== this.sessionGen) {
      result.success(false);
      return;
    }
    if (!granted) {
      result.error('PERMISSION_DENIED', '未获得麦克风权限，请在系统设置中授权', null);
      return;
    }

    this.cancelListeningSync(false);
    await this.releaseCapturerAsync();
    if (myGen !== this.sessionGen) {
      result.success(false);
      return;
    }

    try {
      const streamInfo: audio.AudioStreamInfo = {
        samplingRate: audio.AudioSamplingRate.SAMPLE_RATE_16000,
        channels: audio.AudioChannel.CHANNEL_1,
        sampleFormat: audio.AudioSampleFormat.SAMPLE_FORMAT_S16LE,
        encodingType: audio.AudioEncodingType.ENCODING_TYPE_RAW,
      };
      const capturerInfo: audio.AudioCapturerInfo = {
        source: audio.SourceType.SOURCE_TYPE_MIC,
        capturerFlags: 0,
      };
      const options: audio.AudioCapturerOptions = {
        streamInfo: streamInfo,
        capturerInfo: capturerInfo,
      };
      const cap: audio.AudioCapturer = await audio.createAudioCapturer(options);
      if (myGen !== this.sessionGen) {
        try {
          await cap.release();
        } catch (_err) {
        }
        result.success(false);
        return;
      }
      this.pcmChunks = [];
      this.pcmByteLength = 0;
      this.wavRecording = true;
      this.capturer = cap;

      cap.on('readData', (buffer: ArrayBuffer): void => {
        if (!this.wavRecording || myGen !== this.sessionGen || buffer.byteLength <= 0) {
          return;
        }
        if (this.pcmByteLength + buffer.byteLength <= MAX_PCM_BYTES) {
          const copy: Uint8Array = new Uint8Array(buffer.byteLength);
          copy.set(new Uint8Array(buffer));
          this.pcmChunks.push(copy);
          this.pcmByteLength += copy.byteLength;
        } else {
          this.wavRecording = false;
        }
      });

      await cap.start();
      if (myGen !== this.sessionGen) {
        await this.releaseCapturerAsync();
        result.success(false);
        return;
      }
      result.success(true);
    } catch (_err) {
      await this.releaseCapturerAsync();
      if (myGen !== this.sessionGen) {
        result.success(false);
        return;
      }
      result.error('AUDIO_START_FAILED', '无法启动麦克风录音，请检查录音权限与设备', null);
    }
  }

  private async handleStopWavRecording(result: MethodResult): Promise<void> {
    this.sessionGen += 1;
    this.wavRecording = false;
    const chunks: Array<Uint8Array> = this.pcmChunks;
    const totalBytes: number = this.pcmByteLength;
    this.pcmChunks = [];
    this.pcmByteLength = 0;
    await this.releaseCapturerAsync();

    if (totalBytes < 3200) {
      result.error('EMPTY_AUDIO', '未采集到有效语音，请按住说话稍长一些', null);
      return;
    }
    const wavBytes: Uint8Array = wrapPcmChunksAsWav(chunks, totalBytes);
    result.success(wavBytes);
  }

  private cancelWavSync(bumpGen: boolean = true): void {
    if (bumpGen) {
      this.sessionGen += 1;
    }
    this.wavRecording = false;
    this.pcmChunks = [];
    this.pcmByteLength = 0;
    const cap: audio.AudioCapturer | null = this.capturer;
    this.capturer = null;
    if (cap != null) {
      try {
        cap.off('readData');
      } catch (_err) {
      }
      cap.stop().then((): void => {
        cap.release();
      }).catch((): void => {
        cap.release();
      });
    }
  }

  private async releaseCapturerAsync(): Promise<void> {
    const cap: audio.AudioCapturer | null = this.capturer;
    this.capturer = null;
    if (cap == null) {
      return;
    }
    try {
      cap.off('readData');
    } catch (_err) {
    }
    try {
      await cap.stop();
    } catch (_err) {
    }
    try {
      await cap.release();
    } catch (_err) {
    }
  }
}
