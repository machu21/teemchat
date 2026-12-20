import React from 'react';
import Link from 'next/link';
import { AppIcon } from '@/components/icons/AppIcon';
import type { SpaceIntroData, SpaceIntroItem } from '@/lib/seo/spaceIntro';
import styles from './SpaceIntro.module.css';

interface SpaceIntroProps {
  intro: SpaceIntroData;
  /** Loading message shown above the intro while the space connects. */
  status: string;
}

function IntroList({ items }: { items: SpaceIntroItem[] }) {
  return (
    <ul className={styles.list}>
      {items.map((item) => (
        <li key={item.title} className={styles.item}>
          <span className={styles.itemIcon} aria-hidden="true">
            <AppIcon name={item.icon} size={18} />
          </span>
          <div>
            <h3 className={styles.itemTitle}>{item.title}</h3>
            <p className={styles.itemText}>{item.text}</p>
          </div>
        </li>
      ))}
    </ul>
  );
}

/** Join-screen intro for a public space: what it is, what you can do, how to join. */
export function SpaceIntro({ intro, status }: SpaceIntroProps) {
  return (
    <article className={styles.intro}>
      <p className={styles.status} role="status">
        {status}
      </p>
      <h1 className={styles.title}>{intro.name}</h1>
      <p className={styles.lead}>{intro.description}</p>
      {intro.map && (
        <p className={styles.map}>
          <AppIcon name="map" size={16} />
          <span>
            {intro.map.name} · {intro.map.tagline}
          </span>
        </p>
      )}

      <h2 className={styles.heading}>What you can do here</h2>
      <IntroList items={intro.features} />

      {intro.areas.length > 0 && (
        <>
          <h2 className={styles.heading}>Places to explore</h2>
          <IntroList items={intro.areas} />
        </>
      )}

      <h2 className={styles.heading}>How to join</h2>
      <p className={styles.join}>
        Pick a name and a pixel character to join as a guest in seconds. TeemChat runs in your browser on
        desktop and mobile, with no download needed.
      </p>

      <Link href="/" className={styles.homeLink}>
        <AppIcon name="arrowLeft" size={16} />
        TeemChat home
      </Link>
    </article>
  );
}
