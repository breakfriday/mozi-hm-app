import { common } from '@kit.AbilityKit';
import { pasteboard } from '@kit.BasicServicesKit';
import { fileIo, fileUri, picker } from '@kit.CoreFileKit';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { http } from '@kit.NetworkKit';
import { BridgeSocket } from './BridgeSocket';

export enum DropKind {
  TEXT = 0,
  IMAGE = 1,
  FILE = 2
}

export enum DropDirection {
  OUTGOING = 0,
  INCOMING = 1
}

export enum DropStatus {
  SENDING = 0,
  SENT = 1,
  RECEIVED = 2,
  SAVING = 3,
  SAVED = 4,
  FAILED = 5
}

interface WireMessage {
  type?: string;
  id?: string;
  text?: string;
  content?: string;
  url?: string;
  downloadUrl?: string;
  name?: string;
  fileName?: string;
  mime?: string;
  size?: number;
  timestamp?: number;
}

class OutgoingTextWire {
  type: string = 'text';
  id: string = '';
  text: string = '';
  isLink: boolean = false;
  timestamp: number = 0;
}

export class DropItem {
  id: string = '';
  kind: DropKind = DropKind.TEXT;
  direction: DropDirection = DropDirection.OUTGOING;
  status: DropStatus = DropStatus.SENT;
  title: string = '';
  text: string = '';
  mime: string = '';
  size: number = 0;
  progress: number = 0;
  previewUri: string = '';
  remoteUrl: string = '';
  localUri: string = '';
  error: string = '';
  timestamp: number = 0;

  clone(): DropItem {
    const next = new DropItem();
    next.id = this.id;
    next.kind = this.kind;
    next.direction = this.direction;
    next.status = this.status;
    next.title = this.title;
    next.text = this.text;
    next.mime = this.mime;
    next.size = this.size;
    next.progress = this.progress;
    next.previewUri = this.previewUri;
    next.remoteUrl = this.remoteUrl;
    next.localUri = this.localUri;
    next.error = this.error;
    next.timestamp = this.timestamp;
    return next;
  }
}

export function extractHttpUrl(text: string): string {
  const match = text.match(/https?:\/\/[^\s"'<>]+/i);
  return match ? match[0] : '';
}

export function formatFileSize(bytes: number): string {
  if (bytes <= 0) {
    return '—';
  }
  if (bytes < 1024) {
    return `${bytes} B`;
  }
  if (bytes < 1024 * 1024) {
    return `${(bytes / 1024).toFixed(1)} KB`;
  }
  if (bytes < 1024 * 1024 * 1024) {
    return `${(bytes / (1024 * 1024)).toFixed(2)} MB`;
  }
  return `${(bytes / (1024 * 1024 * 1024)).toFixed(2)} GB`;
}

function guessMimeType(fileName: string, fallbackKind: DropKind): string {
  const lower = fileName.toLowerCase();
  if (lower.endsWith('.png')) { return 'image/png'; }
  if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) { return 'image/jpeg'; }
  if (lower.endsWith('.webp')) { return 'image/webp'; }
  if (lower.endsWith('.gif')) { return 'image/gif'; }
  if (lower.endsWith('.bmp')) { return 'image/bmp'; }
  if (lower.endsWith('.heic')) { return 'image/heic'; }
  if (lower.endsWith('.mp4')) { return 'video/mp4'; }
  if (lower.endsWith('.mov')) { return 'video/quicktime'; }
  if (lower.endsWith('.mp3')) { return 'audio/mpeg'; }
  if (lower.endsWith('.wav')) { return 'audio/wav'; }
  if (lower.endsWith('.pdf')) { return 'application/pdf'; }
  if (lower.endsWith('.zip')) { return 'application/zip'; }
  if (lower.endsWith('.json')) { return 'application/json'; }
  if (lower.endsWith('.txt') || lower.endsWith('.md')) { return 'text/plain'; }
  return fallbackKind === DropKind.IMAGE ? 'image/jpeg' : 'application/octet-stream';
}

function isImageByMeta(mime: string, name: string): boolean {
  if (mime.toLowerCase().startsWith('image/')) {
    return true;
  }
  return /\.(png|jpe?g|webp|gif|bmp|heic)$/i.test(name);
}

export class DropService {
  private items: DropItem[] = [];
  private seq: number = 0;
  onChange: (list: DropItem[], incomingAdded: boolean) => void = () => {};

  getItems(): DropItem[] {
    return this.items;
  }

  clearFinished(): void {
    this.items = this.items.filter((it: DropItem) =>
      it.status === DropStatus.SENDING || it.status === DropStatus.SAVING);
    this.emit(false);
  }

  private nextId(prefix: string): string {
    this.seq++;
    return `${prefix}_${Date.now()}_${this.seq}`;
  }

  private emit(incomingAdded: boolean): void {
    this.onChange(this.items.slice(), incomingAdded);
  }

  private upsert(updated: DropItem, incomingAdded: boolean = false): void {
    const idx = this.items.findIndex((it: DropItem) => it.id === updated.id);
    if (idx >= 0) {
      const nextList = this.items.slice();
      nextList[idx] = updated.clone();
      this.items = nextList;
    } else {
      this.items = [updated.clone(), ...this.items].slice(0, 100);
    }
    this.emit(incomingAdded);
  }

  async sendText(rawText: string, httpBase: string, bridge: BridgeSocket): Promise<void> {
    const content = rawText.trim();
    if (content.length === 0) {
      return;
    }
    const item = new DropItem();
    item.id = this.nextId('txt');
    item.kind = DropKind.TEXT;
    item.direction = DropDirection.OUTGOING;
    item.status = DropStatus.SENDING;
    item.text = content;
    item.title = extractHttpUrl(content).length > 0 ? '链接分享' : '文本投送';
    item.timestamp = Date.now();
    this.upsert(item);

    await this.dispatchTextItem(item, httpBase, bridge);
  }

  async retryItem(context: common.UIAbilityContext, itemId: string, httpBase: string, bridge: BridgeSocket): Promise<void> {
    const found = this.items.find((it: DropItem) => it.id === itemId);
    if (!found) {
      return;
    }
    const copy = found.clone();
    copy.error = '';
    copy.progress = 0;
    copy.status = DropStatus.SENDING;
    this.upsert(copy);

    if (copy.kind === DropKind.TEXT) {
      await this.dispatchTextItem(copy, httpBase, bridge);
    } else if (copy.localUri.length > 0) {
      await this.uploadSingleUri(context, copy.localUri, copy.kind, httpBase, copy);
    } else {
      copy.status = DropStatus.FAILED;
      copy.error = '本地原文件已失效，请重新选择';
      this.upsert(copy);
    }
  }

  private async dispatchTextItem(item: DropItem, httpBase: string, bridge: BridgeSocket): Promise<void> {
    const wire = new OutgoingTextWire();
    wire.id = item.id;
    wire.text = item.text;
    wire.isLink = extractHttpUrl(item.text).length > 0;
    wire.timestamp = item.timestamp;
    const payload = JSON.stringify(wire);

    const wsSent = await bridge.sendText(payload);
    if (wsSent) {
      item.status = DropStatus.SENT;
      item.error = '';
      this.upsert(item);
      return;
    }

    if (httpBase.length === 0) {
      item.status = DropStatus.FAILED;
      item.error = '服务器地址格式有误';
      this.upsert(item);
      return;
    }

    const req = http.createHttp();
    try {
      const headers: Record<string, string> = { 'Content-Type': 'application/json; charset=utf-8' };
      const resp = await req.request(`${httpBase}/share`, {
        method: http.RequestMethod.POST,
        header: headers,
        extraData: payload,
        connectTimeout: 6000,
        readTimeout: 8000
      });
      if (resp.responseCode >= 200 && resp.responseCode < 300) {
        item.status = DropStatus.SENT;
        item.error = '';
      } else {
        item.status = DropStatus.FAILED;
        item.error = `服务端返回 HTTP ${resp.responseCode}`;
      }
    } catch (_) {
      item.status = DropStatus.FAILED;
      item.error = '未连接服务器，请检查服务端状态后点重试';
    } finally {
      req.destroy();
    }
    this.upsert(item);
  }

  async pickAndSendPhotos(context: common.UIAbilityContext, httpBase: string): Promise<number> {
    try {
      const photoPicker = new photoAccessHelper.PhotoViewPicker();
      const options = new photoAccessHelper.PhotoSelectOptions();
      options.MIMEType = photoAccessHelper.PhotoViewMIMETypes.IMAGE_VIDEO_TYPE;
      options.maxSelectNumber = 9;
      const res = await photoPicker.select(options);
      const uris = res.photoUris || [];
      for (let i = 0; i < uris.length; i++) {
        const uri = uris[i];
        let fileName = '';
        try { fileName = new fileUri.FileUri(uri).name; } catch (_) {}
        const kind = /\.(mp4|mov|mkv|avi)$/i.test(fileName) ? DropKind.FILE : DropKind.IMAGE;
        void this.uploadSingleUri(context, uri, kind, httpBase);
      }
      return uris.length;
    } catch (_) {
      throw new Error('拉起相册选择器失败');
    }
  }

  async pickAndSendFiles(context: common.UIAbilityContext, httpBase: string): Promise<number> {
    try {
      const docPicker = new picker.DocumentViewPicker(context);
      const options = new picker.DocumentSelectOptions();
      options.maxSelectNumber = 9;
      const uris = await docPicker.select(options);
      for (let i = 0; i < uris.length; i++) {
        const uri = uris[i];
        let fileName = '';
        try { fileName = new fileUri.FileUri(uri).name; } catch (_) {}
        const kind = isImageByMeta('', fileName) ? DropKind.IMAGE : DropKind.FILE;
        void this.uploadSingleUri(context, uri, kind, httpBase);
      }
      return uris.length;
    } catch (_) {
      throw new Error('拉起文件选择器失败');
    }
  }

  private async uploadSingleUri(
    context: common.UIAbilityContext,
    uri: string,
    defaultKind: DropKind,
    httpBase: string,
    existing?: DropItem
  ): Promise<void> {
    const item = existing ? existing.clone() : new DropItem();
    if (!existing) {
      item.id = this.nextId('file');
      item.direction = DropDirection.OUTGOING;
      item.localUri = uri;
      item.timestamp = Date.now();
    }

    let tempPath = '';
    try {
      let name = '';
      try {
        name = decodeURIComponent(new fileUri.FileUri(uri).name);
      } catch (_) {
        name = '';
      }
      if (name.length === 0) {
        name = defaultKind === DropKind.IMAGE ? `image_${Date.now()}.jpg` : `file_${Date.now()}.bin`;
      }
      const mime = guessMimeType(name, defaultKind);
      const kind = isImageByMeta(mime, name) ? DropKind.IMAGE : DropKind.FILE;

      const srcFile = fileIo.openSync(uri, fileIo.OpenMode.READ_ONLY);
      let fileSize = 0;
      try {
        const stat = fileIo.statSync(srcFile.fd);
        fileSize = stat.size;
        const safeSuffix = name.replace(/[^a-zA-Z0-9._-]/g, '_');
        tempPath = `${context.cacheDir}/drop_${Date.now()}_${this.seq}_${safeSuffix}`;
        fileIo.copyFileSync(srcFile.fd, tempPath);
      } finally {
        try { fileIo.closeSync(srcFile); } catch (_) {}
      }

      item.kind = kind;
      item.title = name;
      item.mime = mime;
      item.size = fileSize;
      item.status = DropStatus.SENDING;
      item.progress = 1;
      item.error = '';
      if (kind === DropKind.IMAGE) {
        item.previewUri = uri;
      }
      this.upsert(item);

      if (httpBase.length === 0) {
        item.status = DropStatus.FAILED;
        item.error = '服务器配置有误，请检查 IP 和端口';
        this.upsert(item);
        return;
      }

      const req = http.createHttp();
      let lastReported = 0;
      req.on('dataSendProgress', (info: http.DataSendProgressInfo) => {
        const total = info.totalSize > 0 ? info.totalSize : fileSize;
        if (total <= 0) {
          return;
        }
        const pct = Math.min(99, Math.max(1, Math.round((info.sendSize * 100) / total)));
        if (pct - lastReported >= 4 || pct >= 99) {
          lastReported = pct;
          item.progress = pct;
          this.upsert(item);
        }
      });

      try {
        const headers: Record<string, string> = {
          'Content-Type': 'multipart/form-data',
          'X-File-Name': encodeURIComponent(name),
          'X-Drop-Id': item.id
        };
        const formList: Array<http.MultiFormData> = [
          {
            name: 'file',
            contentType: mime,
            remoteFileName: name,
            filePath: tempPath
          }
        ];
        const resp = await req.request(`${httpBase}/upload`, {
          method: http.RequestMethod.POST,
          header: headers,
          multiFormDataList: formList,
          connectTimeout: 10000,
          readTimeout: 120000
        });

        if (resp.responseCode >= 200 && resp.responseCode < 300) {
          item.progress = 100;
          item.status = DropStatus.SENT;
          item.error = '';
          if (typeof resp.result === 'string' && resp.result.trim().startsWith('{')) {
            try {
              const body = JSON.parse(resp.result) as WireMessage;
              const retUrl = body.url || body.downloadUrl || '';
              if (retUrl.length > 0) {
                item.remoteUrl = this.resolveRemoteUrl(retUrl, httpBase);
              }
            } catch (_) {}
          }
        } else {
          item.status = DropStatus.FAILED;
          item.error = `上传失败（HTTP ${resp.responseCode}）`;
        }
      } catch (_) {
        item.status = DropStatus.FAILED;
        item.error = '上传失败，请确认服务端支持 POST /upload';
      } finally {
        try { req.off('dataSendProgress'); } catch (_) {}
        req.destroy();
      }
      this.upsert(item);
    } catch (err) {
      item.status = DropStatus.FAILED;
      item.error = (err as Error).message || '读取本地文件失败';
      this.upsert(item);
    } finally {
      if (tempPath.length > 0) {
        try { fileIo.unlinkSync(tempPath); } catch (_) {}
      }
    }
  }

  handleIncomingWire(raw: string, httpBase: string): void {
    const trimmed = raw.trim();
    if (trimmed.length === 0) {
      return;
    }

    let msg: WireMessage | undefined = undefined;
    if (trimmed.startsWith('{') && trimmed.endsWith('}')) {
      try {
        msg = JSON.parse(trimmed) as WireMessage;
      } catch (_) {
        msg = undefined;
      }
    }

    if (!msg) {
      const plainItem = new DropItem();
      plainItem.id = this.nextId('in');
      plainItem.kind = DropKind.TEXT;
      plainItem.direction = DropDirection.INCOMING;
      plainItem.status = DropStatus.RECEIVED;
      plainItem.text = trimmed;
      plainItem.title = extractHttpUrl(trimmed).length > 0 ? '收到链接' : '收到文本';
      plainItem.timestamp = Date.now();
      this.upsert(plainItem, true);
      return;
    }

    if (msg.id && this.items.some((it: DropItem) => it.id === msg!.id)) {
      return;
    }

    const msgType = (msg.type || '').toLowerCase();
    const fileUrl = msg.downloadUrl || msg.url || '';
    const fileName = msg.name || msg.fileName || '';
    const textContent = msg.text || msg.content || '';

    const isFilePayload = msgType === 'file' || msgType === 'image' ||
      (fileUrl.length > 0 && (fileName.length > 0 || (msg.mime || '').length > 0));

    const item = new DropItem();
    item.id = msg.id && msg.id.length > 0 ? msg.id : this.nextId('in');
    item.direction = DropDirection.INCOMING;
    item.status = DropStatus.RECEIVED;
    item.timestamp = msg.timestamp && msg.timestamp > 0 ? msg.timestamp : Date.now();

    if (isFilePayload) {
      const resolvedUrl = this.resolveRemoteUrl(fileUrl, httpBase);
      const finalName = fileName.length > 0 ? fileName : this.nameFromUrl(resolvedUrl);
      const mime = msg.mime || guessMimeType(finalName, msgType === 'image' ? DropKind.IMAGE : DropKind.FILE);
      const img = msgType === 'image' || isImageByMeta(mime, finalName);
      item.kind = img ? DropKind.IMAGE : DropKind.FILE;
      item.title = finalName;
      item.mime = mime;
      item.size = msg.size || 0;
      item.remoteUrl = resolvedUrl;
      if (img && resolvedUrl.length > 0) {
        item.previewUri = resolvedUrl;
      }
      item.text = textContent;
    } else {
      const body = textContent.length > 0 ? textContent : (fileUrl.length > 0 ? fileUrl : trimmed);
      item.kind = DropKind.TEXT;
      item.text = body;
      item.title = extractHttpUrl(body).length > 0 ? '收到链接' : '收到文本';
    }

    this.upsert(item, true);
  }

  async saveRemoteItem(context: common.UIAbilityContext, itemId: string): Promise<string> {
    const found = this.items.find((it: DropItem) => it.id === itemId);
    if (!found || found.remoteUrl.length === 0) {
      return '文件下载地址无效';
    }
    const item = found.clone();
    item.status = DropStatus.SAVING;
    item.progress = 1;
    item.error = '';
    this.upsert(item);

    const req = http.createHttp();
    let lastPct = 0;
    req.on('dataReceiveProgress', (info: http.DataReceiveProgressInfo) => {
      if (info.totalSize > 0) {
        const pct = Math.min(99, Math.max(1, Math.round((info.receiveSize * 100) / info.totalSize)));
        if (pct - lastPct >= 5 || pct >= 99) {
          lastPct = pct;
          item.progress = pct;
          this.upsert(item);
        }
      }
    });

    try {
      const resp = await req.request(item.remoteUrl, {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        connectTimeout: 10000,
        readTimeout: 120000
      });
      if (resp.responseCode < 200 || resp.responseCode >= 300 || !(resp.result instanceof ArrayBuffer)) {
        item.status = DropStatus.RECEIVED;
        item.error = `下载失败（HTTP ${resp.responseCode}）`;
        this.upsert(item);
        return item.error;
      }
      const dataBuffer = resp.result as ArrayBuffer;
      if (item.size === 0) {
        item.size = dataBuffer.byteLength;
      }

      const docPicker = new picker.DocumentViewPicker(context);
      const saveOpts = new picker.DocumentSaveOptions();
      saveOpts.newFileNames = [item.title || `drop_${Date.now()}`];
      const uris = await docPicker.save(saveOpts);
      if (!uris || uris.length === 0) {
        item.status = DropStatus.RECEIVED;
        item.progress = 0;
        this.upsert(item);
        return '已取消保存';
      }

      const destFile = fileIo.openSync(uris[0], fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.TRUNC);
      try {
        fileIo.writeSync(destFile.fd, dataBuffer);
      } finally {
        try { fileIo.closeSync(destFile); } catch (_) {}
      }

      item.localUri = uris[0];
      item.progress = 100;
      item.status = DropStatus.SAVED;
      item.error = '';
      this.upsert(item);
      return '已保存到手机文件管理';
    } catch (err) {
      item.status = DropStatus.RECEIVED;
      item.error = (err as Error).message || '下载或保存失败';
      this.upsert(item);
      return item.error;
    } finally {
      try { req.off('dataReceiveProgress'); } catch (_) {}
      req.destroy();
    }
  }

  async copyText(content: string): Promise<boolean> {
    if (content.length === 0) {
      return false;
    }
    try {
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, content);
      await pasteboard.getSystemPasteboard().setData(data);
      return true;
    } catch (_) {
      return false;
    }
  }

  async readClipboardAfterAuth(): Promise<string> {
    try {
      const data = await pasteboard.getSystemPasteboard().getData();
      return data.getPrimaryText() || '';
    } catch (_) {
      return '';
    }
  }

  async openBrowserLink(context: common.UIAbilityContext, rawUrl: string): Promise<boolean> {
    const link = extractHttpUrl(rawUrl);
    if (link.length === 0) {
      return false;
    }
    try {
      await context.openLink(link, { appLinkingOnly: false });
      return true;
    } catch (_) {
      return false;
    }
  }

  private resolveRemoteUrl(rawUrl: string, httpBase: string): string {
    const trimmed = rawUrl.trim();
    if (trimmed.length === 0) {
      return '';
    }
    if (/^https?:\/\//i.test(trimmed)) {
      return trimmed;
    }
    if (httpBase.length === 0) {
      return trimmed;
    }
    return `${httpBase}${trimmed.startsWith('/') ? '' : '/'}${trimmed}`;
  }

  private nameFromUrl(url: string): string {
    const clean = url.split('?')[0].split('#')[0];
    const parts = clean.split('/');
    const last = parts[parts.length - 1] || '';
    try {
      return last.length > 0 ? decodeURIComponent(last) : `file_${Date.now()}`;
    } catch (_) {
      return last.length > 0 ? last : `file_${Date.now()}`;
    }
  }
}
