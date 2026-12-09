import { afterEach, describe, expect, it, vi } from 'vitest';
import {
  MELODY_SCALE,
  PAD_XFADE,
  PROGRESSION,
  SurvivalMusic,
  dangerLevel,
  easeToward,
  midiToHz,
  musicMix,
  nextMelodyNote,
  type MusicNote,
} from './survivalMusic';
import { SurvivalAudio } from './survivalAudio';

// ------------------------------------------------------------ a fake Web Audio graph

/** Records every oscillator started, with its frequency and wave type. */
class FakeCtx {
  currentTime = 0;
  state: AudioContextState = 'running';
  destination = new FakeNode(this);
  started: { freq: number; type: OscillatorType; at: number }[] = [];
  sampleRate = 8000;
  createGain() {
    return new FakeNode(this);
  }
  createBiquadFilter() {
    return new FakeNode(this);
  }
  createDelay() {
    return new FakeNode(this);
  }
  createStereoPanner() {
    return new FakeNode(this);
  }
  createOscillator() {
    return new FakeOsc(this);
  }
  createBufferSource() {
    return new FakeNode(this);
  }
  createBuffer(_c: number, len: number) {
    return { getChannelData: () => new Float32Array(len) };
  }
  resume() {
    return Promise.resolve();
  }
  closed = false;
  close() {
    this.closed = true;
    this.state = 'closed';
    return Promise.resolve();
  }
}

class FakeParam {
  value = 0;
  setValueAtTime(v: number) {
    this.value = v;
  }
  setTargetAtTime(v: number) {
    this.value = v;
  }
  exponentialRampToValueAtTime(v: number) {
    this.value = v;
  }
}

class FakeNode {
  gain = new FakeParam();
  frequency = new FakeParam();
  Q = new FakeParam();
  delayTime = new FakeParam();
  pan = new FakeParam();
  playbackRate = new FakeParam();
  detune = new FakeParam();
  type = '';
  loop = false;
  buffer: unknown = null;
  constructor(protected ctx: FakeCtx) {}
  connect<T>(n: T): T {
    return n;
  }
  disconnect() {}
  start() {}
  stop() {}
}

class FakeOsc extends FakeNode {
  declare type: OscillatorType;
  start(at = 0) {
    this.ctx.started.push({ freq: this.frequency.value, type: this.type, at });
  }
}

/** Runs `seconds` of frames at 60 fps. */
function run(music: SurvivalMusic, ctx: FakeCtx, mood: Parameters<SurvivalMusic['update']>[0], seconds: number) {
  for (let i = 0; i < seconds * 60; i++) {
    ctx.currentTime += 1 / 60;
    music.update(mood, 1 / 60);
  }
}

const makeMusic = () => {
  const ctx = new FakeCtx();
  const music = new SurvivalMusic(ctx as unknown as AudioContext, ctx.createGain() as unknown as AudioNode);
  return { ctx, music };
};

// ------------------------------------------------------------ the mix

describe('soundtrack: mix follows the mood', () => {
  it('daytime calm is pad and melody, no tension', () => {
    const m = musicMix({ night: 0, danger: 0 });
    expect(m.pad).toBeGreaterThan(0.4);
    expect(m.melody).toBeGreaterThan(0.7);
    expect(m.tension).toBe(0);
    expect(m.bpm).toBe(66);
  });

  it('night is slower and darker: more pad, less melody', () => {
    const day = musicMix({ night: 0, danger: 0 });
    const night = musicMix({ night: 1, danger: 0 });
    expect(night.bpm).toBeLessThan(day.bpm);
    expect(night.pad).toBeGreaterThan(day.pad);
    expect(night.melody).toBeLessThan(day.melody);
  });

  it('being hunted brings in tension, drops the melody and speeds up', () => {
    const m = musicMix({ night: 0, danger: 1 });
    expect(m.tension).toBe(1);
    expect(m.melody).toBe(0);
    expect(m.bpm).toBe(120);
  });

  it('every level stays in 0–1 even for bad input', () => {
    for (const mood of [
      { night: -5, danger: 9 },
      { night: NaN, danger: Infinity },
      { night: 0.5, danger: 0.5 },
    ]) {
      const m = musicMix(mood);
      for (const v of [m.pad, m.melody, m.tension]) {
        expect(v).toBeGreaterThanOrEqual(0);
        expect(v).toBeLessThanOrEqual(1);
      }
      expect(m.bpm).toBeGreaterThanOrEqual(58);
      expect(m.bpm).toBeLessThanOrEqual(120);
    }
  });
});

describe('soundtrack: danger', () => {
  it('is 0 with nobody chasing', () => {
    expect(dangerLevel(0, 2)).toBe(0);
    expect(dangerLevel(0, Infinity)).toBe(0);
  });

  it('rises with more chasers and with how close they are', () => {
    expect(dangerLevel(1, 12)).toBeLessThan(dangerLevel(1, 2));
    expect(dangerLevel(1, 2)).toBeLessThan(dangerLevel(6, 2));
    expect(dangerLevel(20, 0)).toBeLessThanOrEqual(1);
    expect(dangerLevel(20, 0)).toBeGreaterThan(0.9);
  });

  it('builds fast and lets go slowly, so it does not flicker', () => {
    const up = easeToward(0, 1, 1);
    const down = easeToward(1, 0, 1);
    expect(up).toBeGreaterThan(0.6);
    expect(down).toBeGreaterThan(0.8);
    expect(easeToward(0.4, 1, 0)).toBe(0.4);
  });
});

describe('soundtrack: melody', () => {
  it('stays in A minor pentatonic and moves in small steps', () => {
    let seed = 3;
    const rnd = () => {
      seed = (seed * 1664525 + 1013904223) >>> 0;
      return seed / 4294967296;
    };
    let note = 76;
    for (let i = 0; i < 500; i++) {
      const next = nextMelodyNote(note, PROGRESSION[i % 4], rnd);
      expect(MELODY_SCALE).toContain(next);
      expect(Math.abs(MELODY_SCALE.indexOf(next) - MELODY_SCALE.indexOf(note))).toBeLessThanOrEqual(3);
      note = next;
    }
  });

  it('midiToHz tunes A4 to 440', () => {
    expect(midiToHz(69)).toBe(440);
    expect(midiToHz(57)).toBeCloseTo(220);
  });
});

// ------------------------------------------------------------ what actually gets played

describe('soundtrack: scheduling', () => {
  const bassHz = Math.max(...PROGRESSION.map((c) => midiToHz(c.root - 12))) + 1;

  it('calm: melody notes, no low tension pulse', () => {
    const { ctx, music } = makeMusic();
    run(music, ctx, { night: 0, danger: 0 }, 20);
    const melody = ctx.started.filter((s) => s.type === 'triangle' && s.freq >= midiToHz(69) - 1);
    const pulse = ctx.started.filter((s) => s.type === 'sawtooth' && s.freq < bassHz);
    expect(melody.length).toBeGreaterThan(3);
    expect(pulse.length).toBe(0);
  });

  it('hunted: a fast low pulse plays, faster than calm beats', () => {
    const { ctx, music } = makeMusic();
    run(music, ctx, { night: 0, danger: 1 }, 20);
    const pulse = ctx.started.filter((s) => s.type === 'sawtooth' && s.freq < bassHz);
    // ~120 bpm eighths for most of 20 s (danger eases in over ~1 s)
    expect(pulse.length).toBeGreaterThan(50);
  });

  it('no mood (dead, or muted): nothing is scheduled', () => {
    const { ctx, music } = makeMusic();
    run(music, ctx, null, 10);
    expect(ctx.started.length).toBe(0);
  });

  it('a hidden tab does not catch up with a burst of notes', () => {
    const { ctx, music } = makeMusic();
    run(music, ctx, { night: 0, danger: 0 }, 2);
    const before = ctx.started.length;
    ctx.currentTime += 120; // two minutes in the background
    music.update({ night: 0, danger: 0 }, 0.5);
    expect(ctx.started.length - before).toBeLessThan(8);
  });

  it('schedules notes only a short way ahead of the clock', () => {
    const { ctx, music } = makeMusic();
    run(music, ctx, { night: 0.5, danger: 0.5 }, 10);
    const latest = Math.max(...ctx.started.map((s) => s.at));
    expect(latest).toBeLessThanOrEqual(ctx.currentTime + 0.3 + 60 / 66 / 2);
  });
});

describe('soundtrack in SurvivalAudio', () => {
  afterEach(() => vi.unstubAllGlobals());

  const unlocked = () => {
    const ctx = new FakeCtx();
    vi.stubGlobal('window', { AudioContext: function FakeAudioContext() { return ctx; } });
    const audio = new SurvivalAudio();
    audio.unlock();
    // The ambience loops (engine, generator, helicopter) start at unlock: count only what comes after
    ctx.started.length = 0;
    return { ctx, audio };
  };
  const mood = { night: 0, danger: 0 };
  const ambience = { rain: 0, wind: 0, sheltered: false, engine: null, heartbeat: 0, helicopter: 0, generator: 0, fire: 0, mood };
  const frames = (audio: SurvivalAudio, ctx: FakeCtx, n: number) => {
    for (let i = 0; i < n; i++) {
      ctx.currentTime += 1 / 60;
      audio.setAmbience(ambience);
    }
  };

  it('plays once unlocked', () => {
    const { ctx, audio } = unlocked();
    frames(audio, ctx, 300);
    expect(ctx.started.length).toBeGreaterThan(0);
    expect(audio.musicMix?.melody).toBeGreaterThan(0);
  });

  it('stops scheduling while the space playlist plays, and comes back after', () => {
    const { ctx, audio } = unlocked();
    audio.setMusicDucked(true);
    frames(audio, ctx, 300);
    expect(ctx.started.length).toBe(0);
    audio.setMusicDucked(false);
    frames(audio, ctx, 300);
    expect(ctx.started.length).toBeGreaterThan(0);
  });

  it('the Soundtrack setting turns it off', () => {
    const { ctx, audio } = unlocked();
    audio.setSettings({ volume: 0.7, sfx: true, ambience: true, music: false });
    frames(audio, ctx, 300);
    expect(ctx.started.length).toBe(0);
  });
});

// ------------------------------------------------------------ no overlapping music

describe('soundtrack: voices never pile up', () => {
  /** Calm, then hunted (tempo jumps mid-bar), then calm again, at night and by day. */
  const session = () => {
    const { ctx, music } = makeMusic();
    const notes: MusicNote[] = [];
    music.onNote = (n) => notes.push(n);
    run(music, ctx, { night: 0, danger: 0 }, 15);
    run(music, ctx, { night: 1, danger: 1 }, 15);
    run(music, ctx, { night: 0.3, danger: 0.4 }, 15);
    run(music, ctx, { night: 0, danger: 0 }, 20);
    return notes;
  };
  const eps = 1e-6;

  it('one chord at a time: each pad chord ends as the next begins (short crossfade only)', () => {
    const pads = session().filter((n) => n.layer === 'pad');
    const chords = [...new Set(pads.map((n) => n.at))].sort((a, b) => a - b);
    expect(chords.length).toBeGreaterThan(10);
    for (let i = 1; i < chords.length; i++) {
      const prevEnd = Math.max(...pads.filter((n) => n.at === chords[i - 1]).map((n) => n.end));
      expect(prevEnd).toBeLessThanOrEqual(chords[i] + PAD_XFADE + eps);
    }
  });

  it('the melody is one voice: a note ends before the next one starts', () => {
    const melody = session()
      .filter((n) => n.layer === 'melody')
      .sort((a, b) => a.at - b.at);
    expect(melody.length).toBeGreaterThan(10);
    for (let i = 1; i < melody.length; i++) {
      expect(melody[i - 1].end).toBeLessThanOrEqual(melody[i].at + eps);
    }
  });

  it('the tension shimmer and pulse stay inside their own bar and beat', () => {
    const notes = session();
    const shimmers = [...new Set(notes.filter((n) => n.layer === 'shimmer').map((n) => n.at))].sort((a, b) => a - b);
    expect(shimmers.length).toBeGreaterThan(3);
    for (let i = 1; i < shimmers.length; i++) {
      const prevEnd = Math.max(...notes.filter((n) => n.layer === 'shimmer' && n.at === shimmers[i - 1]).map((n) => n.end));
      expect(prevEnd).toBeLessThanOrEqual(shimmers[i] + eps);
    }
    const pulse = notes.filter((n) => n.layer === 'pulse').sort((a, b) => a.at - b.at);
    for (let i = 1; i < pulse.length; i++) expect(pulse[i - 1].end).toBeLessThanOrEqual(pulse[i].at + eps);
  });
});

describe('only one survival soundtrack can play', () => {
  afterEach(() => vi.unstubAllGlobals());

  it('starting a second game silences the first (no two soundtracks at once)', () => {
    const ctxs: FakeCtx[] = [];
    vi.stubGlobal('window', {
      AudioContext: function FakeAudioContext() {
        const c = new FakeCtx();
        ctxs.push(c);
        return c;
      },
    });
    const first = new SurvivalAudio();
    first.unlock();
    expect(first.running).toBe(true);

    const second = new SurvivalAudio();
    second.unlock();
    expect(second.running).toBe(true);
    expect(first.running).toBe(false);
    expect(ctxs[0].closed).toBe(true);

    // The silenced one stays quiet: its frames schedule nothing
    const before = ctxs[0].started.length;
    first.setAmbience({ rain: 0, wind: 0, sheltered: false, engine: null, heartbeat: 0, helicopter: 0, generator: 0, fire: 0, mood: { night: 0, danger: 0 } });
    expect(ctxs[0].started.length).toBe(before);
    second.stop();
  });
});
