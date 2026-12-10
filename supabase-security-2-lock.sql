-- ALKO — پاراستن، پێنگاڤا ٢: داخستن (Security step 2: lock)
-- Run ONLY after the new app version is live and you have logged in with it successfully.
-- Supabase → SQL Editor → New query → paste all → Run
-- After this, the "docs" table can no longer be read or changed with the public key;
-- only the alko_* functions (which need a login) and the server job (secret key) can reach it.

alter table public.docs enable row level security;

do $$
declare p record;
begin
  for p in select policyname from pg_policies where schemaname = 'public' and tablename = 'docs' loop
    execute format('drop policy %I on public.docs', p.policyname);
  end loop;
end $$;

revoke all on table public.docs from anon, authenticated;

-- the old direct-write helper (merge_doc) is no longer used by the app
do $$
declare f record;
begin
  for f in select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'public' and p.proname = 'merge_doc' loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
  end loop;
end $$;

-- live updates now come through alko_since, so "docs" no longer needs to be in Realtime
do $$
begin
  if exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'docs') then
    alter publication supabase_realtime drop table public.docs;
  end if;
end $$;

-- report: anything else in this project that the public key can still reach (should be empty)
select 'table' as kind, table_name as name, string_agg(distinct privilege_type, ', ') as access
  from information_schema.role_table_grants
 where table_schema = 'public' and grantee in ('anon', 'authenticated')
 group by table_name
union all
select 'function', p.proname, 'execute'
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
 where n.nspname = 'public' and p.proname not like 'alko\_%'
   and has_function_privilege('anon', p.oid, 'execute')
order by 1, 2;
