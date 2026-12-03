-- ============================================================================
-- BioDex — Goupil « shérif » (v2.30) : ses corrections sûres remplacent le nom publié.
-- ============================================================================
-- Décision de Sylvain (03/12/2026), option A : pour les trouvailles d'avant BioCLIP
-- (identifiées par Claude ou à la main), non vérifiées, quand Goupil est sûr à 95 % :
--   • désaccord d'ordre ou de famille → le nom devient celui de Goupil ;
--   • publiée au genre / à la famille / sans nom latin → Goupil précise l'espèce.
-- L'ancien nom est gardé (nom_avant, nom_sci_avant) : tout est réversible.
-- Une décision humaine (admin_valider) passe toujours avant Goupil.
--
-- Données (appliquées à part, execute_sql) : import des 397 avis du banc 2.5
-- (C:\Goupil\agent\biodex\avis-banc.json) puis renommage des 71 trouvailles.
-- Tout annuler :
--   update public.posts set espece = nom_avant, espece_sci = nom_sci_avant,
--     nom_avant = null, nom_sci_avant = null, renomme_par = null, renomme_le = null
--   where renomme_par = 'goupil';      (en service_role, ou désactiver le déclencheur)
-- ============================================================================

alter table public.posts
  add column if not exists nom_avant text,
  add column if not exists nom_sci_avant text,
  add column if not exists renomme_par text check (renomme_par is null or renomme_par in ('goupil')),
  add column if not exists renomme_le timestamptz;

-- Protection : seuls admins / service touchent ces colonnes ; si l'auteur change
-- lui-même le nom, la correction de Goupil s'efface (l'auteur a repris la main).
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
    new.nom_avant := null; new.nom_sci_avant := null; new.renomme_par := null; new.renomme_le := null;
  else
    new.statut_validation := old.statut_validation; new.valide_par := old.valide_par; new.valide_le := old.valide_le;
    new.espece_ia := old.espece_ia; new.espece_sci_ia := old.espece_sci_ia;
    new.nom_avant := old.nom_avant; new.nom_sci_avant := old.nom_sci_avant;
    new.renomme_par := old.renomme_par; new.renomme_le := old.renomme_le;
    if new.espece is distinct from old.espece or new.espece_sci is distinct from old.espece_sci then
      new.statut_validation := 'non_verifie'; new.valide_par := null; new.valide_le := null;
      new.nom_avant := null; new.nom_sci_avant := null; new.renomme_par := null; new.renomme_le := null;
    end if;
  end if;
  return new;
end;
$$;

-- Une correction humaine remplace celle de Goupil (l'IA d'origine reste le nom d'avant Goupil).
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
      espece_ia = coalesce(p.espece_ia, p.nom_avant, p.espece), espece_sci_ia = coalesce(p.espece_sci_ia, p.nom_sci_avant, p.espece_sci),
      espece = nullif(left(trim(coalesce(p_espece, '')), 120), ''), espece_sci = nullif(left(trim(coalesce(p_espece_sci, '')), 120), ''),
      nom_avant = null, nom_sci_avant = null, renomme_par = null, renomme_le = null,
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

-- Remettre le nom d'avant Goupil (une trouvaille).
create or replace function public.admin_annuler_goupil(p_id bigint)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare n int;
begin
  perform public.exiger_admin();
  update public.posts set espece = nom_avant, espece_sci = nom_sci_avant,
    nom_avant = null, nom_sci_avant = null, renomme_par = null, renomme_le = null,
    statut_validation = 'non_verifie', valide_par = null, valide_le = null
  where id = p_id and renomme_par = 'goupil';
  get diagnostics n = row_count;
  return jsonb_build_object('ok', n = 1, 'raison', case when n = 1 then null else 'pas_renommee' end);
end;
$$;
revoke all on function public.admin_annuler_goupil(bigint) from public, anon;
grant execute on function public.admin_annuler_goupil(bigint) to authenticated;

-- Raisons : une trouvaille renommée par Goupil reste à revoir ; son ancien désaccord ne compte plus.
create or replace function public.raisons_validation(p public.posts)
returns text[] language sql stable security definer set search_path = '' as $$
  select array_remove(array[
    case when coalesce(trim(p.espece), '') = '' and coalesce(trim(p.espece_sci), '') = '' then 'sans_espece' end,
    case when coalesce(trim(p.espece_sci), '') <> '' and p.espece_sci !~ '^[A-Z][a-z]+ [a-z][a-z-]+' then 'pas_espece' end,
    case when p.renomme_par is null and (p.confiance is null or p.confiance < 70) then 'confiance_faible' end,
    case when exists (select 1 from public.reactions_detail r where r.post_id = p.id::text and r.type = 'doute') then 'doute' end,
    case when p.renomme_par = 'goupil' then 'goupil_renomme' end,
    case when p.renomme_par is null and exists (select 1 from public.avis_relecteur g where g.post_id = p.id
                        and g.verdict in ('desaccord_famille', 'desaccord_ordre')) then 'goupil_desaccord' end
  ], null);
$$;
revoke all on function public.raisons_validation(public.posts) from public, anon, authenticated;

-- ---------- File « à valider » : l'avis joint, désaccords en tête ----------
-- Nouveau mode 'goupil_accord' : non vérifiées où Goupil est d'accord (validation rapide).
create or replace function public.admin_a_valider(p_mode text default 'prioritaires', p_limite int default 20, p_decalage int default 0)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare r jsonb;
begin
  perform public.exiger_admin();
  with base as (
    select p.*, public.raisons_validation(p) as raisons,
      (select count(*) from public.reactions_detail x where x.post_id = p.id::text and x.type = 'doute') as nb_doutes,
      (select count(*) from public.commentaires c where c.post_id = p.id) as nb_commentaires,
      (select to_jsonb(g) - 'post_id' from public.avis_relecteur g where g.post_id = p.id) as avis_goupil
    from public.posts p
    where case p_mode
      when 'traites' then p.statut_validation <> 'non_verifie'
      else p.statut_validation = 'non_verifie' end
  ), filtre as (
    select * from base
    where case p_mode
      when 'prioritaires' then cardinality(raisons) > 0
      when 'goupil_accord' then avis_goupil->>'verdict' = 'concordant'
      else true end
  )
  select jsonb_build_object(
    'total', (select count(*) from filtre),
    'elements', coalesce((select jsonb_agg(to_jsonb(e) - 'owner_id' - 'valide_par' - 'ordre1' - 'ordre2' order by e.ordre1 desc, e.ordre2 desc) from (
      select f.*,
        case when p_mode = 'traites' then extract(epoch from f.valide_le)
             else ('doute' = any(f.raisons))::int * 1000 + ('goupil_desaccord' = any(f.raisons))::int * 500 + ('goupil_renomme' = any(f.raisons))::int * 400
                + ('sans_espece' = any(f.raisons))::int * 100 + cardinality(f.raisons) end as ordre1,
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

-- ---------- admin_goupil : compteur des renommées ----------
create or replace function public.admin_goupil()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare r jsonb;
begin
  perform public.exiger_admin();
  select jsonb_build_object(
    'autorise', exists (select 1 from private.goupil_jetons),
    'posts', (select count(*) from public.posts),
    'avis', jsonb_build_object(
      'total', (select count(*) from public.avis_relecteur),
      'premier', (select min(recu_le) from public.avis_relecteur),
      'dernier', (select max(recu_le) from public.avis_relecteur),
      'par_verdict', coalesce((select jsonb_object_agg(verdict, n) from (select verdict, count(*) n from public.avis_relecteur group by verdict) x), '{}'::jsonb),
      'modeles', coalesce((select jsonb_object_agg(coalesce(modele, '?'), n) from (select modele, count(*) n from public.avis_relecteur group by modele) x), '{}'::jsonb)
    ),
    'sans_avis', (select count(*) from public.posts p where not exists (select 1 from public.avis_relecteur a where a.post_id = p.id)),
    'nouveaux_sans_avis', (select count(*) from public.posts p
       where p.created_at > (select coalesce(min(recu_le), now()) from public.avis_relecteur)
         and not exists (select 1 from public.avis_relecteur a where a.post_id = p.id)),
    'dernier_post', (select max(created_at) from public.posts),
    'renommees', jsonb_build_object(
      'total', (select count(*) from public.posts where renomme_par = 'goupil'),
      'a_revoir', (select count(*) from public.posts where renomme_par = 'goupil' and statut_validation = 'non_verifie'),
      'dernier', (select max(renomme_le) from public.posts where renomme_par = 'goupil')),
    'a_traiter', jsonb_build_object(
      'desaccords', (select count(*) from public.avis_relecteur a join public.posts p on p.id = a.post_id
                      where p.statut_validation = 'non_verifie' and a.verdict in ('desaccord_famille', 'desaccord_ordre')),
      'accords', (select count(*) from public.avis_relecteur a join public.posts p on p.id = a.post_id
                      where p.statut_validation = 'non_verifie' and a.verdict = 'concordant'),
      'voisines', (select count(*) from public.avis_relecteur a join public.posts p on p.id = a.post_id
                      where p.statut_validation = 'non_verifie' and a.verdict = 'voisine')
    ),
    -- Ce que tes décisions disent de Goupil : verdict × statut, sur les trouvailles traitées.
    'bilan', coalesce((select jsonb_agg(jsonb_build_object('verdict', verdict, 'statut', statut, 'n', n)) from (
       select a.verdict, p.statut_validation statut, count(*) n
       from public.avis_relecteur a join public.posts p on p.id = a.post_id
       where p.statut_validation <> 'non_verifie' group by 1, 2) x), '[]'::jsonb),
    'desaccords', coalesce((select jsonb_agg(x order by x.probabilite desc nulls last, x.id desc) from (
       select p.id, p.espece, p.espece_sci, p.nom_avant, p.renomme_par, p.photo_url, p.statut_validation, a.verdict, a.propose_sci, a.propose_fr, a.propose_famille, a.probabilite
       from public.avis_relecteur a join public.posts p on p.id = a.post_id
       where a.verdict in ('desaccord_famille', 'desaccord_ordre')
       order by (p.statut_validation = 'non_verifie') desc, a.probabilite desc nulls last limit 40) x), '[]'::jsonb),
    'suggestions', jsonb_build_object(
      'par_statut', coalesce((select jsonb_object_agg(statut, n) from (select statut, count(*) n from public.suggestions group by statut) x), '{}'::jsonb),
      'dernieres', coalesce((select jsonb_agg(x order by x.created_at desc) from (
         select s.id, s.post_id, s.created_at, s.annonce, s.annonce_sci, s.propose_rang, s.propose_sci, s.propose_fr, s.statut, s.vue_le, s.repondu_le
         from public.suggestions s order by s.created_at desc limit 10) x), '[]'::jsonb)
    )
  ) into r;
  return r;
end;
$$;
revoke all on function public.admin_goupil() from public, anon;
grant execute on function public.admin_goupil() to authenticated;
