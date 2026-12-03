-- v2.31 — Onglet Goupil : la liste de ses renommages (journal), pour voir clairement ce qu'il a fait.
-- On ajoute 'renommees_liste' à admin_goupil sans toucher au reste : enveloppe autour de l'ancienne fonction.
alter function public.admin_goupil() rename to admin_goupil_base;
revoke all on function public.admin_goupil_base() from public, anon, authenticated;

create or replace function public.admin_goupil()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  perform public.exiger_admin();
  return public.admin_goupil_base() || jsonb_build_object(
    'renommees_liste', coalesce((select jsonb_agg(x order by x.renomme_le desc, x.id desc) from (
       select p.id, p.espece, p.espece_sci, p.nom_avant, p.nom_sci_avant, p.renomme_le, p.photo_url, p.statut_validation, p.auteur
       from public.posts p where p.renomme_par = 'goupil'
       order by p.renomme_le desc, p.id desc limit 200) x), '[]'::jsonb));
end;
$$;
revoke all on function public.admin_goupil() from public, anon;
grant execute on function public.admin_goupil() to authenticated;
