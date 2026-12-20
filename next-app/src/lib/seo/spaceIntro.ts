import { getMapConfig } from '@/game/map/mapRegistry';
import type { IconName } from '@/lib/icons';

/**
 * Text a public space shows on its loading / join screen. The world itself is
 * drawn on a canvas, so without this the HTML a visitor (or a search engine)
 * gets for /space/<code> is only a loading message.
 */
export interface SpaceIntroItem {
  icon: IconName;
  title: string;
  text: string;
}

export interface SpaceIntroData {
  name: string;
  description: string;
  /** Null for survival spaces: their city is generated, with no fixed areas to list. */
  map: { name: string; tagline: string } | null;
  areas: SpaceIntroItem[];
  features: SpaceIntroItem[];
  survival: boolean;
}

export interface SpaceIntroSource {
  name: string;
  description: string;
  mapTheme?: string | null;
  mode?: string | null;
}

const SOCIAL_FEATURES: SpaceIntroItem[] = [
  {
    icon: 'mic',
    title: 'Walk up to talk',
    text: 'Proximity voice: people get louder as you walk closer and fade out as you walk away. Spaces are voice only, with no camera.',
  },
  {
    icon: 'message',
    title: 'Chat with the room',
    text: 'Send text messages to everyone in the space while you explore.',
  },
  {
    icon: 'users',
    title: 'Meet people',
    text: 'See who is around, wave, and add new friends to keep in touch after you leave.',
  },
];

const SURVIVAL_FEATURES: SpaceIntroItem[] = [
  {
    icon: 'biohazard',
    title: 'Survive together',
    text: 'Scavenge supplies, barricade buildings and hold out against the zombies as a team.',
  },
  {
    icon: 'mic',
    title: 'Talk while you play',
    text: 'Proximity voice: teammates get louder as you get closer, so stick together.',
  },
  {
    icon: 'shield',
    title: 'Ages 13 and up',
    text: 'Zombie Survival spaces are for players 13 and older.',
  },
];

export function buildSpaceIntro({ name, description, mapTheme, mode }: SpaceIntroSource): SpaceIntroData {
  const survival = mode === 'zombie' || mapTheme === 'zombie_city';
  // Skip the map lookup for survival: zombie_city is generated on first access.
  const map = survival ? null : getMapConfig(mapTheme);

  return {
    name,
    description,
    map: map ? { name: map.name, tagline: map.tagline } : null,
    areas: map ? map.zones.map((zone) => ({ icon: zone.icon, title: zone.name, text: zone.description })) : [],
    features: survival ? SURVIVAL_FEATURES : SOCIAL_FEATURES,
    survival,
  };
}
