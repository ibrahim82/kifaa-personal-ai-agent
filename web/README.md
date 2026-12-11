# KIFAA approvals | موافقات كفاءة

A single-page app where a KIFAA user signs in and:

- approves or denies consent requests the KIFAA agent filed (two-step approval, tied to the exact parameters shown),
- withdraws an approval the agent hasn't used yet,
- confirms or rejects memories the agent proposed,
- starts and ends agent sessions.

KIFAA runs in simulation mode: approving records the decision only. Nothing is sent, booked or paid.

## How it's secured

The page talks to Supabase with the project's publishable key, which is meant to be public.
Row-level security and the database functions `approve_consent`, `deny_consent`, `revoke_consent`,
`review_memory`, `start_agent_session` and `end_agent_session` limit each signed-in user to their own data.
Text written by the agent is always rendered as plain text, never as HTML.

## Supabase setting

Add this page's address to **Authentication → URL Configuration → Redirect URLs**, so sign-in links return here.
