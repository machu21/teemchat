import { describe, it, expect, vi, beforeAll, beforeEach } from 'vitest';
import type { PlaylistTrack } from '../src/lib/models/chat';
import type { UserSession } from '../src/lib/models/user';
import { createGuestSession } from '../src/lib/models/user';

// ------------------------------------------------------------ controllable Supabase

/** A promise we settle by hand, to make a load or upload "slow". */
function deferred<T>() {
  let resolve!: (v: T) => void;
  let reject!: (e: unknown) => void;
  const promise = new Promise<T>((res, rej) => {
    resolve = res;
    reject = rej;
  });
  return { promise, resolve, reject };
}

const playlistRows = new Map<string, Promise<{ data: unknown[] | null }>>();
let storageUpload: Promise<{ data: { path: string } | null; error: null }> = Promise.resolve({ data: { path: 'x.mp3' }, error: null });

vi.mock('../src/lib/supabase', () => ({
  supabase: {
    from: () => ({
      select: () => ({
        eq: (_col: string, spaceId: string) => ({
          order: () => playlistRows.get(spaceId) ?? Promise.resolve({ data: [] }),
        }),
      }),
      insert: () => ({
        select: () => ({ single: () => Promise.resolve({ data: { id: '0b3c1d9e-1111-4a4a-9b9b-000000000abc' }, error: null }) }),
      }),
      update: () => ({ eq: () => Promise.resolve({ error: null }) }),
    }),
    storage: {
      from: () => ({
        upload: () => storageUpload,
        getPublicUrl: (path: string) => ({ data: { publicUrl: `https://storage.test/${path}` } }),
      }),
    },
    auth: { getUser: () => Promise.resolve({ data: { user: null } }) },
  },
}));

// ------------------------------------------------------------ a fake audio element

class FakeAudio {
  static all: FakeAudio[] = [];
  src = '';
  currentTime = 0;
  duration = 120;
  volume = 1;
  paused = true;
  ended = false;
  error: null = null;
  nextPlay: Promise<void> | null = null;
  ontimeupdate: (() => void) | null = null;
  onended: (() => void) | null = null;
  onloadedmetadata: (() => void) | null = null;
  onerror: (() => void) | null = null;
  constructor(src?: string) {
    FakeAudio.all.push(this);
    if (src) {
      this.src = src;
      // Metadata "loads" right away (uploadTrack reads the duration)
      queueMicrotask(() => this.onloadedmetadata?.());
    }
  }
  load() {}
  play() {
    this.paused = false;
    const p = this.nextPlay ?? Promise.resolve();
    this.nextPlay = null;
    return p;
  }
  pause() {
    this.paused = true;
  }
  removeAttribute(name: string) {
    if (name === 'src') this.src = '';
  }
}

let PlaylistService: typeof import('../src/lib/services/playlist').PlaylistService;
const player = () => FakeAudio.all[0];

beforeAll(async () => {
  vi.stubGlobal('window', globalThis);
  vi.stubGlobal('Audio', FakeAudio);
  ({ PlaylistService } = await import('../src/lib/services/playlist'));
});

const SPACE_A = '11111111-1111-4111-8111-111111111111';
const SPACE_B = '22222222-2222-4222-8222-222222222222';

const row = (spaceId: string, title: string) => ({
  id: `${spaceId.slice(0, 8)}-0000-4000-8000-${title.length.toString().padStart(12, '0')}`,
  space_id: spaceId,
  title,
  artist: 'Band',
  audio_url: `https://storage.test/${spaceId}/${title}.mp3`,
  duration_seconds: 100,
  created_by: 'someone',
  created_at: '2026-01-01T00:00:00Z',
});

const member = (): UserSession => ({ ...createGuestSession('Owner'), id: '33333333-3333-4333-8333-333333333333', isGuest: false });

beforeEach(() => {
  PlaylistService.reset();
  playlistRows.clear();
  storageUpload = Promise.resolve({ data: { path: 'x.mp3' }, error: null });
});

describe('music isolation: each space plays only its own music', () => {
  it('a slow load from a space you left cannot replace the new space playlist', async () => {
    const slowA = deferred<{ data: unknown[] | null }>();
    playlistRows.set(SPACE_A, slowA.promise);
    playlistRows.set(SPACE_B, Promise.resolve({ data: [row(SPACE_B, 'B theme')] }));

    const loadA = PlaylistService.loadPlaylist(SPACE_A);
    // Leave A before its tracks arrive, enter B
    PlaylistService.reset();
    await PlaylistService.loadPlaylist(SPACE_B);
    slowA.resolve({ data: [row(SPACE_A, 'A theme')] });
    await loadA;

    expect(PlaylistService.playlist.length).toBeGreaterThan(0);
    expect(PlaylistService.playlist.every((t) => t.spaceId === SPACE_B)).toBe(true);
    expect(PlaylistService.playlist.some((t) => t.title === 'B theme')).toBe(true);
    expect(PlaylistService.currentTrack?.spaceId).toBe(SPACE_B);
  });

  it('an upload that finishes after you left does not join or play in the next space', async () => {
    const slowUpload = deferred<{ data: { path: string } | null; error: null }>();
    storageUpload = slowUpload.promise;
    await PlaylistService.loadPlaylist(SPACE_A);

    const file = new File(['mp3 bytes'], 'a-song.mp3', { type: 'audio/mpeg' });
    const upload = PlaylistService.uploadTrack(file, SPACE_A, member(), 'A song', 'Band');
    PlaylistService.reset();
    await PlaylistService.loadPlaylist(SPACE_B);
    slowUpload.resolve({ data: { path: 'a.mp3' }, error: null });
    const uploaded = await upload;

    expect(uploaded.spaceId).toBe(SPACE_A);
    expect(PlaylistService.playlist.some((t) => t.title === 'A song')).toBe(false);
    expect(PlaylistService.currentTrack?.title).not.toBe('A song');
    expect(PlaylistService.isPlaying).toBe(false);
    expect(player().paused).toBe(true);
  });

  it('a play() that fails after you left does not restart the old track', async () => {
    await PlaylistService.loadPlaylist(SPACE_A);
    const trackA = PlaylistService.playlist[0];
    PlaylistService.playTrack(trackA);
    PlaylistService.togglePlayPause(); // pause
    const failing = deferred<void>();
    player().nextPlay = failing.promise;
    PlaylistService.togglePlayPause(); // resume: the browser will refuse this play()

    PlaylistService.reset(); // left the space
    failing.reject(new Error('NotAllowedError'));
    await new Promise((r) => setTimeout(r, 0));

    expect(PlaylistService.currentTrack).toBeNull();
    expect(PlaylistService.isPlaying).toBe(false);
    expect(player().src).toBe('');
  });

  it('refuses to play a track that belongs to another space', async () => {
    await PlaylistService.loadPlaylist(SPACE_B);
    const foreign: PlaylistTrack = { ...PlaylistService.playlist[0], id: 'foreign', spaceId: SPACE_A, audioUrl: 'https://x/a.mp3' };
    PlaylistService.playTrack(foreign);
    expect(PlaylistService.currentTrack?.id).not.toBe('foreign');
    expect(player().src).not.toBe('https://x/a.mp3');
  });

  it('an upload cached in one space is never played for a same-named track in another', async () => {
    // Space A: upload "Theme" by "Band" (kept in memory under its id and its name)
    await PlaylistService.loadPlaylist('space-a-local');
    const file = new File(['A audio'], 'theme.mp3', { type: 'audio/mpeg' });
    const a = await PlaylistService.uploadTrack(file, 'space-a-local', null, 'Theme', 'Band');
    const aUrl = a.audioUrl;

    // Space B has its own "Theme" by "Band", whose saved blob: URL died with an old tab
    PlaylistService.reset();
    await PlaylistService.loadPlaylist('space-b-local');
    const b: PlaylistTrack = { ...a, id: 'track-b', spaceId: 'space-b-local', audioUrl: 'blob:dead-from-an-old-tab' };
    PlaylistService.playlist.push(b);
    const createUrl = vi.spyOn(URL, 'createObjectURL');
    PlaylistService.playTrack(b);
    await new Promise((r) => setTimeout(r, 0));

    // B's audio was not rebuilt from A's upload
    expect(createUrl).not.toHaveBeenCalled();
    expect(player().src).not.toBe(aUrl);
    createUrl.mockRestore();
  });
});
