-- Anti-cheat: the server now times every frontier-level attempt and counts
-- deaths itself, instead of trusting the browser.
--
--  * start_level(token, level)   — called by the client every time the player
--    (re)spawns on their frontier level. Attempt #1 is free; every further
--    attempt is a death (so leaving mid-level and coming back also counts).
--  * complete_level(token, level) — rejected with 'not_started' if the level was
--    never started, or 'too_fast' if the current attempt is shorter than
--    level_min_ms for that level.
--  * report_deaths — now a no-op (kept so old cached clients don't error).
--  * level_runs   — per-player, per-level log for reviewing suspicious runs.
--  * suspicious_runs — admin-only view (SQL editor), not exposed to the browser.

-- ---------------------------------------------------------------- tables
create table if not exists public.level_runs (
  player_id        uuid not null references public.players(id) on delete cascade,
  level            int  not null check (level between 1 and 30),
  attempts         int  not null default 0,
  first_started_at timestamptz,
  last_started_at  timestamptz,
  completed_at     timestamptz,
  winning_ms       int,           -- duration of the attempt that cleared it
  primary key (player_id, level)
);
alter table public.level_runs enable row level security;
revoke all on public.level_runs from anon, authenticated;

-- Minimum time (ms) for a clearing attempt, per level. Default 1500 ms is
-- deliberately lenient; tighten it per level once level_runs has honest data,
-- e.g. to ~70% of the fastest legit winning_ms:
--   update public.level_min_ms set min_ms = 2500 where level = 7;
create table if not exists public.level_min_ms (
  level  int primary key check (level between 1 and 30),
  min_ms int not null
);
alter table public.level_min_ms enable row level security;
revoke all on public.level_min_ms from anon, authenticated;
insert into public.level_min_ms (level, min_ms)
  select g, 1500 from generate_series(1, 30) g
  on conflict (level) do nothing;

-- ---------------------------------------------------------------- RPCs
create or replace function public.start_level(p_token uuid, p_level integer)
returns json
language plpgsql
security definer
set search_path to 'public'
as $function$
declare
  v_player public.players;
  v_attempts int;
begin
  v_player := public._session_player(p_token);
  if v_player.id is null then return json_build_object('error','bad_session'); end if;

  -- only the frontier level is timed/counted; replays are practice
  if p_level = v_player.levels_cleared + 1 and p_level <= 30 then
    insert into public.level_runs as r (player_id, level, attempts, first_started_at, last_started_at)
      values (v_player.id, p_level, 1, now(), now())
    on conflict (player_id, level) do update
      set attempts = r.attempts + 1, last_started_at = now()
    returning attempts into v_attempts;

    if v_attempts > 1 then
      update public.players set deaths = deaths + 1, updated_at = now()
        where id = v_player.id returning * into v_player;
    end if;
  end if;

  return json_build_object('player', public._player_json(v_player));
end $function$;

create or replace function public.complete_level(p_token uuid, p_level integer)
returns json
language plpgsql
security definer
set search_path to 'public'
as $function$
declare
  v_player public.players;
  v_run    public.level_runs;
  v_ms     int;
  v_min    int;
begin
  v_player := public._session_player(p_token);
  if v_player.id is null then return json_build_object('error','bad_session'); end if;

  if p_level = v_player.levels_cleared + 1 and p_level <= 30 then
    select * into v_run from public.level_runs
      where player_id = v_player.id and level = p_level
      for update;
    if v_run.last_started_at is null then
      return json_build_object('error','not_started', 'player', public._player_json(v_player));
    end if;

    v_ms := (extract(epoch from (now() - v_run.last_started_at)) * 1000)::int;
    select min_ms into v_min from public.level_min_ms where level = p_level;
    if v_ms < coalesce(v_min, 1500) then
      return json_build_object('error','too_fast', 'player', public._player_json(v_player));
    end if;

    update public.level_runs set completed_at = now(), winning_ms = v_ms
      where player_id = v_player.id and level = p_level;
    update public.players set levels_cleared = p_level, updated_at = now()
      where id = v_player.id returning * into v_player;
  end if;

  return json_build_object('player', public._player_json(v_player));
end $function$;

-- Deaths are now counted by start_level; this stays only so old cached
-- clients get a normal response instead of an error.
create or replace function public.report_deaths(p_token uuid, p_level integer, p_count integer)
returns json
language plpgsql
security definer
set search_path to 'public'
as $function$
declare v_player public.players;
begin
  v_player := public._session_player(p_token);
  if v_player.id is null then return json_build_object('error','bad_session'); end if;
  return json_build_object('player', public._player_json(v_player));
end $function$;

revoke all on function public.start_level(uuid, integer) from public;
grant execute on function public.start_level(uuid, integer) to anon, authenticated;

-- ---------------------------------------------------------------- review
-- Run in the SQL editor:  select * from public.suspicious_runs limit 20;
-- Low total_attempts + low fastest/median winning_ms + short run_minutes = look closer.
create or replace view public.suspicious_runs as
select p.name,
       p.levels_cleared,
       p.deaths,
       sum(r.attempts)                                             as total_attempts,
       min(r.winning_ms)                                           as fastest_level_ms,
       percentile_cont(0.5) within group (order by r.winning_ms)::int as median_level_ms,
       round(extract(epoch from (max(r.completed_at) - min(r.first_started_at))) / 60, 1) as run_minutes
from public.players p
join public.level_runs r on r.player_id = p.id
where r.completed_at is not null
group by p.id
order by sum(r.attempts) asc, median_level_ms asc;
revoke all on public.suspicious_runs from anon, authenticated;
