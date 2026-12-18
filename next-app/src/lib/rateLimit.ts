export interface RateLimitConfig {
  max: number; // Maximum number of requests allowed within the window
  windowMs: number; // Time window in milliseconds
}

export interface RateLimitResult {
  success: boolean; // Whether the request is permitted
  limit: number; // The maximum limit configured
  remaining: number; // Number of remaining requests allowed in the current window
  reset: number; // Unix timestamp (in seconds) when the oldest window request expires
  retryAfter?: number; // Seconds to wait before making another request (if success is false)
}

export const RATE_LIMITS = {
  // Strictest: AI LLM inference calls (protects expensive Gemini API quota)
  AI_CHAT: { max: 10, windowMs: 60 * 1000 } as const,
  // Authenticated user limit for AI chat
  USER_AI_CHAT: { max: 15, windowMs: 60 * 1000 } as const,
  // Companion Screen Help: each request carries a screenshot, so it is throttled harder
  AI_SCREEN_HELP: { max: 8, windowMs: 60 * 1000 } as const,
  USER_AI_SCREEN_HELP: { max: 6, windowMs: 60 * 1000 } as const,
  // AI meeting notes: one summary per minute per user
  USER_MEETING_NOTES: { max: 1, windowMs: 60 * 1000 } as const,
  // LiveKit WebRTC access token generation
  LIVEKIT_TOKEN: { max: 20, windowMs: 60 * 1000 } as const,
  // Authenticated user limit for LiveKit token
  USER_LIVEKIT_TOKEN: { max: 25, windowMs: 60 * 1000 } as const,
  // Authentication and Sign-Up velocity limit (prevents bot farm mass account creation)
  AUTH_SIGNUP: { max: 5, windowMs: 15 * 60 * 1000 } as const,
  // IP-level login attempt limit (prevents credential-stuffing across accounts)
  AUTH_LOGIN: { max: 10, windowMs: 15 * 60 * 1000 } as const,
  // Per-account login failure limit (prevents brute-force password guessing against an email)
  AUTH_LOGIN_ACCOUNT: { max: 5, windowMs: 15 * 60 * 1000 } as const,
  // Guest session generation limit
  GUEST_CREATE: { max: 10, windowMs: 15 * 60 * 1000 } as const,
  // Self-service account deletion (per IP)
  ACCOUNT_DELETE: { max: 3, windowMs: 15 * 60 * 1000 } as const,
  // Push notification triggers (one per DM / friend request / game move)
  USER_PUSH_NOTIFY: { max: 40, windowMs: 60 * 1000 } as const,
  // Standard API routes limit
  DEFAULT_API: { max: 60, windowMs: 60 * 1000 } as const,
  // Admin API reading limit
  ADMIN_API: { max: 120, windowMs: 60 * 1000 } as const,
  // Admin API write/mutation limit
  ADMIN_MUTATION: { max: 40, windowMs: 60 * 1000 } as const,
};

export class RateLimiter {
  private store: Map<string, number[]>;
  private lastCleanup: number;
  private readonly cleanupIntervalMs: number;

  constructor(cleanupIntervalMs = 60 * 1000) {
    this.store = new Map();
    this.lastCleanup = Date.now();
    this.cleanupIntervalMs = cleanupIntervalMs;
  }

  public check(key: string, config: RateLimitConfig, now = Date.now()): RateLimitResult {
    this.lazyCleanup(now, config.windowMs);

    const windowStart = now - config.windowMs;
    const existing = this.store.get(key) || [];

    // Filter out timestamps outside the sliding window
    const validTimestamps = existing.filter((ts) => ts > windowStart);

    if (validTimestamps.length >= config.max) {
      const oldest = validTimestamps[0] ?? now;
      const resetMs = oldest + config.windowMs;
      const retryAfter = Math.max(1, Math.ceil((resetMs - now) / 1000));
      const reset = Math.ceil(resetMs / 1000);

      this.store.set(key, validTimestamps);
      return {
        success: false,
        limit: config.max,
        remaining: 0,
        reset,
        retryAfter,
      };
    }

    validTimestamps.push(now);
    this.store.set(key, validTimestamps);

    const oldest = validTimestamps[0] ?? now;
    const reset = Math.ceil((oldest + config.windowMs) / 1000);

    return {
      success: true,
      limit: config.max,
      remaining: Math.max(0, config.max - validTimestamps.length),
      reset,
    };
  }

  public reset(): void {
    this.store.clear();
    this.lastCleanup = Date.now();
  }

  public resetKey(key: string): void {
    this.store.delete(key);
  }

  public size(): number {
    return this.store.size;
  }

  public manualCleanup(now = Date.now(), maxWindowMs = 60 * 1000): void {
    const oldestAllowed = now - maxWindowMs;
    for (const [key, timestamps] of this.store.entries()) {
      const active = timestamps.filter((ts) => ts > oldestAllowed);
      if (active.length === 0) {
        this.store.delete(key);
      } else {
        this.store.set(key, active);
      }
    }
  }

  private lazyCleanup(now: number, maxWindowMs: number): void {
    if (now - this.lastCleanup < this.cleanupIntervalMs && this.store.size < 5000) {
      return;
    }

    this.lastCleanup = now;
    this.manualCleanup(now, maxWindowMs);
  }
}

// Global default singleton instance
export const defaultRateLimiter = new RateLimiter();

export function checkRateLimit(
  key: string,
  config: RateLimitConfig,
  limiter: RateLimiter = defaultRateLimiter
): RateLimitResult {
  return limiter.check(key, config);
}

export function getClientIp(req: Request): string {
  const forwarded = req.headers.get('x-forwarded-for');
  if (forwarded) {
    const ip = forwarded.split(',')[0]?.trim();
    if (ip) return ip;
  }

  const realIp = req.headers.get('x-real-ip');
  if (realIp && realIp.trim()) {
    return realIp.trim();
  }

  const cfConnectingIp = req.headers.get('cf-connecting-ip');
  if (cfConnectingIp && cfConnectingIp.trim()) {
    return cfConnectingIp.trim();
  }

  return '127.0.0.1';
}

export function getClientCountry(req: Request): string {
  const cf = req.headers.get('cf-ipcountry')?.trim();
  if (cf && cf.length === 2 && cf !== 'XX' && cf !== 'T1') {
    return cf.toUpperCase();
  }

  const vercel = req.headers.get('x-vercel-ip-country')?.trim();
  if (vercel && vercel.length === 2 && vercel !== 'XX') {
    return vercel.toUpperCase();
  }

  const cloudfront = req.headers.get('cloudfront-viewer-country')?.trim();
  if (cloudfront && cloudfront.length === 2 && cloudfront !== 'XX') {
    return cloudfront.toUpperCase();
  }

  const custom = req.headers.get('x-country-code')?.trim();
  if (custom && custom.length === 2 && custom !== 'XX') {
    return custom.toUpperCase();
  }

  return 'XX';
}

export function getRateLimitHeaders(result: RateLimitResult): Record<string, string> {
  const headers: Record<string, string> = {
    'X-RateLimit-Limit': String(result.limit),
    'X-RateLimit-Remaining': String(result.remaining),
    'X-RateLimit-Reset': String(result.reset),
  };

  if (result.retryAfter !== undefined) {
    headers['Retry-After'] = String(result.retryAfter);
  }

  return headers;
}
