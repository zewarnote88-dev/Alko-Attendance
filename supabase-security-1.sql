-- ALKO — پاراستن، پێنگاڤا ١ (Security step 1)
-- Supabase → SQL Editor → New query → paste all → Run
-- This step only ADDS things (login sessions + safe functions). Nothing old is removed,
-- so the current app keeps working until step 2 (supabase-security-2-lock.sql) is run.
--
-- After step 2 the app never touches the "docs" table directly: every read/write goes through
-- the alko_* functions below, which check a login token on the server.
--   • no login            → nothing (except: is an admin set up yet?)
--   • password hashes     → never sent to the browser
--   • users / admin       → only the admin (or a section admin, for their own section) can change them
--   • "names only" users  → only the worker list, no attendance data, no writes
--   • backups / change log→ full content only for the admin

-- ---------- tables ----------
create table if not exists public.alko_sessions (
  token   text primary key,
  u       text not null,
  created timestamptz not null default now(),
  expires timestamptz not null
);
create index if not exists alko_sessions_u on public.alko_sessions (u);
alter table public.alko_sessions enable row level security;
revoke all on table public.alko_sessions from anon, authenticated;

create table if not exists public.alko_fails (
  u  text not null,
  at timestamptz not null default now()
);
create index if not exists alko_fails_u on public.alko_fails (u, at);
alter table public.alko_fails enable row level security;
revoke all on table public.alko_fails from anon, authenticated;

-- every change stamps updated_at on the server (the app checks for changes with it)
alter table public.docs add column if not exists updated_at timestamptz default now();
create index if not exists docs_updated_at on public.docs (updated_at);

create or replace function public._alko_touch() returns trigger
language plpgsql as $$
begin
  new.updated_at := now();
  return new;
end $$;
drop trigger if exists alko_touch on public.docs;
create trigger alko_touch before insert or update on public.docs
  for each row execute function public._alko_touch();

-- ---------- helpers (not callable from the browser) ----------
create or replace function public._alko_h(p_salt text, p_pw text) returns text
language sql immutable as $$
  select encode(sha256(convert_to(coalesce(p_salt, '') || ':' || coalesce(p_pw, ''), 'UTF8')), 'hex')
$$;

create or replace function public._alko_rnd() returns text
language sql volatile as $$
  select encode(sha256(convert_to(gen_random_uuid()::text || gen_random_uuid()::text || clock_timestamp()::text, 'UTF8')), 'hex')
$$;

create or replace function public._alko_cfg() returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce((select data from docs where path = 'app/config'), '{}'::jsonb)
$$;

-- one user record WITH salt/h ("zewar" = the main admin)
create or replace function public._alko_user(p_u text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare c jsonb := _alko_cfg(); r jsonb;
begin
  if p_u = 'zewar' then
    if jsonb_typeof(c->'admin') is distinct from 'object' or coalesce(c->'admin'->>'h', '') = '' then return null; end if;
    return jsonb_build_object('u', 'zewar', 'admin', true, 'salt', c->'admin'->>'salt', 'h', c->'admin'->>'h');
  end if;
  select x into r from jsonb_array_elements(case when jsonb_typeof(c->'users') = 'array' then c->'users' else '[]'::jsonb end) x
   where x->>'u' = p_u limit 1;
  return r - 'admin';  -- only "zewar" is ever the main admin
end $$;

create or replace function public._alko_pub(p_user jsonb) returns jsonb
language sql immutable as $$ select p_user - 'salt' - 'h' $$;

-- who owns this token? (raises 'auth' / 28000 when the token is missing, expired or the user is gone)
create or replace function public._alko_me(p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_u text; r jsonb;
begin
  select u into v_u from alko_sessions where token = p_token and expires > now();
  if v_u is null then raise exception 'auth' using errcode = '28000'; end if;
  r := _alko_user(v_u);
  if r is null then
    delete from alko_sessions where token = p_token;
    raise exception 'auth' using errcode = '28000';
  end if;
  return r;
end $$;

create or replace function public._alko_is_admin(me jsonb) returns boolean
language sql immutable as $$ select coalesce((me->>'admin')::boolean, false) $$;
create or replace function public._alko_is_nod(me jsonb) returns boolean
language sql immutable as $$ select not _alko_is_admin(me) and coalesce((me->>'nod')::boolean, false) $$;
create or replace function public._alko_sec(me jsonb) returns text
language sql immutable as $$ select case when coalesce((me->>'sadm')::boolean, false) and coalesce(me->>'sec', 'sabgh') <> '*'
                                         then coalesce(me->>'sec', 'sabgh') end $$;

-- config as the browser sees it: no salt / h anywhere
create or replace function public._alko_clean_cfg(c jsonb) returns jsonb
language sql immutable as $$
  select (c - 'users' - 'admin')
    || jsonb_build_object('users', coalesce((select jsonb_agg(x - 'salt' - 'h' order by i)
                                               from jsonb_array_elements(case when jsonb_typeof(c->'users') = 'array' then c->'users' else '[]'::jsonb end)
                                                    with ordinality t(x, i)), '[]'::jsonb))
    || jsonb_build_object('admin', case when coalesce(c->'admin'->>'h', '') <> '' then jsonb_build_object('on', true) end)
$$;

create or replace function public._alko_out(p_path text, p_data jsonb) returns jsonb
language sql immutable as $$
  select case when p_path = 'app/config' then _alko_clean_cfg(p_data) else p_data end
$$;

-- full read of one path
create or replace function public._alko_can_read(me jsonb, p_path text) returns boolean
language sql immutable as $$
  select case
    when _alko_is_admin(me) then true
    when p_path = 'app/config' then true
    when _alko_is_nod(me) then false
    when p_path like 'bak/%' or p_path like 'log/%' or p_path like 'push/%' then false
    else true end
$$;

create or replace function public._alko_can_write(me jsonb, p_path text) returns boolean
language sql immutable as $$
  select case
    when p_path like 'push/%' then true
    when _alko_is_nod(me) then false
    when _alko_is_admin(me) then true
    else p_path like 'days/%' or p_path like 'weeks/%' or p_path like 'log/%' or p_path like 'bak/%' or p_path = 'app/config' end
$$;

create or replace function public._alko_jmerge(a jsonb, b jsonb) returns jsonb
language plpgsql immutable as $$
declare k text; v jsonb; r jsonb;
begin
  if jsonb_typeof(a) is distinct from 'object' or jsonb_typeof(b) is distinct from 'object' then return b; end if;
  r := a;
  for k, v in select * from jsonb_each(b) loop
    r := jsonb_set(r, array[k], _alko_jmerge(r->k, v), true);
  end loop;
  return r;
end $$;

-- keep stored salt/h unless the writer is allowed to set a new password and sent one
create or replace function public._alko_keep_pw(n jsonb, old jsonb) returns jsonb
language sql immutable as $$
  select case when coalesce(n->>'h', '') <> '' and coalesce(n->>'salt', '') <> '' then n - 'admin'
              when old is null then n - 'salt' - 'h' - 'admin'
              else (n - 'salt' - 'h' - 'admin') || jsonb_build_object('salt', old->'salt', 'h', old->'h') end
$$;

-- a config write: everything from the browser except users/admin, which follow the rules above
create or replace function public._alko_cfg_write(me jsonb, p_token text, n jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare
  c   jsonb := _alko_cfg();
  cu  jsonb := case when jsonb_typeof(c->'users') = 'array' then c->'users' else '[]'::jsonb end;
  nu  jsonb := case when jsonb_typeof(n->'users') = 'array' then n->'users' else '[]'::jsonb end;
  sec text  := _alko_sec(me);
  res jsonb := '[]'::jsonb;
  x jsonb; y jsonb; o jsonb; seen text[] := '{}';
begin
  if jsonb_typeof(n) is distinct from 'object' then raise exception 'bad config' using errcode = '22023'; end if;

  if _alko_is_admin(me) then
    for y in select v from jsonb_array_elements(nu) with ordinality t(v, i) order by i loop
      if coalesce(y->>'u', '') = '' or y->>'u' = 'zewar' or (y->>'u') = any(seen) then continue; end if;
      select v into o from jsonb_array_elements(cu) v where v->>'u' = y->>'u' limit 1;
      res := res || jsonb_build_array(_alko_keep_pw(y, o));
      seen := seen || (y->>'u');
    end loop;

  elsif sec is not null then
    -- section admin: may add / change / remove users of their own section only (never themselves)
    for x in select v from jsonb_array_elements(cu) with ordinality t(v, i) order by i loop
      if x->>'u' = me->>'u' or coalesce(x->>'sec', 'sabgh') <> sec then
        res := res || jsonb_build_array(x);
      else
        select v into y from jsonb_array_elements(nu) v where v->>'u' = x->>'u' limit 1;
        if y is not null then
          res := res || jsonb_build_array(_alko_keep_pw(y, x) || jsonb_build_object('sec', sec, 'sadm', false));
        end if;
      end if;
      seen := seen || (x->>'u');
    end loop;
    for y in select v from jsonb_array_elements(nu) with ordinality t(v, i) order by i loop
      if coalesce(y->>'u', '') = '' or y->>'u' = 'zewar' or (y->>'u') = any(seen) then continue; end if;
      if coalesce(y->>'sec', 'sabgh') <> sec then continue; end if;
      res := res || jsonb_build_array((y - 'admin') || jsonb_build_object('sec', sec, 'sadm', false));
      seen := seen || (y->>'u');
    end loop;

  else
    res := cu;  -- ordinary users cannot change users at all
  end if;

  n := (n - 'users' - 'admin') || jsonb_build_object('users', res, 'admin', c->'admin');
  insert into docs(path, data) values ('app/config', n)
    on conflict (path) do update set data = excluded.data;

  -- a removed user or a changed password ends that user's sessions (except the one making the change)
  delete from alko_sessions s
   where s.token <> p_token and s.u <> 'zewar'
     and exists (select 1 from jsonb_array_elements(cu) o2
                  where o2->>'u' = s.u
                    and not exists (select 1 from jsonb_array_elements(res) r2
                                     where r2->>'u' = o2->>'u' and r2->>'h' is not distinct from o2->>'h'));
end $$;

create or replace function public._alko_session(p_u text, p_long boolean) returns text
language plpgsql security definer set search_path = public as $$
declare t text := _alko_rnd();
begin
  delete from alko_sessions where expires < now();
  insert into alko_sessions(token, u, expires)
  values (t, p_u, now() + case when coalesce(p_long, false) then interval '90 days' else interval '3 days' end);
  return t;
end $$;

create or replace function public._alko_pw_ok(p_u text, p_pw text) returns boolean
language plpgsql security definer set search_path = public as $$
declare r jsonb := _alko_user(p_u); n int;
begin
  select count(*) into n from alko_fails where u = p_u and at > now() - interval '5 minutes';
  if n >= 3 then raise exception 'too_many' using errcode = 'P0001', hint = 'wait 5 minutes'; end if;
  if r is not null and coalesce(r->>'h', '') <> '' and _alko_h(r->>'salt', p_pw) = r->>'h' then
    delete from alko_fails where u = p_u;
    return true;
  end if;
  insert into alko_fails(u) values (coalesce(p_u, ''));
  delete from alko_fails where at < now() - interval '1 day';
  return false;
end $$;

-- ---------- functions the app calls ----------
create or replace function public.alko_status() returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('admin', coalesce(_alko_cfg()->'admin'->>'h', '') <> '')
$$;

-- first run only: set the admin (zewar) password
create or replace function public.alko_setup(p_pw text, p_long boolean default false) returns jsonb
language plpgsql security definer set search_path = public as $$
declare c jsonb := _alko_cfg(); s text := _alko_rnd();
begin
  if coalesce(c->'admin'->>'h', '') <> '' then raise exception 'forbidden' using errcode = '42501'; end if;
  if length(coalesce(p_pw, '')) < 4 then raise exception 'short' using errcode = '22023'; end if;
  insert into docs(path, data) values ('app/config', jsonb_build_object('admin', jsonb_build_object('salt', s, 'h', _alko_h(s, p_pw))))
    on conflict (path) do update set data = docs.data || excluded.data;
  return jsonb_build_object('token', _alko_session('zewar', p_long), 'me', jsonb_build_object('u', 'zewar', 'admin', true));
end $$;

create or replace function public.alko_login(p_u text, p_pw text, p_long boolean default false) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_u text := lower(trim(coalesce(p_u, '')));
begin
  if not _alko_pw_ok(v_u, p_pw) then return null; end if;
  return jsonb_build_object('token', _alko_session(v_u, p_long), 'me', _alko_pub(_alko_user(v_u)));
end $$;

create or replace function public.alko_me(p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  return _alko_pub(_alko_me(p_token));
end $$;

create or replace function public.alko_logout(p_token text) returns void
language sql security definer set search_path = public as $$
  delete from alko_sessions where token = p_token
$$;

-- confirm a password before a sensitive action. p_who: 'admin' or 'self'
create or replace function public.alko_check(p_token text, p_who text, p_pw text) returns boolean
language plpgsql security definer set search_path = public as $$
declare me jsonb := _alko_me(p_token);
begin
  return _alko_pw_ok(case when p_who = 'admin' then 'zewar' else me->>'u' end, p_pw);
end $$;

-- my account: new name and/or new password (the current password is required)
create or replace function public.alko_update_self(p_token text, p_cur text, p_newu text, p_newpw text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  me jsonb := _alko_me(p_token); c jsonb; cu jsonb; v_u text := me->>'u';
  nu text := lower(trim(coalesce(p_newu, ''))); s text; res jsonb := '[]'::jsonb; x jsonb;
begin
  if not _alko_pw_ok(v_u, p_cur) then raise exception 'wrong_password' using errcode = '28P01'; end if;
  if p_newpw is not null and p_newpw <> '' and length(p_newpw) < 4 then raise exception 'short' using errcode = '22023'; end if;
  c := _alko_cfg();
  if _alko_is_admin(me) then
    if coalesce(p_newpw, '') = '' then return _alko_pub(me); end if;
    s := _alko_rnd();
    update docs set data = jsonb_set(data, '{admin}', jsonb_build_object('salt', s, 'h', _alko_h(s, p_newpw))) where path = 'app/config';
    delete from alko_sessions where u = 'zewar' and token <> p_token;
    return _alko_pub(me);
  end if;
  if nu = '' then nu := v_u; end if;
  if length(nu) < 2 then raise exception 'short_name' using errcode = '22023'; end if;
  cu := case when jsonb_typeof(c->'users') = 'array' then c->'users' else '[]'::jsonb end;
  if nu <> v_u and (nu = 'zewar' or exists (select 1 from jsonb_array_elements(cu) v where v->>'u' = nu)) then
    raise exception 'name_taken' using errcode = '23505';
  end if;
  for x in select v from jsonb_array_elements(cu) with ordinality t(v, i) order by i loop
    if x->>'u' = v_u then
      x := jsonb_set(x, '{u}', to_jsonb(nu));
      if coalesce(p_newpw, '') <> '' then s := _alko_rnd(); x := x || jsonb_build_object('salt', s, 'h', _alko_h(s, p_newpw)); end if;
      me := x;
    end if;
    res := res || jsonb_build_array(x);
  end loop;
  update docs set data = jsonb_set(data, '{users}', res) where path = 'app/config';
  update alko_sessions set u = nu where u = v_u;
  if coalesce(p_newpw, '') <> '' then delete from alko_sessions where u = nu and token <> p_token; end if;
  return _alko_pub(me);
end $$;

-- the main admin sets a new admin password (already logged in as admin)
create or replace function public.alko_admin_pw(p_token text, p_pw text) returns void
language plpgsql security definer set search_path = public as $$
declare me jsonb := _alko_me(p_token); s text := _alko_rnd();
begin
  if not _alko_is_admin(me) then raise exception 'forbidden' using errcode = '42501'; end if;
  if length(coalesce(p_pw, '')) < 4 then raise exception 'short' using errcode = '22023'; end if;
  update docs set data = jsonb_set(data, '{admin}', jsonb_build_object('salt', s, 'h', _alko_h(s, p_pw))) where path = 'app/config';
  delete from alko_sessions where u = 'zewar' and token <> p_token;
end $$;

-- start-up load: config + other small docs + days/weeks from the given dates on
create or replace function public.alko_load(p_token text, p_days_from text, p_weeks_from text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me jsonb := _alko_me(p_token);
begin
  return jsonb_build_object('now', now(), 'rows', coalesce((
    select jsonb_agg(jsonb_build_object('path', path, 'data', _alko_out(path, data)))
      from docs
     where _alko_can_read(me, path)
       and path not like 'log/%' and path not like 'bak/%' and path not like 'push/%'
       and (   (path not like 'days/%' and path not like 'weeks/%')
            or (path like 'days/%'  and path >= 'days/'  || p_days_from)
            or (path like 'weeks/%' and path >= 'weeks/' || p_weeks_from))), '[]'::jsonb));
end $$;

-- docs with lo <= path < hi (older months, on demand)
create or replace function public.alko_range(p_token text, p_lo text, p_hi text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me jsonb := _alko_me(p_token);
begin
  return coalesce((select jsonb_agg(jsonb_build_object('path', path, 'data', _alko_out(path, data)))
                     from docs where path >= p_lo and path < p_hi and _alko_can_read(me, path)), '[]'::jsonb);
end $$;

create or replace function public.alko_get(p_token text, p_path text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me jsonb := _alko_me(p_token);
begin
  if not _alko_can_read(me, p_path) then raise exception 'forbidden' using errcode = '42501'; end if;
  return (select _alko_out(path, data) from docs where path = p_path);
end $$;

-- list by prefix. p_keys = null → full data (rules as alko_get); p_keys = ['at','by'] → only those
-- top-level values as text (backup list: allowed for everyone except "names only" users)
create or replace function public.alko_list(p_token text, p_prefix text, p_keys text[], p_n int) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me jsonb := _alko_me(p_token);
begin
  if p_keys is null then
    if not _alko_can_read(me, p_prefix || 'x') then raise exception 'forbidden' using errcode = '42501'; end if;
    return coalesce((select jsonb_agg(jsonb_build_object('path', path, 'data', _alko_out(path, data)) order by path desc)
                       from (select path, data from docs where path like p_prefix || '%' and _alko_can_read(me, path)
                              order by path desc limit least(coalesce(p_n, 1000), 5000)) q), '[]'::jsonb);
  end if;
  if _alko_is_nod(me) or p_prefix like 'push/%' then raise exception 'forbidden' using errcode = '42501'; end if;
  if p_prefix like 'log/%' and not _alko_is_admin(me) then raise exception 'forbidden' using errcode = '42501'; end if;
  return coalesce((select jsonb_agg(r order by r->>'path' desc)
                     from (select jsonb_build_object('path', path)
                                  || coalesce((select jsonb_object_agg(k, data->>k) from unnest(p_keys) k), '{}'::jsonb) r
                             from docs where path like p_prefix || '%'
                            order by path desc limit least(coalesce(p_n, 1000), 5000)) q), '[]'::jsonb);
end $$;

-- write a whole doc
create or replace function public.alko_put(p_token text, p_path text, p_data jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare me jsonb := _alko_me(p_token);
begin
  if not _alko_can_write(me, p_path) then raise exception 'forbidden' using errcode = '42501'; end if;
  if p_path = 'app/config' then perform _alko_cfg_write(me, p_token, p_data); return; end if;
  if p_path like 'push/%' then p_data := coalesce(p_data, '{}'::jsonb) || jsonb_build_object('u', me->>'u'); end if;
  insert into docs(path, data) values (p_path, p_data)
    on conflict (path) do update set data = excluded.data;
end $$;

-- merge into a doc (days / weeks)
create or replace function public.alko_merge(p_token text, p_path text, p_data jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare me jsonb := _alko_me(p_token);
begin
  if p_path = 'app/config' or p_path like 'push/%' or not _alko_can_write(me, p_path) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  insert into docs(path, data) values (p_path, p_data)
    on conflict (path) do update set data = _alko_jmerge(docs.data, excluded.data);
end $$;

-- what changed since the given server time (the app asks every few seconds)
create or replace function public.alko_since(p_token text, p_since timestamptz) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me jsonb := _alko_me(p_token);
begin
  return jsonb_build_object('now', now(), 'rows', coalesce((
    select jsonb_agg(jsonb_build_object('path', path, 'data', _alko_out(path, data)))
      from docs
     where updated_at > coalesce(p_since, now()) - interval '20 seconds'
       and path not like 'log/%' and path not like 'bak/%' and path not like 'push/%'
       and _alko_can_read(me, path)), '[]'::jsonb));
end $$;

-- ---------- who may call what ----------
do $$
declare f record;
begin
  for f in select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'public' and (p.proname like '\_alko\_%' or p.proname like 'alko\_%') loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
  end loop;
end $$;
grant execute on function public.alko_status(), public.alko_setup(text, boolean), public.alko_login(text, text, boolean),
  public.alko_me(text), public.alko_logout(text), public.alko_check(text, text, text),
  public.alko_update_self(text, text, text, text), public.alko_admin_pw(text, text), public.alko_load(text, text, text), public.alko_range(text, text, text),
  public.alko_get(text, text), public.alko_list(text, text, text[], int), public.alko_put(text, text, jsonb),
  public.alko_merge(text, text, jsonb), public.alko_since(text, timestamptz)
  to anon, authenticated;

select 'ALKO step 1 OK' as result;
