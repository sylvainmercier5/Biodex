-- ============================================================================
-- BioDex — Fiabilité (v2.22)
-- ============================================================================
-- 1. Limite quotidienne d'identifications PAR PERSONNE (en plus du budget mensuel
--    commun) : public.identifications_jour + compter_identification(p_max).
--    Appelée par la fonction Netlify « identifier » avec le jeton de la personne :
--    auth.uid() prouve QUI demande, personne ne peut gonfler le compteur d'un autre.
--    Les admins ne sont pas limités.
-- 2. Surveillance : public.etat_services (lisible par tous, pour la page d'état)
--    et public.incidents (privé). noter_etat() n'est appelable qu'avec la clé de
--    service (fonction Netlify « surveiller », toutes les 10 min). Une panne n'est
--    déclarée qu'après 2 échecs d'affilée ; chaque panne et chaque retour crée un
--    incident, qui prévient les admins par notification push (fonction « notifier »).
-- 3. Sauvegardes : bucket privé « sauvegardes » (export nocturne des tables).
-- ============================================================================

-- ---------- 1. Limite quotidienne ----------
create table public.identifications_jour (
  owner_id uuid not null references auth.users(id) on delete cascade,
  jour date not null,
  n int not null default 0,
  primary key (owner_id, jour)
);
alter table public.identifications_jour enable row level security;
revoke all on public.identifications_jour from public, anon, authenticated;

create or replace function public.compter_identification(p_max int)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  moi uuid := auth.uid();
  aujourdhui date := (now() at time zone 'Europe/Paris')::date;
  v_n int;
begin
  if moi is null then return jsonb_build_object('autorise', false, 'raison', 'identite'); end if;
  if exists (select 1 from public.admins a where a.email = (auth.jwt() ->> 'email')) then
    return jsonb_build_object('autorise', true, 'illimite', true);
  end if;
  insert into public.identifications_jour as i (owner_id, jour, n) values (moi, aujourdhui, 1)
  on conflict (owner_id, jour) do update set n = i.n + 1
  returning i.n into v_n;
  if v_n > greatest(p_max, 1) then
    update public.identifications_jour set n = n - 1 where owner_id = moi and jour = aujourdhui;
    return jsonb_build_object('autorise', false, 'raison', 'limite', 'n', v_n - 1, 'max', p_max);
  end if;
  return jsonb_build_object('autorise', true, 'n', v_n, 'max', p_max);
end;
$$;
revoke all on function public.compter_identification(int) from public, anon;
grant execute on function public.compter_identification(int) to authenticated;

-- ---------- 2. Surveillance ----------
create table public.etat_services (
  service text primary key check (char_length(service) <= 40),
  ok boolean not null,
  detail text check (detail is null or char_length(detail) <= 300),
  echecs int not null default 0,
  en_panne boolean not null default false,
  depuis timestamptz not null default now(),   -- début de l'état actuel (ok ou panne)
  verifie timestamptz not null default now()
);
alter table public.etat_services enable row level security;
revoke all on public.etat_services from public, anon, authenticated;
grant select on public.etat_services to anon, authenticated;
create policy etat_services_lecture on public.etat_services for select to anon, authenticated using (true);

create table public.incidents (
  id bigint generated always as identity primary key,
  cree timestamptz not null default now(),
  service text not null,
  panne boolean not null,          -- true : début de panne ; false : retour à la normale
  texte text not null check (char_length(texte) <= 300)
);
alter table public.incidents enable row level security;
revoke all on public.incidents from public, anon, authenticated;

create or replace function public.noter_etat(p_service text, p_ok boolean, p_detail text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare e public.etat_services;
begin
  insert into public.etat_services (service, ok, detail) values (p_service, p_ok, left(p_detail, 300))
  on conflict (service) do nothing;
  select * into e from public.etat_services where service = p_service for update;

  if p_ok then
    if e.en_panne then
      insert into public.incidents (service, panne, texte)
      values (p_service, false, left(p_service || ' remarche (panne depuis ' ||
        to_char(e.depuis at time zone 'Europe/Paris', 'DD/MM HH24:MI') || ')', 300));
    end if;
    update public.etat_services set ok = true, detail = left(p_detail, 300), echecs = 0,
      en_panne = false, depuis = case when e.en_panne or not e.ok then now() else e.depuis end, verifie = now()
    where service = p_service;
  else
    update public.etat_services set ok = false, detail = left(p_detail, 300), echecs = e.echecs + 1,
      en_panne = e.en_panne or e.echecs + 1 >= 2,
      depuis = case when e.ok then now() else e.depuis end, verifie = now()
    where service = p_service;
    if not e.en_panne and e.echecs + 1 >= 2 then
      insert into public.incidents (service, panne, texte)
      values (p_service, true, left(p_service || ' ne répond plus : ' || coalesce(p_detail, '?'), 300));
    end if;
  end if;
  -- Petit ménage : vieux compteurs et vieux incidents.
  delete from public.identifications_jour where jour < (now() at time zone 'Europe/Paris')::date - 30;
  delete from public.incidents where cree < now() - interval '180 days';
  return jsonb_build_object('ok', true);
end;
$$;
revoke all on function public.noter_etat(text, boolean, text) from public, anon, authenticated;
grant execute on function public.noter_etat(text, boolean, text) to service_role;

create trigger bd_push_incidents after insert on public.incidents
  for each row execute function public.bd_push_prevenir();

-- ---------- 3. Sauvegardes ----------
insert into storage.buckets (id, name, public) values ('sauvegardes', 'sauvegardes', false)
on conflict (id) do nothing;
-- Aucune politique : seule la clé de service y lit et écrit.

-- ---------- Ajouts (même jour) ----------
-- Identités des admins (pour leur envoyer les alertes push), clé de service seulement.
create or replace function public.admins_ids()
returns setof uuid language sql stable security definer set search_path = '' as $$
  select u.id from auth.users u join public.admins a on lower(a.email) = lower(u.email);
$$;
revoke all on function public.admins_ids() from public, anon, authenticated;
grant execute on function public.admins_ids() to service_role;

-- Export nocturne : liste des tables publiques (pour ne jamais en oublier une nouvelle)
-- et correspondance identités ↔ e-mails (indispensable pour restaurer les propriétaires).
create or replace function public.tables_a_sauvegarder()
returns setof text language sql stable security definer set search_path = '' as $$
  select c.relname::text from pg_class c join pg_namespace n on n.oid = c.relnamespace
  where n.nspname = 'public' and c.relkind = 'r' and c.relname <> 'push_journal' order by 1;
$$;
revoke all on function public.tables_a_sauvegarder() from public, anon, authenticated;
grant execute on function public.tables_a_sauvegarder() to service_role;

create or replace function public.export_utilisateurs()
returns table(id uuid, email text, anonyme boolean, cree timestamptz, derniere_connexion timestamptz)
language sql stable security definer set search_path = '' as $$
  select u.id, u.email::text, coalesce(u.is_anonymous, false), u.created_at, u.last_sign_in_at from auth.users u order by u.created_at;
$$;
revoke all on function public.export_utilisateurs() from public, anon, authenticated;
grant execute on function public.export_utilisateurs() to service_role;

-- ---------- v2.23 : un seul abonnement push par (personne, appareil) ----------
-- Au déménagement vers biodex.larenardiere87.com, réactiver les notifications crée un
-- nouvel abonnement ; l'ancien (lucanus.netlify.app) ferait doublon.
create or replace function public.push_enregistrer(p_endpoint text, p_p256dh text, p_auth text, p_prefs jsonb, p_appareil text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare moi uuid := auth.uid();
begin
  if moi is null then return jsonb_build_object('ok', false, 'raison', 'identite'); end if;
  if p_endpoint is null or p_endpoint not like 'https://%' then return jsonb_build_object('ok', false, 'raison', 'endpoint'); end if;
  insert into public.push_abonnements (owner_id, endpoint, p256dh, auth, prefs, appareil)
  values (moi, p_endpoint, p_p256dh, p_auth, coalesce(p_prefs, '{"suggestions": true, "commentaires": true, "reactions": true, "defis": true, "mur": false}'::jsonb), left(p_appareil, 200))
  on conflict (endpoint) do update set owner_id = excluded.owner_id, p256dh = excluded.p256dh, auth = excluded.auth, prefs = excluded.prefs, appareil = excluded.appareil;
  if p_appareil is not null and length(p_appareil) > 20 then
    delete from public.push_abonnements
    where owner_id = moi and appareil = left(p_appareil, 200) and endpoint <> p_endpoint;
  end if;
  return jsonb_build_object('ok', true);
end; $$;

-- ---------- v2.23 (correctif) : signatures de navigateur comparées sans numéros de version ----------
create or replace function public.push_enregistrer(p_endpoint text, p_p256dh text, p_auth text, p_prefs jsonb, p_appareil text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare moi uuid := auth.uid();
begin
  if moi is null then return jsonb_build_object('ok', false, 'raison', 'identite'); end if;
  if p_endpoint is null or p_endpoint not like 'https://%' then return jsonb_build_object('ok', false, 'raison', 'endpoint'); end if;
  insert into public.push_abonnements (owner_id, endpoint, p256dh, auth, prefs, appareil)
  values (moi, p_endpoint, p_p256dh, p_auth, coalesce(p_prefs, '{"suggestions": true, "commentaires": true, "reactions": true, "defis": true, "mur": false}'::jsonb), left(p_appareil, 200))
  on conflict (endpoint) do update set owner_id = excluded.owner_id, p256dh = excluded.p256dh, auth = excluded.auth, prefs = excluded.prefs, appareil = excluded.appareil;
  if p_appareil is not null and length(p_appareil) > 20 then
    delete from public.push_abonnements
    where owner_id = moi and endpoint <> p_endpoint and appareil is not null
      and regexp_replace(appareil, '[0-9][0-9.]*', '#', 'g') = regexp_replace(left(p_appareil, 200), '[0-9][0-9.]*', '#', 'g');
  end if;
  return jsonb_build_object('ok', true);
end; $$;

-- ---------- v2.24 : tableau de bord de l'administration (onglet « Santé ») ----------
-- Voir la définition en ligne : public.admin_tableau_de_bord(), réservée aux admins (est vérifié
-- par l'e-mail du jeton), n'expose que des comptes et des états de service.
