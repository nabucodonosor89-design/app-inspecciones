-- ============================================================
-- Nuevo contador (físico + acumulado) — parte 1: tabla, offset, RPCs y aviso (03/12/2026)
-- Spec: proyecto claude/prompt-cowork-nuevo-contador-v1.md (aprobado por Andrés 02/12/2026)
--
-- Cuando cambian el horómetro/odómetro, el físico vuelve a cero pero SAP sigue acumulando.
-- Evelyn registra la FECHA del cambio y el VALOR con que arrancó el nuevo; el último valor del viejo
-- lo propone la app desde los partes. Acumulado de una lectura física v (equipo, unidad, fecha f):
--   v + Σ (valor_final_viejo − valor_nuevo) de los cambios vigentes con fecha ≤ f
-- (lecturas del mismo día del cambio = contador nuevo).
-- ============================================================

create table if not exists public.equipo_cambios_contador (
  id bigserial primary key,
  equipo text not null,                              -- ID técnico
  unidad text not null check (unidad in ('h', 'km')),
  fecha date not null,                               -- fecha del cambio
  valor_nuevo numeric not null check (valor_nuevo >= 0),
  valor_final_viejo numeric not null check (valor_final_viejo >= 0),
  nota text,
  cargado_por uuid,
  cargado_en timestamptz not null default now(),
  anulado_en timestamptz,
  anulado_por uuid
);
create index if not exists equipo_cambios_contador_idx
  on public.equipo_cambios_contador (equipo, unidad, fecha) where anulado_en is null;
create unique index if not exists equipo_cambios_contador_uno_por_dia
  on public.equipo_cambios_contador (equipo, unidad, fecha) where anulado_en is null;
alter table public.equipo_cambios_contador enable row level security;   -- sin políticas: todo por RPC
revoke all on public.equipo_cambios_contador from anon, authenticated;

-- ---------- offset acumulado (interno) ----------
-- p_fecha null = offset vigente hoy (todos los cambios).
-- sin SET search_path para que Postgres la incruste en las consultas (los que la llaman ya fijan search_path)
create or replace function public.contador_offset(p_equipo text, p_unidad text, p_fecha date)
returns numeric language sql stable as $$
  select coalesce(sum(c.valor_final_viejo - c.valor_nuevo), 0)
  from public.equipo_cambios_contador c
  where c.anulado_en is null and c.equipo = upper(trim(p_equipo)) and c.unidad = p_unidad
    and (p_fecha is null or c.fecha <= p_fecha)
$$;
revoke all on function public.contador_offset(text, text, date) from public, anon, authenticated;

-- ---------- propuesta: último parte válido antes de la fecha y primero desde la fecha ----------
create or replace function public.contador_cambio_propuesta(p_equipo text, p_unidad text, p_fecha date)
returns table(viejo_fecha date, viejo_valor numeric, nuevo_fecha date, nuevo_valor numeric)
language sql stable security definer set search_path to 'public' as $$
  select a.fecha, a.v, d.fecha, d.v
  from (select 1) x
  left join lateral (
    select p.fecha, max(p.contador_fin) v from pd_partes_vigentes p
    where p.valido and p.equipo = upper(trim(p_equipo)) and p.modo = p_unidad and p.contador_fin is not null and p.fecha < p_fecha
    group by p.fecha order by p.fecha desc limit 1) a on true
  left join lateral (
    select p.fecha, min(least(coalesce(p.contador_ini, p.contador_fin), p.contador_fin)) v from pd_partes_vigentes p
    where p.equipo = upper(trim(p_equipo)) and p.modo = p_unidad and p.contador_fin is not null and p.fecha >= p_fecha
    group by p.fecha order by p.fecha limit 1) d on true
  where puede_completar_ordenes()
$$;

-- ---------- aviso: posibles cambios según los partes (último año) ----------
-- Salto = día con parte válido cuyo contador < 50 % del día válido anterior y caída > 50 h / > 1.000 km.
-- No se sugiere si ya hay un cambio vigente del equipo y unidad a ±7 días. Permiso una sola vez; fecha constante (índice).
create or replace function public.contador_cambios_sugeridos(p_equipo text default null)
returns table(equipo text, unidad text, fecha date, valor_nuevo numeric, valor_final_viejo numeric, fecha_final_viejo date)
language sql stable security definer set search_path to 'public' as $$
  with ok as (select puede_completar_ordenes() v),
  d as (
    select p.equipo, p.modo, p.fecha, max(p.contador_fin) c
    from pd_partes p
    where (select v from ok) and p.valido and p.eliminado_en is null and p.contador_fin is not null
      and p.modo in ('h', 'km') and p.fecha >= current_date - 425
      and (p_equipo is null or p.equipo = upper(trim(p_equipo)))
    group by p.equipo, p.modo, p.fecha
  ),
  l as (
    select d.*, lag(d.c) over w prev, lag(d.fecha) over w prev_fecha
    from d window w as (partition by d.equipo, d.modo order by d.fecha)
  ),
  s as (
    select l.* from l
    where l.prev is not null and l.fecha >= current_date - 365
      and l.c < l.prev * 0.5
      and l.prev - l.c > case when l.modo = 'km' then 1000 else 50 end
  )
  select s.equipo, s.modo, s.fecha,
         (select min(least(coalesce(p.contador_ini, p.contador_fin), p.contador_fin)) from pd_partes p
           where p.equipo = s.equipo and p.modo = s.modo and p.fecha = s.fecha and p.valido and p.eliminado_en is null),
         s.prev, s.prev_fecha
  from s
  where not exists (
      select 1 from equipo_cambios_contador x
      where x.anulado_en is null and x.equipo = s.equipo and x.unidad = s.modo
        and x.fecha between s.fecha - 7 and s.fecha + 7)
  order by s.equipo, s.fecha
$$;

-- ---------- estado por equipo (para chips en Bandeja y Desde el último) ----------
create or replace function public.contador_estado_equipos()
returns table(equipo text, ultimo_cambio date, ultimo_cambio_unidad text, sugerido_fecha date, sugerido_unidad text)
language sql stable security definer set search_path to 'public' as $$
  with ok as (select puede_completar_ordenes() v),
  c as (
    select distinct on (x.equipo) x.equipo, x.fecha, x.unidad from equipo_cambios_contador x
    where (select v from ok) and x.anulado_en is null order by x.equipo, x.fecha desc),
  s as (
    select distinct on (g.equipo) g.equipo, g.fecha, g.unidad from contador_cambios_sugeridos() g
    order by g.equipo, g.fecha desc)
  select coalesce(c.equipo, s.equipo), c.fecha, c.unidad, s.fecha, s.unidad
  from c full join s on s.equipo = c.equipo
$$;

-- Equipos (de la lista) con un salto hacia atrás en los partes en el último año. Una sola pasada (interno).
create or replace function public.contador_saltos(p_equipos text[])
returns table(equipo text) language sql stable set search_path to 'public' as $$
  with d as (
    select p.equipo, p.modo, p.fecha, max(p.contador_fin) c
    from pd_partes p
    where p.equipo = any(p_equipos) and p.valido and p.eliminado_en is null and p.contador_fin is not null
      and p.modo in ('h', 'km') and p.fecha >= current_date - 425
    group by p.equipo, p.modo, p.fecha
  ),
  l as (select d.*, lag(d.c) over (partition by d.equipo, d.modo order by d.fecha) prev from d)
  select distinct l.equipo from l
  where l.prev is not null and l.fecha >= current_date - 365
    and l.c < l.prev * 0.5 and l.prev - l.c > case when l.modo = 'km' then 1000 else 50 end
$$;
revoke all on function public.contador_saltos(text[]) from public, anon, authenticated;

create index if not exists sap_cargas_eq_norm_fecha_idx
  on public.sap_cargas_combustible (upper(trim(equipo)), fecha) include (horometro) where horometro > 0;

-- ---------- cambios de un equipo ----------
create or replace function public.contador_cambios_equipo(p_equipo text)
returns table(id bigint, unidad text, fecha date, valor_nuevo numeric, valor_final_viejo numeric, nota text,
              cargado_en timestamptz, cargado_por text, anulado_en timestamptz, anulado_por text)
language sql stable security definer set search_path to 'public' as $$
  select c.id, c.unidad, c.fecha, c.valor_nuevo, c.valor_final_viejo, c.nota,
         c.cargado_en, uc.nombre_completo, c.anulado_en, ua.nombre_completo
  from equipo_cambios_contador c
  left join usuarios uc on uc.id = c.cargado_por
  left join usuarios ua on ua.id = c.anulado_por
  where puede_completar_ordenes() and c.equipo = upper(trim(p_equipo))
  order by c.fecha desc, c.id desc
$$;

-- ---------- cargar ----------
create or replace function public.contador_cambio_cargar(p_equipo text, p_unidad text, p_fecha date,
  p_valor_nuevo numeric, p_valor_final_viejo numeric, p_nota text default null)
returns bigint language plpgsql security definer set search_path to 'public' as $$
declare
  v_eq text := nullif(upper(trim(p_equipo)), '');
  v_id bigint;
begin
  if not puede_completar_ordenes() then raise exception 'Sin permiso'; end if;
  if v_eq is null then raise exception 'Falta el equipo'; end if;
  if p_unidad not in ('h', 'km') then raise exception 'La unidad tiene que ser h o km'; end if;
  if p_fecha is null then raise exception 'Falta la fecha del cambio'; end if;
  if p_fecha > (now() at time zone 'America/Asuncion')::date then raise exception 'La fecha del cambio no puede ser futura'; end if;
  if p_fecha < date '2020-01-01' then raise exception 'Revisá el año de la fecha'; end if;
  if p_valor_nuevo is null or p_valor_nuevo < 0 then raise exception 'Falta el valor con que arrancó el contador nuevo'; end if;
  if p_valor_final_viejo is null or p_valor_final_viejo < 0 then raise exception 'Falta el último valor del contador viejo'; end if;
  if not exists (select 1 from equipos where upper(trim(numero_identificacion)) = v_eq) then
    raise exception 'El equipo % no está en Gestión de Equipos', v_eq;
  end if;
  if exists (select 1 from equipo_cambios_contador where anulado_en is null and equipo = v_eq and unidad = p_unidad and fecha = p_fecha) then
    raise exception 'Ya hay un cambio de contador de % en esa fecha', v_eq;
  end if;
  insert into equipo_cambios_contador (equipo, unidad, fecha, valor_nuevo, valor_final_viejo, nota, cargado_por)
  values (v_eq, p_unidad, p_fecha, p_valor_nuevo, p_valor_final_viejo, nullif(trim(p_nota), ''),
          (select id from usuarios where email = auth.email()))
  returning id into v_id;
  return v_id;
end $$;

-- ---------- anular ----------
create or replace function public.contador_cambio_anular(p_id bigint)
returns void language plpgsql security definer set search_path to 'public' as $$
begin
  if not puede_completar_ordenes() then raise exception 'Sin permiso'; end if;
  update equipo_cambios_contador
     set anulado_en = now(), anulado_por = (select id from usuarios where email = auth.email())
   where id = p_id and anulado_en is null;
  if not found then raise exception 'El cambio no existe o ya estaba anulado'; end if;
end $$;

do $$ declare f text; begin
  foreach f in array array[
    'contador_cambio_propuesta(text, text, date)', 'contador_cambios_sugeridos(text)', 'contador_estado_equipos()',
    'contador_cambios_equipo(text)', 'contador_cambio_cargar(text, text, date, numeric, numeric, text)', 'contador_cambio_anular(bigint)']
  loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;
