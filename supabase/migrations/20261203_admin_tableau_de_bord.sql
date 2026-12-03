-- BioDex v2.24 — Écran administrateur, onglet « Santé » : un seul appel, réservé aux admins.
-- Rien de personnel n'en sort : uniquement des comptes et des états de service.
create or replace function public.admin_tableau_de_bord()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare r jsonb; aujourdhui date := (now() at time zone 'Europe/Paris')::date;
begin
  if not exists (select 1 from public.admins a where a.email = (auth.jwt() ->> 'email')) then
    raise exception 'réservé aux admins' using errcode = '42501';
  end if;
  select jsonb_build_object(
    'services', (select coalesce(jsonb_agg(jsonb_build_object('service', service, 'ok', ok, 'en_panne', en_panne, 'detail', detail, 'depuis', depuis, 'verifie', verifie) order by service), '[]'::jsonb) from public.etat_services),
    'incidents', (select coalesce(jsonb_agg(x order by x->>'cree' desc), '[]'::jsonb) from (select jsonb_build_object('cree', cree, 'service', service, 'panne', panne, 'texte', texte) x from public.incidents order by cree desc limit 8) t),
    'budget', (select jsonb_build_object('mois', mois, 'consomme', micro_consommes, 'plafond', micro_plafond, 'appels', appels) from public.ia_budget order by mois desc limit 1),
    'identifications', jsonb_build_object(
      'aujourdhui', (select coalesce(sum(n), 0) from public.identifications_jour where jour = aujourdhui),
      'personnes', (select count(*) from public.identifications_jour where jour = aujourdhui),
      'au_plafond', (select count(*) from public.identifications_jour where jour = aujourdhui and n >= 40),
      'sept_jours', (select coalesce(sum(n), 0) from public.identifications_jour where jour > aujourdhui - 7)),
    'sauvegarde', (select jsonb_build_object('nom', name, 'octets', (metadata->>'size')::bigint, 'quand', created_at) from storage.objects where bucket_id = 'sauvegardes' order by created_at desc limit 1),
    'nb_sauvegardes', (select count(*) from storage.objects where bucket_id = 'sauvegardes'),
    'comptes', jsonb_build_object(
      'total', (select count(*) from auth.users),
      'proteges', (select count(*) from auth.users where email is not null and not coalesce(is_anonymous, false)),
      'nouveaux_7j', (select count(*) from auth.users where created_at > now() - interval '7 days'),
      'actifs_7j', (select count(*) from auth.users where last_sign_in_at > now() - interval '7 days')),
    'collections', jsonb_build_object(
      'observations', (select count(*) from public.observations where not supprime),
      'personnes', (select count(distinct owner_id) from public.observations where not supprime),
      'photos', (select coalesce(sum(cardinality(photos)), 0) from public.observations where not supprime)),
    'notifications', (select count(*) from public.push_abonnements),
    'semaines', (select coalesce(jsonb_agg(jsonb_build_object('semaine', s, 'posts', coalesce(p.n, 0), 'auteurs', coalesce(p.a, 0)) order by s), '[]'::jsonb)
                 from generate_series(date_trunc('week', now()) - interval '11 weeks', date_trunc('week', now()), interval '1 week') s
                 left join (select date_trunc('week', created_at) w, count(*) n, count(distinct auteur) a from public.posts group by 1) p on p.w = s)
  ) into r;
  return r;
end;
$$;
revoke all on function public.admin_tableau_de_bord() from public, anon;
grant execute on function public.admin_tableau_de_bord() to authenticated;
