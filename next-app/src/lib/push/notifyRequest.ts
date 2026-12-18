export const PUSH_KINDS = ['dm', 'friend_request', 'game_invite', 'game_turn'] as const;
export type PushKind = (typeof PUSH_KINDS)[number];

const UUID_REGEX = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

/** Validates the body of POST /api/push/notify. */
export function parseNotifyRequest(body: unknown): { kind: PushKind; id: string } | null {
  if (!body || typeof body !== 'object') return null;
  const b = body as Record<string, unknown>;
  if (typeof b.kind !== 'string' || !(PUSH_KINDS as readonly string[]).includes(b.kind)) return null;
  if (typeof b.id !== 'string' || !UUID_REGEX.test(b.id)) return null;
  return { kind: b.kind as PushKind, id: b.id };
}
