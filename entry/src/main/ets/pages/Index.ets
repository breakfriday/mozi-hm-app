import { scanBarcode, scanCore } from '@kit.ScanKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { parseDeviceLinkQr } from '../services/DeviceLinkQr';
import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { BridgeSocket, WsState } from '../services/BridgeSocket';
import {
  DropDirection,
  DropItem,
  DropKind,
  DropService,
  DropStatus,
  extractHttpUrl,
  formatFileSize
} from '../services/DropService';
import { MicrophoneStream } from '../services/MicrophoneStream';
import { SPECTRUM_BANDS } from '../services/SpectrumAnalyzer';

enum AppTab {
  MIC = 0,
  DROP = 1
}

function createBandIndices(): number[] {
  const arr: number[] = [];
  for (let i = 0; i < SPECTRUM_BANDS; i++) {
    arr.push(i);
  }
  return arr;
}

@Entry
@Component
struct Index {
  @State activeTab: AppTab = AppTab.MIC;
  // Use available window width, not device type, to support split-screen.
  @State wideLayout: boolean = false;
  @State unreadDrops: number = 0;

  @State host: string = '192.168.1.100';
  @State port: string = '8080';
  @State path: string = '/';
  @State secure: boolean = false;
  @State wsState: WsState = WsState.IDLE;
  @State settings: boolean = false;
  @State scanning: boolean = false;
  @State ready: boolean = false;
  @State notice: string = '';

  @State running: boolean = false;
  @State starting: boolean = false;
  @State elapsed: number = 0;
  @State bytes: number = 0;
  @State frames: number = 0;
  @State level: number = 0;
  @State peakHz: number = 0;
  @State bands: number[] = new Array<number>(SPECTRUM_BANDS).fill(0);

  @State draftText: string = '';
  @State dropItems: DropItem[] = [];

  @StorageLink('appForeground') @Watch('onForegroundChanged') foreground: boolean = true;

  private readonly bandIndices: number[] = createBandIndices();
  private bridge: BridgeSocket = new BridgeSocket();
  private stream: MicrophoneStream = new MicrophoneStream();
  private dropService: DropService = new DropService();
  private prefs?: preferences.Preferences;
  private timer: number = -1;
  private started: number = 0;
  private operation: number = 0;

  aboutToAppear(): void {
    this.bridge.onStateChange = (state: WsState, message: string) => {
      this.wsState = state;
      if (message.length > 0) {
        this.notice = message;
      } else if (state === WsState.CONNECTED &&
        (this.notice.includes('离线') || this.notice.includes('连接') || this.notice.includes('断开'))) {
        this.notice = '';
      }
    };
    this.bridge.onTextMessage = (raw: string) => {
      this.dropService.handleIncomingWire(raw, this.httpBase());
    };
    this.dropService.onChange = (list: DropItem[], incomingAdded: boolean) => {
      this.dropItems = list;
      if (incomingAdded && this.activeTab !== AppTab.DROP) {
        this.unreadDrops++;
      }
    };
    this.stream.onFailure = (message: string) => {
      this.endCapture(message);
    };
    this.loadSettings();
  }

  aboutToDisappear(): void {
    this.endCapture();
    this.bridge.disconnect(true);
  }

  onForegroundChanged(): void {
    if (!this.foreground) {
      if (this.running || this.starting) {
        this.endCapture('已进入后台，麦克风已停止');
      }
      this.bridge.disconnect(true);
    } else if (!this.scanning && this.ready && this.validateUrl().length === 0) {
      this.bridge.connect(this.wsUrl());
    }
  }

  async loadSettings(): Promise<void> {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      this.prefs = await preferences.getPreferences(ctx, { name: 'microphone_server' });
      this.host = await this.prefs.get('host', this.host) as string;
      this.port = await this.prefs.get('port', this.port) as string;
      this.path = await this.prefs.get('path', '/') as string;
      this.secure = await this.prefs.get('secure', false) as boolean;
    } catch (_) {
      this.notice = '配置读取失败，本次使用默认地址';
    }
    this.ready = true;
    if (this.foreground && this.validateUrl().length === 0) {
      this.bridge.connect(this.wsUrl());
    }
  }

  hostContext(): common.UIAbilityContext {
    return this.getUIContext().getHostContext() as common.UIAbilityContext;
  }

  wsUrl(): string {
    return `${this.secure ? 'wss' : 'ws'}://${this.host.trim()}:${this.port.trim()}${this.path.trim()}`;
  }

  httpBase(): string {
    if (this.validateUrl().length > 0) {
      return '';
    }
    return `${this.secure ? 'https' : 'http'}://${this.host.trim()}:${this.port.trim()}`;
  }

  validateUrl(): string {
    const host = this.host.trim();
    const port = this.port.trim();
    const reqPath = this.path.trim();
    if (!/^(\[[0-9a-fA-F:]+\]|[a-zA-Z0-9]+([a-zA-Z0-9.-]*[a-zA-Z0-9])?)$/.test(host)) {
      return '请输入有效 IP 或主机名；IPv6 请使用方括号';
    }
    if (/^[0-9.]+$/.test(host) && (host.split('.').length !== 4 ||
      host.split('.').some((part: string) => Number(part) > 255 || part.length === 0))) {
      return 'IPv4 地址格式不正确';
    }
    if (!/^\d+$/.test(port) || Number(port) < 1 || Number(port) > 65535) {
      return '端口范围为 1–65535';
    }
    if (!reqPath.startsWith('/') || /[\s#]/.test(reqPath)) {
      return '路径须以 / 开头，且不能包含空格或 #';
    }
    return '';
  }

  async scanConnection(): Promise<void> {
    if (this.scanning || !this.ready || this.running || this.starting) {
      return;
    }
    if (!canIUse('SystemCapability.Multimedia.Scan.ScanBarcode')) {
      this.notice = '当前设备不支持系统扫码，请手动配置服务器';
      this.settings = true;
      return;
    }
    this.scanning = true;
    this.notice = '';
    try {
      const result = await scanBarcode.startScanForResult(this.hostContext(), {
        scanTypes: [scanCore.ScanType.QR_CODE],
        enableMultiMode: false,
        enableAlbum: true
      });
      const config = parseDeviceLinkQr(result.originalValue);
      this.host = config.host;
      this.port = config.port.toString();
      this.path = config.path;
      this.secure = config.secure;
      await this.save();
    } catch (error) {
      const businessError = error as BusinessError;
      this.notice = businessError.code === 1000500002
        ? '已取消扫码，连接配置未更改'
        : ((error as Error).message || '扫码失败，请检查系统扫码服务或手动配置');
      // The scanner may background this ability and disconnect the old socket.
      if (this.foreground && this.validateUrl().length === 0) {
        this.bridge.connect(this.wsUrl());
      }
    } finally {
      this.scanning = false;
    }
  }

  async save(): Promise<void> {
    const err = this.validateUrl();
    if (err.length > 0) {
      this.notice = err;
      return;
    }
    try {
      if (!this.prefs) {
        throw new Error('配置不可用');
      }
      await this.prefs.put('host', this.host.trim());
      await this.prefs.put('port', this.port.trim());
      await this.prefs.put('path', this.path.trim());
      await this.prefs.put('secure', this.secure);
      await this.prefs.flush();
      this.settings = false;
      this.notice = '配置已保存，正在连接服务器…';
      this.bridge.connect(this.wsUrl());
    } catch (_) {
      this.notice = '配置保存失败，本次直接连接当前地址';
      this.bridge.connect(this.wsUrl());
    }
  }

  reconnectWs(): void {
    const err = this.validateUrl();
    if (err.length > 0) {
      this.notice = err;
      this.settings = true;
      return;
    }
    this.notice = '';
    this.bridge.connect(this.wsUrl());
  }

  switchTab(tab: AppTab): void {
    this.activeTab = tab;
    if (tab === AppTab.DROP) {
      this.unreadDrops = 0;
      if (this.wsState === WsState.IDLE && this.validateUrl().length === 0) {
        this.bridge.connect(this.wsUrl());
      }
    }
  }

  async beginCapture(): Promise<void> {
    const op = ++this.operation;
    this.starting = true;
    this.notice = '';
    this.bytes = 0;
    this.frames = 0;
    this.elapsed = 0;
    this.peakHz = 0;
    const err = this.validateUrl();
    const targetUrl = err.length === 0 ? this.wsUrl() : '';
    try {
      await this.stream.start(this.hostContext(), this.bridge, targetUrl);
      if (op !== this.operation) {
        return;
      }
      this.starting = false;
      this.running = true;
      this.started = Date.now();
      if (err.length > 0) {
        this.notice = `${err}（当前仅本地采集）`;
      }
      this.timer = setInterval(() => {
        const stats = this.stream.sample();
        this.bytes = stats.bytes;
        this.frames = stats.frames;
        this.level = stats.level;
        this.peakHz = stats.peakHz;
        this.bands = stats.bands.slice();
        this.elapsed = Math.floor((Date.now() - this.started) / 1000);
      }, 50);
    } catch (error) {
      if (op === this.operation) {
        this.endCapture((error as Error).message || '麦克风启动失败，请检查权限');
      }
    }
  }

  endCapture(message: string = ''): void {
    ++this.operation;
    this.running = false;
    this.starting = false;
    clearInterval(this.timer);
    this.timer = -1;
    this.level = 0;
    this.peakHz = 0;
    this.bands = new Array<number>(SPECTRUM_BANDS).fill(0);
    this.stream.stop();
    if (message.length > 0) {
      this.notice = message;
    }
  }

  async submitDraftText(): Promise<void> {
    const content = this.draftText.trim();
    if (content.length === 0) {
      this.notice = '请先输入或粘贴要投送的链接或文本';
      return;
    }
    this.draftText = '';
    this.notice = '';
    await this.dropService.sendText(content, this.httpBase(), this.bridge);
  }

  async triggerPickPhotos(): Promise<void> {
    try {
      const count = await this.dropService.pickAndSendPhotos(this.hostContext(), this.httpBase());
      if (count > 0) {
        this.notice = '';
      }
    } catch (_) {
      this.notice = '拉起相册选择器失败';
    }
  }

  async triggerPickFiles(): Promise<void> {
    try {
      const count = await this.dropService.pickAndSendFiles(this.hostContext(), this.httpBase());
      if (count > 0) {
        this.notice = '';
      }
    } catch (_) {
      this.notice = '拉起文件选择器失败';
    }
  }

  time(): string {
    const mins = Math.floor(this.elapsed / 60).toString().padStart(2, '0');
    const secs = (this.elapsed % 60).toString().padStart(2, '0');
    return `${mins}:${secs}`;
  }

  clockOf(ts: number): string {
    const d = new Date(ts);
    const hh = d.getHours().toString().padStart(2, '0');
    const mm = d.getMinutes().toString().padStart(2, '0');
    const ss = d.getSeconds().toString().padStart(2, '0');
    return `${hh}:${mm}:${ss}`;
  }

  dbfs(): number {
    return Math.round(20 * Math.log10(Math.max(this.level, 0.00001)));
  }

  formatFreq(hz: number): string {
    if (hz >= 1000) {
      return `${(hz / 1000).toFixed(2)} kHz`;
    }
    return `${hz} Hz`;
  }

  accentColor(): string {
    if (!this.running) {
      return '#fabd2f';
    }
    if (this.wsState === WsState.CONNECTED) {
      return '#b8bb26';
    }
    if (this.wsState === WsState.CONNECTING) {
      return '#fabd2f';
    }
    return '#8ec07c';
  }

  wsStatusLabel(): string {
    if (this.wsState === WsState.CONNECTED) {
      return 'WS · 已连接';
    }
    if (this.wsState === WsState.CONNECTING) {
      return 'WS · 连接中';
    }
    return 'WS · 离线';
  }

  wsStatusColor(): string {
    if (this.wsState === WsState.CONNECTED) {
      return '#b8bb26';
    }
    if (this.wsState === WsState.CONNECTING) {
      return '#fabd2f';
    }
    return '#928374';
  }

  micBadgeText(): string {
    if (this.starting) {
      return '启动中';
    }
    if (!this.running) {
      return '待机';
    }
    if (this.wsState === WsState.CONNECTED) {
      return '采集中 · 已推流';
    }
    if (this.wsState === WsState.CONNECTING) {
      return '采集中 · 连接 WS…';
    }
    return '采集中 · 本地监听';
  }

  barColor(value: number): string {
    if (!this.running) {
      return '#504945';
    }
    if (value > 0.82) {
      return '#fb4934';
    }
    if (value > 0.60) {
      return '#fe8019';
    }
    if (value > 0.36) {
      return '#fabd2f';
    }
    return this.wsState === WsState.CONNECTED ? '#b8bb26' : '#8ec07c';
  }

  kindTag(item: DropItem): string {
    if (item.kind === DropKind.IMAGE) {
      return 'IMAGE';
    }
    if (item.kind === DropKind.FILE) {
      return 'FILE';
    }
    return extractHttpUrl(item.text).length > 0 ? 'LINK' : 'TEXT';
  }

  itemStatusLabel(item: DropItem): string {
    if (item.status === DropStatus.SENDING) {
      return item.kind === DropKind.TEXT ? '投送中…' : `上传 ${item.progress}%`;
    }
    if (item.status === DropStatus.SENT) {
      return '已送达';
    }
    if (item.status === DropStatus.RECEIVED) {
      return '已接收';
    }
    if (item.status === DropStatus.SAVING) {
      return `下载 ${item.progress}%`;
    }
    if (item.status === DropStatus.SAVED) {
      return '已保存 ✓';
    }
    return '未送达';
  }

  itemStatusColor(item: DropItem): string {
    if (item.status === DropStatus.FAILED) {
      return '#fb4934';
    }
    if (item.status === DropStatus.SENDING || item.status === DropStatus.SAVING) {
      return '#fabd2f';
    }
    if (item.status === DropStatus.SENT || item.status === DropStatus.SAVED) {
      return '#b8bb26';
    }
    return '#8ec07c';
  }

  @Builder
  caption(text: string) {
    Text(text).fontSize(11).fontWeight(FontWeight.Medium).fontColor('#a89984').letterSpacing(2)
  }

  @Builder
  metric(value: string, label: string) {
    Column({ space: 7 }) {
      Text(value).fontSize(24).fontFamily('monospace').fontColor('#ebdbb2').fontWeight(FontWeight.Medium)
      Text(label).fontSize(11).fontColor('#a89984')
    }.layoutWeight(1)
  }

  @Builder
  tabBar() {
    Row({ space: 6 }) {
      Row({ space: 6 }) {
        SymbolGlyph($r('sys.symbol.mic'))
          .fontSize(15)
          .fontColor([this.activeTab === AppTab.MIC ? '#282828' : '#bdae93'])
        Text('MIC · 拾音')
          .fontSize(13)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.activeTab === AppTab.MIC ? '#282828' : '#ebdbb2')
        if (this.running && this.activeTab !== AppTab.MIC) {
          Circle().width(6).height(6).fill('#b8bb26')
        }
      }
      .layoutWeight(1)
      .height(40)
      .justifyContent(FlexAlign.Center)
      .borderRadius(10)
      .backgroundColor(this.activeTab === AppTab.MIC ? '#fabd2f' : Color.Transparent)
      .onClick(() => this.switchTab(AppTab.MIC))

      Row({ space: 6 }) {
        SymbolGlyph($r('sys.symbol.paperplane'))
          .fontSize(15)
          .fontColor([this.activeTab === AppTab.DROP ? '#282828' : '#bdae93'])
        Text('DROP · 投送')
          .fontSize(13)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.activeTab === AppTab.DROP ? '#282828' : '#ebdbb2')
        if (this.unreadDrops > 0) {
          Text(`${this.unreadDrops > 99 ? '99+' : this.unreadDrops}`)
            .fontSize(10)
            .fontWeight(FontWeight.Bold)
            .fontColor('#282828')
            .backgroundColor('#fe8019')
            .borderRadius(8)
            .padding({ left: 6, right: 6, top: 2, bottom: 2 })
        }
      }
      .layoutWeight(1)
      .height(40)
      .justifyContent(FlexAlign.Center)
      .borderRadius(10)
      .backgroundColor(this.activeTab === AppTab.DROP ? '#fabd2f' : Color.Transparent)
      .onClick(() => this.switchTab(AppTab.DROP))
    }
    .width('100%')
    .padding(4)
    .backgroundColor('#1d2021')
    .borderRadius(13)
    .border({ width: 1, color: '#3c3836' })
  }

  @Builder
  micSection() {
    Column({ space: 20 }) {
      Row() {
        Column({ space: 8 }) {
          this.caption('YOUR VOICE, VISUALIZED')
          Text('让声音，清晰可见。').fontSize(26).fontWeight(FontWeight.Bold).fontColor('#ebdbb2')
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      }.width('100%')

      Column({ space: 18 }) {
        Row() {
          this.caption('LIVE SPECTRUM')
          Blank()
          Row({ space: 6 }) {
            Circle().width(6).height(6).fill(this.running ? this.accentColor() : (this.starting ? '#fabd2f' : '#928374'))
            Text(this.micBadgeText()).fontSize(11).fontColor(this.running ? this.accentColor() : '#bdae93')
          }.padding({ left: 10, right: 10, top: 6, bottom: 6 }).backgroundColor('#3c3836').borderRadius(20)
        }.width('100%')

        Stack() {
          Circle().width(132).height(132).fill('#32302f')
            .stroke(this.running ? this.accentColor() : '#504945').strokeWidth(1.2)
          Circle().width(104).height(104).fill(this.running
            ? (this.wsState === WsState.CONNECTED ? '#414329' : '#2e3b36')
            : '#3c3836')
          SymbolGlyph($r('sys.symbol.mic')).fontSize(48).fontColor([this.accentColor()])
        }.margin({ top: 2 })

        Column({ space: 6 }) {
          Text(this.running
            ? (this.wsState === WsState.CONNECTED ? '正在聆听 · 实时推流' : '正在聆听 · 频谱分析中')
            : this.starting ? '正在开启麦克风…' : '准备好，开口即现')
            .fontSize(20).fontWeight(FontWeight.Medium).fontColor('#ebdbb2')
          Text(this.running
            ? (this.wsState === WsState.CONNECTED
              ? '麦克风采集中 · 音频帧已同步推往服务器'
              : '本地麦克风正常工作 · 即使离线也能实时观测频域波形')
            : '开启即享 36 段对数频谱 · 连上 WebSocket 自动无线推流')
            .fontSize(11).fontColor('#a89984').textAlign(TextAlign.Center)
        }

        Column({ space: 8 }) {
          Row({ space: 3 }) {
            ForEach(this.bandIndices, (index: number) => {
              Rect()
                .width(4)
                .height(4 + this.bands[index] * 58)
                .radius(2)
                .fill(this.barColor(this.bands[index]))
            }, (index: number) => index.toString())
          }
          .height(64)
          .width('100%')
          .justifyContent(FlexAlign.Center)
          .alignItems(VerticalAlign.Bottom)

          Row() {
            Text('60Hz').fontSize(9).fontFamily('monospace').fontColor('#7c6f64')
            Blank()
            Text('250Hz').fontSize(9).fontFamily('monospace').fontColor('#7c6f64')
            Blank()
            Text('1kHz').fontSize(9).fontFamily('monospace').fontColor('#7c6f64')
            Blank()
            Text('4kHz').fontSize(9).fontFamily('monospace').fontColor('#7c6f64')
            Blank()
            Text('8kHz').fontSize(9).fontFamily('monospace').fontColor('#7c6f64')
          }.width('100%').padding({ left: 4, right: 4 })
        }
        .width('100%')
        .padding({ left: 10, right: 10, top: 14, bottom: 10 })
        .backgroundColor('#282828')
        .borderRadius(12)
        .border({ width: 1, color: '#3c3836' })

        Row() {
          Text(this.running && this.peakHz > 0 ? `主频 ${this.formatFreq(this.peakHz)}` : '主频 — Hz')
            .fontSize(10).fontFamily('monospace').fontColor('#a89984')
          Blank()
          Text(this.running ? `${this.dbfs()} dBFS` : '— dBFS')
            .fontSize(10).fontFamily('monospace').fontColor('#a89984')
        }.width('100%').margin({ top: -6 })

        Button(this.running ? '■   停止采集' : this.starting ? '取消启动' : '开始采集  →')
          .width('100%').height(52).borderRadius(12).fontSize(16).fontWeight(FontWeight.Bold)
          .backgroundColor(this.running ? '#fb4934' : '#fabd2f').fontColor('#282828').enabled(this.ready)
          .onClick(() => {
            if (this.running || this.starting) {
              this.endCapture();
            } else {
              this.beginCapture();
            }
          })
      }
      .padding(20)
      .width('100%')
      .backgroundColor('#32302f')
      .borderRadius(20)
      .border({ width: 1, color: '#504945' })

      Row() {
        this.metric(this.time(), '采集时长')
        this.metric(`${(this.bytes / 1024).toFixed(1)}`, '已推流 / KB')
        this.metric(`${this.frames}`, '已发帧数')
      }.width('100%').padding({ top: 2, bottom: 2 })
    }.width('100%')
  }

  @Builder
  actionChip(label: string, fg: string, bg: string, action: () => void) {
    Button(label, { type: ButtonType.Normal })
      .height(28)
      .fontSize(11)
      .fontWeight(FontWeight.Medium)
      .fontColor(fg)
      .backgroundColor(bg)
      .borderRadius(8)
      .padding({ left: 10, right: 10 })
      .onClick(action)
  }

  @Builder
  dropCard(item: DropItem) {
    Column({ space: 10 }) {
      Row({ space: 8 }) {
        Text(item.direction === DropDirection.OUTGOING ? '↑ 本机投出' : '↓ 远端投来')
          .fontSize(10)
          .fontWeight(FontWeight.Bold)
          .fontColor(item.direction === DropDirection.OUTGOING ? '#fabd2f' : '#8ec07c')
          .backgroundColor('#3c3836')
          .borderRadius(6)
          .padding({ left: 7, right: 7, top: 3, bottom: 3 })

        Text(`${this.kindTag(item)} · ${this.clockOf(item.timestamp)}`)
          .fontSize(10)
          .fontFamily('monospace')
          .fontColor('#928374')

        Blank()

        Text(this.itemStatusLabel(item))
          .fontSize(10)
          .fontFamily('monospace')
          .fontColor(this.itemStatusColor(item))
      }.width('100%')

      if (item.kind === DropKind.TEXT) {
        Text(item.text)
          .fontSize(13)
          .lineHeight(20)
          .fontColor(extractHttpUrl(item.text).length > 0 ? '#83a598' : '#ebdbb2')
          .maxLines(6)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
      } else if (item.kind === DropKind.IMAGE) {
        Row({ space: 12 }) {
          Stack() {
            Rect().width(58).height(58).radius(10).fill('#1d2021')
            SymbolGlyph($r('sys.symbol.picture')).fontSize(24).fontColor(['#665c54'])
            if (item.previewUri.length > 0) {
              Image(item.previewUri)
                .width(58)
                .height(58)
                .borderRadius(10)
                .objectFit(ImageFit.Cover)
            }
          }.width(58).height(58)

          Column({ space: 5 }) {
            Text(item.title)
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
              .fontColor('#ebdbb2')
              .maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Text(formatFileSize(item.size))
              .fontSize(11)
              .fontFamily('monospace')
              .fontColor('#a89984')
          }.alignItems(HorizontalAlign.Start).layoutWeight(1)
        }.width('100%')
      } else {
        Row({ space: 12 }) {
          Stack() {
            Rect().width(46).height(46).radius(10).fill('#3c3836')
            SymbolGlyph($r('sys.symbol.doc')).fontSize(22).fontColor(['#fabd2f'])
          }.width(46).height(46)

          Column({ space: 5 }) {
            Text(item.title)
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
              .fontColor('#ebdbb2')
              .maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Text(formatFileSize(item.size))
              .fontSize(11)
              .fontFamily('monospace')
              .fontColor('#a89984')
          }.alignItems(HorizontalAlign.Start).layoutWeight(1)
        }.width('100%')
      }

      if (item.status === DropStatus.SENDING || item.status === DropStatus.SAVING) {
        Progress({ value: Math.max(4, item.progress), total: 100, type: ProgressType.Linear })
          .width('100%')
          .color(item.direction === DropDirection.OUTGOING ? '#fabd2f' : '#8ec07c')
          .backgroundColor('#1d2021')
      }

      if (item.error.length > 0) {
        Text(item.error).fontSize(11).fontColor('#fb4934').width('100%')
      }

      Row({ space: 8 }) {
        if (item.kind === DropKind.TEXT) {
          this.actionChip('复制', '#ebdbb2', '#3c3836', () => {
            this.dropService.copyText(item.text).then((ok: boolean) => {
              this.notice = ok ? '已复制到剪贴板' : '复制失败';
            });
          })
          if (extractHttpUrl(item.text).length > 0) {
            this.actionChip('打开链接 ↗', '#282828', '#8ec07c', () => {
              this.dropService.openBrowserLink(this.hostContext(), item.text).then((ok: boolean) => {
                if (!ok) { this.notice = '无法打开该链接'; }
              });
            })
          }
        } else {
          if (item.direction === DropDirection.INCOMING && item.remoteUrl.length > 0) {
            this.actionChip(
              item.status === DropStatus.SAVED ? '再次保存 ↓' : '保存到设备 ↓',
              '#282828',
              '#8ec07c',
              () => {
                if (item.status === DropStatus.SAVING) { return; }
                this.dropService.saveRemoteItem(this.hostContext(), item.id).then((msg: string) => {
                  this.notice = msg;
                });
              }
            )
          }
          if (item.remoteUrl.length > 0) {
            this.actionChip('复制地址', '#ebdbb2', '#3c3836', () => {
              this.dropService.copyText(item.remoteUrl).then((ok: boolean) => {
                this.notice = ok ? '已复制文件地址' : '复制失败';
              });
            })
          }
        }

        if (item.direction === DropDirection.OUTGOING && item.status === DropStatus.FAILED) {
          this.actionChip('重试 ↻', '#282828', '#fabd2f', () => {
            this.dropService.retryItem(this.hostContext(), item.id, this.httpBase(), this.bridge);
          })
        }
      }.width('100%')
    }
    .width('100%')
    .padding(14)
    .backgroundColor('#282828')
    .borderRadius(14)
    .border({ width: 1, color: item.direction === DropDirection.INCOMING ? '#42524a' : '#3c3836' })
  }

  @Builder
  dropSection() {
    Column({ space: 20 }) {
      Row() {
        Column({ space: 8 }) {
          this.caption('AIR BRIDGE · 隔空互传')
          Text('链接、原图与文件，即刻互投。').fontSize(25).fontWeight(FontWeight.Bold).fontColor('#ebdbb2')
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      }.width('100%')

      Column({ space: 14 }) {
        Row() {
          this.caption('QUICK DROP / 发送台')
          Blank()
          Text('WS 信令 + HTTP 直传').fontSize(10).fontFamily('monospace').fontColor('#7c6f64')
        }.width('100%')

        Column({ space: 10 }) {
          TextInput({ text: this.draftText, placeholder: '输入或粘贴链接、文本片段…' })
            .onChange((v: string) => this.draftText = v)
            .onSubmit(() => { this.submitDraftText(); })
            .backgroundColor('#1d2021')
            .fontColor('#ebdbb2')
            .placeholderColor('#7c6f64')
            .caretColor('#fabd2f')
            .borderRadius(10)
            .height(46)
            .width('100%')

          Row({ space: 10 }) {
            PasteButton({ text: PasteDescription.PASTE, buttonType: ButtonType.Normal })
              .height(40)
              .borderRadius(10)
              .backgroundColor('#3c3836')
              .fontColor('#ebdbb2')
              .fontSize(13)
              .padding({ left: 16, right: 16 })
              .onClick((_event: ClickEvent, result: PasteButtonOnClickResult) => {
                if (result === PasteButtonOnClickResult.SUCCESS) {
                  this.dropService.readClipboardAfterAuth().then((clip: string) => {
                    if (clip.trim().length > 0) {
                      this.draftText = clip.trim();
                      this.notice = '已粘贴剪贴板内容';
                    } else {
                      this.notice = '剪贴板暂无文本内容';
                    }
                  });
                } else {
                  this.notice = '未能读取剪贴板，也可在输入框长按粘贴';
                }
              })

            Button('发送链接 / 文本  ↗')
              .layoutWeight(1)
              .height(40)
              .borderRadius(10)
              .fontSize(13)
              .fontWeight(FontWeight.Bold)
              .backgroundColor(this.draftText.trim().length > 0 ? '#fabd2f' : '#504945')
              .fontColor(this.draftText.trim().length > 0 ? '#282828' : '#a89984')
              .onClick(() => { this.submitDraftText(); })
          }.width('100%')
        }.width('100%')

        Row({ space: 12 }) {
          Column({ space: 8 }) {
            Row({ space: 8 }) {
              Stack() {
                Rect().width(34).height(34).radius(9).fill('#3c3836')
                SymbolGlyph($r('sys.symbol.picture')).fontSize(18).fontColor(['#8ec07c'])
              }
              Text('选图片').fontSize(15).fontWeight(FontWeight.Bold).fontColor('#ebdbb2')
            }.width('100%')
            Text('相册原图 / 视频多选').fontSize(11).fontColor('#a89984').width('100%')
          }
          .layoutWeight(1)
          .padding(14)
          .backgroundColor('#282828')
          .borderRadius(14)
          .border({ width: 1, color: '#3c3836' })
          .onClick(() => { this.triggerPickPhotos(); })

          Column({ space: 8 }) {
            Row({ space: 8 }) {
              Stack() {
                Rect().width(34).height(34).radius(9).fill('#3c3836')
                SymbolGlyph($r('sys.symbol.folder')).fontSize(18).fontColor(['#fabd2f'])
              }
              Text('选文件').fontSize(15).fontWeight(FontWeight.Bold).fontColor('#ebdbb2')
            }.width('100%')
            Text('文档 · 压缩包 · 代码').fontSize(11).fontColor('#a89984').width('100%')
          }
          .layoutWeight(1)
          .padding(14)
          .backgroundColor('#282828')
          .borderRadius(14)
          .border({ width: 1, color: '#3c3836' })
          .onClick(() => { this.triggerPickFiles(); })
        }.width('100%')
      }
      .padding(18)
      .width('100%')
      .backgroundColor('#32302f')
      .borderRadius(20)
      .border({ width: 1, color: '#504945' })

      Column({ space: 14 }) {
        Row({ space: 8 }) {
          this.caption('TRANSFER STREAM / 双向列表')
          Text(`${this.dropItems.length}`)
            .fontSize(10)
            .fontFamily('monospace')
            .fontColor('#ebdbb2')
            .backgroundColor('#3c3836')
            .borderRadius(8)
            .padding({ left: 7, right: 7, top: 2, bottom: 2 })
          Blank()
          if (this.dropItems.length > 0) {
            Button('清空', { type: ButtonType.Normal })
              .height(26)
              .fontSize(11)
              .fontColor('#a89984')
              .backgroundColor(Color.Transparent)
              .onClick(() => this.dropService.clearFinished())
          }
        }.width('100%')

        if (this.dropItems.length === 0) {
          Column({ space: 8 }) {
            SymbolGlyph($r('sys.symbol.paperplane')).fontSize(30).fontColor(['#665c54'])
            Text('尚无投送记录').fontSize(14).fontWeight(FontWeight.Medium).fontColor('#bdae93')
            Text('本机发出的链接、图片、文件，以及服务端通过 WebSocket 推来的消息都会实时呈现在这里')
              .fontSize(11).lineHeight(17).fontColor('#7c6f64').textAlign(TextAlign.Center)
          }
          .width('100%')
          .padding({ left: 20, right: 20, top: 28, bottom: 28 })
          .backgroundColor('#282828')
          .borderRadius(14)
          .border({ width: 1, color: '#3c3836' })
        } else {
          Column({ space: 10 }) {
            ForEach(
              this.dropItems,
              (item: DropItem) => {
                this.dropCard(item)
              },
              (item: DropItem) => `${item.id}_${item.status}_${item.progress}_${item.error}`
            )
          }.width('100%')
        }
      }
      .padding(18)
      .width('100%')
      .backgroundColor('#32302f')
      .borderRadius(20)
      .border({ width: 1, color: '#504945' })
    }.width('100%')
  }

  @Builder
  serverForm() {
    Column({ space: 14 }) {
      Text('服务器配置').fontSize(20).fontColor('#ebdbb2').fontWeight(FontWeight.Bold).width('100%')
      Text('同一地址同时用于 WS 实时总线与 HTTP 文件上传（POST /upload）')
        .fontSize(12).fontColor('#a89984').width('100%')
      Column({ space: 7 }) {
        Text('IP 地址 / 主机名').fontSize(12).fontColor('#bdae93').width('100%')
        TextInput({ text: this.host, placeholder: '192.168.1.100' }).onChange((v: string) => this.host = v)
          .backgroundColor('#1d2021').fontColor('#ebdbb2').caretColor('#fabd2f').borderRadius(10).height(48)
      }
      Row({ space: 12 }) {
        Column({ space: 7 }) {
          Text('端口').fontSize(12).fontColor('#bdae93').width('100%')
          TextInput({ text: this.port, placeholder: '8080' }).type(InputType.Number).onChange((v: string) => this.port = v)
            .backgroundColor('#1d2021').fontColor('#ebdbb2').borderRadius(10).height(48)
        }.layoutWeight(1)
        Column({ space: 7 }) {
          Text('WS 路径').fontSize(12).fontColor('#bdae93').width('100%')
          TextInput({ text: this.path, placeholder: '/' }).onChange((v: string) => this.path = v)
            .backgroundColor('#1d2021').fontColor('#ebdbb2').borderRadius(10).height(48)
        }.layoutWeight(1)
      }
      Row() {
        Text('安全连接 WSS / HTTPS').fontSize(13).fontColor('#ebdbb2').layoutWeight(1)
        Toggle({ type: ToggleType.Switch, isOn: this.secure }).selectedColor('#b8bb26').onChange((v: boolean) => this.secure = v)
      }.width('100%')
      Button('保存并连接').width('100%').height(46).backgroundColor('#fabd2f')
        .fontColor('#282828').fontWeight(FontWeight.Bold).onClick(() => this.save())
    }
    .padding(20)
    .backgroundColor('#32302f')
    .borderRadius(16)
    .width('100%')
    .enabled(!this.starting && this.wsState !== WsState.CONNECTING)
  }

  @Builder
  connectionPanel() {
    Column({ space: 14 }) {
        Column({ space: 14 }) {
          Button(this.scanning ? '正在扫码…' : '扫码连接 Mozi  ↗')
            .width('100%')
            .height(42)
            .fontSize(14)
            .fontWeight(FontWeight.Bold)
            .fontColor('#282828')
            .backgroundColor('#8ec07c')
            .borderRadius(10)
            .enabled(this.ready && !this.scanning && !this.running && !this.starting)
            .onClick(() => { this.scanConnection(); })
          Text(this.running ? '请先停止采集，再扫码切换服务器' : '扫描电脑端「设备互联服务」二维码，自动保存并连接')
            .fontSize(11).fontColor('#a89984').width('100%')
          Row({ space: 8 }) {
            this.caption('BRIDGE SERVER / 连接')
            Blank()
            if (this.wsState !== WsState.CONNECTED && this.wsState !== WsState.CONNECTING) {
              Button('重连', { type: ButtonType.Normal })
                .backgroundColor('#3c3836')
                .fontColor('#8ec07c')
                .fontSize(12)
                .height(28)
                .borderRadius(8)
                .padding({ left: 10, right: 10 })
                .onClick(() => this.reconnectWs())
            }
            Button(this.settings ? '收起' : '配置  ↗', { type: ButtonType.Normal })
              .backgroundColor(Color.Transparent)
              .fontColor('#fabd2f')
              .fontSize(12)
              .height(28)
              .enabled(!this.starting && this.wsState !== WsState.CONNECTING && this.ready)
              .onClick(() => this.settings = !this.settings)
          }.width('100%')

          Row({ space: 12 }) {
            Text(this.wsState === WsState.CONNECTED ? '↗' : '!')
              .fontSize(20)
              .fontWeight(FontWeight.Bold)
              .fontColor(this.wsState === WsState.CONNECTED ? '#b8bb26' : '#fe8019')
              .width(38)
              .height(38)
              .textAlign(TextAlign.Center)
              .backgroundColor('#3c3836')
              .borderRadius(10)
            Column({ space: 5 }) {
              Text(this.wsUrl()).fontSize(13).fontFamily('monospace').fontColor('#ebdbb2').maxLines(1)
              Text(`上传端点: ${this.httpBase().length > 0 ? `${this.httpBase()}/upload` : '请修正配置'}`)
                .fontSize(10).fontFamily('monospace').fontColor('#a89984').maxLines(1)
            }.alignItems(HorizontalAlign.Start).layoutWeight(1)
          }.width('100%')
        }.padding(16).width('100%').backgroundColor('#32302f').borderRadius(14)

        if (this.settings) {
          this.serverForm()
        }

        if (this.notice.length > 0) {
          Text(this.notice)
            .fontSize(12)
            .fontColor('#fabd2f')
            .lineHeight(19)
            .width('100%')
            .padding(12)
            .backgroundColor('#3c3836')
            .borderRadius(10)
        }

    }.width('100%')
  }

  build() {
    Column() {
      // Header and tabs stay outside the scrolling content.
      Column({ space: 20 }) {
        Row() {
          Row({ space: 10 }) {
            Stack() {
              Rect().width(36).height(36).radius(10).fill('#fabd2f')
              SymbolGlyph($r('sys.symbol.mic')).fontSize(22).fontColor(['#282828'])
            }
            Text('声桥').fontSize(23).fontWeight(FontWeight.Bold).fontColor('#ebdbb2')
          }.layoutWeight(1)

          Row({ space: 6 }) {
            Circle().width(6).height(6).fill(this.wsStatusColor())
            Text(this.wsStatusLabel()).fontSize(11).fontFamily('monospace').fontColor(this.wsStatusColor())
          }
          .padding({ left: 10, right: 10, top: 5, bottom: 5 })
          .backgroundColor('#32302f')
          .borderRadius(16)
          .onClick(() => {
            if (this.wsState !== WsState.CONNECTED && this.wsState !== WsState.CONNECTING) {
              this.reconnectWs();
            }
          })
        }.width('100%')

        this.tabBar()
      }
      .padding({ left: 24, right: 24, top: 22, bottom: 16 })
      .width('100%')
      .constraintSize({ maxWidth: this.wideLayout ? 1200 : 600 })
      .flexShrink(0)

      Scroll() {
        Column({ space: 20 }) {
          GridRow({
            columns: { xs: 1, sm: 1, md: 12, lg: 12 },
            gutter: { x: 24, y: 20 },
            breakpoints: { value: ['600vp', '840vp', '1200vp'], reference: BreakpointsReference.ComponentSize }
          }) {
            GridCol({ span: { xs: 1, sm: 1, md: 7, lg: 8 } }) {
              Column() {
                if (this.activeTab === AppTab.MIC) {
                  this.micSection()
                } else {
                  this.dropSection()
                }
              }.width('100%')
            }
            GridCol({ span: { xs: 1, sm: 1, md: 5, lg: 4 } }) {
              this.connectionPanel()
            }
          }
          .width('100%')
  
  
          Row({ space: 8 }) {
            Text('PCM S16LE · 512-pt FFT').fontSize(11).fontColor('#8ec07c')
            Text('·  WS + HTTP DROP').fontSize(11).fontColor('#a89984')
          }.width('100%').justifyContent(FlexAlign.Center)
        }
        .padding({ left: 24, right: 24, top: 6, bottom: 28 })
        .width('100%')
        .constraintSize({ maxWidth: this.wideLayout ? 1200 : 600 })
      }
      .width('100%')
      .layoutWeight(1)
      .scrollBar(BarState.Off)
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#282828')
    .onAreaChange((_oldArea: Area, newArea: Area) => {
      this.wideLayout = Number(newArea.width) >= 888;
    })
  }
}
