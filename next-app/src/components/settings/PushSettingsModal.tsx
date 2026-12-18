'use client';

import React, { useEffect, useState } from 'react';
import { NeoModal } from '@/components/neo/NeoModal';
import { AppIcon } from '@/components/icons/AppIcon';
import {
  DEFAULT_PUSH_PREFERENCES,
  disablePush,
  enablePush,
  isPushEnabledHere,
  loadPushPreferences,
  pushSupport,
  savePushPreferences,
  type PushPreferences,
  type PushSupport,
} from '@/lib/push/client';
import boardStyles from '@/components/world/Boards.module.css';

interface PushSettingsModalProps {
  userId: string;
  onClose: () => void;
}

const CATEGORIES: { key: keyof PushPreferences; label: string; hint: string }[] = [
  { key: 'dms', label: 'Direct messages', hint: 'Who sent it, never what it says' },
  { key: 'friends', label: 'Friend requests', hint: 'When someone wants to be friends' },
  { key: 'games', label: 'Chat games', hint: 'Invites and your turn' },
  { key: 'events', label: 'Events', hint: '15 minutes before events you RSVP to' },
];

export function PushSettingsModal({ userId, onClose }: PushSettingsModalProps) {
  const [support, setSupport] = useState<PushSupport>('none');
  const [enabled, setEnabled] = useState(false);
  const [prefs, setPrefs] = useState<PushPreferences>(DEFAULT_PUSH_PREFERENCES);
  const [busy, setBusy] = useState(false);
  const [message, setMessage] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    let cancelled = false;
    const s = pushSupport();
    Promise.all([isPushEnabledHere().catch(() => false), loadPushPreferences(userId).catch(() => DEFAULT_PUSH_PREFERENCES)]).then(
      ([on, p]) => {
        if (cancelled) return;
        setSupport(s);
        setEnabled(on);
        setPrefs(p);
      }
    );
    return () => {
      cancelled = true;
    };
  }, [userId]);

  const toggleDevice = async () => {
    setBusy(true);
    setError(null);
    setMessage(null);
    if (enabled) {
      await disablePush().catch(() => {});
      setEnabled(false);
      setMessage('Notifications are off on this device.');
    } else {
      const res = await enablePush();
      if (res.ok) {
        setEnabled(true);
        setMessage('Notifications are on for this device.');
      } else {
        setError(res.error || 'Could not turn on notifications.');
      }
    }
    setBusy(false);
  };

  const toggleCategory = async (key: keyof PushPreferences) => {
    const next = { ...prefs, [key]: !prefs[key] };
    setPrefs(next);
    if (!(await savePushPreferences(userId, next))) {
      setPrefs(prefs);
      setError('Could not save that setting.');
    }
  };

  return (
    <NeoModal isOpen onClose={onClose} title="Push notifications" maxWidth="460px">
      <div className={boardStyles.stack} data-testid="push-settings">
        {support === 'none' ? (
          <p className={boardStyles.muted} data-testid="push-unsupported">
            This browser can&apos;t receive push notifications. On iPhone, add TeemChat to your Home Screen or use the
            app.
          </p>
        ) : (
          <div className={boardStyles.row} style={{ justifyContent: 'space-between' }}>
            <span className={boardStyles.muted}>
              <AppIcon name={enabled ? 'bellRing' : 'bell'} /> {enabled ? 'On for this device' : 'Off for this device'}
            </span>
            <button
              type="button"
              className={`${boardStyles.btn} ${enabled ? '' : boardStyles.primary}`}
              disabled={busy}
              onClick={toggleDevice}
              data-testid="push-toggle-device"
            >
              {busy ? 'Working…' : enabled ? 'Turn off' : 'Turn on'}
            </button>
          </div>
        )}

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

        <span className={boardStyles.label}>Notify me about</span>
        {CATEGORIES.map((c) => (
          <label key={c.key} className={boardStyles.row} style={{ cursor: 'pointer', justifyContent: 'space-between' }}>
            <span>
              <strong>{c.label}</strong>
              <br />
              <span className={boardStyles.muted}>{c.hint}</span>
            </span>
            <input
              type="checkbox"
              checked={prefs[c.key]}
              onChange={() => toggleCategory(c.key)}
              aria-label={c.label}
            />
          </label>
        ))}
      </div>
    </NeoModal>
  );
}
