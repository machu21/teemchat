/**
 * Remembers on this device that someone gave an under-13 birth date, so going back
 * and entering an older date doesn't get them in (a "neutral age screen").
 * Storage can be blocked (private mode); then the refusal only lasts this visit.
 */

const KEY = 'teem_age_blocked';
let blockedThisVisit = false;

export function markAgeBlocked(): void {
  blockedThisVisit = true;
  try {
    localStorage.setItem(KEY, '1');
  } catch {
    // Storage blocked: the in-memory flag still applies
  }
}

export function isAgeBlocked(): boolean {
  if (blockedThisVisit) return true;
  try {
    return typeof window !== 'undefined' && localStorage.getItem(KEY) === '1';
  } catch {
    return false;
  }
}
