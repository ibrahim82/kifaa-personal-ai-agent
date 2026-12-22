# kifaa-layover: real layover alerts

Checks each active layover against Google Maps traffic and sends Telegram messages: the plan, a
change (a stop cut, or an earlier leave-by), "get ready", and "leave now".

It is separate from `kifaa-watcher`, and the migration changes no existing table or function.
`layover-core.js` is a copy of the file in `kifaa-approvals`. If you change one, copy it to the other.

## Install, in this order

1. Deploy the function **without JWT verification** (it checks the cron secret itself):
   `supabase functions deploy kifaa-layover --no-verify-jwt --project-ref xbcaspaikjeovemvnhgm`
   It uses the `GOOGLE_MAPS_API_KEY` and `TELEGRAM_BOT_TOKEN` secrets that `kifaa-watcher` already has.
2. Run `supabase/migrations/20261223010000_kifaa_layover_alerts.sql` in the Supabase SQL editor.
3. Open KIFAA, sign in, link Telegram, plan a layover and press "Send me real alerts".
   The first message should arrive within about two minutes.

The SQL file starts with the steps to undo it.

## Limits

- No live flight or gate data. The traveller enters a delay on the page.
- Traffic is checked from 4 hours before leave-by. Google is asked about 10 to 20 times per trip.
- Drive baselines, buffers and opening hours are estimates in `layover-core.js`.

## Tests

`deno test supabase/functions/kifaa-layover/decide_test.ts`
