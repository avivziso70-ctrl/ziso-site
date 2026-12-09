-- Radio stations in the showroom music player (Aviv 9.12.2026: the business holds a public-performance licence).
-- A station is a second kind of "style": key r_<name>. The list (key, name, stream address) lives in
-- showroom_music.stations = [{"k":"r_glglz","n":"גלגלצ","u":"https://..."}], so the player on the main PC and the
-- CRM panel both take it from here: a station is added or removed with one update, no visit to the PC.
-- Function signatures are unchanged on purpose (a new parameter would create an overload PostgREST cannot pick).
-- Applied as migration showroom_music_radio.
alter table public.showroom_music
  add column if not exists station text,
  add column if not exists now_station text,
  add column if not exists stations jsonb not null default '[]'::jsonb;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'showroom_music_station_shape') then
    alter table public.showroom_music add constraint showroom_music_station_shape
      check (station is null or station ~ '^r_[a-z0-9]{2,16}$');
  end if;
  if not exists (select 1 from pg_constraint where conname = 'showroom_music_stations_array') then
    alter table public.showroom_music add constraint showroom_music_stations_array
      check (jsonb_typeof(stations) = 'array');
  end if;
end $$;

-- The player reports what it plays (a style or a station key) and gets back what should play, plus the stations.
create or replace function public.showroom_music_report(p_style text default null, p_paused boolean default null, p_volume integer default null, p_track text default null)
returns jsonb language plpgsql security definer set search_path to 'public' as $function$
declare r public.showroom_music;
begin
  update public.showroom_music set
    now_style = case when p_style in ('piano','lofi','ambient','classic') then p_style else null end,
    now_station = case when p_style ~ '^r_[a-z0-9]{2,16}$' then p_style else null end,
    now_paused = p_paused,
    now_volume = case when p_volume between 0 and 100 then p_volume else null end,
    now_track = left(regexp_replace(coalesce(p_track, ''), '[[:cntrl:]<>]', '', 'g'), 120),
    seen_at = now()
  where id = 1 returning * into r;
  return jsonb_build_object('style', coalesce(r.station, r.style), 'paused', r.paused, 'volume', r.volume,
                            'skip', r.skip, 'rev', r.rev, 'stations', r.stations);
end $function$;

-- Staff press: p_style is a music style or the key of a station on the list.
create or replace function public.showroom_music_set(p_style text default null, p_paused boolean default null, p_volume integer default null, p_next boolean default false)
returns jsonb language plpgsql security definer set search_path to 'public' as $function$
declare me text := public.crm_me(); eff text;
begin
  if me is null then return null; end if;
  if p_style is not null and p_style not in ('piano','lofi','ambient','classic')
     and not exists (select 1 from public.showroom_music m, jsonb_array_elements(m.stations) e where m.id = 1 and e ->> 'k' = p_style and p_style ~ '^r_[a-z0-9]{2,16}$')
  then raise exception 'bad style'; end if;
  if p_volume is not null and p_volume not between 0 and 100 then raise exception 'bad volume'; end if;
  -- fields the caller did not send follow what the player really plays now (someone may have changed it on the player itself)
  select coalesce(p_style,
                  case when m.seen_at > now() - interval '20 seconds' then coalesce(m.now_station, m.now_style) end,
                  m.station, m.style) into eff
    from public.showroom_music m where m.id = 1;
  update public.showroom_music m set
    station = case when eff ~ '^r_[a-z0-9]{2,16}$' then eff else null end,
    style = case when eff in ('piano','lofi','ambient','classic') then eff else m.style end,
    paused = coalesce(p_paused, case when m.seen_at > now() - interval '20 seconds' then m.now_paused end, m.paused),
    volume = coalesce(p_volume, case when m.seen_at > now() - interval '20 seconds' and m.now_volume between 0 and 100 then m.now_volume end, m.volume),
    skip = m.skip + case when coalesce(p_next, false) then 1 else 0 end,
    rev = m.rev + 1, updated_at = now(), updated_by = me
  where m.id = 1;
  return public.showroom_music_state();
end $function$;
