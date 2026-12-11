// The watcher's decision for one check of one tracked event: which message (if any) to send,
// the trip's state, and when to check again. Pure: no network, no database, so it can be tested alone.

export const BUFFER_MIN = 10;          // leave-by aims to arrive this many minutes early
export const TIGHT_MIN = 5;            // leave-by less than this far away = "tight": time to leave
export const RECHECK_MIN = 10;         // normal re-check interval
export const RECHECK_NEAR_MIN = 5;     // re-check interval in the 30 minutes before leave-by
export const AFTER_LEAVE_MIN = 15;     // stop this long after leave-by (no live location: assume they left)
export const WORSE_ABS_S = 5 * 60;     // "worse" needs at least 5 more minutes...
export const WORSE_REL = 0.15;         // ...and at least 15% more than the travel time last sent
export const LATE_REPEAT_S = 10 * 60;  // a late alert repeats only if the delay grew by 10 more minutes
export const GAP_MIN = 10;             // at most one message per event in any 10 minutes
export const MAX_MESSAGES = 5;         // per event
export const MAX_ALERTS = 3;           // "worse" + "late" per event

export type State = "on_time" | "tight" | "late";
export type Kind = "plan" | "nudge" | "worse" | "late" | "good";

export type Prev = {
  isNew: boolean;                 // no state yet, or the event's time/place/start changed
  messagesSent: number;
  alertsSent: number;
  notifiedDurationS: number | null;
  notifiedState: State | null;    // state when the last message was sent
  notifiedDelayS: number | null;
  nudgeSent: boolean;
  goodSent: boolean;
  lastMessageAt: Date | null;
};

export type Decision = {
  kind: Kind | null;
  state: State;
  delayS: number;
  leaveBy: Date;
  nextCheck: Date;
  done: boolean;                  // stop tracking after this check
};

export function decide(now: Date, due: Date, durationS: number, prev: Prev): Decision {
  const t = now.getTime();
  const leaveBy = new Date(due.getTime() - durationS * 1000 - BUFFER_MIN * 60_000);
  const delayS = Math.max(0, Math.round((t + durationS * 1000 - due.getTime()) / 1000));
  const toLeave = leaveBy.getTime() - t;
  const state: State = delayS > 0 ? "late" : toLeave < TIGHT_MIN * 60_000 ? "tight" : "on_time";
  let nextCheck = new Date(t + (toLeave <= 30 * 60_000 ? RECHECK_NEAR_MIN : RECHECK_MIN) * 60_000);
  // Land one check just inside the "time to leave" window, so the nudge comes about 5 minutes ahead.
  const nudgeAt = leaveBy.getTime() - TIGHT_MIN * 60_000 + 30_000;
  if (!prev.nudgeSent && nudgeAt > t && nudgeAt < nextCheck.getTime()) nextCheck = new Date(nudgeAt);
  // Stop at the start, or 15 minutes after leave-by; also when no further check would come before then.
  const stopAt = Math.min(due.getTime(), leaveBy.getTime() + AFTER_LEAVE_MIN * 60_000);
  const done = t >= stopAt || nextCheck.getTime() >= stopAt;

  const pick = (kind: Kind | null): Decision => ({ kind, state, delayS, leaveBy, nextCheck, done });

  if (prev.isNew || prev.messagesSent === 0) return pick("plan");
  if (prev.messagesSent >= MAX_MESSAGES) return pick(null);
  if (prev.lastMessageAt && t - prev.lastMessageAt.getTime() < GAP_MIN * 60_000) {
    // Too soon after the last message: check again when the gap is over (or sooner, as normal).
    const gapEnd = new Date(prev.lastMessageAt.getTime() + GAP_MIN * 60_000);
    return { ...pick(null), nextCheck: gapEnd < nextCheck ? gapEnd : nextCheck };
  }

  const last = prev.notifiedDurationS ?? durationS;
  if (state === "late" && prev.alertsSent < MAX_ALERTS &&
      (prev.notifiedState !== "late" || delayS - (prev.notifiedDelayS ?? 0) >= LATE_REPEAT_S)) {
    return pick("late");
  }
  if (state !== "late" && prev.alertsSent < MAX_ALERTS &&
      durationS - last >= Math.max(WORSE_ABS_S, last * WORSE_REL)) {
    return pick("worse");
  }
  if (state === "tight" && !prev.nudgeSent) return pick("nudge");
  if (state === "on_time" && prev.notifiedState === "late" && !prev.goodSent) return pick("good");
  return pick(null);
}
