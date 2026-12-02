import { webSocket } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';

export enum WsState {
  IDLE = 0,
  CONNECTING = 1,
  CONNECTED = 2,
  OFFLINE = 3
}

export class BridgeSocket {
  private socket?: webSocket.WebSocket;
  private wsGen: number = 0;
  private wsTimer: number = -1;
  private state: WsState = WsState.IDLE;
  private message: string = '';
  private currentUrl: string = '';
  private pendingBinary: number = 0;

  onStateChange: (state: WsState, message: string) => void = () => {};
  onTextMessage: (raw: string) => void = () => {};

  getState(): WsState {
    return this.state;
  }

  getMessage(): string {
    return this.message;
  }

  getCurrentUrl(): string {
    return this.currentUrl;
  }

  connect(url: string): void {
    if (url.length === 0) {
      this.degrade('服务器配置格式有误');
      return;
    }
    if (this.state === WsState.CONNECTED && this.currentUrl === url && this.socket) {
      return;
    }
    if (this.state === WsState.CONNECTING && this.currentUrl === url && this.socket) {
      return;
    }

    this.cleanupSocket();
    const token = ++this.wsGen;
    this.currentUrl = url;
    this.pendingBinary = 0;
    this.updateState(WsState.CONNECTING, '');

    const sock = webSocket.createWebSocket();
    this.socket = sock;

    this.wsTimer = setTimeout(() => {
      if (token === this.wsGen && this.state === WsState.CONNECTING) {
        this.degrade('WS 连接超时，请确认服务端已启动');
      }
    }, 10000);

    sock.on('open', () => {
      if (token !== this.wsGen) {
        try { sock.close(); } catch (_) {}
        return;
      }
      this.clearTimer();
      this.updateState(WsState.CONNECTED, '');
    });

    sock.on('message', (err: BusinessError, data: string | ArrayBuffer) => {
      if (err || token !== this.wsGen) {
        return;
      }
      if (typeof data === 'string' && data.trim().length > 0) {
        this.onTextMessage(data);
      }
    });

    sock.on('error', () => {
      if (token === this.wsGen) {
        this.degrade('WS 连接失败，当前处于离线状态');
      }
    });

    sock.on('close', () => {
      if (token === this.wsGen) {
        const msg = this.state === WsState.CONNECTED
          ? '服务器已断开连接'
          : '无法连接 WebSocket 服务器';
        this.degrade(msg);
      }
    });

    sock.connect(url).then((ok: boolean) => {
      if (!ok && token === this.wsGen) {
        this.degrade('无法连接 WebSocket 服务器');
      }
    }).catch(() => {
      if (token === this.wsGen) {
        this.degrade('无法连接 WebSocket 服务器');
      }
    });
  }

  sendAudioFrame(buffer: ArrayBuffer, onSent: (bytes: number) => void): void {
    if (this.state !== WsState.CONNECTED || !this.socket) {
      return;
    }
    const token = this.wsGen;
    const sock = this.socket;
    if (this.pendingBinary >= 16) {
      setTimeout(() => {
        if (token === this.wsGen) {
          this.degrade('网络发送过慢，已暂停 WS 推流（本地采集继续）');
        }
      }, 0);
      return;
    }
    const copy = buffer.slice(0);
    this.pendingBinary++;
    sock.send(copy).then((ok: boolean) => {
      if (token !== this.wsGen) {
        return;
      }
      this.pendingBinary--;
      if (!ok) {
        this.degrade('音频推流中断（本地采集继续）');
        return;
      }
      onSent(copy.byteLength);
    }).catch(() => {
      if (token === this.wsGen) {
        this.degrade('音频推流异常（本地采集继续）');
      }
    });
  }

  async sendText(payload: string): Promise<boolean> {
    if (this.state !== WsState.CONNECTED || !this.socket) {
      return false;
    }
    try {
      return await this.socket.send(payload);
    } catch (_) {
      return false;
    }
  }

  disconnect(toIdle: boolean = true, reason: string = ''): void {
    this.cleanupSocket();
    this.currentUrl = '';
    this.updateState(toIdle ? WsState.IDLE : WsState.OFFLINE, reason);
  }

  private degrade(reason: string): void {
    this.cleanupSocket();
    this.updateState(WsState.OFFLINE, reason);
  }

  private updateState(nextState: WsState, msg: string): void {
    this.state = nextState;
    this.message = msg;
    this.onStateChange(nextState, msg);
  }

  private clearTimer(): void {
    if (this.wsTimer !== -1) {
      clearTimeout(this.wsTimer);
      this.wsTimer = -1;
    }
  }

  private cleanupSocket(): void {
    ++this.wsGen;
    this.clearTimer();
    this.pendingBinary = 0;
    const sock = this.socket;
    this.socket = undefined;
    if (sock) {
      try {
        sock.off('open');
        sock.off('message');
        sock.off('close');
        sock.off('error');
      } catch (_) {}
      try { sock.close(); } catch (_) {}
    }
  }
}
