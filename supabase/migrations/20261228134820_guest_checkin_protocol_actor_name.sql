alter table public.guests add column if not exists checked_in_by_name text;
alter table public.guest_checkin_history add column if not exists checked_in_by_name text;
update public.guest_checkin_history h set checked_in_by_name=p.full_name
from public.profiles p where h.checked_in_by=p.id and h.checked_in_by_name is null;

create or replace function public.record_guest_qr_checkin(p_invitation_token uuid)
returns jsonb language plpgsql security definer set search_path=''
as $function$
declare
  v_user_id uuid:=auth.uid(); v_role text; v_actor_name text; v_guest_id uuid;
  v_couple_id uuid; v_guest_name text; v_table text; v_checked_at timestamptz;
  v_checked_by uuid; v_checked_by_name text; v_method text; v_already_checked_in boolean:=false;
begin
  if v_user_id is null then raise exception 'Connexion requise pour enregistrer une arrivée.'; end if;
  v_role:=public.get_my_role();
  select p.full_name into v_actor_name from public.profiles p where p.id=v_user_id;
  select g.id,g.couple_id,g.full_name,g.table_number,g.checked_in_at,g.checked_in_by,g.checked_in_by_name,g.checked_in_method
  into v_guest_id,v_couple_id,v_guest_name,v_table,v_checked_at,v_checked_by,v_checked_by_name,v_method
  from public.guests g where g.invitation_token=p_invitation_token for update;
  if v_guest_id is null then return pg_catalog.jsonb_build_object('ok',false,'message','Invitation introuvable.'); end if;
  if v_role not in ('owner','employee','client') or not private.has_event_access(v_couple_id) then
    raise exception 'Tu n’es pas autorisé à contrôler les invités de ce mariage.';
  end if;
  if v_checked_at is null then
    v_method:=case when v_role='employee' then 'protocol_scan' else 'staff_scan' end;
    update public.guests set checked_in_at=pg_catalog.now(),checked_in_by=v_user_id,
      checked_in_by_name=v_actor_name,checked_in_method=v_method
    where id=v_guest_id returning checked_in_at,checked_in_by,checked_in_by_name,checked_in_method
    into v_checked_at,v_checked_by,v_checked_by_name,v_method;
    insert into public.guest_checkin_history(guest_id,couple_id,checked_in_at,method,checked_in_by,checked_in_by_role,checked_in_by_name)
    values(v_guest_id,v_couple_id,v_checked_at,v_method,v_user_id,v_role,v_actor_name);
  else v_already_checked_in:=true;
  end if;
  return pg_catalog.jsonb_build_object('ok',true,'already_checked_in',v_already_checked_in,'guest_name',v_guest_name,
    'table_number',v_table,'checked_in_at',v_checked_at,'checkin_method',coalesce(v_method,'legacy'),
    'checked_in_by',v_checked_by,'checked_in_by_name',v_checked_by_name);
end;
$function$;

create or replace function public.find_guest_table_by_door_token(p_door_token uuid,p_guest_name text)
returns jsonb language plpgsql security definer set search_path=''
as $function$
declare
  v_name text:=pg_catalog.btrim(pg_catalog.regexp_replace(coalesce(p_guest_name,''),'[[:space:]]+',' ','g'));
  v_couple_id uuid; v_couple_name text; v_count integer; v_guest_id uuid; v_guest_name text;
  v_table text; v_seat text; v_checked_in_at timestamptz; v_checked_in_by uuid;
  v_checked_in_by_name text; v_method text; v_already_checked_in boolean:=false;
begin
  if p_door_token is null or pg_catalog.length(v_name)<2 or pg_catalog.length(v_name)>100 then
    return pg_catalog.jsonb_build_object('ok',false,'message','Saisissez votre prénom et votre nom.');
  end if;
  select c.id,c.couple_name into v_couple_id,v_couple_name from public.couples c where c.door_checkin_token=p_door_token;
  if v_couple_id is null then return pg_catalog.jsonb_build_object('ok',false,'message','Ce QR code d’accueil est invalide. Adressez-vous au protocole.'); end if;
  select pg_catalog.count(*)::integer into v_count from public.guests g where g.couple_id=v_couple_id
    and pg_catalog.lower(pg_catalog.btrim(pg_catalog.regexp_replace(g.full_name,'[[:space:]]+',' ','g')))=pg_catalog.lower(v_name);
  if v_count=0 then return pg_catalog.jsonb_build_object('ok',false,'message','Invitation introuvable. Vérifiez l’orthographe ou adressez-vous au protocole.'); end if;
  if v_count>1 then return pg_catalog.jsonb_build_object('ok',false,'ambiguous',true,'message','Plusieurs invités portent ce nom. Le protocole doit confirmer votre identité.'); end if;
  select g.id,g.full_name,g.table_number,g.seat_number,g.checked_in_at,g.checked_in_by,g.checked_in_by_name,g.checked_in_method
  into v_guest_id,v_guest_name,v_table,v_seat,v_checked_in_at,v_checked_in_by,v_checked_in_by_name,v_method
  from public.guests g where g.couple_id=v_couple_id
    and pg_catalog.lower(pg_catalog.btrim(pg_catalog.regexp_replace(g.full_name,'[[:space:]]+',' ','g')))=pg_catalog.lower(v_name) for update;
  v_already_checked_in:=v_checked_in_at is not null;
  if not v_already_checked_in then
    update public.guests set checked_in_at=pg_catalog.now(),checked_in_by=null,checked_in_by_name=null,checked_in_method='guest_self'
    where id=v_guest_id returning checked_in_at,checked_in_method into v_checked_in_at,v_method;
    insert into public.guest_checkin_history(guest_id,couple_id,checked_in_at,method,checked_in_by,checked_in_by_role,checked_in_by_name)
    values(v_guest_id,v_couple_id,v_checked_in_at,'guest_self',null,'guest',null);
  end if;
  return pg_catalog.jsonb_build_object('ok',true,'guest_name',v_guest_name,'couple_name',v_couple_name,
    'table_number',v_table,'seat_number',v_seat,'table_assigned',v_table is not null and pg_catalog.btrim(v_table)<>'',
    'already_checked_in',v_already_checked_in,'checked_in_at',v_checked_in_at,'checkin_method',coalesce(v_method,'guest_self'),
    'checked_in_by_name',v_checked_in_by_name,
    'message',case when v_table is null or pg_catalog.btrim(v_table)='' then 'Votre arrivée est enregistrée. Veuillez contacter le protocole pour votre placement.'
    else 'Votre arrivée est confirmée. Voici votre placement.' end);
end;
$function$;
