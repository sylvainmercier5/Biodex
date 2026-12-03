-- ============================================================================
-- BioDex — Onglet admin « 🦊 Goupil » (v2.29) : tout le relecteur en un appel.
-- Lecture seule, admins uniquement. Aucun owner_id ni position renvoyé.
-- Retour arrière : drop function public.admin_goupil();
-- ============================================================================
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
       select p.id, p.espece, p.espece_sci, p.photo_url, p.statut_validation, a.verdict, a.propose_sci, a.propose_fr, a.propose_famille, a.probabilite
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
