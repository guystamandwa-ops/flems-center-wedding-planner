create or replace function public.get_employee_assigned_guests()
returns jsonb language plpgsql security definer set search_path='public','pg_temp'
as $function$
declare v_result jsonb;
begin
  if auth.uid() is null or public.get_my_role()<>'employee' then raise exception 'Accès réservé aux employés connectés'; end if;
  select coalesce(jsonb_agg(jsonb_build_object(
    'token',g.invitation_token,'name',g.full_name,'rsvp',g.rsvp,'tableNumber',g.table_number,
    'checkedInAt',g.checked_in_at,'checkinMethod',g.checked_in_method,'checkedInByName',g.checked_in_by_name,
    'coupleId',c.id,'coupleName',c.couple_name
  ) order by c.couple_name,g.full_name),'[]'::jsonb)
  into v_result from public.guests g join public.couples c on c.id=g.couple_id
  where exists(select 1 from public.tasks t where t.couple_id=c.id and t.assigned_to=auth.uid());
  return v_result;
end;
$function$;

create or replace function public.get_employee_assigned_wedding_info()
returns jsonb language plpgsql security definer set search_path='public','pg_temp'
as $function$
declare v_result jsonb;
begin
  if auth.uid() is null or public.get_my_role()<>'employee' then raise exception 'Accès réservé aux employés connectés'; end if;
  select coalesce(jsonb_agg(jsonb_build_object(
    'couple',jsonb_build_object('id',c.id,'couple_name',c.couple_name,'wedding_date',c.wedding_date,'venue',c.venue,'theme_color',c.theme_color),
    'guests',coalesce((select jsonb_agg(jsonb_build_object(
      'token',g.invitation_token,'name',g.full_name,'rsvp',g.rsvp,'tableNumber',g.table_number,
      'checkedInAt',g.checked_in_at,'checkinMethod',g.checked_in_method,'checkedInByName',g.checked_in_by_name
    ) order by g.full_name) from public.guests g where g.couple_id=c.id),'[]'::jsonb),
    'tasks',coalesce((select jsonb_agg(jsonb_build_object('title',t.title,'due_date',t.due_date,'is_done',t.is_done,'assigned_to',t.assigned_to) order by t.due_date nulls last,t.title) from public.tasks t where t.couple_id=c.id),'[]'::jsonb),
    'budget',(select jsonb_build_object('currency',b.currency,'planned_amount',b.planned_amount) from public.budgets b where b.couple_id=c.id limit 1),
    'expenses',coalesce((select jsonb_agg(jsonb_build_object('description',e.description,'amount',e.amount,'spent_at',e.spent_at) order by e.spent_at) from public.expenses e join public.budgets b on b.id=e.budget_id where b.couple_id=c.id),'[]'::jsonb),
    'events',coalesce((select jsonb_agg(jsonb_build_object('title',ev.title,'event_date',ev.event_date,'event_time',ev.event_time,'location',ev.location,'reminder',ev.reminder) order by ev.event_date) from public.calendar_events ev where ev.couple_id=c.id),'[]'::jsonb),
    'beverages',coalesce((select jsonb_agg(jsonb_build_object('name',bo.name) order by bo.name) from public.beverage_options bo where bo.couple_id=c.id and bo.active=true),'[]'::jsonb)
  ) order by c.couple_name),'[]'::jsonb)
  into v_result from public.couples c
  where exists(select 1 from public.tasks t where t.couple_id=c.id and t.assigned_to=auth.uid());
  return v_result;
end;
$function$;
