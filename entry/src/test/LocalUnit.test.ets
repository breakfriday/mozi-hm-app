import { describe, it, expect } from '@ohos/hypium';
import { SpectrumAnalyzer, SPECTRUM_BANDS } from '../main/ets/services/SpectrumAnalyzer';

export default function localUnitTest() {
  describe('SpectrumAnalyzerTest', () => {
    it('returnsZeroFrameWhenSilent', 0, () => {
      const analyzer = new SpectrumAnalyzer();
      const silence = new Int16Array(512);
      analyzer.pushSamples(silence);
      const frame = analyzer.compute();
      expect(frame.bands.length).assertEqual(SPECTRUM_BANDS);
      expect(frame.peakHz).assertEqual(0);
      expect(frame.level).assertEqual(0);
      for (let i = 0; i < SPECTRUM_BANDS; i++) {
        expect(frame.bands[i]).assertEqual(0);
      }
    });

    it('detects1kHzSineWaveAccurately', 0, () => {
      const analyzer = new SpectrumAnalyzer();
      const pcm = new Int16Array(1024);
      const freq = 1000;
      const sampleRate = 16000;
      for (let i = 0; i < pcm.length; i++) {
        pcm[i] = Math.round(Math.sin((2 * Math.PI * freq * i) / sampleRate) * 20000);
      }
      analyzer.pushSamples(pcm);
      const frame = analyzer.compute();
      expect(Math.abs(frame.peakHz - 1000) <= 15).assertTrue();
      expect(frame.level > 0.4).assertTrue();

      let maxBand = 0;
      let maxVal = 0;
      for (let b = 0; b < SPECTRUM_BANDS; b++) {
        if (frame.bands[b] > maxVal) {
          maxVal = frame.bands[b];
          maxBand = b;
        }
      }
      // 1kHz lies near the middle of the 62.5Hz..7600Hz log scale (~band 20)
      expect(maxBand >= 17 && maxBand <= 23).assertTrue();
      expect(maxVal > 0.5).assertTrue();
    });

    it('removesDcOffset', 0, () => {
      const analyzer = new SpectrumAnalyzer();
      const dcOnly = new Int16Array(512);
      dcOnly.fill(12000);
      analyzer.pushSamples(dcOnly);
      const frame = analyzer.compute();
      expect(frame.peakHz).assertEqual(0);
      expect(frame.bands[0]).assertEqual(0);
    });
  });
}
