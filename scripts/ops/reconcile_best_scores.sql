-- One-way repair of personal bests from verified records (owner approval required).
-- Run against the confirmed PerfectTap project as the database owner:
--   dry run : psql "$DB" -X -v ON_ERROR_STOP=1 -f scripts/ops/reconcile_best_scores.sql
--   apply   : psql "$DB" -X -v ON_ERROR_STOP=1 -v apply=true -v operator=… -v ticket=… -v reason='…(>= 10 chars)' \
--               -f scripts/ops/reconcile_best_scores.sql
-- Raises profiles.best_scores[key] to the verified best (leaderboard_scores with a
-- session) when that is higher. Never lowers, never touches the verified board,
-- never promotes self-reported or legacy values. Idempotent; audited on apply.
\if :{?apply}
\else
  \set apply false
\endif
begin;
\if :apply
select * from private.reconcile_best_scores(false, :'operator', :'ticket', :'reason');
\else
select * from private.reconcile_best_scores(true);
\endif
commit;
