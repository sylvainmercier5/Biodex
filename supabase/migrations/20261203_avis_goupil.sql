-- ============================================================================
-- BioDex — Second avis du relecteur Goupil dans la file « À valider » (v2.28)
-- ============================================================================
-- Goupil (anon + jeton, même empreinte que les suggestions) dépose, pour chaque
-- trouvaille, le verdict de son propre passage BioCLIP. L'avis n'est lisible que
-- par les admins (via admin_a_valider) ; il ne valide jamais rien tout seul.
-- Rien de personnel n'est reçu : numéro du post, verdict, taxon, probabilité, modèle.
--
-- Couper Goupil : delete from private.goupil_jetons;   (coupe aussi les suggestions)
-- Retour arrière :
--   drop function public.goupil_donner_avis(text, jsonb);
--   drop table public.avis_relecteur;
--   puis remettre raisons_validation / admin_a_valider de 20261203_validation.sql.
-- ============================================================================

create table if not exists public.avis_relecteur (
  post_id bigint primary key references public.posts(id) on delete cascade,
  verdict text not null check (verdict in
    ('concordant', 'voisine', 'desaccord_famille', 'desaccord_ordre', 'pas_sur', 'hors_sujet', 'introuvable')),
  rang text check (rang is null or rang in ('espece', 'genre', 'famille', 'ordre')),
  propose_sci text check (propose_sci is null or char_length(propose_sci) between 1 and 120),
  propose_fr text check (propose_fr is null or char_length(propose_fr) <= 120),
  propose_famille text check (propose_famille is null or char_length(propose_famille) <= 120),
  propose_ordre text check (propose_ordre is null or char_length(propose_ordre) <= 120),
  probabilite real check (probabilite is null or probabilite between 0 and 1),
  modele text check (modele is null or char_length(modele) <= 40),
  recu_le timestamptz not null default now()
);
alter table public.avis_relecteur enable row level security;
revoke all on public.avis_relecteur from public, anon, authenticated;

-- ---------- Dépôt par lots (1 à 200 avis par appel) ----------
-- p_avis : [{"post_id": 15, "verdict": "desaccord_ordre", "rang": "espece",
--            "sci": "Tettigonia viridissima", "fr": "Grande sauterelle verte",
--            "famille": "Tettigoniidae", "ordre": "Orthoptera", "prob": 0.98, "modele": "bioclip-2.5"}, …]
-- Un nouvel avis sur le même post remplace l'ancien.
-- Rend {"ok": true, "enregistres": n, "refuses": [{"post_id": x, "raison": "…"}]}
--   ou {"ok": false, "raison": "jeton" | "lot"}.
create or replace function public.goupil_donner_avis(p_jeton text, p_avis jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare
  a jsonb; v_id bigint; v_verdict text; v_rang text; v_prob real;
  n int := 0; refus jsonb := '[]'::jsonb;
begin
  if not private.goupil_jeton_valide(p_jeton) then
    return jsonb_build_object('ok', false, 'raison', 'jeton');
  end if;
  if p_avis is null or jsonb_typeof(p_avis) <> 'array' or jsonb_array_length(p_avis) not between 1 and 200 then
    return jsonb_build_object('ok', false, 'raison', 'lot');
  end if;
  for a in select * from jsonb_array_elements(p_avis) loop
    begin
      v_id := (a->>'post_id')::bigint;
      v_verdict := a->>'verdict';
      v_rang := nullif(a->>'rang', '');
      v_prob := (a->>'prob')::real;
      if v_id is null or not exists (select 1 from public.posts where id = v_id) then
        refus := refus || jsonb_build_object('post_id', a->'post_id', 'raison', 'post_absent'); continue;
      end if;
      if v_verdict in ('desaccord_famille', 'desaccord_ordre') and coalesce(trim(a->>'sci'), '') = '' then
        refus := refus || jsonb_build_object('post_id', v_id, 'raison', 'proposition'); continue;
      end if;
      insert into public.avis_relecteur as t (post_id, verdict, rang, propose_sci, propose_fr, propose_famille, propose_ordre, probabilite, modele, recu_le)
      values (v_id, v_verdict, v_rang, nullif(trim(a->>'sci'), ''), nullif(trim(a->>'fr'), ''),
              nullif(trim(a->>'famille'), ''), nullif(trim(a->>'ordre'), ''), v_prob, nullif(trim(a->>'modele'), ''), now())
      on conflict (post_id) do update set verdict = excluded.verdict, rang = excluded.rang,
        propose_sci = excluded.propose_sci, propose_fr = excluded.propose_fr,
        propose_famille = excluded.propose_famille, propose_ordre = excluded.propose_ordre,
        probabilite = excluded.probabilite, modele = excluded.modele, recu_le = now();
      n := n + 1;
    exception when others then
      -- verdict, rang, longueur ou probabilité hors des valeurs permises
      refus := refus || jsonb_build_object('post_id', a->'post_id', 'raison', 'valeurs');
    end;
  end loop;
  return jsonb_build_object('ok', true, 'enregistres', n, 'refuses', refus);
end;
$$;
revoke all on function public.goupil_donner_avis(text, jsonb) from public;
grant execute on function public.goupil_donner_avis(text, jsonb) to anon, authenticated;

-- ---------- Un désaccord de Goupil devient une raison de revoir ----------
create or replace function public.raisons_validation(p public.posts)
returns text[] language sql stable security definer set search_path = '' as $$
  select array_remove(array[
    case when coalesce(trim(p.espece), '') = '' and coalesce(trim(p.espece_sci), '') = '' then 'sans_espece' end,
    case when coalesce(trim(p.espece_sci), '') <> '' and p.espece_sci !~ '^[A-Z][a-z]+ [a-z][a-z-]+' then 'pas_espece' end,
    case when p.confiance is null or p.confiance < 70 then 'confiance_faible' end,
    case when exists (select 1 from public.reactions_detail r where r.post_id = p.id::text and r.type = 'doute') then 'doute' end,
    case when exists (select 1 from public.avis_relecteur g where g.post_id = p.id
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
             else ('doute' = any(f.raisons))::int * 1000 + ('goupil_desaccord' = any(f.raisons))::int * 500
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
