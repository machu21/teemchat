'use client';

import React, { useEffect, useState } from 'react';
import { PlaylistService, formatTrackTime } from '@/lib/services/playlist';
import styles from '@/app/space/[code]/world.module.css';

interface PlaylistProgressProps {
  /** Only the map owner may seek. */
  canSeek: boolean;
}

/**
 * The music player's scrubber and time row. It listens to playback ticks itself,
 * so the space page (and the game canvas under it) doesn't re-render every second.
 */
export function PlaylistProgress({ canSeek }: PlaylistProgressProps) {
  const [time, setTime] = useState({ current: PlaylistService.currentTime, duration: PlaylistService.duration });

  useEffect(() => {
    // Whole seconds are all the UI shows: skip the in-between ticks
    return PlaylistService.subscribeTime((current, duration) => {
      setTime((prev) =>
        Math.floor(prev.current) === Math.floor(current) && prev.duration === duration
          ? prev
          : { current, duration }
      );
    });
  }, []);

  return (
    <div className={styles.progressContainer}>
      <input
        type="range"
        className={styles.progressSlider}
        min={0}
        max={time.duration || 100}
        value={time.current || 0}
        disabled={!canSeek}
        onChange={(e) => canSeek && PlaylistService.seek(Number(e.target.value))}
        aria-label="Track progress"
      />
      <div className={styles.timeRow}>
        <span>{formatTrackTime(time.current)}</span>
        <span>{formatTrackTime(time.duration)}</span>
      </div>
    </div>
  );
}
