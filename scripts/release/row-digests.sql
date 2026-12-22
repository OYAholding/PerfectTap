-- Read-only: one line per table, name|rows|digest over every column of every row.
-- Same data gives the same digest on any server; no value can be read from it.
set timezone = 'UTC'; set datestyle = 'ISO, YMD'; set intervalstyle = 'postgres'; set extra_float_digits = 1; set bytea_output = 'hex';
select format('select %L, count(*), md5(coalesce(string_agg(h, '''' order by h collate "C"), '''')) from (select md5(r::text) as h from %I.%I r) x',
              n.nspname || '.' || c.relname, n.nspname, c.relname)
from pg_class c join pg_namespace n on n.oid = c.relnamespace
where c.relkind = 'r' and n.nspname in ('auth', 'public', 'private', 'legacy', 'supabase_migrations') and c.relname <> 'pre_upgrade_1_2_1'
order by n.nspname collate "C", c.relname collate "C" \gexec
