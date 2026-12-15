-- The time zone a team's days run in: its Today, its weeks and months, and the day its apps count
-- usage in (see docs/teams.md). Owners change it in the team's settings; new and existing teams
-- start in Europe/Rome, which follows Italian daylight saving time on its own.
ALTER TABLE teams ADD COLUMN time_zone TEXT NOT NULL DEFAULT 'Europe/Rome';
