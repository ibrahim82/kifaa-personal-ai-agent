# KIFAA approvals | موافقات كفاءة

KIFAA is a calm, accessible, approval-first personal assistant (Create AI Agents
Championship, Personal category): it plans with you, reminds you when to leave,
prepares messages/bookings/shares — then stops and asks. This single-page app is
where a KIFAA user signs in and:

- chats with KIFAA, sees today (with leave-by times) and compares places,
- approves or denies consent requests the KIFAA agent filed (two-step approval,
  tied to the exact parameters shown — if the request changes, the approval
  no longer applies),
- withdraws an approval the agent hasn't used yet,
- confirms, edits or rejects memories the agent proposed,
- starts and ends agent sessions,
- sets display (extra-large text, high contrast, plain language), voice
  (Arabic dialects + English), gaze/switch control, travel alerts, a morning
  brief and Google Calendar — in English or Arabic (full RTL).

KIFAA runs in simulation mode: approving records the decision only. Nothing is
sent, booked or paid. The one exception is the user's own Google Calendar:
approving a calendar change makes that change for real.

## Public demo (no sign-in)

**Try the demo — no sign-in** on the landing page (or open `#demo`) runs the
same approval flow on seeded sample data, entirely on the page: no account, no
Supabase calls, nothing leaves the browser. It seeds three requests — a routine
leave-time reminder, a sensitive health-note share with a family member, and an
excessive-data request (all messages + location history + contacts + calendar,
no end date) that KIFAA visibly flags with a plain-language warning and a
recommendation to deny or narrow. Each request can be approved (two-step, exact
scope), edited narrower (less data, recipient back to you, expiry once / 7 days
/ until revoked) or denied; decisions land in a live audit log with an undo
window, approved access can be withdrawn, and proposed memories can be kept,
edited or deleted. Demo logic lives in `demo-core.js` (pure, no network) and
works in Arabic RTL too.

Championship judges also have a full judge test account (sample data, nightly
reset, demo calendar) — its email and password are given in the submission
portal, never in this repo.

## Layover mode (no sign-in)

**Layover** in the top bar (or `#layover`) plans a short Dubai city visit between two
flights of up to 24 hours. It asks about UAE entry first, counts back from boarding
(not departure), and refuses the city plan when the safe window is under 3 hours, the
places are closed, or entry isn't confirmed. Late landing, traffic and gate changes
shrink the plan and move the leave-by time; a changed plan cancels an approved car.

It is a planner on fixed estimates, not live data: the "what if" buttons stand in for
flight, traffic and gate feeds, and the car is simulated. Drive times, buffers and
opening hours are at the top of `layover-core.js`; check them before relying on them.

**Real alerts:** a signed-in user with Telegram linked can start alerts for their own flight
times. The `kifaa-layover` function in the main KIFAA repo checks Google Maps traffic and sends
them. The card stays hidden until that function and its database update are installed.

## Safety model

- Approval-first: nothing is done on the user's behalf without their yes;
  risky/excessive requests are flagged in plain language.
- Consent is scoped and can expire (once / 7 days / until revoked); approvals
  can be withdrawn before use and access revoked at any time.
- Every decision is written to an audit log the user can read.
- Family helpers and care providers see only what the user approves sharing,
  for as long as approved — never messages, tasks, memories or location by
  default.
- Memories are proposed, never assumed; the user confirms, edits or deletes.
- Data minimisation, 30-day retention for approvals/activity, no ads, no data
  sale — see `privacy.html`.

## Planned pricing (pilot, not yet charged)

The user is always in control, whoever pays:

- **Personal — AED 29/month:** planning, leave-time reminders, approvals,
  memories, voice and accessibility controls.
- **Family — AED 49/month:** everything in Personal, paid by family, plus
  approved sharing with chosen family members.
- **Care provider — AED 39/person/month:** per seat for care organisations;
  each person still approves everything themselves.

## Tests

```
node --test tests/*.test.js
```

`layover.test.js` covers the layover rules. `demo.test.js` covers the demo state machine: approve / deny /
edit-narrow (scope can only shrink, recipient can only move back to you),
flagged-request risk confirmation, expiry scoping (once / 7 days / until
revoke), undo window, revoke, memory keep/edit/delete, audit-log ordering and
reset. All passing at the time of writing; no dependencies beyond Node.

Run locally with any static server, e.g. `python3 -m http.server` and open
`http://localhost:8000/` (demo at `http://localhost:8000/#demo`).

## How it's secured

The page talks to Supabase (`xbcaspaikjeovemvnhgm.supabase.co`) with the
project's publishable key, which is meant to be public. Row-level security and
the database functions `approve_consent`, `deny_consent`, `revoke_consent`,
`review_memory`, `start_agent_session` and `end_agent_session` limit each
signed-in user to their own data. Text written by the agent is always rendered
as plain text, never as HTML. The public demo never calls Supabase.

## Supabase setting

Add this page's address to **Authentication → URL Configuration → Redirect URLs**, so sign-in links return here.
