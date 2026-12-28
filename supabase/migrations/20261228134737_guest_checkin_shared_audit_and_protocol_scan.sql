alter table public.guests add column if not exists checked_in_method text;
alter table public.guests drop constraint if exists guests_checked_in_method_check;
alter table public.guests add constraint guests_checked_in_method_check
  check (checked_in_method is null or checked_in_method in ('guest_self','protocol_scan','staff_scan','legacy'));

create table if not exists public.guest_checkin_history (
  id uuid primary key default gen_random_uuid(),
  guest_id uuid not null unique references public.guests(id) on delete cascade,
  couple_id uuid not null references public.couples(id) on delete cascade,
  checked_in_at timestamptz not null default now(),
  method text not null check (method in ('guest_self','protocol_scan','staff_scan','legacy')),
  checked_in_by uuid references auth.users(id) on delete set null,
  checked_in_by_role text
);
create index if not exists guest_checkin_history_couple_time_idx on public.guest_checkin_history(couple_id,checked_in_at desc);
alter table public.guest_checkin_history enable row level security;
revoke all on table public.guest_checkin_history from anon,authenticated;
grant select on table public.guest_checkin_history to authenticated;
drop policy if exists guest_checkin_history_read_event on public.guest_checkin_history;
create policy guest_checkin_history_read_event on public.guest_checkin_history for select to authenticated
using (public.get_my_role()='owner' or private.has_event_access(couple_id));

insert into public.guest_checkin_history(guest_id,couple_id,checked_in_at,method,checked_in_by)
select id,couple_id,checked_in_at,coalesce(checked_in_method,'legacy'),checked_in_by
from public.guests where checked_in_at is not null on conflict(guest_id) do nothing;
update public.guests set checked_in_method='legacy' where checked_in_at is not null and checked_in_method is null;

create or replace function public.find_guest_table_by_door_token(p_door_token uuid,p_guest_name text)
returns jsonb language plpgsql security definer set search_path=''
as $function$
declare
  v_name text:=pg_catalog.btrim(pg_catalog.regexp_replace(coalesce(p_guest_name,''),'[[:space:]]+',' ','g'));
  v_couple_id uuid; v_couple_name text; v_count integer; v_guest_id uuid;
  v_guest_name text; v_table text; v_seat text; v_checked_in_at timestamptz;
  v_method text; v_already_checked_in boolean:=false;
begin
  if p_door_token is null or pg_catalog.length(v_name)<2 or pg_catalog.length(v_name)>100 then
    return pg_catalog.jsonb_build_object('ok',false,'message','Saisissez votre prénom et votre nom.');
  end if;
  select c.id,c.couple_name into v_couple_id,v_couple_name from public.couples c where c.door_checkin_token=p_door_token;
  if v_couple_id is null then return pg_catalog.jsonb_build_object('ok',false,'message','Ce QR code d’accueil est invalide. Adressez-vous au protocole.'); end if;
  select pg_catalog.count(*)::integer into v_count from public.guests g
  where g.couple_id=v_couple_id and pg_catalog.lower(pg_catalog.btrim(pg_catalog.regexp_replace(g.full_name,'[[:space:]]+',' ','g')))=pg_catalog.lower(v_name);
  if v_count=0 then return pg_catalog.jsonb_build_object('ok',false,'message','Invitation introuvable. Vérifiez l’orthographe ou adressez-vous au protocole.'); end if;
  if v_count>1 then return pg_catalog.jsonb_build_object('ok',false,'ambiguous',true,'message','Plusieurs invités portent ce nom. Le protocole doit confirmer votre identité.'); end if;
  select g.id,g.full_name,g.table_number,g.seat_number,g.checked_in_at,g.checked_in_method
  into v_guest_id,v_guest_name,v_table,v_seat,v_checked_in_at,v_method
  from public.guests g where g.couple_id=v_couple_id
  and pg_catalog.lower(pg_catalog.btrim(pg_catalog.regexp_replace(g.full_name,'[[:space:]]+',' ','g')))=pg_catalog.lower(v_name) for update;
  v_already_checked_in:=v_checked_in_at is not null;
  if not v_already_checked_in then
    update public.guests set checked_in_at=pg_catalog.now(),checked_in_by=null,checked_in_method='guest_self'
    where id=v_guest_id returning checked_in_at,checked_in_method into v_checked_in_at,v_method;
    insert into public.guest_checkin_history(guest_id,couple_id,checked_in_at,method,checked_in_by,checked_in_by_role)
    values(v_guest_id,v_couple_id,v_checked_in_at,'guest_self',null,'guest');
  end if;
  return pg_catalog.jsonb_build_object('ok',true,'guest_name',v_guest_name,'couple_name',v_couple_name,
    'table_number',v_table,'seat_number',v_seat,'table_assigned',v_table is not null and pg_catalog.btrim(v_table)<>'',
    'already_checked_in',v_already_checked_in,'checked_in_at',v_checked_in_at,'checkin_method',coalesce(v_method,'guest_self'),
    'message',case when v_table is null or pg_catalog.btrim(v_table)='' then 'Votre arrivée est enregistrée. Veuillez contacter le protocole pour votre placement.'
    else 'Votre arrivée est confirmée. Voici votre placement.' end);
end;
$function$;

create or replace function public.record_guest_qr_checkin(p_invitation_token uuid)
returns jsonb language plpgsql security definer set search_path=''
as $function$
declare
  v_user_id uuid:=auth.uid(); v_role text; v_guest_id uuid; v_couple_id uuid;
  v_guest_name text; v_table text; v_checked_at timestamptz; v_checked_by uuid;
  v_method text; v_already_checked_in boolean:=false;
begin
  if v_user_id is null then raise exception 'Connexion requise pour enregistrer une arrivée.'; end if;
  v_role:=public.get_my_role();
  select g.id,g.couple_id,g.full_name,g.table_number,g.checked_in_at,g.checked_in_by,g.checked_in_method
  into v_guest_id,v_couple_id,v_guest_name,v_table,v_checked_at,v_checked_by,v_method
  from public.guests g where g.invitation_token=p_invitation_token for update;
  if v_guest_id is null then return pg_catalog.jsonb_build_object('ok',false,'message','Invitation introuvable.'); end if;
  if v_role not in ('owner','employee','client') or not private.has_event_access(v_couple_id) then
    raise exception 'Tu n’es pas autorisé à contrôler les invités de ce mariage.';
  end if;
  if v_checked_at is null then
    v_method:=case when v_role='employee' then 'protocol_scan' else 'staff_scan' end;
    update public.guests set checked_in_at=pg_catalog.now(),checked_in_by=v_user_id,checked_in_method=v_method
    where id=v_guest_id returning checked_in_at,checked_in_by,checked_in_method into v_checked_at,v_checked_by,v_method;
    insert into public.guest_checkin_history(guest_id,couple_id,checked_in_at,method,checked_in_by,checked_in_by_role)
    values(v_guest_id,v_couple_id,v_checked_at,v_method,v_user_id,v_role);
  else v_already_checked_in:=true;
  end if;
  return pg_catalog.jsonb_build_object('ok',true,'already_checked_in',v_already_checked_in,'guest_name',v_guest_name,
    'table_number',v_table,'checked_in_at',v_checked_at,'checkin_method',coalesce(v_method,'legacy'),'checked_in_by',v_checked_by);
end;
$function$;

revoke all on function public.find_guest_table_for_door(uuid,text) from public,anon,authenticated;
revoke all on function public.find_guest_table_by_door_token(uuid,text) from public;
grant execute on function public.find_guest_table_by_door_token(uuid,text) to anon,authenticated;
revoke all on function public.record_guest_qr_checkin(uuid) from public;
grant execute on function public.record_guest_qr_checkin(uuid) to authenticated;
