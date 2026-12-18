import { describe, it, expect, vi } from 'vitest';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';

vi.mock('../src/lib/supabase', () => ({
  supabase: { from: vi.fn(), rpc: vi.fn(), functions: { invoke: vi.fn() }, channel: vi.fn(), auth: { getSession: vi.fn() } },
  removeRealtimeChannel: vi.fn(),
  cleanupExistingChannel: vi.fn(),
}));

import {
  COIN_PACKS,
  COSMETICS,
  HAT_IDS,
  NAMETAG_IDS,
  cosmeticById,
  nameTagColors,
  normalizeCosmetics,
} from '../src/lib/cosmetics/catalog';
import { normalizeAvatarConfig, defaultMaleAvatarConfig } from '../src/lib/models/avatar';
import { appearanceKey, configToAppearance } from '../src/game/art/character/appearance';
import { renderCharacter } from '../src/game/art/character/render';
import { canClaimDaily, nextDailyAmount, shopErrorMessage, utcToday } from '../src/lib/services/shop';
import { toggleEquip } from '../src/components/shop/ShopModal';
import { isIconName } from '../src/lib/icons';

const root = resolve(__dirname, '..', '..');
const migration = readFileSync(resolve(root, 'supabase/migrations/20261213_cosmetics_shop.sql'), 'utf8');
const checkoutFn = readFileSync(resolve(root, 'supabase/functions/create-checkout-session/index.ts'), 'utf8');
const webhookFn = readFileSync(resolve(root, 'supabase/functions/stripe-webhook/index.ts'), 'utf8');

describe('catalog', () => {
  it('matches the database seed (ids, kinds and prices)', () => {
    const seeded = [...migration.matchAll(/\('([a-z0-9_]+)', '(hat|nametag)', (\d+), \d+\)/g)].map((m) => ({
      id: m[1],
      kind: m[2],
      price: Number(m[3]),
    }));
    expect(seeded).toHaveLength(COSMETICS.length);
    for (const s of seeded) {
      const item = cosmeticById(s.id);
      expect(item, s.id).toBeDefined();
      expect(item?.kind).toBe(s.kind);
      expect(item?.price).toBe(s.price);
    }
  });

  it('every item has a registered icon and a unique id', () => {
    expect(new Set(COSMETICS.map((c) => c.id)).size).toBe(COSMETICS.length);
    for (const c of COSMETICS) expect(isIconName(c.icon), c.id).toBe(true);
    expect(COSMETICS.filter((c) => c.kind === 'hat').map((c) => c.id)).toEqual([...HAT_IDS]);
    expect(COSMETICS.filter((c) => c.kind === 'nametag').map((c) => c.id)).toEqual([...NAMETAG_IDS]);
  });

  it('coin packs match the checkout function and the webhook', () => {
    for (const p of COIN_PACKS) {
      const cents = Math.round(p.priceUsd * 100);
      expect(checkoutFn).toContain(`${p.id}: { coins: ${p.coins}, unitAmount: ${cents} }`);
      expect(webhookFn).toContain(`${p.id}: ${p.coins}`);
    }
  });

  it('has colors for every name tag', () => {
    for (const id of NAMETAG_IDS) expect(nameTagColors(id)).not.toBeNull();
    expect(nameTagColors(undefined)).toBeNull();
  });
});

describe('equipped cosmetics on the avatar', () => {
  it('keeps only known ids in the right slot', () => {
    expect(normalizeCosmetics({ hat: 'hat_crown', nametag: 'tag_gold' })).toEqual({ hat: 'hat_crown', nametag: 'tag_gold' });
    expect(normalizeCosmetics({ hat: 'tag_gold', nametag: 'hat_crown' })).toBeUndefined();
    expect(normalizeCosmetics({ hat: 'hat_fake', extra: 'x' })).toBeUndefined();
    expect(normalizeCosmetics('hat_crown')).toBeUndefined();
    expect(normalizeCosmetics(null)).toBeUndefined();
  });

  it('survives normalizeAvatarConfig (presence and profile loads)', () => {
    const cfg = normalizeAvatarConfig({ ...defaultMaleAvatarConfig, cosmetics: { hat: 'hat_halo', nametag: 'nope' } });
    expect(cfg.cosmetics).toEqual({ hat: 'hat_halo' });
    expect(normalizeAvatarConfig(defaultMaleAvatarConfig).cosmetics).toBeUndefined();
  });

  it('equip toggles per slot', () => {
    const crown = cosmeticById('hat_crown')!;
    const party = cosmeticById('hat_party')!;
    const gold = cosmeticById('tag_gold')!;
    let eq = toggleEquip(undefined, crown);
    expect(eq).toEqual({ hat: 'hat_crown' });
    eq = toggleEquip(eq, gold);
    expect(eq).toEqual({ hat: 'hat_crown', nametag: 'tag_gold' });
    eq = toggleEquip(eq, party);
    expect(eq.hat).toBe('hat_party');
    eq = toggleEquip(eq, party);
    expect(eq).toEqual({ nametag: 'tag_gold' });
  });
});

describe('hat rendering', () => {
  const base = normalizeAvatarConfig(defaultMaleAvatarConfig);

  it('changes the sprite cache key', () => {
    const plain = appearanceKey(configToAppearance(base));
    const crowned = appearanceKey(configToAppearance({ ...base, cosmetics: { hat: 'hat_crown' } }));
    expect(crowned).not.toBe(plain);
  });

  it.each(HAT_IDS.map((h) => [h]))('%s draws in every direction and stays inside the sprite', (hat) => {
    const withHat = configToAppearance({ ...base, cosmetics: { hat } });
    const without = configToAppearance(base);
    for (const dir of ['down', 'up', 'left', 'right'] as const) {
      const a = renderCharacter({ appearance: withHat, dir, pose: 'stand', frame: 0 }).buf;
      const b = renderCharacter({ appearance: without, dir, pose: 'stand', frame: 0 }).buf;
      let diff = 0;
      for (let i = 0; i < a.data.length; i++) if (a.data[i] !== b.data[i]) diff++;
      expect(diff, `${hat} ${dir}`).toBeGreaterThan(0);
    }
  });
});

describe('daily reward maths (mirrors claim_daily_coins)', () => {
  const now = new Date(Date.UTC(2026, 11, 13, 9, 0));

  it('first claim and broken streaks pay 20', () => {
    expect(nextDailyAmount({ coins: 0, streak: 0, lastDailyOn: null }, now)).toBe(20);
    expect(nextDailyAmount({ coins: 0, streak: 5, lastDailyOn: '2026-12-10' }, now)).toBe(20);
  });

  it('a streak adds 5 per day, capped at +30', () => {
    expect(nextDailyAmount({ coins: 0, streak: 1, lastDailyOn: '2026-12-12' }, now)).toBe(25);
    expect(nextDailyAmount({ coins: 0, streak: 3, lastDailyOn: '2026-12-12' }, now)).toBe(35);
    expect(nextDailyAmount({ coins: 0, streak: 40, lastDailyOn: '2026-12-12' }, now)).toBe(50);
  });

  it('knows when today is already claimed', () => {
    expect(utcToday(now)).toBe('2026-12-13');
    expect(canClaimDaily({ coins: 0, streak: 1, lastDailyOn: '2026-12-13' }, now)).toBe(false);
    expect(canClaimDaily({ coins: 0, streak: 1, lastDailyOn: '2026-12-12' }, now)).toBe(true);
  });

  it('turns database errors into short messages', () => {
    expect(shopErrorMessage({ message: 'not enough coins' })).toBe('Not enough coins yet.');
    expect(shopErrorMessage({ message: 'already owned' })).toBe('You already own this.');
    expect(shopErrorMessage({ message: 'create an account to buy cosmetics' })).toMatch(/full account/);
    expect(shopErrorMessage({ message: 'Could not find the function public.buy_cosmetic' })).toMatch(/not open yet/);
    expect(shopErrorMessage(null)).toMatch(/try again/);
  });
});

describe('SQL safety', () => {
  it('keeps the money functions locked down', () => {
    expect(migration).toMatch(/revoke all on function public\.grant_stripe_coins\(uuid, int, text\) from public, anon, authenticated;/);
    expect(migration).toMatch(/revoke all on function private\.add_coins\(uuid, int, text, text\) from public, anon, authenticated;/);
    expect(migration).not.toMatch(/drop table/i);
    // Users can read but never write wallet, ledger or ownership rows directly.
    for (const t of ['user_wallets', 'coin_ledger', 'user_cosmetics']) {
      expect(migration).toContain(`alter table public.${t} enable row level security;`);
      expect(migration).not.toMatch(new RegExp(`on public\\.${t}\\s+for (insert|update|delete)`));
    }
  });
});
