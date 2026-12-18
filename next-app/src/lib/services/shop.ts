import { supabase } from '../supabase';
import { COIN_PACKS, cosmeticById, type CoinPackId, type CosmeticId } from '../cosmetics/catalog';

const UUID_REGEX = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export interface Wallet {
  coins: number;
  streak: number;
  /** UTC date (YYYY-MM-DD) of the last daily claim, or null. */
  lastDailyOn: string | null;
}

export const EMPTY_WALLET: Wallet = { coins: 0, streak: 0, lastDailyOn: null };

export interface DailyClaim {
  granted: number;
  coins: number;
  streak: number;
  claimedToday: boolean;
}

/** Today's UTC date in the format Postgres returns for a `date`. */
export function utcToday(now: Date = new Date()): string {
  return now.toISOString().slice(0, 10);
}

export function canClaimDaily(wallet: Wallet, now: Date = new Date()): boolean {
  return wallet.lastDailyOn !== utcToday(now);
}

/** Coins the next daily claim pays (mirrors claim_daily_coins in SQL). */
export function nextDailyAmount(wallet: Wallet, now: Date = new Date()): number {
  const today = utcToday(now);
  const yesterday = utcToday(new Date(now.getTime() - 86_400_000));
  const streak = wallet.lastDailyOn === yesterday ? wallet.streak + 1 : wallet.lastDailyOn === today ? wallet.streak : 1;
  return 20 + 5 * Math.min(Math.max(streak, 1) - 1, 6);
}

/** Turns a Postgres exception from the shop RPCs into a short message. */
export function shopErrorMessage(error: { message?: string } | null | undefined): string {
  const m = (error?.message || '').toLowerCase();
  if (m.includes('not enough coins')) return 'Not enough coins yet.';
  if (m.includes('already owned')) return 'You already own this.';
  if (m.includes('create an account')) return 'Create a full account to collect coins and cosmetics.';
  if (m.includes('not available')) return 'This item is not available right now.';
  if (m.includes('could not find the function') || m.includes('does not exist')) return 'The shop is not open yet. Please try again later.';
  return 'Something went wrong. Please try again.';
}

export class ShopService {
  static async getWallet(userId: string): Promise<Wallet> {
    if (!UUID_REGEX.test(userId)) return EMPTY_WALLET;
    const { data, error } = await supabase
      .from('user_wallets')
      .select('coins, daily_streak, last_daily_on')
      .eq('user_id', userId)
      .maybeSingle();
    if (error || !data) return EMPTY_WALLET;
    const row = data as { coins: number; daily_streak: number; last_daily_on: string | null };
    return { coins: Number(row.coins) || 0, streak: Number(row.daily_streak) || 0, lastDailyOn: row.last_daily_on };
  }

  static async getOwned(userId: string): Promise<Set<CosmeticId>> {
    if (!UUID_REGEX.test(userId)) return new Set();
    const { data, error } = await supabase.from('user_cosmetics').select('item_id').eq('user_id', userId).limit(500);
    if (error || !data) return new Set();
    const ids = (data as { item_id: string }[])
      .map((r) => cosmeticById(r.item_id)?.id)
      .filter((id): id is CosmeticId => Boolean(id));
    return new Set(ids);
  }

  static async claimDaily(): Promise<{ claim?: DailyClaim; error?: string }> {
    const { data, error } = await supabase.rpc('claim_daily_coins');
    if (error || !data) return { error: shopErrorMessage(error) };
    const d = data as { granted: number; coins: number; streak: number; claimed_today: boolean };
    return {
      claim: {
        granted: Number(d.granted) || 0,
        coins: Number(d.coins) || 0,
        streak: Number(d.streak) || 0,
        claimedToday: Boolean(d.claimed_today),
      },
    };
  }

  static async buy(itemId: CosmeticId): Promise<{ coins?: number; error?: string }> {
    if (!cosmeticById(itemId)) return { error: 'This item is not available right now.' };
    const { data, error } = await supabase.rpc('buy_cosmetic', { p_item: itemId });
    if (error || !data) return { error: shopErrorMessage(error) };
    return { coins: Number((data as { coins: number }).coins) || 0 };
  }

  /** Rewards a finished two-player chat game you won. Returns coins granted (0 if none). */
  static async claimGameWin(gameId: string): Promise<number> {
    if (!UUID_REGEX.test(gameId)) return 0;
    const { data, error } = await supabase.rpc('claim_game_coins', { p_game: gameId });
    if (error || !data) return 0;
    return Number((data as { granted?: number }).granted) || 0;
  }

  /** Sends the user to Stripe Checkout for a coin pack (web and Android only). */
  static async startCoinCheckout(packId: CoinPackId): Promise<void> {
    if (!COIN_PACKS.some((p) => p.id === packId)) throw new Error('Unknown coin pack.');
    const { data, error } = await supabase.functions.invoke('create-checkout-session', {
      body: { product: 'coins', pack: packId, successUrl: '/dashboard?shop=success', cancelUrl: '/dashboard?shop=cancel' },
    });
    const url = (data as { url?: unknown } | null)?.url;
    if (error || typeof url !== 'string' || !url.startsWith('https://')) {
      throw new Error('Payments are unavailable right now. Please try again in a moment.');
    }
    window.location.assign(url);
  }
}
