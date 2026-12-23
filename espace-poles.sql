-- Espace pôles : équipe visible par tous ses membres, gestion par les responsables, commentaires du Bureau,
-- projets et tâches liées à un événement ou une conférence, notifications, droits de suppression.
-- À lancer après notifications.sql.
-- À lancer une fois dans Supabase (SQL Editor, New query, Run). Peut être relancé sans risque.

begin;

-- 1. Les membres d'un pôle voient toute leur équipe (nom et rôle seulement, jamais les e-mails).
--    role est vide pour une personne hors du pôle qui a écrit un commentaire ou à qui une tâche est confiée
--    (par exemple un membre du Bureau), pour que son nom s'affiche quand même.
create or replace function public.somun_pole_people(p_pole text)
returns table(user_id uuid, role text, prenom text, nom text)
language sql stable security definer set search_path = '' as $$
  with people as (
    select pm.user_id from public.pole_members pm where pm.pole_id = p_pole
    union
    select tk.assigned_to from public.tasks tk where tk.pole_id = p_pole and tk.assigned_to is not null
    union
    select c.author_id from public.pole_task_comments c join public.tasks tk on tk.id = c.task_id where tk.pole_id = p_pole
  )
  select p.id, pm.role, p.prenom, p.nom
  from people x
  join public.profiles p on p.id = x.user_id
  left join public.pole_members pm on pm.user_id = x.user_id and pm.pole_id = p_pole
  where (select public.is_bureau()) or (select public.is_pole_member(p_pole))
  order by (pm.role = 'lead') desc nulls last, p.prenom, p.nom;
$$;
revoke all on function public.somun_pole_people(text) from public, anon;
grant execute on function public.somun_pole_people(text) to authenticated;

-- 2. Les responsables ajoutent et retirent les membres de leur propre pôle.
--    Nommer ou retirer un responsable reste réservé au Bureau (règle pm_write, inchangée).
drop policy if exists pm_lead_insert on public.pole_members;
create policy pm_lead_insert on public.pole_members for insert to authenticated
  with check (role = 'member' and (select public.is_pole_lead(pole_id)));
drop policy if exists pm_lead_delete on public.pole_members;
create policy pm_lead_delete on public.pole_members for delete to authenticated
  using (role = 'member' and (select public.is_pole_lead(pole_id)));

-- 3. Le Bureau peut commenter les tâches de tous les pôles, même sans en être membre.
drop policy if exists ptc_bureau_insert on public.pole_task_comments;
create policy ptc_bureau_insert on public.pole_task_comments for insert to authenticated
  with check (author_id = (select auth.uid()) and (select public.is_bureau()));

-- 4. Projets d'un pôle, et rattachement d'une tâche à UN événement, UNE conférence ou UN projet (ou à rien)
create table if not exists public.pole_projects (
  id         uuid primary key default gen_random_uuid(),
  pole_id    text not null references public.poles(id) on delete cascade,
  name       text not null check (char_length(btrim(name)) between 1 and 80),
  created_by uuid default auth.uid() references public.profiles(id) on delete set null,
  created_at timestamptz not null default now(),
  unique (id, pole_id)
);
create index if not exists pole_projects_pole_idx on public.pole_projects (pole_id);
alter table public.pole_projects enable row level security;
revoke all on public.pole_projects from anon, authenticated;
grant select, insert, delete on public.pole_projects to authenticated;
drop policy if exists pp_select on public.pole_projects;
create policy pp_select on public.pole_projects for select to authenticated
  using ((select public.is_bureau()) or public.is_pole_member(pole_id));
drop policy if exists pp_insert on public.pole_projects;
create policy pp_insert on public.pole_projects for insert to authenticated
  with check (created_by = (select auth.uid()) and ((select public.is_bureau()) or public.is_pole_member(pole_id)));
drop policy if exists pp_delete on public.pole_projects;
create policy pp_delete on public.pole_projects for delete to authenticated
  using ((select public.is_bureau()) or public.is_pole_lead(pole_id)
         or (created_by = (select auth.uid()) and public.is_pole_member(pole_id)));

alter table public.tasks
  add column if not exists event_id      bigint references public.events(id) on delete set null,
  add column if not exists conference_id uuid references public.conferences(id) on delete set null,
  add column if not exists project_id    uuid;
do $$ begin
  -- le projet doit appartenir au même pôle ; le supprimer garde ses tâches
  alter table public.tasks add constraint tasks_project_fkey foreign key (project_id, pole_id)
    references public.pole_projects (id, pole_id) on delete set null (project_id);
exception when duplicate_object then null; end $$;
do $$ begin
  alter table public.tasks add constraint tasks_one_link_chk check (num_nonnulls(event_id, conference_id, project_id) <= 1);
exception when duplicate_object then null; end $$;
create index if not exists tasks_pole_idx       on public.tasks (pole_id);
create index if not exists tasks_assigned_idx   on public.tasks (assigned_to);
create index if not exists tasks_event_idx      on public.tasks (event_id);
create index if not exists tasks_conference_idx on public.tasks (conference_id);
create index if not exists tasks_project_idx    on public.tasks (project_id, pole_id);

-- 5. Suppression d'une tâche : Bureau, responsables du pôle, ou son auteur·rice.
--    Lire, créer et modifier restent ouverts à tout le pôle.
drop policy if exists tasks_all on public.tasks;
drop policy if exists pole_members_manage_tasks on public.tasks;
drop policy if exists tasks_select on public.tasks;
create policy tasks_select on public.tasks for select to authenticated
  using ((select public.is_bureau()) or public.is_pole_member(pole_id));
drop policy if exists tasks_insert on public.tasks;
create policy tasks_insert on public.tasks for insert to authenticated
  with check ((select public.is_bureau()) or public.is_pole_member(pole_id));
drop policy if exists tasks_update on public.tasks;
create policy tasks_update on public.tasks for update to authenticated
  using ((select public.is_bureau()) or public.is_pole_member(pole_id))
  with check ((select public.is_bureau()) or public.is_pole_member(pole_id));
drop policy if exists tasks_delete on public.tasks;
create policy tasks_delete on public.tasks for delete to authenticated
  using ((select public.is_bureau()) or public.is_pole_lead(pole_id)
         or (created_by = (select auth.uid()) and public.is_pole_member(pole_id)));

create or replace function private.somun_in_pole(uid uuid, p_pole text) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.pole_members where user_id = uid and pole_id = p_pole)
      or exists (select 1 from public.profiles where id = uid and role = 'bureau');
$$;
revoke all on function private.somun_in_pole(uuid, text) from public, anon, authenticated;

-- L'auteur·rice est rempli par la base et ne peut pas être changé ; une tâche se confie à quelqu'un du pôle ou du Bureau.
create or replace function private.somun_task_guard() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if tg_op = 'INSERT' then
    new.created_by := coalesce((select auth.uid()), new.created_by);
  elsif new.created_by is distinct from old.created_by and new.created_by is not null then
    new.created_by := old.created_by;
  end if;
  if new.assigned_to is not null and (tg_op = 'INSERT' or new.assigned_to is distinct from old.assigned_to)
     and not private.somun_in_pole(new.assigned_to, new.pole_id) then
    raise exception 'Cette personne ne fait pas partie du pôle';
  end if;
  return new;
end $$;
drop trigger if exists somun_task_guard on public.tasks;
create trigger somun_task_guard before insert or update on public.tasks
  for each row execute function private.somun_task_guard();

-- 6. Notifications : tâche confiée, et commentaire sur une tâche confiée ou créée par soi
create or replace function private.somun_my_name() returns text
language sql stable security definer set search_path = '' as $$
  select nullif(btrim(coalesce(p.prenom,'') || ' ' || coalesce(p.nom,'')), '') from public.profiles p where p.id = (select auth.uid());
$$;
revoke all on function private.somun_my_name() from public, anon, authenticated;

create or replace function private.somun_nf_tasks() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if new.assigned_to is not null and new.status <> 'done'
     and (tg_op = 'INSERT' or new.assigned_to is distinct from old.assigned_to) then
    perform private.somun_notify(new.assigned_to, 'task_assigned', jsonb_build_object('task', new.id, 'title', new.title,
      'due', new.due_date, 'from', private.somun_my_name(), 'pole', (select name_fr from public.poles where id = new.pole_id)), 'pole-' || new.pole_id);
  end if;
  return new;
end $$;
drop trigger if exists nf_tasks on public.tasks;
create trigger nf_tasks after insert or update on public.tasks for each row execute function private.somun_nf_tasks();

create or replace function private.somun_nf_task_comments() returns trigger
language plpgsql security definer set search_path = '' as $$
declare tk record; u uuid;
begin
  select id, title, pole_id, assigned_to, created_by into tk from public.tasks where id = new.task_id;
  for u in select distinct x from unnest(array[tk.assigned_to, tk.created_by]) x where x is not null and x <> new.author_id loop
    if private.somun_in_pole(u, tk.pole_id) then
      perform private.somun_notify(u, 'task_comment', jsonb_build_object('task', tk.id, 'title', tk.title,
        'from', private.somun_my_name(), 'excerpt', left(new.content, 140)), 'pole-' || tk.pole_id);
    end if;
  end loop;
  return new;
end $$;
drop trigger if exists nf_task_comments on public.pole_task_comments;
create trigger nf_task_comments after insert on public.pole_task_comments for each row execute function private.somun_nf_task_comments();

commit;
