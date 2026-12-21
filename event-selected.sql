-- Espace des sélectionné·e·s : visites d'ambassade et cafés débats
-- À lancer une fois dans Supabase (SQL Editor, New query, Run). Peut être relancé sans risque.

-- 1. Nouveau type d'activité « Café débat »
alter table public.events drop constraint if exists events_type_check;
alter table public.events add constraint events_type_check
  check (type = any (array['Training','Conférence','Visite','Café débat','Voyage','Soirée']));

-- 2. Infos réservées aux participant·e·s confirmé·e·s
create table if not exists public.event_selected_info (
  event_id      bigint primary key references public.events(id) on delete cascade,
  meeting_place text,
  meeting_time  time,
  whatsapp_url  text,
  essentials    jsonb,           -- liste « à prendre » ; vide = liste conseillée par le site
  notes         text,
  updated_at    timestamptz not null default now(),
  updated_by    uuid default auth.uid()
);
alter table public.event_selected_info enable row level security;

-- inscrit·e confirmé·e à cette activité ?
create or replace function private.somun_is_confirmed(eid bigint)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.registrations r
                 where r.event_id = eid and r.user_id = (select auth.uid()) and r.status = 'confirmed');
$$;
revoke all on function private.somun_is_confirmed(bigint) from public, anon;
grant execute on function private.somun_is_confirmed(bigint) to authenticated;

drop policy if exists esi_read on public.event_selected_info;
create policy esi_read on public.event_selected_info for select to authenticated
  using ((select private.somun_is_bureau_v2()) or (select private.somun_is_re_lead_v2()) or private.somun_is_confirmed(event_id));

drop policy if exists esi_write on public.event_selected_info;
create policy esi_write on public.event_selected_info for all to authenticated
  using ((select private.somun_is_bureau_v2()) or (select private.somun_is_re_lead_v2()))
  with check ((select private.somun_is_bureau_v2()) or (select private.somun_is_re_lead_v2()));

grant select, insert, update, delete on public.event_selected_info to authenticated;
revoke all on public.event_selected_info from anon;

-- 3. Liste des participant·e·s confirmé·e·s (prénom et nom seulement)
create or replace function public.somun_event_participants(eid bigint)
returns table (user_id uuid, name text)
language sql stable security definer set search_path = '' as $$
  select r.user_id, trim(coalesce(p.prenom,'') || ' ' || coalesce(p.nom,'')) as name
  from public.registrations r
  join public.profiles p on p.id = r.user_id
  where r.event_id = eid and r.status = 'confirmed'
    and ((select private.somun_is_bureau_v2()) or (select private.somun_is_re_lead_v2()) or private.somun_is_confirmed(eid))
  order by 2;
$$;
revoke all on function public.somun_event_participants(bigint) from public, anon;
grant execute on function public.somun_event_participants(bigint) to authenticated;
