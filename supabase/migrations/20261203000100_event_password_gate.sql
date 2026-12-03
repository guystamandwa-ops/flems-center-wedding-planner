-- Mot de passe individuel par mariage pour les comptes clients.
-- Les administrateurs et les employés affectés conservent leur accès actuel.

create schema if not exists private;
create table if not exists private.event_passwords (
  couple_id uuid primary key references public.couples(id) on delete cascade,
  password_hash text not null,
  updated_at timestamptz not null default now()
);
create table if not exists private.event_access_sessions (
  couple_id uuid not null references public.couples(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  expires_at timestamptz not null,
  created_at timestamptz not null default now(),
  primary key (couple_id, user_id)
);
create table if not exists private.event_password_attempts (
  couple_id uuid not null references public.couples(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  failed_attempts integer not null default 0,
  locked_until timestamptz,
  primary key (couple_id, user_id)
);
alter table private.event_passwords enable row level security;
alter table private.event_access_sessions enable row level security;
alter table private.event_password_attempts enable row level security;
revoke all on private.event_passwords, private.event_access_sessions, private.event_password_attempts from public, anon, authenticated;

create or replace function private.has_event_access(p_couple_id uuid)
returns boolean language plpgsql stable security definer
set search_path = public, private, pg_temp
as $$
declare v_role text;
begin
  if auth.uid() is null then return false; end if;
  select role into v_role from public.profiles where id = auth.uid();
  if v_role = 'owner' then return true; end if;
  if v_role = 'employee' then
    return exists(select 1 from public.tasks t where t.couple_id=p_couple_id and t.assigned_to=auth.uid());
  end if;
  if v_role = 'client' then
    return exists(select 1 from public.couples c join private.event_access_sessions s on s.couple_id=c.id
      where c.id=p_couple_id and c.client_user_id=auth.uid() and s.user_id=auth.uid() and s.expires_at>now());
  end if;
  return false;
end;
$$;
revoke all on function private.has_event_access(uuid) from public, anon;
grant usage on schema private to authenticated;
grant execute on function private.has_event_access(uuid) to authenticated;

create or replace function public.has_my_event_access()
returns boolean language sql stable security definer
set search_path = public, private, pg_temp
as $$
  select exists(select 1 from public.couples c where c.client_user_id=auth.uid() and private.has_event_access(c.id));
$$;
revoke all on function public.has_my_event_access() from public, anon;
grant execute on function public.has_my_event_access() to authenticated;

create or replace function public.verify_my_event_password(p_password text)
returns boolean language plpgsql security definer
set search_path = public, private, extensions, pg_temp
as $$
declare v_couple_id uuid; v_hash text; v_attempts integer; v_locked_until timestamptz;
begin
  if auth.uid() is null or length(coalesce(p_password,''))<8 or length(p_password)>100 then return false; end if;
  select c.id into v_couple_id from public.couples c join public.profiles p on p.id=c.client_user_id and p.role='client'
  where c.client_user_id=auth.uid() limit 1;
  if v_couple_id is null then return false; end if;
  select failed_attempts,locked_until into v_attempts,v_locked_until from private.event_password_attempts
    where couple_id=v_couple_id and user_id=auth.uid() for update;
  if v_locked_until is not null and v_locked_until>now() then return false; end if;
  if v_locked_until is not null and v_locked_until<=now() then
    delete from private.event_password_attempts where couple_id=v_couple_id and user_id=auth.uid();
    v_attempts:=0;
  end if;
  select password_hash into v_hash from private.event_passwords where couple_id=v_couple_id;
  if v_hash is null then return false; end if;
  if extensions.crypt(p_password,v_hash)=v_hash then
    insert into private.event_access_sessions(couple_id,user_id,expires_at) values(v_couple_id,auth.uid(),now()+interval '12 hours')
    on conflict(couple_id,user_id) do update set expires_at=excluded.expires_at,created_at=now();
    delete from private.event_password_attempts where couple_id=v_couple_id and user_id=auth.uid();
    return true;
  end if;
  insert into private.event_password_attempts(couple_id,user_id,failed_attempts,locked_until) values(v_couple_id,auth.uid(),1,null)
  on conflict(couple_id,user_id) do update
    set failed_attempts=case when private.event_password_attempts.locked_until is not null and private.event_password_attempts.locked_until<=now() then 1 else private.event_password_attempts.failed_attempts+1 end,
        locked_until=case when (case when private.event_password_attempts.locked_until is not null and private.event_password_attempts.locked_until<=now() then 1 else private.event_password_attempts.failed_attempts+1 end)>=8 then now()+interval '15 minutes' else null end;
  return false;
end;
$$;
revoke all on function public.verify_my_event_password(text) from public, anon;
grant execute on function public.verify_my_event_password(text) to authenticated;

create or replace function public.set_event_password(p_couple_id uuid,p_password text)
returns boolean language plpgsql security definer
set search_path = public, private, extensions, pg_temp
as $$
begin
  if auth.uid() is null or coalesce((select role from public.profiles where id=auth.uid()),'')<>'owner' then raise exception 'Action réservée à l’administrateur.'; end if;
  if p_password is null or length(p_password)<12 or length(p_password)>100 then raise exception 'Mot de passe invalide.'; end if;
  if not exists(select 1 from public.couples where id=p_couple_id) then raise exception 'Mariage introuvable.'; end if;
  insert into private.event_passwords(couple_id,password_hash,updated_at)
  values(p_couple_id,extensions.crypt(p_password,extensions.gen_salt('bf',12)),now())
  on conflict(couple_id) do update set password_hash=excluded.password_hash,updated_at=now();
  delete from private.event_access_sessions where couple_id=p_couple_id;
  delete from private.event_password_attempts where couple_id=p_couple_id;
  return true;
end;
$$;
revoke all on function public.set_event_password(uuid,text) from public, anon;
grant execute on function public.set_event_password(uuid,text) to authenticated;

drop policy if exists couples_read on public.couples;
create policy couples_read on public.couples for select to authenticated using (private.has_event_access(id));

drop policy if exists guests_access on public.guests;
create policy guests_access on public.guests for all to authenticated
using (get_my_role()='owner' or (get_my_role()='client' and private.has_event_access(couple_id)))
with check (get_my_role()='owner' or (get_my_role()='client' and private.has_event_access(couple_id)));
create policy guests_employee_read on public.guests for select to authenticated
using (get_my_role()='employee' and private.has_event_access(couple_id));

drop policy if exists budgets_read on public.budgets;
create policy budgets_read on public.budgets for select to authenticated
using (get_my_role()='owner' or (get_my_role()='client' and private.has_event_access(couple_id)));

drop policy if exists expenses_read on public.expenses;
create policy expenses_read on public.expenses for select to authenticated
using (get_my_role()='owner' or (get_my_role()='client' and exists(select 1 from public.budgets b where b.id=expenses.budget_id and private.has_event_access(b.couple_id))));

drop policy if exists calendar_read on public.calendar_events;
create policy calendar_read on public.calendar_events for select to authenticated
using (get_my_role()='owner' or (get_my_role()='client' and private.has_event_access(couple_id)));

drop policy if exists beverage_options_owner_or_couple_manage on public.beverage_options;
create policy beverage_options_owner_or_couple_manage on public.beverage_options for all to authenticated
using (get_my_role()='owner' or (get_my_role()='client' and private.has_event_access(couple_id)))
with check (get_my_role()='owner' or (get_my_role()='client' and private.has_event_access(couple_id)));
create policy beverage_options_employee_read on public.beverage_options for select to authenticated
using (get_my_role()='employee' and private.has_event_access(couple_id));

create or replace function public.can_manage_flems_couple(p_couple_id uuid)
returns boolean language sql stable security definer
set search_path = public, private, pg_temp
as $$
  select auth.uid() is not null and private.has_event_access(p_couple_id);
$$;
revoke all on function public.can_manage_flems_couple(uuid) from public, anon;
grant execute on function public.can_manage_flems_couple(uuid) to authenticated;
