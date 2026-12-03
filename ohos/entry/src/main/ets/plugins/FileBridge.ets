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
import Want from '@ohos.app.ability.Want';
import fs from '@ohos.file.fs';
import fileUri from '@ohos.file.fileuri';
import picker from '@ohos.file.picker';
import uniformTypeDescriptor from '@ohos.data.uniformTypeDescriptor';
import { systemShare } from '@kit.ShareKit';

const TAG: string = 'TallyIsleFileBridge';
const CHANNEL_NAME: string = 'com.tallyisle/files';
const SHARED_EXPORTS_DIR: string = 'shared_exports';
const EXPORT_CACHE_TTL_MS: number = 24 * 60 * 60 * 1000;

const ERROR_CANCELLED: string = 'CANCELLED';
const ERROR_INVALID_ARGS: string = 'INVALID_ARGS';
const ERROR_IO: string = 'IO_ERROR';
const ERROR_UNAVAILABLE: string = 'UNAVAILABLE';

function sanitizeFileName(raw: string, fallback: string): string {
  const trimmed: string = raw.trim();
  if (trimmed.length === 0) {
    return fallback;
  }
  const normalized: string = trimmed
    .split('/').join('_')
    .split('\\').join('_')
    .split('\u0000').join('_');
  if (normalized === '.' || normalized === '..') {
    return fallback;
  }
  return normalized;
}

function normalizeDirectoryPath(rawPath: string): string {
  let clean: string = rawPath.trim();
  while (clean.length > 1 && clean.endsWith('/')) {
    clean = clean.substring(0, clean.length - 1);
  }
  return clean;
}

function extractExtension(fileName: string): string {
  const dotIndex: number = fileName.lastIndexOf('.');
  if (dotIndex < 0 || dotIndex === fileName.length - 1) {
    return '';
  }
  return fileName.substring(dotIndex + 1).toLowerCase();
}

function hasValidHttpHost(url: string): boolean {
  const lower: string = url.toLowerCase();
  let rest: string = '';
  if (lower.startsWith('https://')) {
    rest = url.substring(8);
  } else if (lower.startsWith('http://')) {
    rest = url.substring(7);
  } else {
    return false;
  }
  const slashIdx: number = rest.indexOf('/');
  const queryIdx: number = rest.indexOf('?');
  const hashIdx: number = rest.indexOf('#');
  let endIdx: number = rest.length;
  if (slashIdx >= 0 && slashIdx < endIdx) {
    endIdx = slashIdx;
  }
  if (queryIdx >= 0 && queryIdx < endIdx) {
    endIdx = queryIdx;
  }
  if (hashIdx >= 0 && hashIdx < endIdx) {
    endIdx = hashIdx;
  }
  const authority: string = rest.substring(0, endIdx).trim();
  return authority.length > 0;
}

const MAILTO_ADDRESS_REGEX: RegExp = /^[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}$/;
const UNSAFE_EXTERNAL_URL_REGEX: RegExp = /[\x00-\x1F\x7F\s"'`$|&;<>\\?#]/;

function isValidMailtoUrl(url: string): boolean {
  if (!url.toLowerCase().startsWith('mailto:')) {
    return false;
  }
  if (UNSAFE_EXTERNAL_URL_REGEX.test(url)) {
    return false;
  }
  return MAILTO_ADDRESS_REGEX.test(url.substring(7));
}

function resolveUniformTypeId(fileName: string): string {
  const ext: string = extractExtension(fileName);
  if (ext.length > 0) {
    try {
      const matched: string = uniformTypeDescriptor.getUniformDataTypeByFilenameExtension(
        '.' + ext,
        uniformTypeDescriptor.UniformDataType.FILE
      );
      if (matched && matched.length > 0) {
        return matched;
      }
    } catch (_err) {
      // Custom extensions such as .tally fall back cleanly to general.file.
    }
  }
  return uniformTypeDescriptor.UniformDataType.FILE;
}

export class FileBridge implements MethodCallHandler {
  private context: common.UIAbilityContext;
  private channel: MethodChannel | null = null;

  constructor(context: common.UIAbilityContext) {
    this.context = context;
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

  onMethodCall(call: MethodCall, result: MethodResult): void {
    switch (call.method) {
      case 'saveBytes':
        this.handleSaveBytes(call, result);
        break;
      case 'shareBytes':
        this.handleShareBytes(call, result);
        break;
      case 'openExternalUrl':
        this.handleOpenExternalUrl(call, result);
        break;
      case 'pickBackupDirectory':
        this.handlePickBackupDirectory(result);
        break;
      case 'checkDirectoryAccessible':
        this.handleCheckDirectoryAccessible(call, result);
        break;
      case 'listDirectoryBackups':
        this.handleListDirectoryBackups(call, result);
        break;
      case 'writeDirectoryBackup':
        this.handleWriteDirectoryBackup(call, result);
        break;
      case 'readDirectoryBackup':
        this.handleReadDirectoryBackup(call, result);
        break;
      case 'deleteDirectoryBackup':
        this.handleDeleteDirectoryBackup(call, result);
        break;
      default:
        result.notImplemented();
        break;
    }
  }

  private handleSaveBytes(call: MethodCall, result: MethodResult): void {
    const bytesArg: Any = call.argument('bytes');
    if (!(bytesArg instanceof Uint8Array)) {
      result.error(ERROR_INVALID_ARGS, '缺少待保存文件内容', null);
      return;
    }
    const bytes: Uint8Array = bytesArg as Uint8Array;
    const rawNameArg: Any = call.argument('suggestedName');
    const rawName: string = typeof rawNameArg === 'string' ? rawNameArg : '';
    const safeName: string = sanitizeFileName(rawName, 'backup.tally');

    const saveOptions: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
    saveOptions.newFileNames = [safeName];

    let documentPicker: picker.DocumentViewPicker;
    try {
      documentPicker = new picker.DocumentViewPicker(this.context);
    } catch (err) {
      Log.e(TAG, 'Failed to create DocumentViewPicker: ' + JSON.stringify(err));
      result.error(ERROR_UNAVAILABLE, '无法打开系统文件保存器', null);
      return;
    }

    documentPicker.save(saveOptions).then((uris: Array<string>): void => {
      if (!uris || uris.length === 0 || uris[0].length === 0) {
        result.error(ERROR_CANCELLED, '已取消保存', null);
        return;
      }
      this.writeAllBytesAsync(uris[0], bytes, false).then((): void => {
        result.success(null);
      }).catch((ioErr: Error): void => {
        Log.e(TAG, 'Failed writing saved file: ' + JSON.stringify(ioErr));
        result.error(ERROR_IO, '文件未完成保存', null);
      });
    }).catch((err: Error): void => {
      Log.e(TAG, 'DocumentViewPicker.save failed: ' + JSON.stringify(err));
      result.error(ERROR_IO, '文件未完成保存', null);
    });
  }

  private handlePickBackupDirectory(result: MethodResult): void {
    const saveOptions: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
    saveOptions.pickerMode = picker.DocumentPickerMode.DOWNLOAD;

    let documentPicker: picker.DocumentViewPicker;
    try {
      documentPicker = new picker.DocumentViewPicker(this.context);
    } catch (err) {
      Log.e(TAG, 'Failed to create DocumentViewPicker for DOWNLOAD: ' + JSON.stringify(err));
      result.error(ERROR_UNAVAILABLE, '无法打开系统下载目录授权', null);
      return;
    }

    documentPicker.save(saveOptions).then((uris: Array<string>): void => {
      if (!uris || uris.length === 0 || uris[0].length === 0) {
        result.error(ERROR_CANCELLED, '已取消选择备份目录', null);
        return;
      }
      this.ensurePickDirectoryAsync(uris[0]).then((dirPath: string): void => {
        const binding: Map<string, Any> = new Map<string, Any>();
        binding.set('mode', 'ohosDownload');
        binding.set('locator', dirPath);
        binding.set('displayPath', '文件管理 / 下载 / 帐屿');
        result.success(binding);
      }).catch((ioErr: Error): void => {
        Log.e(TAG, 'Failed resolving DOWNLOAD backup directory: ' + JSON.stringify(ioErr));
        result.error(ERROR_IO, '无法准备公共下载备份目录', null);
      });
    }).catch((err: Error): void => {
      Log.e(TAG, 'DocumentViewPicker DOWNLOAD save failed: ' + JSON.stringify(err));
      result.error(ERROR_IO, '无法绑定公共下载备份目录', null);
    });
  }

  private async ensurePickDirectoryAsync(rawUri: string): Promise<string> {
    const dirPath: string = normalizeDirectoryPath(new fileUri.FileUri(rawUri).path);
    if (dirPath.length === 0) {
      throw new Error('未能解析公共下载目录路径');
    }
    const exists: boolean = await fs.access(dirPath);
    if (!exists) {
      await fs.mkdir(dirPath);
    }
    return dirPath;
  }

  private handleCheckDirectoryAccessible(call: MethodCall, result: MethodResult): void {
    const locatorArg: Any = call.argument('locator');
    const dirPath: string = typeof locatorArg === 'string' ? normalizeDirectoryPath(locatorArg) : '';
    if (dirPath.length === 0) {
      result.success(false);
      return;
    }
    this.checkDirectoryAccessibleAsync(dirPath).then((ok: boolean): void => {
      result.success(ok);
    }).catch((): void => {
      result.success(false);
    });
  }

  private async checkDirectoryAccessibleAsync(dirPath: string): Promise<boolean> {
    const rwOk: boolean = await fs.access(dirPath, fs.AccessModeType.READ_WRITE);
    if (!rwOk) {
      return false;
    }
    const stat: fs.Stat = await fs.stat(dirPath);
    if (!stat.isDirectory()) {
      return false;
    }
    await fs.listFile(dirPath);
    return true;
  }

  private handleListDirectoryBackups(call: MethodCall, result: MethodResult): void {
    const locatorArg: Any = call.argument('locator');
    const dirPath: string = typeof locatorArg === 'string' ? normalizeDirectoryPath(locatorArg) : '';
    if (dirPath.length === 0) {
      result.error(ERROR_INVALID_ARGS, '缺少目录定位标识', null);
      return;
    }
    this.listDirectoryBackupsAsync(dirPath).then((items: Array<Map<string, Any>>): void => {
      result.success(items);
    }).catch((err: Error): void => {
      Log.e(TAG, 'listDirectoryBackups failed: ' + JSON.stringify(err));
      result.error(ERROR_IO, '无法读取外部备份目录', null);
    });
  }

  private async listDirectoryBackupsAsync(dirPath: string): Promise<Array<Map<string, Any>>> {
    const exists: boolean = await fs.access(dirPath);
    if (!exists) {
      throw new Error('外部备份目录不存在或不可访问');
    }
    const entries: Array<string> = await fs.listFile(dirPath);
    const items: Array<Map<string, Any>> = new Array<Map<string, Any>>();
    for (let i: number = 0; i < entries.length; i++) {
      const name: string = entries[i];
      const lower: string = name.toLowerCase();
      if (lower.endsWith('.tmp')) {
        continue;
      }
      const childPath: string = dirPath + '/' + name;
      try {
        const stat: fs.Stat = await fs.stat(childPath);
        if (stat.isFile()) {
          const isTallyArchive: boolean =
            lower.endsWith('.tally') || lower.endsWith('.tallyzip');
          if (isTallyArchive && stat.size <= 0) {
            continue;
          }
          const item: Map<string, Any> = new Map<string, Any>();
          item.set('fileName', name);
          item.set('sizeBytes', stat.size);
          item.set('modifiedAtMs', Math.floor(stat.mtime * 1000));
          items.push(item);
        }
      } catch (_ignoreChild) {
        // Ignore transient stat failure on individual child entry.
      }
    }
    return items;
  }

  private handleWriteDirectoryBackup(call: MethodCall, result: MethodResult): void {
    const locatorArg: Any = call.argument('locator');
    const dirPath: string = typeof locatorArg === 'string' ? normalizeDirectoryPath(locatorArg) : '';
    const nameArg: Any = call.argument('fileName');
    const rawName: string = typeof nameArg === 'string' ? nameArg : '';
    const safeName: string = sanitizeFileName(rawName, '');
    const bytesArg: Any = call.argument('bytes');
    if (dirPath.length === 0 || safeName.length === 0 || !(bytesArg instanceof Uint8Array)) {
      result.error(ERROR_INVALID_ARGS, '写入外部备份目录参数无效', null);
      return;
    }
    const bytes: Uint8Array = bytesArg as Uint8Array;
    this.writeDirectoryBackupAsync(dirPath, safeName, bytes).then((): void => {
      result.success(null);
    }).catch((err: Error): void => {
      Log.e(TAG, 'writeDirectoryBackup failed: ' + JSON.stringify(err));
      result.error(ERROR_IO, '写入外部备份文件失败', null);
    });
  }

  private async writeDirectoryBackupAsync(
    dirPath: string,
    safeName: string,
    bytes: Uint8Array
  ): Promise<void> {
    const dirExists: boolean = await fs.access(dirPath);
    if (!dirExists) {
      throw new Error('外部备份目录不存在或不可访问');
    }
    const tmpPath: string = dirPath + '/' + safeName + '.tmp';
    const finalPath: string = dirPath + '/' + safeName;
    try {
      await this.writeAllBytesAsync(tmpPath, bytes, true);
    } catch (writeErr) {
      try {
        if (await fs.access(tmpPath)) {
          await fs.unlink(tmpPath);
        }
      } catch (_cleanupErr) {
      }
      throw writeErr as Error;
    }
    // P1-02: Atomically replace `finalPath` via POSIX `fs.rename` without
    // pre-unlinking `finalPath`, so an unexpected rename error never destroys
    // both the live backup and the newly staged `.tmp` file.
    await fs.rename(tmpPath, finalPath);
  }

  private handleReadDirectoryBackup(call: MethodCall, result: MethodResult): void {
    const locatorArg: Any = call.argument('locator');
    const dirPath: string = typeof locatorArg === 'string' ? normalizeDirectoryPath(locatorArg) : '';
    const nameArg: Any = call.argument('fileName');
    const rawName: string = typeof nameArg === 'string' ? nameArg : '';
    const safeName: string = sanitizeFileName(rawName, '');
    if (dirPath.length === 0 || safeName.length === 0) {
      result.error(ERROR_INVALID_ARGS, '读取外部备份文件参数无效', null);
      return;
    }
    const targetPath: string = dirPath + '/' + safeName;
    this.readAllBytesAsync(targetPath).then((data: Uint8Array): void => {
      result.success(data);
    }).catch((err: Error): void => {
      Log.e(TAG, 'readDirectoryBackup failed: ' + JSON.stringify(err));
      result.error(ERROR_IO, err.message === 'NOT_FOUND' ? '外部备份文件不存在' : '读取外部备份文件失败', null);
    });
  }

  private async writeAllBytesAsync(
    pathOrUri: string,
    bytes: Uint8Array,
    createIfMissing: boolean
  ): Promise<void> {
    const mode: number = createIfMissing
      ? (fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC)
      : (fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
    const outFile: fs.File = await fs.open(pathOrUri, mode);
    try {
      const chunkMax: number = 4 * 1024 * 1024;
      let offset: number = 0;
      while (offset < bytes.byteLength) {
        const end: number = Math.min(offset + chunkMax, bytes.byteLength);
        let chunkBuf: ArrayBuffer = bytes.buffer.slice(
          bytes.byteOffset + offset,
          bytes.byteOffset + end
        );
        let fileOffset: number = offset;
        while (chunkBuf.byteLength > 0) {
          const written: number = await fs.write(outFile.fd, chunkBuf, {
            offset: fileOffset,
            length: chunkBuf.byteLength
          });
          if (written <= 0) {
            throw new Error('Zero bytes written during async write');
          }
          fileOffset += written;
          if (written >= chunkBuf.byteLength) {
            break;
          }
          chunkBuf = chunkBuf.slice(written);
        }
        offset = end;
      }
      await fs.fsync(outFile.fd);
    } finally {
      await fs.close(outFile);
    }
  }

  private async readAllBytesAsync(targetPath: string): Promise<Uint8Array> {
    const exists: boolean = await fs.access(targetPath);
    if (!exists) {
      throw new Error('NOT_FOUND');
    }
    const stat: fs.Stat = await fs.stat(targetPath);
    const totalSize: number = stat.size;
    if (totalSize <= 0) {
      return new Uint8Array(0);
    }
    const outBytes: Uint8Array = new Uint8Array(totalSize);
    const chunkMax: number = 4 * 1024 * 1024;
    const scratch: ArrayBuffer = new ArrayBuffer(Math.min(chunkMax, totalSize));
    const inFile: fs.File = await fs.open(targetPath, fs.OpenMode.READ_ONLY);
    try {
      let readTotal: number = 0;
      while (readTotal < totalSize) {
        const remaining: number = totalSize - readTotal;
        const toRead: number = Math.min(remaining, scratch.byteLength);
        const readLen: number = await fs.read(inFile.fd, scratch, {
          offset: readTotal,
          length: toRead
        });
        if (readLen <= 0) {
          throw new Error('Unexpected EOF before stat.size reached');
        }
        outBytes.set(new Uint8Array(scratch, 0, readLen), readTotal);
        readTotal += readLen;
      }
    } finally {
      await fs.close(inFile);
    }
    return outBytes;
  }

  private handleDeleteDirectoryBackup(call: MethodCall, result: MethodResult): void {
    const locatorArg: Any = call.argument('locator');
    const dirPath: string = typeof locatorArg === 'string' ? normalizeDirectoryPath(locatorArg) : '';
    const nameArg: Any = call.argument('fileName');
    const rawName: string = typeof nameArg === 'string' ? nameArg : '';
    const safeName: string = sanitizeFileName(rawName, '');
    if (dirPath.length === 0 || safeName.length === 0) {
      result.error(ERROR_INVALID_ARGS, '删除外部备份文件参数无效', null);
      return;
    }
    const targetPath: string = dirPath + '/' + safeName;
    this.deleteFileIfExistsAsync(targetPath).then((): void => {
      result.success(null);
    }).catch((err: Error): void => {
      Log.e(TAG, 'deleteDirectoryBackup failed: ' + JSON.stringify(err));
      result.error(ERROR_IO, '删除外部备份文件失败', null);
    });
  }

  private async deleteFileIfExistsAsync(targetPath: string): Promise<void> {
    if (await fs.access(targetPath)) {
      await fs.unlink(targetPath);
    }
  }

  private handleShareBytes(call: MethodCall, result: MethodResult): void {
    const bytesArg: Any = call.argument('bytes');
    if (!(bytesArg instanceof Uint8Array)) {
      result.error(ERROR_INVALID_ARGS, '缺少待分享文件内容', null);
      return;
    }
    const bytes: Uint8Array = bytesArg as Uint8Array;
    const rawNameArg: Any = call.argument('fileName');
    const rawName: string = typeof rawNameArg === 'string' ? rawNameArg : '';
    const safeName: string = sanitizeFileName(rawName, 'backup.tally');
    const subjectArg: Any = call.argument('subject');
    const shareTitle: string =
      (typeof subjectArg === 'string' && subjectArg.trim().length > 0)
        ? subjectArg.trim()
        : safeName;

    this.prepareSharedFileAsync(safeName, bytes).then((targetPath: string): void => {
      try {
        const shareUri: string = fileUri.getUriFromPath(targetPath);
        const utdId: string = resolveUniformTypeId(safeName);
        const record: systemShare.SharedRecord = {
          utd: utdId,
          uri: shareUri,
          title: shareTitle,
          label: safeName,
        };
        const sharedData: systemShare.SharedData = new systemShare.SharedData(record);
        const controller: systemShare.ShareController = new systemShare.ShareController(sharedData);
        const options: systemShare.ShareControllerOptions = {
          selectionMode: systemShare.SelectionMode.SINGLE,
          previewMode: systemShare.SharePreviewMode.DETAIL,
        };
        controller.show(this.context, options).then((): void => {
          result.success(null);
        }).catch((shareErr: Error): void => {
          Log.e(TAG, 'ShareController.show failed: ' + JSON.stringify(shareErr));
          result.error(ERROR_UNAVAILABLE, '无法调起系统分享', null);
        });
      } catch (err) {
        Log.e(TAG, 'ShareKit setup failed: ' + JSON.stringify(err));
        result.error(ERROR_UNAVAILABLE, '无法调起系统分享', null);
      }
    }).catch((ioErr: Error): void => {
      Log.e(TAG, 'Failed preparing shared file: ' + JSON.stringify(ioErr));
      result.error(ERROR_IO, '准备分享文件失败', null);
    });
  }

  private async prepareSharedFileAsync(safeName: string, bytes: Uint8Array): Promise<string> {
    const exportsDir: string = this.context.cacheDir + '/' + SHARED_EXPORTS_DIR;
    if (!(await fs.access(exportsDir))) {
      await fs.mkdir(exportsDir);
    }
    await this.pruneOldExportsAsync(exportsDir);
    const targetPath: string = exportsDir + '/' + safeName;
    await this.writeAllBytesAsync(targetPath, bytes, true);
    return targetPath;
  }

  private handleOpenExternalUrl(call: MethodCall, result: MethodResult): void {
    const urlArg: Any = call.argument('url');
    const url: string = typeof urlArg === 'string' ? urlArg.trim() : '';
    const isHttp: boolean = hasValidHttpHost(url);
    const isMailto: boolean = isValidMailtoUrl(url);
    if (!isHttp && !isMailto) {
      result.error(ERROR_INVALID_ARGS, '仅支持打开 HTTP/HTTPS 或邮件链接', null);
      return;
    }

    const want: Want = isMailto
      ? {
          action: 'ohos.want.action.sendToData',
          uri: url,
        }
      : {
          action: 'ohos.want.action.viewData',
          entities: ['entity.system.browsable'],
          uri: url,
        };
    this.context.startAbility(want).then((): void => {
      result.success(null);
    }).catch((err: Error): void => {
      Log.e(TAG, 'startAbility external url failed: ' + JSON.stringify(err));
      result.error(ERROR_UNAVAILABLE, isMailto ? '无法调起系统邮件应用' : '无法调起系统浏览器', null);
    });
  }

  private async pruneOldExportsAsync(exportsDir: string): Promise<void> {
    try {
      const cutoffMs: number = Date.now() - EXPORT_CACHE_TTL_MS;
      const entries: Array<string> = await fs.listFile(exportsDir);
      for (let i: number = 0; i < entries.length; i++) {
        const childPath: string = exportsDir + '/' + entries[i];
        try {
          const stat: fs.Stat = await fs.stat(childPath);
          if (stat.isFile() && stat.mtime * 1000 < cutoffMs) {
            await fs.unlink(childPath);
          }
        } catch (_ignoreChild) {
          // Ignore individual stale file cleanup errors.
        }
      }
    } catch (_ignoreDir) {
      // Ignore directory listing failures during best-effort cache pruning.
    }
  }
}
