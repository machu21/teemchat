'use client';

import React, { useEffect, useMemo, useState } from 'react';
import { NeoModal } from '@/components/neo/NeoModal';
import { PixelAvatar } from '@/components/neo/PixelAvatar';
import { AppIcon } from '@/components/icons/AppIcon';
import { useSessionStore } from '@/stores/session';
import { useIsNativeApp } from '@/lib/platform/nativeApp';
import {
  COIN_PACKS,
  COSMETICS,
  nameTagColors,
  type CoinPackId,
  type CosmeticItem,
  type CosmeticKind,
  type EquippedCosmetics,
} from '@/lib/cosmetics/catalog';
import { EMPTY_WALLET, ShopService, canClaimDaily, nextDailyAmount, type Wallet } from '@/lib/services/shop';
import type { CosmeticId } from '@/lib/cosmetics/catalog';
import boardStyles from '@/components/world/Boards.module.css';
import styles from './Shop.module.css';

interface ShopModalProps {
  isOpen: boolean;
  onClose: () => void;
}

const TABS: { id: CosmeticKind | 'coins'; label: string }[] = [
  { id: 'hat', label: 'Hats' },
  { id: 'nametag', label: 'Name tags' },
  { id: 'coins', label: 'Get coins' },
];

/** Equipped set after equipping (or, with the same item, unequipping) one item. */
export function toggleEquip(current: EquippedCosmetics | undefined, item: CosmeticItem): EquippedCosmetics {
  const next: EquippedCosmetics = { ...(current ?? {}) };
  if (item.kind === 'hat') {
    if (next.hat === item.id) delete next.hat;
    else next.hat = item.id as EquippedCosmetics['hat'];
  } else if (next.nametag === item.id) {
    delete next.nametag;
  } else {
    next.nametag = item.id as EquippedCosmetics['nametag'];
  }
  return next;
}

function NameTagPreview({ id, name }: { id: EquippedCosmetics['nametag']; name: string }) {
  const c = nameTagColors(id);
  return (
    <span
      className={styles.pill}
      style={{
        background: c?.bg ?? 'rgba(24, 24, 27, 0.88)',
        borderColor: c?.border ?? 'rgba(255, 255, 255, 0.2)',
        color: c?.text ?? '#ffffff',
      }}
    >
      <span className={styles.pillDot} aria-hidden="true" />
      {name}
    </span>
  );
}

export function ShopModal({ isOpen, onClose }: ShopModalProps) {
  const { session, updateProfile } = useSessionStore();
  // Google Play and the App Store require their own billing for digital goods,
  // so coin packs (Stripe) are web-only. Don't point to the website either:
  // both stores treat that as steering.
  const isNativeApp = useIsNativeApp();
  const [tab, setTab] = useState<CosmeticKind | 'coins'>('hat');
  const [wallet, setWallet] = useState<Wallet>(EMPTY_WALLET);
  const [owned, setOwned] = useState<Set<CosmeticId>>(new Set());
  const [loading, setLoading] = useState(true);
  const [busy, setBusy] = useState<string | null>(null);
  const [message, setMessage] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [tryOn, setTryOn] = useState<CosmeticItem | null>(null);

  const userId = session?.id;
  const isGuest = Boolean(session?.isGuest);

  useEffect(() => {
    if (!isOpen || !userId || isGuest) return;
    let cancelled = false;
    Promise.all([ShopService.getWallet(userId), ShopService.getOwned(userId)])
      .then(([w, o]) => {
        if (cancelled) return;
        setWallet(w);
        setOwned(o);
      })
      .finally(() => {
        if (!cancelled) setLoading(false);
      });
    return () => {
      cancelled = true;
    };
  }, [isOpen, userId, isGuest]);

  const equipped = session?.avatarConfig.cosmetics;
  const previewConfig = useMemo(() => {
    if (!session) return null;
    const cosmetics = tryOn ? { ...(equipped ?? {}), [tryOn.kind]: tryOn.id } : equipped;
    return { ...session.avatarConfig, cosmetics };
  }, [session, equipped, tryOn]);

  if (!session || !previewConfig) return null;

  const say = (text: string) => {
    setError(null);
    setMessage(text);
  };
  const fail = (text: string) => {
    setMessage(null);
    setError(text);
  };

  const claimDaily = async () => {
    setBusy('daily');
    const res = await ShopService.claimDaily();
    setBusy(null);
    if (!res.claim) return fail(res.error || 'Could not claim coins.');
    const today = new Date().toISOString().slice(0, 10);
    setWallet({ coins: res.claim.coins, streak: res.claim.streak, lastDailyOn: today });
    say(res.claim.granted > 0 ? `+${res.claim.granted} coins. Streak: ${res.claim.streak} day${res.claim.streak === 1 ? '' : 's'}.` : 'Already claimed today. Come back tomorrow.');
  };

  const buy = async (item: CosmeticItem) => {
    setBusy(item.id);
    const res = await ShopService.buy(item.id);
    setBusy(null);
    if (res.coins === undefined) return fail(res.error || 'Could not buy this item.');
    setWallet((w) => ({ ...w, coins: res.coins as number }));
    setOwned((o) => new Set(o).add(item.id));
    say(`${item.name} is yours. Press Equip to wear it.`);
  };

  const equip = async (item: CosmeticItem) => {
    setBusy(item.id);
    const cosmetics = toggleEquip(equipped, item);
    await updateProfile(session.displayName, session.status, { ...session.avatarConfig, cosmetics }, session.gender);
    setBusy(null);
    setTryOn(null);
    const nowOn = item.kind === 'hat' ? cosmetics.hat === item.id : cosmetics.nametag === item.id;
    say(nowOn ? `${item.name} equipped. Others see it next time you enter a space.` : `${item.name} taken off.`);
  };

  const buyPack = async (packId: CoinPackId) => {
    setBusy(packId);
    try {
      await ShopService.startCoinCheckout(packId);
    } catch (e) {
      fail(e instanceof Error ? e.message : 'Payments are unavailable right now.');
      setBusy(null);
    }
  };

  const claimable = canClaimDaily(wallet);
  const items = COSMETICS.filter((c) => c.kind === tab);

  return (
    <NeoModal isOpen={isOpen} onClose={onClose} title="Shop" maxWidth="640px">
      {isGuest ? (
        <div className={boardStyles.stack} data-testid="shop-guest">
          <p className={boardStyles.muted}>
            Guest sessions can&apos;t keep cosmetics. Create a free account to collect coins every day and dress up your avatar.
          </p>
        </div>
      ) : (
        <div className={boardStyles.stack} data-testid="shop">
          <div className={styles.header}>
            <span className={styles.balance} data-testid="shop-balance">
              <AppIcon name="coins" /> {loading ? '…' : wallet.coins.toLocaleString()} coins
            </span>
            <button
              type="button"
              className={`${boardStyles.btn} ${claimable ? boardStyles.primary : ''}`}
              disabled={!claimable || busy !== null || loading}
              onClick={claimDaily}
              data-testid="shop-daily"
            >
              <AppIcon name="gift" />{' '}
              {claimable ? `Daily reward: +${nextDailyAmount(wallet)}` : `Claimed · ${wallet.streak} day streak`}
            </button>
          </div>

          {message && (
            <p className={boardStyles.muted} role="status">
              {message}
            </p>
          )}
          {error && (
            <p className={boardStyles.error} role="alert">
              {error}
            </p>
          )}

          <div className={styles.preview}>
            <PixelAvatar config={previewConfig} size={96} bustOnly={false} />
            <div className={styles.previewInfo}>
              <NameTagPreview id={previewConfig.cosmetics?.nametag} name={session.displayName} />
              <span className={boardStyles.muted}>
                {tryOn ? `Trying on: ${tryOn.name}` : 'Pick an item to try it on.'}
              </span>
            </div>
          </div>

          <div className={boardStyles.tabs} role="tablist" aria-label="Shop sections">
            {TABS.map((t) => (
              <button
                key={t.id}
                type="button"
                role="tab"
                aria-selected={tab === t.id}
                className={`${boardStyles.tab} ${tab === t.id ? boardStyles.tabOn : ''}`}
                onClick={() => {
                  setTab(t.id);
                  setTryOn(null);
                }}
              >
                {t.label}
              </button>
            ))}
          </div>

          {tab !== 'coins' && (
            <div className={styles.grid}>
              {items.map((item) => {
                const has = owned.has(item.id);
                const on = item.kind === 'hat' ? equipped?.hat === item.id : equipped?.nametag === item.id;
                const affordable = wallet.coins >= item.price;
                return (
                  <div
                    key={item.id}
                    role="button"
                    tabIndex={0}
                    className={`${styles.card} ${tryOn?.id === item.id ? styles.cardOn : ''}`}
                    onClick={() => setTryOn(item)}
                    onKeyDown={(e) => {
                      if (e.key === 'Enter' || e.key === ' ') {
                        e.preventDefault();
                        setTryOn(item);
                      }
                    }}
                    data-testid={`shop-item-${item.id}`}
                  >
                    <span className={styles.cardName}>
                      <AppIcon name={item.icon} /> {item.name}
                    </span>
                    {item.kind === 'nametag' && <NameTagPreview id={item.id as EquippedCosmetics['nametag']} name="Name" />}
                    <span className={styles.price}>
                      {has ? (
                        <>
                          <AppIcon name="check" /> Owned
                        </>
                      ) : (
                        <>
                          <AppIcon name="coins" /> {item.price.toLocaleString()}
                        </>
                      )}
                    </span>
                    {has ? (
                      <button
                        type="button"
                        className={`${boardStyles.btn} ${on ? '' : boardStyles.primary}`}
                        disabled={busy !== null}
                        onClick={(e) => {
                          e.stopPropagation();
                          equip(item);
                        }}
                      >
                        {on ? 'Take off' : 'Equip'}
                      </button>
                    ) : (
                      <button
                        type="button"
                        className={`${boardStyles.btn} ${affordable ? boardStyles.primary : ''}`}
                        disabled={busy !== null || !affordable || loading}
                        onClick={(e) => {
                          e.stopPropagation();
                          buy(item);
                        }}
                        title={affordable ? undefined : 'Not enough coins yet'}
                      >
                        {busy === item.id ? 'Buying…' : 'Buy'}
                      </button>
                    )}
                  </div>
                );
              })}
            </div>
          )}

          {tab === 'coins' && (
            <div className={boardStyles.stack}>
              <p className={boardStyles.muted}>
                Earn coins free: claim the daily reward (bigger with a streak) and win chat games against friends (10 coins
                each, up to 5 a day).
              </p>
              {isNativeApp ? (
                <p className={boardStyles.muted} data-testid="shop-native-note">
                  Coin packs aren&apos;t sold in the app.
                </p>
              ) : (
                <div className={styles.packs}>
                  {COIN_PACKS.map((p) => (
                    <div key={p.id} className={styles.card} style={{ cursor: 'default' }}>
                      <span className={styles.cardName}>
                        <AppIcon name="coins" /> {p.coins.toLocaleString()} coins
                      </span>
                      <span className={styles.price}>${p.priceUsd.toFixed(2)}</span>
                      <button
                        type="button"
                        className={`${boardStyles.btn} ${boardStyles.primary}`}
                        disabled={busy !== null}
                        onClick={() => buyPack(p.id)}
                      >
                        {busy === p.id ? 'Opening checkout…' : 'Buy'}
                      </button>
                    </div>
                  ))}
                </div>
              )}
            </div>
          )}
        </div>
      )}
    </NeoModal>
  );
}
