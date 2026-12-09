import { describe, it, expect, vi, beforeAll, beforeEach } from 'vitest';

vi.mock('../src/lib/supabase', () => ({
  supabase: {
    from: () => ({
      select: () => ({ eq: () => ({ order: () => Promise.resolve({ data: [], error: null }) }) }),
    }),
    storage: { from: () => ({ getPublicUrl: () => ({ data: { publicUrl: 'https://storage.test/x.mp3' } }) }) },
    auth: { getUser: () => Promise.resolve({ data: { user: null } }) },
  },
}));

/** A stand-in for HTMLAudioElement: enough for PlaylistService to drive it. */
class FakeAudio {
  static last: FakeAudio | null = null;
  src = '';
  currentTime = 0;
  duration = NaN;
  volume = 1;
  paused = true;
  ended = false;
  error: null = null;
  ontimeupdate: (() => void) | null = null;
  onended: (() => void) | null = null;
  onloadedmetadata: (() => void) | null = null;
  constructor() {
    FakeAudio.last = this;
  }
  load() {}
  play() {
    this.paused = false;
    return Promise.resolve();
  }
  pause() {
    this.paused = true;
  }
  removeAttribute(name: string) {
    if (name === 'src') this.src = '';
  }
  /** Simulates the browser's ~4 Hz playback tick. */
  tick(t: number, duration = 140) {
    this.currentTime = t;
    this.duration = duration;
    this.ontimeupdate?.();
  }
}

let PlaylistService: typeof import('../src/lib/services/playlist').PlaylistService;
let formatTrackTime: typeof import('../src/lib/services/playlist').formatTrackTime;

beforeAll(async () => {
  vi.stubGlobal('window', globalThis);
  vi.stubGlobal('Audio', FakeAudio);
  ({ PlaylistService, formatTrackTime } = await import('../src/lib/services/playlist'));
});

const track = {
  id: 'preset-lofi-test',
  spaceId: 'test',
  title: 'Pixel Lofi Village Chill',
  artist: 'Teem Beats',
  audioUrl: 'https://cdn.test/lofi.mp3',
  durationSeconds: 140,
  isDefaultPreset: true,
};

describe('music player: formatTrackTime', () => {
  it('formats seconds as mm:ss', () => {
    expect(formatTrackTime(0)).toBe('00:00');
    expect(formatTrackTime(7.9)).toBe('00:07');
    expect(formatTrackTime(140)).toBe('02:20');
    expect(formatTrackTime(3600)).toBe('60:00');
  });

  it('shows 00:00 for bad input (metadata not loaded yet)', () => {
    expect(formatTrackTime(NaN)).toBe('00:00');
    expect(formatTrackTime(Infinity)).toBe('00:00');
    expect(formatTrackTime(-3)).toBe('00:00');
  });
});

describe('music player: playback ticks do not re-render the space page', () => {
  beforeEach(() => {
    PlaylistService.reset();
    PlaylistService.onStateChanged = undefined;
  });

  it('sends timeupdate ticks to time subscribers only, never to onStateChanged', () => {
    PlaylistService.playTrack(track);
    const audio = FakeAudio.last!;
    expect(audio.src).toBe(track.audioUrl);
    expect(audio.paused).toBe(false);

    const pageRender = vi.fn();
    const progress = vi.fn();
    PlaylistService.onStateChanged = pageRender;
    const unsubscribe = PlaylistService.subscribeTime(progress);

    // Ten seconds of playback at the browser's ~4 Hz tick rate
    for (let i = 1; i <= 40; i++) audio.tick(i / 4);

    expect(pageRender).not.toHaveBeenCalled();
    expect(progress).toHaveBeenCalledTimes(40);
    expect(progress).toHaveBeenLastCalledWith(10, 140);
    unsubscribe();
  });

  it('stops calling a subscriber after it unsubscribes (modal closed)', () => {
    PlaylistService.playTrack(track);
    const audio = FakeAudio.last!;
    const progress = vi.fn();
    const unsubscribe = PlaylistService.subscribeTime(progress);
    audio.tick(1);
    unsubscribe();
    audio.tick(2);
    audio.tick(3);
    expect(progress).toHaveBeenCalledTimes(1);
  });

  it('refreshes the progress bar on seek and track change, even while paused', () => {
    PlaylistService.playTrack(track);
    PlaylistService.togglePlayPause(); // pause: no more ticks will come
    const progress = vi.fn();
    const unsubscribe = PlaylistService.subscribeTime(progress);

    PlaylistService.seek(42);
    expect(progress).toHaveBeenLastCalledWith(42, 140);

    PlaylistService.playTrack({ ...track, id: 'preset-ambient-test', durationSeconds: 125 });
    expect(progress).toHaveBeenLastCalledWith(0, 125);
    unsubscribe();
  });
});
