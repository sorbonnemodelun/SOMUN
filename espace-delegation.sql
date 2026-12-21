-- =====================================================================
-- ESPACE DÉLÉGATION (somun.fr, onglet Conférences)
-- Annonces, paiement (RIB, montant, statut), groupe WhatsApp, head delegate et questions.
-- À lancer une seule fois dans Supabase (SQL Editor, New query, Run). Peut être relancé sans risque.
-- Qui peut faire quoi :
--   - Bureau : tout (annonces, statuts de paiement, head delegate, réponses).
--   - Head delegate d'une conférence : publie des annonces et lit/répond aux questions de sa délégation.
--   - Délégué·e : lit les annonces de sa conférence, voit son propre paiement, écrit dans son propre fil.
-- =====================================================================

-- 1. Délégués : rôle de head delegate et suivi du paiement (montant propre à chacun, reçu, statut)
alter table public.conference_delegates
  add column if not exists is_head boolean not null default false,
  add column if not exists amount_due numeric(8,2),                -- vide = montant de la conférence
  add column if not exists payment_status text not null default 'due',
  add column if not exists payment_declared_at timestamptz,
  add column if not exists pay_skip jsonb not null default '[]'::jsonb,   -- postes de la grille non compris (ex. logement)
  add column if not exists pay_adjust numeric(8,2),                       -- ajustement (+/-) : bourse, réduction, supplément
  add column if not exists pay_adjust_note text,
  add column if not exists amount_paid numeric(8,2);                      -- somme déjà reçue par la trésorerie
do $$ begin
  alter table public.conference_delegates
    add constraint conference_delegates_payment_status_chk check (payment_status in ('due','pending','validated'));
exception when duplicate_object then null; end $$;

-- 2. Infos réservées aux délégués : WhatsApp et paiement (lisibles seulement par la délégation et le Bureau)
alter table public.conference_logistics
  add column if not exists whatsapp_url text,
  add column if not exists pay_amount numeric(8,2),
  add column if not exists pay_items jsonb not null default '[]'::jsonb,  -- grille tarifaire : [{k, label, amount}]
  add column if not exists pay_deadline date,
  add column if not exists pay_holder text,
  add column if not exists pay_iban text,
  add column if not exists pay_bic text,
  add column if not exists pay_note text;

-- 3. Fonctions d'aide (security definer pour éviter les boucles entre règles de sécurité)
create or replace function public.cf_is_delegate(p_conf uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from conference_delegates where conference_id = p_conf and user_id = auth.uid());
$$;
create or replace function public.cf_is_head(p_conf uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from conference_delegates where conference_id = p_conf and user_id = auth.uid() and is_head);
$$;
revoke execute on function public.cf_is_delegate(uuid), public.cf_is_head(uuid) from anon, public;
grant execute on function public.cf_is_delegate(uuid), public.cf_is_head(uuid) to authenticated;

-- Nom et rôle de l'auteur, remplis par Supabase (le site ne peut pas les falsifier)
create or replace function public.cf_set_author() returns trigger
language plpgsql security definer set search_path = public as $$
declare conf uuid := new.conference_id;
begin
  new.author_id := auth.uid();
  select nullif(trim(coalesce(p.prenom,'') || ' ' || coalesce(p.nom,'')), '') into new.author_name from profiles p where p.id = auth.uid();
  new.author_role := case when cf_is_bureau() then 'bureau' when cf_is_head(conf) then 'head' else 'delegate' end;
  new.created_at := now();
  return new;
end $$;
revoke execute on function public.cf_set_author() from anon, public;

-- 4. Annonces
create table if not exists public.conference_announcements (
  id uuid primary key default gen_random_uuid(),
  conference_id uuid not null references public.conferences(id) on delete cascade,
  author_id uuid references auth.users(id) on delete set null,
  author_name text,
  author_role text,
  body text not null check (char_length(body) between 1 and 2000),
  pinned boolean not null default false,
  created_at timestamptz not null default now()
);
create index if not exists conference_announcements_conf_idx on public.conference_announcements(conference_id, created_at desc);
alter table public.conference_announcements enable row level security;
drop trigger if exists conference_announcements_author on public.conference_announcements;
create trigger conference_announcements_author before insert on public.conference_announcements
  for each row execute function public.cf_set_author();
drop policy if exists cfa_read on public.conference_announcements;
create policy cfa_read on public.conference_announcements for select to authenticated
  using (cf_is_bureau() or cf_is_delegate(conference_id));
drop policy if exists cfa_insert on public.conference_announcements;
create policy cfa_insert on public.conference_announcements for insert to authenticated
  with check (cf_is_bureau() or cf_is_head(conference_id));
drop policy if exists cfa_update on public.conference_announcements;
create policy cfa_update on public.conference_announcements for update to authenticated
  using (cf_is_bureau() or (author_id = (select auth.uid()) and cf_is_head(conference_id)))
  with check (cf_is_bureau() or (author_id = (select auth.uid()) and cf_is_head(conference_id)));
drop policy if exists cfa_delete on public.conference_announcements;
create policy cfa_delete on public.conference_announcements for delete to authenticated
  using (cf_is_bureau() or (author_id = (select auth.uid()) and cf_is_head(conference_id)));

-- 5. Questions : un fil par délégué·e (delegate_id), partagé avec le Bureau et le head delegate
create table if not exists public.conference_messages (
  id uuid primary key default gen_random_uuid(),
  conference_id uuid not null references public.conferences(id) on delete cascade,
  delegate_id uuid not null references auth.users(id) on delete cascade,
  author_id uuid references auth.users(id) on delete set null,
  author_name text,
  author_role text,
  body text not null check (char_length(body) between 1 and 2000),
  created_at timestamptz not null default now()
);
create index if not exists conference_messages_thread_idx on public.conference_messages(conference_id, delegate_id, created_at);
alter table public.conference_messages enable row level security;
drop trigger if exists conference_messages_author on public.conference_messages;
create trigger conference_messages_author before insert on public.conference_messages
  for each row execute function public.cf_set_author();
drop policy if exists cfm_read on public.conference_messages;
create policy cfm_read on public.conference_messages for select to authenticated
  using (cf_is_bureau() or cf_is_head(conference_id) or (delegate_id = (select auth.uid()) and cf_is_delegate(conference_id)));
drop policy if exists cfm_insert on public.conference_messages;
create policy cfm_insert on public.conference_messages for insert to authenticated
  with check (
    exists (select 1 from public.conference_delegates d where d.conference_id = conference_messages.conference_id and d.user_id = conference_messages.delegate_id)
    and (cf_is_bureau() or cf_is_head(conference_id) or delegate_id = (select auth.uid()))
  );
drop policy if exists cfm_delete on public.conference_messages;
create policy cfm_delete on public.conference_messages for delete to authenticated using (cf_is_bureau());

-- 6. Liste de la délégation (noms, comité/pays, head delegate), visible par ses membres et le Bureau.
--    Ne renvoie ni e-mail ni paiement des autres.
create or replace function public.somun_delegation()
returns table(conference_id uuid, user_id uuid, name text, assignment text, is_head boolean)
language sql stable security definer set search_path = public as $$
  select d.conference_id, d.user_id,
         coalesce(nullif(trim(coalesce(p.prenom,'') || ' ' || coalesce(p.nom,'')), ''), '?') as name,
         d.assignment, d.is_head
  from conference_delegates d
  left join profiles p on p.id = d.user_id
  where cf_is_bureau() or cf_is_delegate(d.conference_id);
$$;
revoke execute on function public.somun_delegation() from anon, public;
grant execute on function public.somun_delegation() to authenticated;

-- 7. « J'ai fait le virement » : le ou la délégué·e passe son propre statut de « à régler » à « en attente »
create or replace function public.cf_declare_payment(p_conference uuid) returns void
language sql security definer set search_path = public as $$
  update conference_delegates
     set payment_status = 'pending', payment_declared_at = now()
   where conference_id = p_conference and user_id = auth.uid() and payment_status = 'due';
$$;
revoke execute on function public.cf_declare_payment(uuid) from anon, public;
grant execute on function public.cf_declare_payment(uuid) to authenticated;

-- 8. La liste des délégués est désormais lue par somun_delegation : rien d'autre à changer dans les règles existantes.
