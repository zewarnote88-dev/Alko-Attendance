-- ALKO: 3 wrong passwords → that user waits 5 minutes (a correct login clears the count)
-- Supabase → SQL Editor → New query → paste all → Run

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
revoke all on function public._alko_pw_ok(text, text) from public, anon, authenticated;

select 'ALKO lock 3x5 OK' as result;
