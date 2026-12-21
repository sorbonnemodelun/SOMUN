-- Ajouter un membre à un événement sans qu'il se soit inscrit (Bureau, ou respo Training pour un training).
-- La personne est inscrite et confirmée directement, et reçoit une notification « Tu es sélectionné·e ».
-- À lancer après notifications.sql (SQL Editor, New query, Run). Peut être relancé.

create or replace function public.somun_add_participant(eid bigint, uid uuid)
returns void language plpgsql security definer set search_path = '' as $$
begin
  if not ((select private.somun_is_bureau_v2())
          or ((select public.is_training_lead()) and exists (select 1 from public.events e where e.id = eid and e.type = 'Training'))) then
    raise exception 'Non autorisé';
  end if;
  insert into public.registrations (event_id, user_id, status)
  values (eid, uid, 'confirmed')
  on conflict (user_id, event_id) do update set status = 'confirmed';
end;
$$;
revoke all on function public.somun_add_participant(bigint, uuid) from public, anon;
grant execute on function public.somun_add_participant(bigint, uuid) to authenticated;

-- Notification aussi quand l'inscription est créée directement confirmée par quelqu'un d'autre
create or replace function private.somun_nf_registrations() returns trigger
language plpgsql security definer set search_path = '' as $$
declare ev record;
begin
  select id, title, type into ev from public.events where id = new.event_id;
  if new.status = 'confirmed' and (tg_op = 'INSERT' or old.status is distinct from 'confirmed') then
    perform private.somun_notify(new.user_id, 'selected', jsonb_build_object('title', ev.title, 'type', ev.type), 'event-' || ev.id);
  end if;
  if tg_op = 'UPDATE'
     and (new.assign_role, new.assign_country, new.assign_committee) is distinct from (old.assign_role, old.assign_country, old.assign_committee)
     and (new.assign_role is not null or new.assign_country is not null) then
    perform private.somun_notify(new.user_id, 'assignment', jsonb_build_object('title', ev.title, 'role', new.assign_role,
      'country', new.assign_country, 'committee', new.assign_committee), 'event-' || ev.id);
  end if;
  return new;
end $$;
drop trigger if exists nf_registrations on public.registrations;
create trigger nf_registrations after insert or update on public.registrations for each row execute function private.somun_nf_registrations();
