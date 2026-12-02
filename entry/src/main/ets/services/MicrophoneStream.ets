import { audio } from '@kit.AudioKit';
import { abilityAccessCtrl, common } from '@kit.AbilityKit';
import { BridgeSocket } from './BridgeSocket';
import { SPECTRUM_BANDS, SpectrumAnalyzer } from './SpectrumAnalyzer';

export class StreamStats {
  bytes: number = 0;
  frames: number = 0;
  level: number = 0;
  peakHz: number = 0;
  bands: number[] = new Array<number>(SPECTRUM_BANDS).fill(0);
}

export class MicrophoneStream {
  private capturer?: audio.AudioCapturer;
  private analyzer: SpectrumAnalyzer = new SpectrumAnalyzer();
  private captureGen: number = 0;
  private active: boolean = false;
  private stats: StreamStats = new StreamStats();
  onFailure: (message: string) => void = () => {};

  isCapturing(): boolean {
    return this.active;
  }

  sample(): StreamStats {
    if (this.active) {
      const frame = this.analyzer.compute();
      this.stats.level = frame.level;
      this.stats.peakHz = frame.peakHz;
      this.stats.bands = frame.bands;
    }
    return this.stats;
  }

  async start(context: common.UIAbilityContext, bridge: BridgeSocket, url: string): Promise<void> {
    const token = ++this.captureGen;
    try {
      await this.releaseCapturer();
      if (token !== this.captureGen) {
        throw new Error('已取消启动');
      }
      this.stats = new StreamStats();
      this.analyzer.reset();

      const permission = await abilityAccessCtrl.createAtManager()
        .requestPermissionsFromUser(context, ['ohos.permission.MICROPHONE']);
      if (token !== this.captureGen) {
        throw new Error('已取消启动');
      }
      if (permission.authResults.length === 0 || permission.authResults[0] !== 0) {
        throw new Error('未获得麦克风权限，请在系统设置中允许访问麦克风');
      }

      const capturer = await audio.createAudioCapturer({
        streamInfo: {
          samplingRate: audio.AudioSamplingRate.SAMPLE_RATE_16000,
          channels: audio.AudioChannel.CHANNEL_1,
          sampleFormat: audio.AudioSampleFormat.SAMPLE_FORMAT_S16LE,
          encodingType: audio.AudioEncodingType.ENCODING_TYPE_RAW
        },
        capturerInfo: { source: audio.SourceType.SOURCE_TYPE_MIC, capturerFlags: 0 }
      });
      if (token !== this.captureGen) {
        await capturer.release();
        throw new Error('已取消启动');
      }
      this.capturer = capturer;

      capturer.on('audioInterrupt', (event: audio.InterruptEvent) => {
        if (event.hintType === audio.InterruptHint.INTERRUPT_HINT_STOP ||
          event.hintType === audio.InterruptHint.INTERRUPT_HINT_PAUSE) {
          this.failCapture('麦克风被系统中断，请重新开始');
        }
      });

      capturer.on('readData', (buffer: ArrayBuffer) => {
        if (!this.active || token !== this.captureGen) {
          return;
        }
        this.analyzer.pushSamples(new Int16Array(buffer));
        bridge.sendAudioFrame(buffer, (sentBytes: number) => {
          if (this.active && token === this.captureGen) {
            this.stats.bytes += sentBytes;
            this.stats.frames++;
          }
        });
      });

      this.active = true;
      await capturer.start();
      if (token !== this.captureGen) {
        throw new Error('已停止');
      }

      if (url.length > 0) {
        bridge.connect(url);
      }
    } catch (error) {
      if (token === this.captureGen) {
        await this.stop();
      }
      throw new Error((error as Error).message || '麦克风启动失败');
    }
  }

  private failCapture(message: string): void {
    if (!this.active) {
      return;
    }
    this.onFailure(message);
    this.stop();
  }

  private async releaseCapturer(): Promise<void> {
    const capturer = this.capturer;
    this.capturer = undefined;
    if (capturer) {
      try {
        capturer.off('readData');
        capturer.off('audioInterrupt');
        await capturer.stop();
      } catch (_) {}
      try {
        await capturer.release();
      } catch (_) {}
    }
  }

  async stop(): Promise<void> {
    ++this.captureGen;
    this.active = false;
    this.analyzer.reset();
    this.stats.level = 0;
    this.stats.peakHz = 0;
    this.stats.bands = new Array<number>(SPECTRUM_BANDS).fill(0);
    await this.releaseCapturer();
  }
}
