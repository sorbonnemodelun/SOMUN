-- Espace notifications : le site crée tout seul une notification personnelle quand
--  - tu es sélectionné·e (activité confirmée, ou ajouté·e à une délégation de conférence)
--  - tu reçois une attribution (pays / chair d'un training, attribution ou rôle de head delegate en conférence)
--  - tu reçois un message (fil de questions) ou une annonce de ta délégation
-- Les nouveaux événements de l'agenda sont signalés par le site lui-même (pas de ligne en base).
-- À lancer une fois dans Supabase (SQL Editor, New query, Run). Peut être relancé.

create table if not exists public.notifications (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid not null references auth.users(id) on delete cascade,
  kind       text not null,
  data       jsonb not null default '{}'::jsonb,
  link       text,
  created_at timestamptz not null default now(),
  read_at    timestamptz
);
create index if not exists notifications_user_idx on public.notifications (user_id, created_at desc);
alter table public.notifications enable row level security;

drop policy if exists nf_read on public.notifications;
create policy nf_read on public.notifications for select to authenticated using (user_id = (select auth.uid()));
drop policy if exists nf_mark on public.notifications;
create policy nf_mark on public.notifications for update to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));
drop policy if exists nf_del on public.notifications;
create policy nf_del on public.notifications for delete to authenticated using (user_id = (select auth.uid()));
revoke all on public.notifications from anon, authenticated;
grant select, delete on public.notifications to authenticated;
grant update (read_at) on public.notifications to authenticated;

create or replace function private.somun_notify(uid uuid, p_kind text, p_data jsonb, p_link text)
returns void language sql security definer set search_path = '' as $$
  insert into public.notifications (user_id, kind, data, link)
  select uid, p_kind, coalesce(p_data,'{}'::jsonb), p_link
  where uid is not null and uid is distinct from (select auth.uid());   -- pas de notif pour sa propre action
$$;
revoke all on function private.somun_notify(uuid, text, jsonb, text) from public, anon, authenticated;

-- 1. Activités : sélection et attribution
create or replace function private.somun_nf_registrations() returns trigger
language plpgsql security definer set search_path = '' as $$
declare ev record;
begin
  select id, title, type into ev from public.events where id = new.event_id;
  if new.status = 'confirmed' and old.status is distinct from 'confirmed' then
    perform private.somun_notify(new.user_id, 'selected', jsonb_build_object('title', ev.title, 'type', ev.type), 'event-' || ev.id);
  end if;
  if (new.assign_role, new.assign_country, new.assign_committee) is distinct from (old.assign_role, old.assign_country, old.assign_committee)
     and (new.assign_role is not null or new.assign_country is not null) then
    perform private.somun_notify(new.user_id, 'assignment', jsonb_build_object('title', ev.title, 'role', new.assign_role,
      'country', new.assign_country, 'committee', new.assign_committee), 'event-' || ev.id);
  end if;
  return new;
end $$;
drop trigger if exists nf_registrations on public.registrations;
create trigger nf_registrations after update on public.registrations for each row execute function private.somun_nf_registrations();

-- 2. Conférences : sélection, attribution, head delegate
create or replace function private.somun_nf_delegates() returns trigger
language plpgsql security definer set search_path = '' as $$
declare cn text;
begin
  select coalesce(name, title) into cn from public.conferences where id = new.conference_id;
  if tg_op = 'INSERT' then
    perform private.somun_notify(new.user_id, 'conf_selected', jsonb_build_object('conf', cn), 'conferences');
    return new;
  end if;
  if new.assignment is distinct from old.assignment and coalesce(new.assignment,'') <> '' then
    perform private.somun_notify(new.user_id, 'conf_assignment', jsonb_build_object('conf', cn, 'assignment', new.assignment), 'conferences');
  end if;
  if coalesce(new.is_head,false) and not coalesce(old.is_head,false) then
    perform private.somun_notify(new.user_id, 'conf_head', jsonb_build_object('conf', cn), 'conferences');
  end if;
  return new;
end $$;
drop trigger if exists nf_delegates on public.conference_delegates;
create trigger nf_delegates after insert or update on public.conference_delegates for each row execute function private.somun_nf_delegates();

-- 3. Messages : réponse dans ton fil (ou question d'un·e délégué·e pour les head delegates)
create or replace function private.somun_nf_messages() returns trigger
language plpgsql security definer set search_path = '' as $$
declare cn text; h record;
begin
  select coalesce(name, title) into cn from public.conferences where id = new.conference_id;
  if new.author_id is distinct from new.delegate_id then
    perform private.somun_notify(new.delegate_id, 'message', jsonb_build_object('conf', cn, 'from', new.author_name, 'excerpt', left(new.body, 140)), 'conferences');
  else
    for h in select user_id from public.conference_delegates where conference_id = new.conference_id and is_head and user_id <> new.author_id loop
      perform private.somun_notify(h.user_id, 'message_head', jsonb_build_object('conf', cn, 'from', new.author_name, 'excerpt', left(new.body, 140)), 'conferences');
    end loop;
  end if;
  return new;
end $$;
drop trigger if exists nf_messages on public.conference_messages;
create trigger nf_messages after insert on public.conference_messages for each row execute function private.somun_nf_messages();

-- 4. Annonces de la délégation
create or replace function private.somun_nf_announcements() returns trigger
language plpgsql security definer set search_path = '' as $$
declare cn text; d record;
begin
  select coalesce(name, title) into cn from public.conferences where id = new.conference_id;
  for d in select user_id from public.conference_delegates where conference_id = new.conference_id loop
    perform private.somun_notify(d.user_id, 'announcement', jsonb_build_object('conf', cn, 'from', new.author_name, 'excerpt', left(new.body, 140)), 'conferences');
  end loop;
  return new;
end $$;
drop trigger if exists nf_announcements on public.conference_announcements;
create trigger nf_announcements after insert on public.conference_announcements for each row execute function private.somun_nf_announcements();

-- Ménage : on garde 6 mois de notifications
delete from public.notifications where created_at < now() - interval '6 months';
