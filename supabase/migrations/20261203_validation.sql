-- ============================================================================
-- BioDex v2.27 — Validation des observations et tableau de bord administrateur
-- ============================================================================
-- • posts : statut de validation (non_verifie, valide, corrige, douteux, rejete), qui et
--   quand, et l'identification d'origine de l'IA quand un admin la corrige.
-- • Seuls les admins (ou la clé de service) changent ces colonnes : un déclencheur les
--   remet en place pour tout le monde ; si l'auteur change l'espèce, la validation saute.
-- • Fonctions admin : file « à valider », valider/corriger, qualité des données,
--   communauté (tout l'historique), export pour la science, alertes du menu.
-- ============================================================================

alter table public.posts
  add column if not exists statut_validation text not null default 'non_verifie'
    check (statut_validation in ('non_verifie', 'valide', 'corrige', 'douteux', 'rejete')),
  add column if not exists valide_par uuid,
  add column if not exists valide_le timestamptz,
  add column if not exists espece_ia text,
  add column if not exists espece_sci_ia text;
create index if not exists posts_statut_validation on public.posts (statut_validation, created_at desc);

create or replace function public.posts_proteger_validation()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if coalesce(auth.role(), '') = 'service_role'
     or exists (select 1 from public.admins a where a.email = (auth.jwt() ->> 'email')) then
    return new;
  end if;
  if tg_op = 'INSERT' then
    new.statut_validation := 'non_verifie'; new.valide_par := null; new.valide_le := null;
    new.espece_ia := null; new.espece_sci_ia := null;
  else
    new.statut_validation := old.statut_validation; new.valide_par := old.valide_par; new.valide_le := old.valide_le;
    new.espece_ia := old.espece_ia; new.espece_sci_ia := old.espece_sci_ia;
    -- L'auteur change son identification : l'ancienne validation ne vaut plus.
    if new.espece is distinct from old.espece or new.espece_sci is distinct from old.espece_sci then
      new.statut_validation := 'non_verifie'; new.valide_par := null; new.valide_le := null;
    end if;
  end if;
  return new;
end;
$$;
revoke all on function public.posts_proteger_validation() from public, anon, authenticated;
drop trigger if exists posts_proteger_validation on public.posts;
create trigger posts_proteger_validation before insert or update on public.posts
  for each row execute function public.posts_proteger_validation();

-- Garde commune des fonctions admin.
create or replace function public.exiger_admin()
returns void language plpgsql stable security definer set search_path = '' as $$
begin
  if not exists (select 1 from public.admins a where a.email = (auth.jwt() ->> 'email')) then
    raise exception 'réservé aux admins' using errcode = '42501';
  end if;
end;
$$;
revoke all on function public.exiger_admin() from public, anon;
grant execute on function public.exiger_admin() to authenticated;

-- Raisons de revoir une trouvaille (aussi utilisées par la qualité des données).
create or replace function public.raisons_validation(p public.posts)
returns text[] language sql stable security definer set search_path = '' as $$
  select array_remove(array[
    case when coalesce(trim(p.espece), '') = '' and coalesce(trim(p.espece_sci), '') = '' then 'sans_espece' end,
    case when coalesce(trim(p.espece_sci), '') <> '' and p.espece_sci !~ '^[A-Z][a-z]+ [a-z][a-z-]+' then 'pas_espece' end,
    case when p.confiance is null or p.confiance < 70 then 'confiance_faible' end,
    case when exists (select 1 from public.reactions_detail r where r.post_id = p.id::text and r.type = 'doute') then 'doute' end
  ], null);
$$;
revoke all on function public.raisons_validation(public.posts) from public, anon, authenticated;

-- ---------- File « à valider » ----------
-- p_mode : 'prioritaires' (non vérifiées avec au moins une raison), 'non_verifies', 'traites'.
create or replace function public.admin_a_valider(p_mode text default 'prioritaires', p_limite int default 20, p_decalage int default 0)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare r jsonb;
begin
  perform public.exiger_admin();
  with base as (
    select p.*, public.raisons_validation(p) as raisons,
      (select count(*) from public.reactions_detail x where x.post_id = p.id::text and x.type = 'doute') as nb_doutes,
      (select count(*) from public.commentaires c where c.post_id = p.id) as nb_commentaires
    from public.posts p
    where case p_mode
      when 'traites' then p.statut_validation <> 'non_verifie'
      when 'non_verifies' then p.statut_validation = 'non_verifie'
      else p.statut_validation = 'non_verifie' end
  ), filtre as (
    select * from base where p_mode <> 'prioritaires' or cardinality(raisons) > 0
  )
  select jsonb_build_object(
    'total', (select count(*) from filtre),
    'elements', coalesce((select jsonb_agg(to_jsonb(e) - 'owner_id' - 'valide_par' order by e.ordre1 desc, e.ordre2 desc) from (
      select f.*,
        case when p_mode = 'traites' then extract(epoch from f.valide_le)
             else ('doute' = any(f.raisons))::int * 1000 + ('sans_espece' = any(f.raisons))::int * 100 + cardinality(f.raisons) end as ordre1,
        extract(epoch from f.created_at) as ordre2
      from filtre f
      order by ordre1 desc, ordre2 desc
      limit least(greatest(p_limite, 1), 100) offset greatest(p_decalage, 0)) e), '[]'::jsonb)
  ) into r;
  return r;
end;
$$;
revoke all on function public.admin_a_valider(text, int, int) from public, anon;
grant execute on function public.admin_a_valider(text, int, int) to authenticated;

-- ---------- Valider / corriger ----------
create or replace function public.admin_valider(p_id bigint, p_statut text, p_espece text default null, p_espece_sci text default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare p public.posts;
begin
  perform public.exiger_admin();
  if p_statut not in ('non_verifie', 'valide', 'corrige', 'douteux', 'rejete') then
    return jsonb_build_object('ok', false, 'raison', 'statut');
  end if;
  select * into p from public.posts where id = p_id for update;
  if not found then return jsonb_build_object('ok', false, 'raison', 'introuvable'); end if;
  if p_statut = 'corrige' then
    if coalesce(trim(p_espece), '') = '' and coalesce(trim(p_espece_sci), '') = '' then
      return jsonb_build_object('ok', false, 'raison', 'espece_vide');
    end if;
    update public.posts set
      espece_ia = coalesce(p.espece_ia, p.espece), espece_sci_ia = coalesce(p.espece_sci_ia, p.espece_sci),
      espece = nullif(left(trim(coalesce(p_espece, '')), 120), ''), espece_sci = nullif(left(trim(coalesce(p_espece_sci, '')), 120), ''),
      statut_validation = 'corrige', valide_par = auth.uid(), valide_le = now()
    where id = p_id;
  elsif p_statut = 'non_verifie' then
    update public.posts set statut_validation = 'non_verifie', valide_par = null, valide_le = null where id = p_id;
  else
    update public.posts set statut_validation = p_statut, valide_par = auth.uid(), valide_le = now() where id = p_id;
  end if;
  return jsonb_build_object('ok', true);
end;
$$;
revoke all on function public.admin_valider(bigint, text, text, text) from public, anon;
grant execute on function public.admin_valider(bigint, text, text, text) to authenticated;

-- ---------- Qualité des données ----------
create or replace function public.admin_qualite()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare r jsonb;
begin
  perform public.exiger_admin();
  with p as (select x.*, public.raisons_validation(x) as raisons from public.posts x)
  select jsonb_build_object(
    'total', (select count(*) from p),
    'espece', (select count(*) from p where espece_sci ~ '^[A-Z][a-z]+ [a-z][a-z-]+'),
    'genre_ou_plus', (select count(*) from p where coalesce(trim(espece_sci), '') <> '' and espece_sci !~ '^[A-Z][a-z]+ [a-z][a-z-]+'),
    'sans_nom_sci', (select count(*) from p where coalesce(trim(espece_sci), '') = ''),
    'confiance', jsonb_build_object(
      'inconnue', (select count(*) from p where confiance is null),
      'moins_50', (select count(*) from p where confiance < 50),
      'de_50_69', (select count(*) from p where confiance between 50 and 69),
      'de_70_89', (select count(*) from p where confiance between 70 and 89),
      'plus_90', (select count(*) from p where confiance >= 90)),
    'gps', (select count(*) from p where lat is not null and lon is not null),
    'gps_exact', (select count(*) from p where lat is not null and precision = 'exacte'),
    'sensibles', (select count(*) from p where precision = 'sensible'),
    'date_obs', (select count(*) from p where date_obs is not null),
    'photo', (select count(*) from p where coalesce(photo_url, '') <> ''),
    'statuts', (select jsonb_object_agg(statut_validation, n) from (select statut_validation, count(*) n from p group by 1) s),
    'a_revoir', (select count(*) from p where statut_validation = 'non_verifie' and cardinality(raisons) > 0),
    'raisons', jsonb_build_object(
      'doute', (select count(*) from p where statut_validation = 'non_verifie' and 'doute' = any(raisons)),
      'sans_espece', (select count(*) from p where statut_validation = 'non_verifie' and 'sans_espece' = any(raisons)),
      'pas_espece', (select count(*) from p where statut_validation = 'non_verifie' and 'pas_espece' = any(raisons)),
      'confiance_faible', (select count(*) from p where statut_validation = 'non_verifie' and 'confiance_faible' = any(raisons))),
    -- « Donnée utilisable pour la science » : espèce nommée, lieu, date, photo, non rejetée.
    'exploitables', (select count(*) from p where espece_sci ~ '^[A-Z][a-z]+ [a-z][a-z-]+' and lat is not null and coalesce(photo_url, '') <> '' and statut_validation <> 'rejete'),
    'exploitables_valides', (select count(*) from p where espece_sci ~ '^[A-Z][a-z]+ [a-z][a-z-]+' and lat is not null and coalesce(photo_url, '') <> '' and statut_validation in ('valide', 'corrige')),
    'validations_mois', (select coalesce(jsonb_agg(jsonb_build_object('mois', to_char(m, 'YYYY-MM'), 'n', coalesce(v.n, 0)) order by m), '[]'::jsonb)
       from generate_series(date_trunc('month', now()) - interval '5 months', date_trunc('month', now()), interval '1 month') g(m)
       left join (select date_trunc('month', valide_le) mm, count(*) n from p where valide_le is not null group by 1) v on v.mm = g.m)
  ) into r;
  return r;
end;
$$;
revoke all on function public.admin_qualite() from public, anon;
grant execute on function public.admin_qualite() to authenticated;

-- ---------- Communauté (tout l'historique) ----------
create or replace function public.admin_communaute()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare r jsonb;
begin
  perform public.exiger_admin();
  select jsonb_build_object(
    'trouvailles', (select count(*) from public.posts),
    'especes', (select count(distinct lower(espece_sci)) from public.posts where espece_sci ~ '^[A-Z][a-z]+ [a-z][a-z-]+'),
    'membres', (select count(distinct lower(trim(auteur))) from public.posts where coalesce(trim(auteur), '') <> ''),
    'actifs_7j', (select count(distinct lower(trim(auteur))) from public.posts where created_at > now() - interval '7 days'),
    'actifs_30j', (select count(distinct lower(trim(auteur))) from public.posts where created_at > now() - interval '30 days'),
    'trouvailles_7j', (select count(*) from public.posts where created_at > now() - interval '7 days'),
    'trouvailles_30j', (select count(*) from public.posts where created_at > now() - interval '30 days'),
    'commentaires_30j', (select count(*) from public.commentaires where created_at > now() - interval '30 days'),
    'reactions_30j', (select count(*) from public.reactions_detail where created_at > now() - interval '30 days'),
    'liste', (select coalesce(jsonb_agg(m order by (m->>'n')::int desc), '[]'::jsonb) from (
       select jsonb_build_object('nom', min(trim(auteur)), 'n', count(*),
         'especes', count(distinct lower(espece_sci)) filter (where espece_sci ~ '^[A-Z][a-z]+ [a-z][a-z-]+'),
         'premier', min(created_at), 'dernier', max(created_at),
         'n30', count(*) filter (where created_at > now() - interval '30 days'),
         'valides', count(*) filter (where statut_validation in ('valide', 'corrige'))) m
       from public.posts where coalesce(trim(auteur), '') <> '' group by lower(trim(auteur))) t),
    'top_especes', (select coalesce(jsonb_agg(jsonb_build_object('sci', sci, 'nom', nom, 'n', n) order by n desc), '[]'::jsonb) from (
       select min(espece_sci) sci, min(espece) nom, count(*) n from public.posts
       where espece_sci ~ '^[A-Z][a-z]+ [a-z][a-z-]+' group by lower(espece_sci) order by count(*) desc limit 10) t),
    'mois', (select coalesce(jsonb_agg(jsonb_build_object('mois', to_char(g.m, 'YYYY-MM'), 'n', coalesce(x.n, 0), 'auteurs', coalesce(x.a, 0), 'especes', coalesce(x.e, 0)) order by g.m), '[]'::jsonb)
       from generate_series(date_trunc('month', now()) - interval '11 months', date_trunc('month', now()), interval '1 month') g(m)
       left join (select date_trunc('month', created_at) mm, count(*) n, count(distinct lower(trim(auteur))) a, count(distinct lower(espece_sci)) e from public.posts group by 1) x on x.mm = g.m)
  ) into r;
  return r;
end;
$$;
revoke all on function public.admin_communaute() from public, anon;
grant execute on function public.admin_communaute() to authenticated;

-- ---------- Export pour la science (colonnes inspirées de Darwin Core) ----------
-- p_filtre : 'valides' (validées ou corrigées), 'exploitables' (espèce + lieu + photo, non rejetées), 'tout'.
-- Les positions des espèces protégées sortent floutées (elles le sont déjà en base).
create or replace function public.admin_export(p_filtre text default 'valides')
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  perform public.exiger_admin();
  return (select coalesce(jsonb_agg(jsonb_build_object(
      'occurrenceID', 'biodex-' || p.id,
      'eventDate', to_char(coalesce(p.date_obs, p.created_at) at time zone 'Europe/Paris', 'YYYY-MM-DD'),
      'scientificName', p.espece_sci,
      'vernacularName', p.espece,
      'taxonRank', case when p.espece_sci ~ '^[A-Z][a-z]+ [a-z][a-z-]+' then 'species' when coalesce(p.espece_sci, '') <> '' then 'higher' else '' end,
      'decimalLatitude', p.lat,
      'decimalLongitude', p.lon,
      'coordinateUncertaintyInMeters', case p.precision when 'exacte' then 50 when 'sensible' then 10000 else 1000 end,
      'locality', p.lieu,
      'recordedBy', p.auteur,
      'basisOfRecord', 'HumanObservation',
      'identificationVerificationStatus', p.statut_validation,
      'identifiedBy', case when p.statut_validation in ('valide', 'corrige') then 'BioDex (validé par un administrateur)' else 'BioDex (IA)' end,
      'identificationRemarks', case when p.espece_sci_ia is not null then 'Identification IA d''origine : ' || coalesce(p.espece_sci_ia, p.espece_ia) else '' end,
      'confidenceAI', p.confiance,
      'associatedMedia', p.photo_url,
      'occurrenceRemarks', p.note,
      'informationWithheld', case when p.precision = 'sensible' then 'Position floutée à ~10 km (espèce protégée)' else '' end
    ) order by p.created_at), '[]'::jsonb)
    from public.posts p
    where case p_filtre
      when 'tout' then true
      when 'exploitables' then p.espece_sci ~ '^[A-Z][a-z]+ [a-z][a-z-]+' and p.lat is not null and coalesce(p.photo_url, '') <> '' and p.statut_validation <> 'rejete'
      else p.statut_validation in ('valide', 'corrige') end);
end;
$$;
revoke all on function public.admin_export(text) from public, anon;
grant execute on function public.admin_export(text) to authenticated;

-- ---------- Pastille du menu ----------
-- Renvoie null pour un non-admin (pas d'erreur : l'appli l'appelle sans savoir).
create or replace function public.admin_alertes()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if not exists (select 1 from public.admins a where a.email = (auth.jwt() ->> 'email')) then return null; end if;
  return jsonb_build_object(
    'pannes', (select count(*) from public.etat_services where not ok),
    'surveillance_arretee', coalesce((select max(verifie) < now() - interval '30 minutes' from public.etat_services), true),
    'doutes', (select count(*) from public.posts p where p.statut_validation = 'non_verifie'
                 and exists (select 1 from public.reactions_detail r where r.post_id = p.id::text and r.type = 'doute')),
    'a_revoir', (select count(*) from public.posts p where p.statut_validation = 'non_verifie' and cardinality(public.raisons_validation(p)) > 0)
  );
end;
$$;
revoke all on function public.admin_alertes() from public, anon;
grant execute on function public.admin_alertes() to authenticated;

-- exiger_admin() ne sert qu'à l'intérieur des fonctions admin.
revoke execute on function public.exiger_admin() from authenticated;
