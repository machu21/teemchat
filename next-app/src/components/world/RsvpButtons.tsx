'use client';

import React, { useState } from 'react';
import { AppIcon } from '@/components/icons/AppIcon';
import { EMPTY_RSVP, EventService, applyRsvpChange, nextRsvp, type RsvpStatus, type RsvpSummary } from '@/lib/services/events';
import styles from './Boards.module.css';

interface RsvpButtonsProps {
  meetingId: string;
  userId: string;
  summary: RsvpSummary | undefined;
  onChange: (meetingId: string, summary: RsvpSummary) => void;
}

/** "Going" / "Interested" toggles with counts. Optimistic, rolled back on failure. */
export function RsvpButtons({ meetingId, userId, summary = EMPTY_RSVP, onChange }: RsvpButtonsProps) {
  const [busy, setBusy] = useState(false);

  const press = async (pressed: RsvpStatus) => {
    if (busy) return;
    const before = summary;
    const next = nextRsvp(before.mine, pressed);
    onChange(meetingId, applyRsvpChange(before, next));
    setBusy(true);
    const ok = await EventService.setRsvp(meetingId, userId, next);
    setBusy(false);
    if (!ok) onChange(meetingId, before);
  };

  return (
    <div className={styles.row} role="group" aria-label="RSVP">
      <button
        type="button"
        className={`${styles.btn} ${summary.mine === 'going' ? styles.primary : ''}`}
        aria-pressed={summary.mine === 'going'}
        disabled={busy}
        onClick={() => press('going')}
        data-testid="rsvp-going"
      >
        <AppIcon name="check" /> Going · {summary.going}
      </button>
      <button
        type="button"
        className={`${styles.btn} ${summary.mine === 'interested' ? styles.primary : ''}`}
        aria-pressed={summary.mine === 'interested'}
        disabled={busy}
        onClick={() => press('interested')}
        data-testid="rsvp-interested"
      >
        <AppIcon name="star" /> Interested · {summary.interested}
      </button>
    </div>
  );
}
