-- JCF OS — Protection serveur, étape B : appliquée APRÈS le déploiement de l'application.
-- Ferme la lecture directe des montants aux collaborateurs et aux magasins sans prix,
-- et supprime l'ancienne table d'authentification maison (vide).

-- 5. Lecture des montants réservée à ceux qui peuvent voir les prix
drop policy if exists asg_store_select on public.assignments;
create policy asg_store_select on public.assignments for select to authenticated
  using (location_id = public.jcf_location_id() and public.jcf_can_see_prices());
drop policy if exists asg_repl_select on public.assignments;

-- 6. Nettoyage de l'ancienne authentification maison (table vide, colonne password)
drop table if exists public.users_extra;
