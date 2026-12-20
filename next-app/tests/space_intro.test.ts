import { describe, expect, it } from 'vitest';
import { buildSpaceIntro } from '@/lib/seo/spaceIntro';
import { getMapConfig } from '@/game/map/mapRegistry';

describe('buildSpaceIntro', () => {
  it('lists the map and its areas for a social space', () => {
    const intro = buildSpaceIntro({
      name: 'Main Headquarters',
      description: 'The public hangout.',
      mapTheme: 'village',
      mode: 'social',
    });
    const village = getMapConfig('village');

    expect(intro.name).toBe('Main Headquarters');
    expect(intro.description).toBe('The public hangout.');
    expect(intro.survival).toBe(false);
    expect(intro.map).toEqual({ name: village.name, tagline: village.tagline });
    expect(intro.areas.map((a) => a.title)).toEqual(village.zones.map((z) => z.name));
    expect(intro.areas[0].text).toBe(village.zones[0].description);
    expect(intro.features.some((f) => /proximity voice/i.test(f.text))).toBe(true);
  });

  it('falls back to the village map for an unknown theme', () => {
    const intro = buildSpaceIntro({ name: 'X', description: 'Y', mapTheme: 'nope' });
    expect(intro.map?.name).toBe(getMapConfig('village').name);
  });

  it('uses survival copy without a fixed map for zombie spaces', () => {
    const intro = buildSpaceIntro({ name: 'Dead City', description: 'Hold out.', mapTheme: 'zombie_city', mode: 'zombie' });
    expect(intro.survival).toBe(true);
    expect(intro.map).toBeNull();
    expect(intro.areas).toEqual([]);
    expect(intro.features.some((f) => /13 and older/.test(f.text))).toBe(true);
  });

  it('never repeats the long map description', () => {
    // Map descriptions name other games; the intro uses the tagline and zones only.
    const village = getMapConfig('village');
    const intro = buildSpaceIntro({ name: 'A', description: 'B', mapTheme: 'village' });
    expect(JSON.stringify(intro)).not.toContain(village.description);
  });
});
