'use client';

import React, { useEffect, useState } from 'react';
import { useRouter } from 'next/navigation';
import { NeoModal } from '@/components/neo/NeoModal';
import { NeoInput } from '@/components/neo/NeoInput';
import { NeoButton } from '@/components/neo/NeoButton';
import { useSafetyStore } from '@/stores/safety';
import { useSessionStore } from '@/stores/session';
import { supabase } from '@/lib/supabase';
import { NOT_ELIGIBLE_MESSAGE, isBelowMinimumAge, validateBirthDate } from '@/lib/safety/ageBand';
import { isAgeBlocked, markAgeBlocked } from '@/lib/safety/ageBlock';
import styles from './Safety.module.css';

interface SafetyGateProps {
  /** Signed-in user (including guests); null when signed out. */
  userId: string | null | undefined;
}

/** Deletes the signed-in (non-guest) account. Best effort: sign-out follows either way. */
async function deleteOwnAccount(): Promise<void> {
  try {
    const { data } = await supabase.auth.getSession();
    const token = data.session?.access_token;
    if (!token) return;
    await fetch('/api/account/delete', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', Authorization: `Bearer ${token}` },
      body: JSON.stringify({ confirm: 'DELETE' }),
    });
  } catch {
    // Network failure: the birth date was never stored, so the gate asks again next time
  }
}

/**
 * Loads the viewer's safety profile (age band, filter, blocks) and asks for a
 * birth date once when none is on file (Google sign-ins, guests, older accounts).
 * Under-13s are not allowed: their account is deleted (guests are deleted by
 * sign-out), they are signed out, and this device keeps refusing them.
 * Mount it on every page a signed-in user lands on.
 */
export function SafetyGate({ userId }: SafetyGateProps) {
  const router = useRouter();
  const load = useSafetyStore((s) => s.load);
  const reset = useSafetyStore((s) => s.reset);
  const loaded = useSafetyStore((s) => s.loaded);
  const loadedFor = useSafetyStore((s) => s.userId);
  const hasBirthDate = useSafetyStore((s) => s.hasBirthDate);
  const setBirthDate = useSafetyStore((s) => s.setBirthDate);
  const isGuest = useSessionStore((s) => s.isGuest);
  const signOut = useSessionStore((s) => s.signOut);

  const [birthDate, setBirthDateInput] = useState('');
  const [error, setError] = useState<string | null>(null);
  const [saving, setSaving] = useState(false);
  const [refused, setRefused] = useState(false);

  useEffect(() => {
    if (!userId) {
      reset();
      return;
    }
    if (loadedFor && loadedFor !== userId) reset();
    load(userId).catch(() => {});
  }, [userId, loadedFor, load, reset]);

  const needsBirthDate = Boolean(userId) && loaded && loadedFor === userId && !hasBirthDate;

  // This device already gave an under-13 answer: refuse without asking again.
  // Only signs out: the account may belong to someone else who shares the device.
  // (needsBirthDate is false on the server, so reading storage here can't mismatch.)
  const deviceBlocked = needsBirthDate && isAgeBlocked();
  useEffect(() => {
    if (deviceBlocked) void signOut();
  }, [deviceBlocked, signOut]);

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    if (isBelowMinimumAge(birthDate)) {
      markAgeBlocked();
      setRefused(true);
      setSaving(true);
      if (!isGuest) await deleteOwnAccount();
      await signOut();
      setSaving(false);
      return;
    }
    const invalid = validateBirthDate(birthDate);
    if (invalid) {
      setError(invalid);
      return;
    }
    setSaving(true);
    const res = await setBirthDate(birthDate);
    setSaving(false);
    setError(res);
  };

  if (refused || deviceBlocked) {
    return (
      <NeoModal isOpen onClose={() => {}} title="Account not available" maxWidth="420px">
        <div className={styles.stack}>
          <p className={styles.lead}>{NOT_ELIGIBLE_MESSAGE}</p>
          <NeoButton
            type="button"
            variant="primary"
            size="lg"
            disabled={saving}
            onClick={() => router.replace('/')}
          >
            {saving ? 'Signing out…' : 'Back to home'}
          </NeoButton>
        </div>
      </NeoModal>
    );
  }

  return (
    <NeoModal
      isOpen={needsBirthDate}
      // Required step: closing is not offered until a birth date is saved.
      onClose={() => {}}
      title="One quick question"
      maxWidth="420px"
    >
      <form className={styles.stack} onSubmit={handleSubmit}>
        <p className={styles.lead}>When were you born? We use this to keep TeemChat safe for everyone.</p>
        <NeoInput
          id="age-gate-birth-date"
          label="DATE OF BIRTH"
          type="date"
          value={birthDate}
          max={new Date().toISOString().slice(0, 10)}
          onChange={(e) => setBirthDateInput(e.target.value)}
          required
        />
        <p className={styles.muted}>
          Your birth date stays private. Other players never see it. It can only be set once.
        </p>
        {error && (
          <p className={styles.error} role="alert">
            {error}
          </p>
        )}
        <NeoButton type="submit" variant="primary" size="lg" disabled={saving || !birthDate}>
          {saving ? 'Saving…' : 'Continue'}
        </NeoButton>
      </form>
    </NeoModal>
  );
}
