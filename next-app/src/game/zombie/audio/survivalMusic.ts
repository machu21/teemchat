// ============================================================
// ZOMBIE MODE — SOUNDTRACK (Web Audio synthesis, no audio files)
// An original, generative score in A minor, built like the rest of
// survivalAudio.ts from oscillators only. Three layers cross-fade with the
// game every frame:
//   pad     — slow chords (i–VI–iv–V), always there, darker at night
//   melody  — sparse minor-pentatonic notes through an echo, when it's calm
//   tension — a driving low pulse and a high dissonant shimmer, when hunted
// The tempo goes up as the danger does. Notes are scheduled a little ahead
// on the AudioContext clock, so frame hitches don't make it stutter.
// ============================================================

/** What the score follows: 0–1 each. */
export interface MusicMood {
  /** 0 = full daylight, 1 = darkest night. */
  night: number;
  /** 0 = nothing hunting you, 1 = a pack on top of you. */
  danger: number;
}

/** Layer levels (0–1) and tempo for a mood. */
export interface MusicMix {
  pad: number;
  melody: number;
  tension: number;
  bpm: number;
}

const clamp01 = (v: number) => (Number.isFinite(v) ? Math.max(0, Math.min(1, v)) : 0);

/** How the layers sit for a mood. Pure, so it can be tested. */
export function musicMix(mood: MusicMood): MusicMix {
  const night = clamp01(mood.night);
  const danger = clamp01(mood.danger);
  const calm = (1 - danger) * (1 - danger);
  // Smoothstep: a zombie or two only hints at tension, a pack brings it all in
  const tension = danger * danger * (3 - 2 * danger);
  return {
    pad: (0.5 + 0.25 * night) * (1 - 0.35 * danger),
    melody: calm * (0.8 - 0.3 * night),
    tension,
    bpm: Math.round(66 - 8 * night + 54 * danger),
  };
}

/**
 * How dangerous it feels, 0–1: chasers within the threat radius, and how
 * close the nearest one is (tiles). One close chaser is about half.
 */
export function dangerLevel(hunters: number, nearestTiles: number): number {
  if (!(hunters > 0)) return 0;
  const crowd = 1 - Math.exp(-hunters / 3);
  const near = Number.isFinite(nearestTiles) ? clamp01(1 - nearestTiles / 14) : 0;
  return clamp01(0.25 + 0.45 * crowd + 0.3 * near);
}

/**
 * Follows a target with separate rise / fall times, so tension builds in a
 * second but takes a while to let go (no flicker as zombies lose you).
 */
export function easeToward(current: number, target: number, dt: number, riseSec = 1, fallSec = 6): number {
  if (!(dt > 0)) return current;
  const tau = target > current ? riseSec : fallSec;
  return target + (current - target) * Math.exp(-dt / tau);
}

/** The chord loop, as MIDI roots (A2, F2, D2, E2) and their chord tones (semitones). */
export const PROGRESSION: { root: number; tones: number[] }[] = [
  { root: 45, tones: [0, 3, 7] }, // A minor
  { root: 41, tones: [0, 4, 7] }, // F major
  { root: 38, tones: [0, 3, 7] }, // D minor
  { root: 40, tones: [0, 4, 7] }, // E major (the harmonic-minor pull back home)
];

/** A minor pentatonic, as MIDI notes across two octaves (A4…G5). */
export const MELODY_SCALE = [69, 72, 74, 76, 79, 81, 84, 86, 88, 91];

export const midiToHz = (m: number) => 440 * Math.pow(2, (m - 69) / 12);

/**
 * Picks the next melody note: a small step from the last one most of the
 * time, landing on a chord tone when it can. `random` is 0–1.
 */
export function nextMelodyNote(last: number, chord: { root: number; tones: number[] }, random: () => number): number {
  const at = Math.max(0, MELODY_SCALE.indexOf(last));
  const step = [-2, -1, -1, 0, 1, 1, 2][Math.floor(random() * 7)];
  let i = Math.max(0, Math.min(MELODY_SCALE.length - 1, at + step));
  const isChordTone = (n: number) => chord.tones.some((t) => (n - chord.root - t) % 12 === 0);
  if (!isChordTone(MELODY_SCALE[i]) && random() < 0.6) {
    // Nudge to the nearest chord tone in the scale, if there is one next door
    for (const d of [1, -1]) {
      const j = i + d;
      if (j >= 0 && j < MELODY_SCALE.length && isChordTone(MELODY_SCALE[j])) {
        i = j;
        break;
      }
    }
  }
  return MELODY_SCALE[i];
}

const SILENT = 0.0001;
/** How long one chord may overlap the next (a crossfade, not two chords at once). */
export const PAD_XFADE = 0.12;

/** One scheduled note, reported to `onNote` (tests, debugging). */
export interface MusicNote {
  layer: 'pad' | 'melody' | 'pulse' | 'shimmer';
  at: number;
  end: number;
  freq: number;
}

/** Plays the score into `out`. Made after a user gesture (with the AudioContext). */
export class SurvivalMusic {
  private padBus: GainNode;
  private melodyBus: GainNode;
  private tensionBus: GainNode;
  private echo: DelayNode;
  private nextBeat = 0;
  private beat = 0;
  /** Beat length for the bar being played: tempo only changes on a bar line, so notes never pile up. */
  private barBeatSec = 0;
  private lastNote = 76;
  private danger = 0;
  private seed = 1337;
  mix: MusicMix = musicMix({ night: 0, danger: 0 });
  onNote?: (n: MusicNote) => void;

  constructor(private ctx: AudioContext, out: AudioNode) {
    const bus = (level: number) => {
      const g = ctx.createGain();
      g.gain.value = level;
      g.connect(out);
      return g;
    };
    this.padBus = bus(0);
    this.tensionBus = bus(0);
    this.melodyBus = bus(0);
    // The melody's echo: on the eighth-note grid (set per bar), quiet and darkened, so repeats
    // land between notes instead of smearing over them
    this.echo = ctx.createDelay(2);
    this.echo.delayTime.value = 0.45;
    const feedback = ctx.createGain();
    feedback.gain.value = 0.25;
    const tone = ctx.createBiquadFilter();
    tone.type = 'lowpass';
    tone.frequency.value = 2200;
    this.melodyBus.connect(this.echo);
    this.echo.connect(tone).connect(feedback).connect(this.echo);
    const wet = ctx.createGain();
    wet.gain.value = 0.3;
    tone.connect(wet).connect(out);
  }

  private random(): number {
    this.seed = (this.seed * 1664525 + 1013904223) >>> 0;
    return this.seed / 4294967296;
  }

  /** Call every frame. `mood` null = no score (not playing, or dead): fade out. */
  update(mood: MusicMood | null, dt: number) {
    const ctx = this.ctx;
    const t = ctx.currentTime;
    this.danger = easeToward(this.danger, mood ? clamp01(mood.danger) : 0, dt);
    const mix = mood ? musicMix({ night: mood.night, danger: this.danger }) : { pad: 0, melody: 0, tension: 0, bpm: 60 };
    this.mix = mix;
    this.padBus.gain.setTargetAtTime(mix.pad * 0.22, t, 0.8);
    this.melodyBus.gain.setTargetAtTime(mix.melody * 0.16, t, 0.8);
    this.tensionBus.gain.setTargetAtTime(mix.tension * 0.2, t, 0.4);
    if (!mood) return;

    // Back from a hidden tab (or the first frame): start fresh instead of catching up
    if (this.nextBeat < t) this.nextBeat = t + 0.1;
    while (this.nextBeat < t + 0.3) {
      if (this.beat % 4 === 0 || this.barBeatSec <= 0) {
        this.barBeatSec = 60 / mix.bpm;
        this.echo.delayTime.setValueAtTime(this.barBeatSec / 2, this.nextBeat);
      }
      this.playBeat(this.nextBeat, this.barBeatSec);
      this.nextBeat += this.barBeatSec;
      this.beat++;
    }
  }

  private playBeat(at: number, beatSec: number) {
    const bar = Math.floor(this.beat / 4);
    const inBar = this.beat % 4;
    const chord = PROGRESSION[bar % PROGRESSION.length];
    const mix = this.mix;

    if (inBar === 0 && mix.pad > 0.02) {
      // The chord fills its bar and fades out into the next one's first moment
      const len = beatSec * 4;
      const attack = Math.min(1.2, len * 0.3);
      const release = Math.min(1.6, len * 0.3);
      const hold = Math.max(0, len + PAD_XFADE - attack - release);
      for (const [k, semis] of [chord.tones[0] - 12, chord.tones[1], chord.tones[2]].entries()) {
        this.note('pad', this.padBus, midiToHz(chord.root + 12 + semis), at, {
          type: k === 0 ? 'sawtooth' : 'triangle',
          attack,
          hold,
          release,
          gain: k === 0 ? 0.35 : 0.5,
          cutoff: 700 + 500 * (1 - mix.tension),
          detune: (k - 1) * 6,
        });
      }
    }

    if (mix.melody > 0.02 && this.random() < 0.45) {
      // One voice: a note always ends before the next beat, where the next one may start
      this.lastNote = nextMelodyNote(this.lastNote, chord, () => this.random());
      const offBeat = this.random() < 0.25;
      const room = (offBeat ? beatSec / 2 : beatSec) * 0.95;
      this.note('melody', this.melodyBus, midiToHz(this.lastNote), at + (offBeat ? beatSec / 2 : 0), {
        type: 'triangle',
        attack: 0.02,
        hold: Math.min(0.05, room * 0.1),
        release: room - 0.02 - Math.min(0.05, room * 0.1),
        gain: 0.6,
        cutoff: 3200,
      });
    }

    if (mix.tension > 0.02) {
      // Low eighth-note pulse on the chord root
      for (const half of [0, 0.5]) {
        this.note('pulse', this.tensionBus, midiToHz(chord.root - 12), at + half * beatSec, {
          type: 'sawtooth',
          attack: 0.005,
          hold: 0.02,
          release: Math.min(0.2, beatSec * 0.4),
          gain: half === 0 ? 0.7 : 0.45,
          cutoff: 320 + 600 * mix.tension,
        });
      }
      // Each bar: a high, rubbing minor second that swells and fades within the bar
      if (inBar === 0) {
        for (const semis of [24, 25]) {
          this.note('shimmer', this.tensionBus, midiToHz(chord.root + 12 + semis), at, {
            type: 'sine',
            attack: beatSec * 1.5,
            hold: beatSec,
            release: beatSec * 1.4,
            gain: 0.18,
            tremolo: 7,
          });
        }
      }
    }
  }

  private note(
    layer: MusicNote['layer'],
    out: AudioNode,
    freq: number,
    at: number,
    o: { type: OscillatorType; attack: number; hold: number; release: number; gain: number; cutoff?: number; detune?: number; tremolo?: number }
  ) {
    const ctx = this.ctx;
    const osc = ctx.createOscillator();
    osc.type = o.type;
    osc.frequency.value = freq;
    if (o.detune) osc.detune.value = o.detune;
    const g = ctx.createGain();
    const end = at + o.attack + o.hold + o.release;
    this.onNote?.({ layer, at, end, freq });
    g.gain.setValueAtTime(SILENT, at);
    g.gain.exponentialRampToValueAtTime(o.gain, at + o.attack);
    g.gain.setValueAtTime(o.gain, at + o.attack + o.hold);
    g.gain.exponentialRampToValueAtTime(SILENT, end);
    let node: AudioNode = osc;
    if (o.cutoff) {
      const f = ctx.createBiquadFilter();
      f.type = 'lowpass';
      f.frequency.value = o.cutoff;
      node = node.connect(f);
    }
    node.connect(g);
    if (o.tremolo) {
      const lfo = ctx.createOscillator();
      const depth = ctx.createGain();
      lfo.frequency.value = o.tremolo;
      depth.gain.value = o.gain * 0.5;
      lfo.connect(depth).connect(g.gain);
      lfo.start(at);
      lfo.stop(end + 0.05);
    }
    g.connect(out);
    osc.start(at);
    osc.stop(end + 0.05);
  }
}
