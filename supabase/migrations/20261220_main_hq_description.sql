-- ==========================================================
-- Main HQ description (2026-12-20)
-- HQ runs the village map, but its seeded description named office rooms
-- (Open Lobby, Focus Lab, Conference Room, Lounge) that it does not have.
-- The description is the /space/main-hq meta description and the lead of its
-- join-screen intro, so it has to match the map's areas.
-- Data only, idempotent: rows already holding the new text are left alone.
-- ==========================================================

update public.spaces
set description = 'TeemChat''s free public hangout. Explore the village, woods, campfire and Crystal Bay beach, and talk to anyone nearby with proximity voice.'
where slug = 'main-hq'
  and description is distinct from 'TeemChat''s free public hangout. Explore the village, woods, campfire and Crystal Bay beach, and talk to anyone nearby with proximity voice.';

update public.worlds
set description = 'TeemChat''s free public hangout. Explore the village, woods, campfire and Crystal Bay beach, and talk to anyone nearby with proximity voice.'
where slug = 'main-hq'
  and description is distinct from 'TeemChat''s free public hangout. Explore the village, woods, campfire and Crystal Bay beach, and talk to anyone nearby with proximity voice.';
