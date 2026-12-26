-- Relie chaque fiche de respo (page Bureau) au compte du respo, pour qu'il puisse modifier sa bio lui-même.
-- À lancer une fois dans Supabase : SQL Editor, New query, coller, Run. Peut être relancé sans risque.
-- Une fiche n'est reliée que si elle n'a encore aucun compte et que le pôle, le prénom et le nom
-- correspondent (sans tenir compte des accents ni des majuscules).

create or replace function private.somun_nom_simple(p text)
returns text language sql immutable set search_path to '' as $$
  select btrim(regexp_replace(
    translate(lower(coalesce(p, '')), 'àáâãäåçèéêëìíîïñòóôõöùúûüýÿ', 'aaaaaaceeeeiiiinooooouuuuyy'),
    '[^a-z]+', ' ', 'g'))
$$;

create or replace function private.somun_relier_fiche_respo(p_user uuid, p_pole text)
returns void language sql security definer set search_path to '' as $$
  update public.pole_leads l
     set user_id = p_user
   where l.id = (
     select c.id
       from public.pole_leads c
       join public.profiles p on p.id = p_user
      where c.user_id is null
        and c.pole_id = p_pole
        and private.somun_nom_simple(c.name) <> ''
        and private.somun_nom_simple(c.name) = private.somun_nom_simple(coalesce(p.prenom, '') || ' ' || coalesce(p.nom, ''))
      order by c.id limit 1)
     and not exists (select 1 from public.pole_leads x where x.user_id = p_user);
$$;
revoke all on function private.somun_relier_fiche_respo(uuid, text) from public, anon, authenticated;

create or replace function private.somun_respo_nomme()
returns trigger language plpgsql security definer set search_path to '' as $$
begin
  perform private.somun_relier_fiche_respo(new.user_id, new.pole_id);
  return null;
end;
$$;
revoke all on function private.somun_respo_nomme() from public, anon, authenticated;

-- Dès que le Bureau nomme un respo, sa fiche est reliée à son compte
drop trigger if exists somun_respo_nomme on public.pole_members;
create trigger somun_respo_nomme
  after insert or update of role on public.pole_members
  for each row when (new.role = 'lead')
  execute function private.somun_respo_nomme();

-- Respos déjà nommés
select private.somun_relier_fiche_respo(user_id, pole_id) from public.pole_members where role = 'lead';

-- Résultat : chaque fiche et son compte
select l.name as fiche, coalesce(p.prenom || ' ' || p.nom, 'aucun compte relié') as compte
  from public.pole_leads l left join public.profiles p on p.id = l.user_id order by l.name;
