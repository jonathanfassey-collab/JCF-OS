-- ═══════════════════════════════════════════════════════════════════════════
-- JCF OS — Protection serveur des tarifs et des montants (30/12/2026)
-- Étape A : appliquée AVANT le déploiement de l'application (compatible avec l'ancienne).
-- La grille tarifaire elle-même n'est PAS dans ce fichier : elle est saisie directement
-- dans la table rate_grid (lignes 'base' et 'indexed', données jsonb par collaborateur).
-- ═══════════════════════════════════════════════════════════════════════════
-- ═══ Protection serveur des tarifs et des montants ═══════════════════════════
-- 1. Qui peut voir les prix : l'admin et les magasins/clients, sauf les magasins dirigés par des salariés
create or replace function public.jcf_can_see_prices()
returns boolean language sql stable security definer set search_path to '' as $$
  select coalesce(public.jcf_role() = 'admin'
      or (public.jcf_role() = 'store' and public.jcf_location_id() <> all (array['l29','l30'])), false)
$$;

-- 2. Grille tarifaire en base (plus dans le code de l'application)
create table if not exists public.rate_grid (
  grid text primary key check (grid in ('base','indexed')),
  valid_from date,
  data jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now()
);
alter table public.rate_grid enable row level security;
drop policy if exists rg_admin_all on public.rate_grid;
create policy rg_admin_all on public.rate_grid for all to authenticated using (public.jcf_is_admin()) with check (public.jcf_is_admin());
drop policy if exists rg_price_select on public.rate_grid;
create policy rg_price_select on public.rate_grid for select to authenticated using (public.jcf_can_see_prices());
revoke all on public.rate_grid from anon;
grant select, insert, update, delete on public.rate_grid to authenticated;

-- Tarif applicable à un collaborateur à une date (grille indexée à partir de sa date d'effet)
create or replace function public.jcf_rate_for(c text, d text)
returns jsonb language sql stable security definer set search_path to '' as $$
  select coalesce(
    (select g.data -> c from public.rate_grid g where g.grid = 'indexed' and g.valid_from is not null and d >= to_char(g.valid_from, 'YYYY-MM-DD') and g.data ? c),
    (select g.data -> c from public.rate_grid g where g.grid = 'base'))
$$;
revoke execute on function public.jcf_rate_for(text, text) from public, anon, authenticated;

-- 3. Réservations : début de période et heures supplémentaires (pour le calcul serveur)
alter table public.assignments add column if not exists period_start boolean not null default false;
alter table public.assignments add column if not exists extra_hours numeric not null default 0;

-- 4. Montants recalculés par le serveur pour toute écriture qui ne vient pas de l'admin
create or replace function public.jcf_assignment_cost_guard()
returns trigger language plpgsql security definer set search_path to '' as $$
declare r jsonb; base numeric; hourly numeric;
begin
  -- écritures de l'admin, ou faites côté serveur (aucun utilisateur connecté) : inchangées
  if auth.uid() is null or public.jcf_is_admin() then return new; end if;
  r := public.jcf_rate_for(new.collaborator_id, new.date);
  hourly := coalesce((r ->> 'hourly')::numeric, 0);
  new.hotel_cost := 0; new.repas_cost := 0; new.ouverture_cost := 0; new.penalite := 0;
  if new.type_id = 'work' then
    -- ancien client : un montant > 0 marquait le premier jour de la période
    if new.period_start or coalesce(new.period_cost, 0) > 0 then
      new.period_start := true;
      new.extra_hours := least(greatest(coalesce(new.extra_hours, 0), 0), 8);
      base := coalesce((r ->> case coalesce(new.booking_type, 'day')
                                when 'week' then 'week' when 'fortnight' then 'fortnight'
                                when 'month' then 'month' else 'day' end)::numeric, 0);
      new.period_cost := case when r is null then 0 else round(base + new.extra_hours * hourly) end;
      new.hotel_nights := greatest(coalesce(new.hotel_nights, 0), 0);
      new.repas_soirs  := greatest(coalesce(new.repas_soirs, 0), 0);
      new.hotel_cost := new.hotel_nights * 120;
      new.repas_cost := new.repas_soirs * 18;
      new.ouverture_cost := case when new.ouverture then 150 else 0 end;
    else
      new.period_cost := 0; new.extra_hours := 0;
      new.hotel_nights := 0; new.repas_soirs := 0; new.ouverture := false;
    end if;
  elsif new.type_id = 'annulation' then
    -- pénalité d'annulation tardive : 30 % du coût horaire des heures annulées
    new.penalite := round(round(hourly * coalesce(new.hours, 0)) * 0.30);
    new.period_cost := new.penalite;
    new.period_start := false; new.extra_hours := 0;
    new.hotel_nights := 0; new.repas_soirs := 0; new.ouverture := false;
  else
    new.period_cost := 0; new.period_start := false; new.extra_hours := 0;
    new.hotel_nights := 0; new.repas_soirs := 0; new.ouverture := false;
  end if;
  return new;
end $$;
drop trigger if exists assignments_cost_guard on public.assignments;
create trigger assignments_cost_guard before insert or update on public.assignments
  for each row execute function public.jcf_assignment_cost_guard();

-- Planning sans montants pour les collaborateurs et les magasins sans prix
create or replace function public.jcf_my_planning()
returns setof public.assignments language sql stable security definer set search_path to '' as $$
  select a.id, a.collaborator_id, a.date, a.location_id, a.type_id, a.hours, a.booking_type,
         0::numeric, a.hotel_nights, 0::numeric, a.repas_soirs, 0::numeric, a.ouverture, 0::numeric, 0::numeric,
         a.created_at, a.source, a.period_start, a.extra_hours
  from public.assignments a
  where (public.jcf_role() = 'replacement' and a.collaborator_id = public.jcf_collaborator_id())
     or (public.jcf_role() = 'store' and not public.jcf_can_see_prices() and a.location_id = public.jcf_location_id())
$$;

-- Suppression par un magasin sans prix (les lignes ne lui sont plus lisibles directement)
create or replace function public.jcf_store_delete(p_id text)
returns boolean language plpgsql security definer set search_path to '' as $$
declare n int;
begin
  delete from public.assignments a
   where a.id = p_id and public.jcf_role() = 'store'
     and ((a.location_id = public.jcf_location_id() and a.type_id = 'work')
       or (a.type_id = 'recup' and public.jcf_store_staff(a.collaborator_id)));
  get diagnostics n = row_count;
  return n > 0;
end $$;

revoke execute on function public.jcf_can_see_prices(), public.jcf_my_planning(), public.jcf_store_delete(text) from public, anon;
grant execute on function public.jcf_can_see_prices(), public.jcf_my_planning(), public.jcf_store_delete(text) to authenticated;
revoke execute on function public.jcf_assignment_cost_guard() from public, anon, authenticated;

