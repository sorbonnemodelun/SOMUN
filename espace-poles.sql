-- Espace pôles : équipe visible par tous ses membres, gestion par les responsables, commentaires du Bureau.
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

commit;
