-- ============================================================================
-- 7 ХОНОГИЙН БИЕЛЭЛТ — өгөгдлийг нээлттэй Firebase-ээс «Ажлын бүртгэл»-ийн
-- хамгаалалттай Supabase сервер рүү шилжүүлэх (2026.12.02)
-- Зөвхөн нэвтэрсэн хүн (Ажлын бүртгэлийн түлхүүр эсвэл 7 хоногийн нэр+нууц үг) уншиж, бичнэ.
-- Нууц үг серверт хэшлэгдэж хадгалагдана, хэн ч уншиж чадахгүй.
-- Дахин ажиллуулахад аюулгүй.
-- ============================================================================
create extension if not exists pgcrypto with schema extensions;

create table if not exists public.wr_docs(
  coll text not null, id text not null, data jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now(), primary key (coll, id));
create table if not exists public.wr_secrets(uid text primary key, hash text not null);
create table if not exists public.wr_sessions(token text primary key, uid text not null, expires_at timestamptz not null);

alter table public.wr_docs enable row level security;
alter table public.wr_secrets enable row level security;
alter table public.wr_sessions enable row level security;
revoke all on public.wr_secrets, public.wr_sessions from anon, authenticated;
revoke all on public.wr_docs from anon, authenticated;
grant select, insert, update on public.wr_docs to anon, authenticated;

create or replace function public.wr_session_uid() returns text
language sql stable security definer set search_path = public as $$
  select s.uid from public.wr_sessions s
  where s.token = nullif(current_setting('request.headers', true)::json->>'x-wr-session', '')
    and s.expires_at > now()
$$;
create or replace function public.wr_ok() returns boolean
language sql stable security definer set search_path = public as $$
  select public.ajl_session_ok() or public.wr_session_uid() is not null
$$;

drop policy if exists wr_docs_rw on public.wr_docs;
create policy wr_docs_rw on public.wr_docs for all to anon, authenticated
  using (public.wr_ok()) with check (public.wr_ok());

-- Нууц үгийг өгөгдлөөс салгаж хэшлэнэ
create or replace function public.wr_docs_guard() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
declare k text;
begin
  new.updated_at := now();
  if (new.coll = 'users' or (new.coll = 'settings' and new.id = 'admin')) and new.data ? 'password' then
    k := case when new.coll = 'users' then new.id else 'admin' end;
    if coalesce(new.data->>'password','') <> '' then
      insert into public.wr_secrets(uid, hash) values (k, crypt(new.data->>'password', gen_salt('bf')))
      on conflict (uid) do update set hash = excluded.hash;
    end if;
    new.data := new.data - 'password';
  end if;
  return new;
end $$;
drop trigger if exists wr_docs_guard on public.wr_docs;
create trigger wr_docs_guard before insert or update on public.wr_docs
  for each row execute function public.wr_docs_guard();

-- Нэвтрэх хуудасны нэрсийн жагсаалт (нууц үггүй)
create or replace function public.wr_user_list() returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', id, 'rank', data->>'rank', 'name', data->>'name') order by id), '[]'::jsonb)
  from public.wr_docs where coll = 'users' and coalesce((data->>'isActive')::boolean, true)
$$;

-- Нэр + нууц үгээр нэвтрэх (5 буруу → 15 минут түгжинэ). p_uid = 'admin' бол админ.
create or replace function public.wr_login(p_uid text, p_pw text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare k text := 'wr:' || coalesce(p_uid,''); m int; h text; ok boolean; t text;
begin
  m := public.ajl_check_lock(k);
  if m > 0 then return jsonb_build_object('ok', false, 'error', 'locked', 'minutes', m); end if;
  if p_uid <> 'admin' and not exists (select 1 from public.wr_docs where coll = 'users' and id = p_uid
                                      and coalesce((data->>'isActive')::boolean, true)) then
    perform public.ajl_register_fail(k);
    return jsonb_build_object('ok', false, 'error', 'bad');
  end if;
  select hash into h from public.wr_secrets where uid = p_uid;
  if h is null then ok := coalesce(p_pw,'') = case when p_uid = 'admin' then 'admin2026' else '1234' end;
  else ok := crypt(coalesce(p_pw,''), h) = h; end if;
  if not ok then
    perform public.ajl_register_fail(k);
    return jsonb_build_object('ok', false, 'error', 'bad');
  end if;
  delete from public.ajl_login_fails where key = k;
  delete from public.wr_sessions where expires_at < now();
  t := encode(gen_random_bytes(32), 'hex');
  insert into public.wr_sessions(token, uid, expires_at) values (t, p_uid, now() + interval '60 days');
  return jsonb_build_object('ok', true, 'token', t);
end $$;

create or replace function public.wr_whoami() returns text
language plpgsql security definer set search_path = public as $$
declare u text := public.wr_session_uid();
begin
  if u is not null then
    update public.wr_sessions set expires_at = now() + interval '60 days'
    where token = current_setting('request.headers', true)::json->>'x-wr-session';
  end if;
  return u;
end $$;
create or replace function public.wr_logout() returns void
language sql security definer set search_path = public as $$
  delete from public.wr_sessions where token = current_setting('request.headers', true)::json->>'x-wr-session'
$$;

-- updateDoc: зөвхөн өгсөн талбаруудыг солино (RLS хамаарна)
create or replace function public.wr_update(p_coll text, p_id text, p_patch jsonb) returns void
language sql security invoker set search_path = public as $$
  update public.wr_docs set data = data || p_patch where coll = p_coll and id = p_id
$$;

revoke all on function public.wr_docs_guard() from public, anon, authenticated;
grant execute on function public.wr_user_list(), public.wr_login(text,text), public.wr_whoami(),
  public.wr_logout(), public.wr_update(text,text,jsonb), public.wr_ok(), public.wr_session_uid() to anon, authenticated;

select 'OK' as tolov;
