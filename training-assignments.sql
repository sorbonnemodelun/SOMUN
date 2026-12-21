-- Trainings : attribution chair / pays pour chaque participant·e, et espace des participant·e·s
-- À lancer une fois dans Supabase (SQL Editor, New query, Run), après event-selected.sql. Peut être relancé.

-- 1. Attribution sur l'inscription
alter table public.registrations add column if not exists assign_role text;
alter table public.registrations add column if not exists assign_country text;   -- code ISO (FR, BR…) ou texte libre
alter table public.registrations add column if not exists assign_committee text;
alter table public.registrations drop constraint if exists registrations_assign_role_check;
alter table public.registrations add constraint registrations_assign_role_check
  check (assign_role is null or assign_role in ('chair','delegate'));

-- 2. Respos Training : lecture et modification de l'espace des trainings
drop policy if exists esi_read on public.event_selected_info;
create policy esi_read on public.event_selected_info for select to authenticated
  using ((select private.somun_is_bureau_v2()) or (select private.somun_is_re_lead_v2())
         or (select public.is_training_lead()) or private.somun_is_confirmed(event_id));

drop policy if exists esi_write_training on public.event_selected_info;
create policy esi_write_training on public.event_selected_info for all to authenticated
  using ((select public.is_training_lead()) and exists (select 1 from public.events e where e.id = event_id and e.type = 'Training'))
  with check ((select public.is_training_lead()) and exists (select 1 from public.events e where e.id = event_id and e.type = 'Training'));

-- 3. Liste des participant·e·s avec leur attribution (le type de retour change : on recrée la fonction)
drop function if exists public.somun_event_participants(bigint);
create function public.somun_event_participants(eid bigint)
returns table (user_id uuid, name text, assign_role text, assign_country text, assign_committee text)
language sql stable security definer set search_path = '' as $$
  select r.user_id, trim(coalesce(p.prenom,'') || ' ' || coalesce(p.nom,'')), r.assign_role, r.assign_country, r.assign_committee
  from public.registrations r join public.profiles p on p.id = r.user_id
  where r.event_id = eid and r.status = 'confirmed'
    and ((select private.somun_is_bureau_v2()) or (select private.somun_is_re_lead_v2())
         or (select public.is_training_lead()) or private.somun_is_confirmed(eid))
  order by 2;
$$;
revoke all on function public.somun_event_participants(bigint) from public, anon;
grant execute on function public.somun_event_participants(bigint) to authenticated;

-- 4. Attribuer (Bureau, ou respo Training pour un training)
create or replace function public.somun_set_assignment(eid bigint, uid uuid, p_role text, p_country text, p_committee text)
returns void language plpgsql security definer set search_path = '' as $$
begin
  if not ((select private.somun_is_bureau_v2())
          or ((select public.is_training_lead()) and exists (select 1 from public.events e where e.id = eid and e.type = 'Training'))) then
    raise exception 'Non autorisé';
  end if;
  update public.registrations
     set assign_role = nullif(p_role,''), assign_country = nullif(left(p_country,80),''), assign_committee = nullif(left(p_committee,120),'')
   where event_id = eid and user_id = uid;
end;
$$;
revoke all on function public.somun_set_assignment(bigint, uuid, text, text, text) from public, anon;
grant execute on function public.somun_set_assignment(bigint, uuid, text, text, text) to authenticated;
