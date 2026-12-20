'use client';

import React, { createContext, useContext } from 'react';
import type { SpaceIntroData } from '@/lib/seo/spaceIntro';

/**
 * Carries the server-built intro from the space layout to the (client) space
 * page, so the join screen is server-rendered with real text. Null for
 * private or unknown spaces.
 */
const SpaceIntroContext = createContext<SpaceIntroData | null>(null);

export function SpaceIntroProvider({
  value,
  children,
}: {
  value: SpaceIntroData | null;
  children: React.ReactNode;
}) {
  return <SpaceIntroContext value={value}>{children}</SpaceIntroContext>;
}

export function useSpaceIntro(): SpaceIntroData | null {
  return useContext(SpaceIntroContext);
}
