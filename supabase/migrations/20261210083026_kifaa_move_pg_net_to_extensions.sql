-- pg_net was created in the public schema by kifaa_travel_watcher; it is not relocatable, so recreate it
-- in the extensions schema. Its functions stay in the net schema, so kifaa_watcher_call is unaffected.
drop extension if exists pg_net;
create extension pg_net with schema extensions;
