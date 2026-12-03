-- BioDex v2.25 — Administration complète : journal quotidien des dépenses IA,
-- onglets « Dépenses » et « Stockage ». Tout est réservé aux admins (ou à la clé de service).

-- ---------- Journal quotidien des appels IA ----------
-- Une ligne par (jour, mode, source, modèle). Alimenté par la fonction Netlify « identifier »
-- avec la clé de service, après chaque appel (coût réel en micro-dollars).
create table if not exists public.ia_journal (
  jour date not null,
  mode text not null check (char_length(mode) <= 20),
  source text not null check (char_length(source) <= 30),
  modele text not null check (char_length(modele) <= 60),
  appels int not null default 0,
  micro bigint not null default 0,
  primary key (jour, mode, source, modele)
);
alter table public.ia_journal enable row level security;
revoke all on public.ia_journal from public, anon, authenticated;

create or replace function public.noter_depense_ia(p_mode text, p_source text, p_modele text, p_micro bigint)
returns void language sql security definer set search_path = '' as $$
  insert into public.ia_journal as j (jour, mode, source, modele, appels, micro)
  values ((now() at time zone 'Europe/Paris')::date, left(coalesce(p_mode, '?'), 20), left(coalesce(p_source, '?'), 30), left(coalesce(p_modele, '?'), 60), 1, greatest(coalesce(p_micro, 0), 0))
  on conflict (jour, mode, source, modele) do update set appels = j.appels + 1, micro = j.micro + excluded.micro;
$$;
revoke all on function public.noter_depense_ia(text, text, text, bigint) from public, anon, authenticated;
grant execute on function public.noter_depense_ia(text, text, text, bigint) to service_role;

-- ---------- Onglet « Dépenses » ----------
create or replace function public.admin_depenses()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare aujourdhui date := (now() at time zone 'Europe/Paris')::date;
begin
  if not exists (select 1 from public.admins a where a.email = (auth.jwt() ->> 'email')) then
    raise exception 'réservé aux admins' using errcode = '42501';
  end if;
  return jsonb_build_object(
    'mois', (select coalesce(jsonb_agg(jsonb_build_object('mois', mois, 'micro', micro_consommes, 'plafond', micro_plafond, 'appels', appels) order by mois), '[]'::jsonb) from public.ia_budget),
    'jours', (select coalesce(jsonb_agg(jsonb_build_object('jour', d, 'micro', coalesce(j.micro, 0), 'appels', coalesce(j.appels, 0)) order by d), '[]'::jsonb)
              from generate_series(aujourdhui - 29, aujourdhui, interval '1 day') d
              left join (select jour, sum(micro) micro, sum(appels) appels from public.ia_journal group by jour) j on j.jour = d::date),
    'par_source', (select coalesce(jsonb_agg(jsonb_build_object('source', source, 'micro', micro, 'appels', appels) order by micro desc), '[]'::jsonb)
                   from (select source, sum(micro) micro, sum(appels) appels from public.ia_journal where jour > aujourdhui - 30 group by source) s),
    'par_mode', (select coalesce(jsonb_agg(jsonb_build_object('mode', mode, 'micro', micro, 'appels', appels) order by micro desc), '[]'::jsonb)
                 from (select mode, sum(micro) micro, sum(appels) appels from public.ia_journal where jour > aujourdhui - 30 group by mode) s),
    'par_modele', (select coalesce(jsonb_agg(jsonb_build_object('modele', modele, 'micro', micro, 'appels', appels) order by micro desc), '[]'::jsonb)
                   from (select modele, sum(micro) micro, sum(appels) appels from public.ia_journal where jour > aujourdhui - 30 group by modele) s),
    'debut_journal', (select min(jour) from public.ia_journal),
    'identifications_jours', (select coalesce(jsonb_agg(jsonb_build_object('jour', d, 'n', coalesce(i.n, 0), 'personnes', coalesce(i.p, 0)) order by d), '[]'::jsonb)
              from generate_series(aujourdhui - 29, aujourdhui, interval '1 day') d
              left join (select jour, sum(n) n, count(*) p from public.identifications_jour group by jour) i on i.jour = d::date)
  );
end;
$$;
revoke all on function public.admin_depenses() from public, anon;
grant execute on function public.admin_depenses() to authenticated;

-- ---------- Onglet « Stockage » ----------
-- Limites de l'offre gratuite Supabase : base 500 Mo, stockage de fichiers 1 Go.
create or replace function public.admin_stockage()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if not exists (select 1 from public.admins a where a.email = (auth.jwt() ->> 'email')) then
    raise exception 'réservé aux admins' using errcode = '42501';
  end if;
  return jsonb_build_object(
    'base_octets', pg_database_size(current_database()),
    'base_limite', 500 * 1024 * 1024,
    'fichiers_limite', 1024 * 1024 * 1024,
    'tables', (select coalesce(jsonb_agg(x order by (x->>'octets')::bigint desc), '[]'::jsonb) from (
      select jsonb_build_object('nom', n.nspname || '.' || c.relname, 'octets', pg_total_relation_size(c.oid), 'lignes', greatest(c.reltuples, 0)::bigint) x
      from pg_class c join pg_namespace n on n.oid = c.relnamespace
      where c.relkind = 'r' and n.nspname in ('public', 'auth', 'storage')
      order by pg_total_relation_size(c.oid) desc limit 12) t),
    'buckets', (select coalesce(jsonb_agg(jsonb_build_object('bucket', b.id, 'public', b.public, 'fichiers', coalesce(o.n, 0), 'octets', coalesce(o.s, 0)) order by coalesce(o.s, 0) desc), '[]'::jsonb)
                from storage.buckets b left join (select bucket_id, count(*) n, sum((metadata->>'size')::bigint) s from storage.objects group by 1) o on o.bucket_id = b.id),
    'croissance', (select coalesce(jsonb_agg(jsonb_build_object('semaine', g.semaine, 'octets', coalesce(o.taille, 0), 'fichiers', coalesce(o.n, 0)) order by g.semaine), '[]'::jsonb)
                   from generate_series(date_trunc('week', now()) - interval '11 weeks', date_trunc('week', now()), interval '1 week') g(semaine)
                   left join (select date_trunc('week', created_at) w, sum((metadata->>'size')::bigint) taille, count(*) n from storage.objects group by 1) o on o.w = g.semaine),
    'sauvegardes', (select coalesce(jsonb_agg(jsonb_build_object('nom', name, 'octets', (metadata->>'size')::bigint, 'quand', created_at) order by created_at desc), '[]'::jsonb)
                    from storage.objects where bucket_id = 'sauvegardes'),
    'comptes_semaines', (select coalesce(jsonb_agg(jsonb_build_object('semaine', g.semaine, 'nouveaux', coalesce(u.n, 0), 'proteges', coalesce(u.p, 0)) order by g.semaine), '[]'::jsonb)
                   from generate_series(date_trunc('week', now()) - interval '11 weeks', date_trunc('week', now()), interval '1 week') g(semaine)
                   left join (select date_trunc('week', created_at) w, count(*) n, count(*) filter (where email is not null and not coalesce(is_anonymous, false)) p from auth.users group by 1) u on u.w = g.semaine)
  );
end;
$$;
revoke all on function public.admin_stockage() from public, anon;
grant execute on function public.admin_stockage() to authenticated;
