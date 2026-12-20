import type { Metadata } from 'next';
import React, { cache } from 'react';
import { supabase } from '@/lib/supabase';
import { SITE_NAME, getSiteUrl } from '@/lib/constants/site';
import { buildSpaceIntro } from '@/lib/seo/spaceIntro';
import { SpaceIntroProvider } from '@/components/world/SpaceIntroContext';

interface SpaceLayoutProps {
  children: React.ReactNode;
  params: Promise<{ code: string }>;
}

interface SpaceInfo {
  decodedCode: string;
  name: string;
  description: string;
  isPublic: boolean;
  mapTheme: string;
  mode: string;
}

/** One lookup per request, shared by generateMetadata and the layout. */
const getSpaceInfo = cache(async (code: string): Promise<SpaceInfo> => {
  const decodedCode = decodeURIComponent(code || '');
  const quoted = `"${decodedCode.replace(/["\\]/g, '\\$&')}"`;

  const info: SpaceInfo = {
    decodedCode,
    name: decodedCode === 'main-hq' ? 'TeemChat HQ' : `Space ${decodedCode}`,
    description:
      'Step into a collaborative 16-bit virtual space with spatial proximity voice chat and customizable retro pixel avatars.',
    isPublic: decodedCode === 'main-hq',
    mapTheme: 'village',
    mode: 'social',
  };

  try {
    const { data: space, error } = await supabase
      .from('spaces')
      .select('name, description, visibility, map_theme, mode')
      // Quote the value so commas or parens in the URL cannot inject extra PostgREST filters.
      .or(`slug.eq.${quoted},join_code.eq.${quoted}`)
      .maybeSingle();

    if (!error && space) {
      if (space.name) info.name = space.name;
      if (space.description) info.description = space.description;
      info.isPublic = space.visibility === 'public';
      if (space.map_theme) info.mapTheme = space.map_theme;
      if (space.mode) info.mode = space.mode;
    }
  } catch (err) {
    console.warn('Space lookup notice:', err);
  }

  return info;
});

export async function generateMetadata({
  params,
}: {
  params: Promise<{ code: string }>;
}): Promise<Metadata> {
  const { code } = await params;
  const siteUrl = getSiteUrl();
  const {
    decodedCode,
    name: spaceName,
    description: spaceDescription,
    isPublic,
    mapTheme,
  } = await getSpaceInfo(code);

  const title = `Join ${spaceName} | ${SITE_NAME}`;
  const canonicalUrl = `${siteUrl}/space/${encodeURIComponent(decodedCode)}`;
  const ogImageUrl = `${canonicalUrl}/opengraph-image`;

  return {
    // absolute: the root layout template would append "| TeemChat" a second time.
    title: { absolute: title },
    description: spaceDescription,
    alternates: {
      canonical: canonicalUrl,
    },
    robots: {
      index: isPublic,
      follow: isPublic,
    },
    openGraph: {
      title,
      description: spaceDescription,
      url: canonicalUrl,
      siteName: SITE_NAME,
      type: 'website',
      images: [
        {
          url: ogImageUrl,
          width: 1200,
          height: 630,
          alt: `${spaceName} - TeemChat Virtual Space`,
        },
      ],
    },
    twitter: {
      card: 'summary_large_image',
      title,
      description: spaceDescription,
      images: [ogImageUrl],
    },
    other: {
      'teemchat:theme': mapTheme,
    },
  };
}

export default async function SpaceLayout({ children, params }: SpaceLayoutProps) {
  const { code } = await params;
  const space = await getSpaceInfo(code);
  // Only public spaces get the indexable intro; private ones keep the plain loading screen.
  const intro = space.isPublic ? buildSpaceIntro(space) : null;
  return <SpaceIntroProvider value={intro}>{children}</SpaceIntroProvider>;
}

