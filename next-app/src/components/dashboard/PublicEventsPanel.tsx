'use client';

import React, { useEffect, useState } from 'react';
import { useRouter } from 'next/navigation';
import { AppIcon } from '@/components/icons/AppIcon';
import { RsvpButtons } from '@/components/world/RsvpButtons';
import { EventService, type RsvpSummary } from '@/lib/services/events';
import type { MeetingWithSpace } from '@/lib/services/meetings';
import { startsIn } from '@/lib/calendar/ics';
import { useSafeText } from '@/stores/safety';
import boardStyles from '@/components/world/Boards.module.css';

interface PublicEventsPanelProps {
  userId: string;
}

/** Events hosts listed publicly, with RSVP. Hidden while there are none. */
export function PublicEventsPanel({ userId }: PublicEventsPanelProps) {
  const router = useRouter();
  const safeText = useSafeText();
  const [events, setEvents] = useState<MeetingWithSpace[]>([]);
  const [rsvps, setRsvps] = useState<Record<string, RsvpSummary>>({});

  useEffect(() => {
    let cancelled = false;
    const load = async () => {
      try {
        const list = await EventService.listPublicUpcoming(8);
        if (cancelled) return;
        setEvents(list);
        const summary = await EventService.summaries(list.map((e) => e.id), userId);
        if (!cancelled) setRsvps(summary);
      } catch {
        // Directory is optional: keep whatever is shown.
      }
    };
    load();
    const id = setInterval(load, 120_000);
    return () => {
      cancelled = true;
      clearInterval(id);
    };
  }, [userId]);

  if (events.length === 0) return null;

  return (
    <section
      className={boardStyles.item}
      aria-label="Upcoming public events"
      style={{ marginBottom: 16 }}
      data-testid="public-events"
    >
      <span className={boardStyles.itemTitle}>
        <AppIcon name="globe" /> Upcoming events
      </span>
      {events.map((e) => {
        const status = startsIn(e.startsAt, e.durationMin);
        return (
          <div key={e.id} className={boardStyles.stack} style={{ gap: 6 }}>
            <div className={boardStyles.row} style={{ justifyContent: 'space-between' }}>
              <span className={boardStyles.muted}>
                <strong>{safeText(e.title)}</strong> · {safeText(e.spaceName)} ·{' '}
                {e.startsAt.toLocaleString([], { weekday: 'short', month: 'short', day: 'numeric', hour: '2-digit', minute: '2-digit' })}{' '}
                · {status}
              </span>
              <button
                type="button"
                className={`${boardStyles.btn} ${boardStyles.primary}`}
                onClick={() => router.push(`/space/${e.spaceSlug || e.spaceId}?meeting=${e.id}`)}
              >
                <AppIcon name="door" /> {status === 'now' ? 'Join now' : 'Open space'}
              </button>
            </div>
            <RsvpButtons
              meetingId={e.id}
              userId={userId}
              summary={rsvps[e.id]}
              onChange={(id, next) => setRsvps((prev) => ({ ...prev, [id]: next }))}
            />
          </div>
        );
      })}
    </section>
  );
}
