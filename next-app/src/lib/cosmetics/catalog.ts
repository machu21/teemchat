import type { IconName } from '@/lib/icons';

/**
 * Cosmetics catalog. Ids and prices must match the seed in
 * supabase/migrations/20261213_cosmetics_shop.sql (the database price is the
 * one charged; tests/cosmetics.test.ts keeps the two in sync).
 */

export const HAT_IDS = ['hat_party', 'hat_top', 'hat_wizard', 'hat_crown', 'hat_halo'] as const;
export const NAMETAG_IDS = ['tag_ocean', 'tag_sunset', 'tag_mint', 'tag_royal', 'tag_gold'] as const;

export type HatId = (typeof HAT_IDS)[number];
export type NameTagId = (typeof NAMETAG_IDS)[number];
export type CosmeticId = HatId | NameTagId;
export type CosmeticKind = 'hat' | 'nametag';

export interface EquippedCosmetics {
  hat?: HatId;
  nametag?: NameTagId;
}

export interface CosmeticItem {
  id: CosmeticId;
  kind: CosmeticKind;
  name: string;
  price: number;
  icon: IconName;
}

export const COSMETICS: readonly CosmeticItem[] = [
  { id: 'hat_party', kind: 'hat', name: 'Party Hat', price: 300, icon: 'sparkles' },
  { id: 'hat_top', kind: 'hat', name: 'Top Hat', price: 450, icon: 'shirt' },
  { id: 'hat_wizard', kind: 'hat', name: 'Wizard Hat', price: 600, icon: 'wand' },
  { id: 'hat_crown', kind: 'hat', name: 'Crown', price: 900, icon: 'crown' },
  { id: 'hat_halo', kind: 'hat', name: 'Halo', price: 1200, icon: 'sun' },
  { id: 'tag_ocean', kind: 'nametag', name: 'Ocean Tag', price: 200, icon: 'tag' },
  { id: 'tag_sunset', kind: 'nametag', name: 'Sunset Tag', price: 250, icon: 'tag' },
  { id: 'tag_mint', kind: 'nametag', name: 'Mint Tag', price: 250, icon: 'tag' },
  { id: 'tag_royal', kind: 'nametag', name: 'Royal Tag', price: 400, icon: 'tag' },
  { id: 'tag_gold', kind: 'nametag', name: 'Gold Tag', price: 700, icon: 'tag' },
];

export function cosmeticById(id: string): CosmeticItem | undefined {
  return COSMETICS.find((c) => c.id === id);
}

export function isHatId(v: unknown): v is HatId {
  return typeof v === 'string' && (HAT_IDS as readonly string[]).includes(v);
}

export function isNameTagId(v: unknown): v is NameTagId {
  return typeof v === 'string' && (NAMETAG_IDS as readonly string[]).includes(v);
}

/** Keeps only known ids in the right slots. Returns undefined when empty. */
export function normalizeCosmetics(raw: unknown): EquippedCosmetics | undefined {
  if (!raw || typeof raw !== 'object') return undefined;
  const r = raw as Record<string, unknown>;
  const out: EquippedCosmetics = {};
  if (isHatId(r.hat)) out.hat = r.hat;
  if (isNameTagId(r.nametag)) out.nametag = r.nametag;
  return out.hat || out.nametag ? out : undefined;
}

export interface NameTagColors {
  bg: string;
  border: string;
  text: string;
}

const NAMETAG_COLORS: Record<NameTagId, NameTagColors> = {
  tag_ocean: { bg: 'rgba(14, 64, 110, 0.94)', border: '#38BDF8', text: '#E0F2FE' },
  tag_sunset: { bg: 'rgba(124, 45, 18, 0.94)', border: '#FB923C', text: '#FFEDD5' },
  tag_mint: { bg: 'rgba(6, 78, 59, 0.94)', border: '#34D399', text: '#D1FAE5' },
  tag_royal: { bg: 'rgba(59, 7, 100, 0.94)', border: '#C084FC', text: '#F3E8FF' },
  tag_gold: { bg: 'rgba(66, 32, 6, 0.95)', border: '#FACC15', text: '#FEF9C3' },
};

export function nameTagColors(id: NameTagId | undefined): NameTagColors | null {
  return id ? NAMETAG_COLORS[id] ?? null : null;
}

/** Coin packs sold through Stripe. Must match create-checkout-session. */
export const COIN_PACKS = [
  { id: 'coins_500', coins: 500, priceUsd: 1.99 },
  { id: 'coins_1200', coins: 1200, priceUsd: 3.99 },
  { id: 'coins_3000', coins: 3000, priceUsd: 8.99 },
] as const;

export type CoinPackId = (typeof COIN_PACKS)[number]['id'];
