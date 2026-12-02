# Supabase backend

Project: `level-devil` (ref `fedtvjkokephaosvsovu`, eu-central-1).
The schema was applied as migration `leaderboard_schema`.

- `players`: name (nickname, unique, case-insensitive), real_name (private, for prizes), bcrypt PIN hash, DiceBear avatar seed, levels_cleared, deaths
- `sessions`: random token per login
- RLS is on with no policies, so the browser can't read the tables directly.
  Everything goes through these RPCs (see `api.js`):
  `register`, `login` (5 wrong PINs → 5 min lock), `me`, `logout`,
  `start_level` (called on every spawn on the frontier level; attempt 2+ = a death),
  `complete_level` (only the next level, max 30; rejected if never started or
  faster than `level_min_ms`), `get_leaderboard`. `report_deaths` is a no-op kept
  for old clients. See `migrations/20261202_anti_cheat.sql`.

Reviewing runs / tuning the anti-cheat floor:

```sql
select * from public.suspicious_runs limit 20;
update public.level_min_ms set min_ms = 2500 where level = 7;
```

Who gets the prize (Supabase SQL editor; real names never reach the browser):

```sql
select * from public.prize_list limit 10;
```

Reset the leaderboard:

```sql
truncate public.players cascade;
```
