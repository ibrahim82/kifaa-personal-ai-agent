alter table public.listing_events drop constraint if exists listing_events_ref_check;
alter table public.listing_events add constraint listing_events_ref_check
  check (ref ~ '^(google_places|amazon_ae|noon_ae|talabat_ae|booking):[A-Za-z0-9_-]{3,255}$');
create or replace function public.kifaa_valid_refs(p_refs text[])
returns boolean language sql immutable set search_path = '' as $$
  select coalesce(bool_and(r ~ '^(google_places|amazon_ae|noon_ae|talabat_ae|booking):[A-Za-z0-9_-]{3,255}$'), true)
    from unnest(p_refs) r;
$$;
revoke all on function public.kifaa_valid_refs(text[]) from public, anon, authenticated;
