create or replace function public.find_guest_table_for_door(
  p_couple_id uuid,
  p_guest_name text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_name text := pg_catalog.btrim(pg_catalog.regexp_replace(coalesce(p_guest_name, ''), '\s+', ' ', 'g'));
  v_count integer;
  v_guest_name text;
  v_table text;
  v_couple_name text;
begin
  if p_couple_id is null or pg_catalog.length(v_name) < 2 or pg_catalog.length(v_name) > 100 then
    return pg_catalog.jsonb_build_object('ok', false, 'message', 'Saisissez votre prénom et votre nom.');
  end if;

  select pg_catalog.count(*)::integer,
         pg_catalog.max(g.full_name),
         pg_catalog.max(g.table_number)
    into v_count, v_guest_name, v_table
  from public.guests as g
  where g.couple_id = p_couple_id
    and pg_catalog.lower(pg_catalog.btrim(pg_catalog.regexp_replace(g.full_name, '\s+', ' ', 'g'))) = pg_catalog.lower(v_name);

  if v_count = 0 then
    return pg_catalog.jsonb_build_object('ok', false, 'message', 'Aucune invitation trouvée avec ce prénom et ce nom. Vérifiez l’orthographe ou adressez-vous au protocole.');
  end if;

  if v_count > 1 then
    return pg_catalog.jsonb_build_object('ok', false, 'ambiguous', true, 'message', 'Plusieurs invités portent ce même nom. Présentez-vous au protocole pour confirmer votre identité.');
  end if;

  select c.couple_name into v_couple_name
  from public.couples as c
  where c.id = p_couple_id;

  return pg_catalog.jsonb_build_object(
    'ok', true,
    'guest_name', v_guest_name,
    'couple_name', v_couple_name,
    'table_number', v_table,
    'table_assigned', v_table is not null and pg_catalog.btrim(v_table) <> ''
  );
end;
$function$;

revoke all on function public.find_guest_table_for_door(uuid, text) from public;
grant execute on function public.find_guest_table_for_door(uuid, text) to anon, authenticated;
