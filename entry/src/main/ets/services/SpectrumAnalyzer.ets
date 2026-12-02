const SAMPLE_RATE: number = 16000;
const FFT_SIZE: number = 512;
const HALF_BINS: number = FFT_SIZE >> 1;
const FFT_BITS: number = 9;
const MIN_FREQ: number = 62.5;
const MAX_FREQ: number = 7600.0;
const FLOOR_DB: number = -62.0;
const CEIL_DB: number = -8.0;

export const SPECTRUM_BANDS: number = 36;

export class SpectrumFrame {
  bands: number[] = new Array<number>(SPECTRUM_BANDS).fill(0);
  level: number = 0;
  peakHz: number = 0;
}

export class SpectrumAnalyzer {
  private ring: Float64Array = new Float64Array(FFT_SIZE);
  private writePos: number = 0;
  private hasSamples: boolean = false;
  private latestPeak: number = 0;

  private hann: Float64Array = new Float64Array(FFT_SIZE);
  private bitRev: Int32Array = new Int32Array(FFT_SIZE);
  private twiddleRe: Float64Array = new Float64Array(HALF_BINS);
  private twiddleIm: Float64Array = new Float64Array(HALF_BINS);

  private real: Float64Array = new Float64Array(FFT_SIZE);
  private imag: Float64Array = new Float64Array(FFT_SIZE);
  private mag: Float64Array = new Float64Array(HALF_BINS);

  private bandLowBin: Float64Array = new Float64Array(SPECTRUM_BANDS);
  private bandHighBin: Float64Array = new Float64Array(SPECTRUM_BANDS);
  private smoothedBands: Float64Array = new Float64Array(SPECTRUM_BANDS);
  private smoothedLevel: number = 0;
  private smoothedPeakHz: number = 0;

  constructor() {
    for (let i = 0; i < FFT_SIZE; i++) {
      this.hann[i] = 0.5 * (1.0 - Math.cos((2.0 * Math.PI * i) / (FFT_SIZE - 1)));
      let rev = 0;
      let x = i;
      for (let b = 0; b < FFT_BITS; b++) {
        rev = (rev << 1) | (x & 1);
        x >>= 1;
      }
      this.bitRev[i] = rev;
    }
    for (let m = 0; m < HALF_BINS; m++) {
      const angle = (-2.0 * Math.PI * m) / FFT_SIZE;
      this.twiddleRe[m] = Math.cos(angle);
      this.twiddleIm[m] = Math.sin(angle);
    }
    const binHz = SAMPLE_RATE / FFT_SIZE;
    const ratio = MAX_FREQ / MIN_FREQ;
    for (let b = 0; b < SPECTRUM_BANDS; b++) {
      const f0 = MIN_FREQ * Math.pow(ratio, b / SPECTRUM_BANDS);
      const f1 = MIN_FREQ * Math.pow(ratio, (b + 1) / SPECTRUM_BANDS);
      this.bandLowBin[b] = f0 / binHz;
      this.bandHighBin[b] = f1 / binHz;
    }
  }

  reset(): void {
    this.ring.fill(0);
    this.smoothedBands.fill(0);
    this.writePos = 0;
    this.hasSamples = false;
    this.latestPeak = 0;
    this.smoothedLevel = 0;
    this.smoothedPeakHz = 0;
  }

  pushSamples(samples: Int16Array): void {
    const len = samples.length;
    if (len === 0) {
      return;
    }
    let peak = 0;
    let pos = this.writePos;
    for (let i = 0; i < len; i++) {
      const normalized = samples[i] / 32768.0;
      const absVal = Math.abs(normalized);
      if (absVal > peak) {
        peak = absVal;
      }
      this.ring[pos] = normalized;
      pos = (pos + 1) & (FFT_SIZE - 1);
    }
    this.writePos = pos;
    this.hasSamples = true;
    if (peak > this.latestPeak) {
      this.latestPeak = peak;
    }
  }

  compute(): SpectrumFrame {
    const frame = new SpectrumFrame();
    if (!this.hasSamples) {
      return frame;
    }

    const rawPeak = this.latestPeak;
    this.latestPeak = rawPeak * 0.65;
    if (rawPeak >= this.smoothedLevel) {
      this.smoothedLevel = this.smoothedLevel * 0.3 + rawPeak * 0.7;
    } else {
      this.smoothedLevel = Math.max(rawPeak, this.smoothedLevel * 0.82);
    }
    frame.level = this.smoothedLevel;

    let mean = 0;
    for (let i = 0; i < FFT_SIZE; i++) {
      mean += this.ring[i];
    }
    mean /= FFT_SIZE;

    const start = this.writePos;
    for (let i = 0; i < FFT_SIZE; i++) {
      const sample = this.ring[(start + i) & (FFT_SIZE - 1)] - mean;
      const revIdx = this.bitRev[i];
      this.real[revIdx] = sample * this.hann[i];
      this.imag[revIdx] = 0;
    }

    for (let len = 2; len <= FFT_SIZE; len <<= 1) {
      const half = len >> 1;
      const step = FFT_SIZE / len;
      for (let base = 0; base < FFT_SIZE; base += len) {
        for (let j = 0; j < half; j++) {
          const twIdx = j * step;
          const wr = this.twiddleRe[twIdx];
          const wi = this.twiddleIm[twIdx];
          const evenIdx = base + j;
          const oddIdx = evenIdx + half;
          const tr = wr * this.real[oddIdx] - wi * this.imag[oddIdx];
          const ti = wr * this.imag[oddIdx] + wi * this.real[oddIdx];
          this.real[oddIdx] = this.real[evenIdx] - tr;
          this.imag[oddIdx] = this.imag[evenIdx] - ti;
          this.real[evenIdx] += tr;
          this.imag[evenIdx] += ti;
        }
      }
    }

    const scale = 4.0 / FFT_SIZE;
    let maxBin = 0;
    let maxMag = 0;
    this.mag[0] = 0;
    this.mag[1] = 0;
    for (let k = 2; k < HALF_BINS; k++) {
      const re = this.real[k];
      const im = this.imag[k];
      const m = Math.sqrt(re * re + im * im) * scale;
      this.mag[k] = m;
      if (k <= 246 && m > maxMag) {
        maxMag = m;
        maxBin = k;
      }
    }

    if (maxMag > 0.0035 && maxBin >= 2 && maxBin < HALF_BINS - 1) {
      const alpha = this.mag[maxBin - 1];
      const beta = this.mag[maxBin];
      const gamma = this.mag[maxBin + 1];
      const denom = alpha - 2.0 * beta + gamma;
      const delta = Math.abs(denom) > 1e-9 ? Math.max(-0.5, Math.min(0.5, 0.5 * (alpha - gamma) / denom)) : 0;
      const instantHz = (maxBin + delta) * (SAMPLE_RATE / FFT_SIZE);
      this.smoothedPeakHz = this.smoothedPeakHz > 0 ? (this.smoothedPeakHz * 0.45 + instantHz * 0.55) : instantHz;
      frame.peakHz = Math.round(this.smoothedPeakHz);
    } else {
      this.smoothedPeakHz = 0;
      frame.peakHz = 0;
    }

    const dbRange = CEIL_DB - FLOOR_DB;
    for (let b = 0; b < SPECTRUM_BANDS; b++) {
      const b0 = this.bandLowBin[b];
      const b1 = this.bandHighBin[b];
      let bandMag = 0;
      if (b1 - b0 <= 1.2) {
        const center = 0.5 * (b0 + b1);
        const idx0 = Math.max(2, Math.min(HALF_BINS - 2, Math.floor(center)));
        const frac = center - idx0;
        bandMag = this.mag[idx0] * (1.0 - frac) + this.mag[idx0 + 1] * frac;
      } else {
        const startBin = Math.max(2, Math.floor(b0));
        const endBin = Math.min(HALF_BINS - 1, Math.ceil(b1));
        let localMax = 0;
        let sumSq = 0;
        let count = 0;
        for (let k = startBin; k <= endBin; k++) {
          const val = this.mag[k];
          if (val > localMax) {
            localMax = val;
          }
          sumSq += val * val;
          count++;
        }
        const rms = count > 0 ? Math.sqrt(sumSq / count) : 0;
        bandMag = localMax * 0.7 + rms * 0.3;
      }

      const tiltDb = (b / (SPECTRUM_BANDS - 1)) * 9.0;
      const db = 20.0 * Math.log10(Math.max(bandMag, 1e-6)) + tiltDb;
      const target = Math.min(1.0, Math.max(0.0, (db - FLOOR_DB) / dbRange));
      const prev = this.smoothedBands[b];
      let next: number;
      if (target >= prev) {
        next = prev * 0.32 + target * 0.68;
      } else {
        next = Math.max(target, prev * 0.80 - 0.012);
      }
      this.smoothedBands[b] = next;
      frame.bands[b] = next;
    }

    return frame;
  }
}
