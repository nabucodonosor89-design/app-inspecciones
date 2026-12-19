-- ============================================================
-- REPUESTOS — demanda proyectada según el trabajo de los equipos (15/12/2026)
-- Reemplaza, en la pestaña Materiales, el "consumo del año pasado" por
-- "cuántos mantenimientos le tocan a cada equipo en el horizonte, según cómo está trabajando".
-- Decisiones de Andrés (15/12/2026):
--   1. Misma lógica de "falta" que la pestaña Insumos de la Bandeja (ip30_insumos):
--      telemetría JD/CAT → parte (vía mantenimiento_seguimiento_v3). Ritmo: telemetría → parte → GPS.
--   2. Horizonte = plazo_reposicion_meses + margen_meses (hoy 1 + 1 = 60 días).
--   3. Kit = reserva de la última TCPV con reserva del equipo; si no tiene, kit de la familia (rep.kit).
--   4. Ritmo = últimos ventana_ritmo_dias (60). Prueba hacia atrás 15/12: total proyectado ÷ real = 1,04
--      (14 d = 0,68; 30 d = 0,93; 90 d = 1,09).
--   5. Sin lectura de ninguna fuente en dias_sin_trabajo (30) = demanda 0, se listan aparte.
--   6. Convive con el consumo histórico (se muestran los dos); el semáforo usa la proyectada.
--   + Stock por centro de abastecimiento (centros_abastecimiento: 1023/1026 → 1022, 1028/1032 → 1002;
--     el resto = su propio centro), igual que la Bandeja.
-- Dependencia: mantenimiento_seguimiento_v3() devuelve filas solo si puede_completar_ordenes()
-- (usuarios.ve_completar_ordenes). Sin ese permiso, "falta" queda vacío y los equipos caen al
-- método "sin último mantenimiento" (proporcional). Hoy los dos usuarios de Repuestos lo tienen.
-- ============================================================

insert into public.rep_parametros (clave, valor, descripcion) values
  ('ventana_ritmo_dias', 60, 'Días hacia atrás para medir el ritmo de trabajo de cada equipo'),
  ('dias_sin_trabajo', 30, 'Sin lectura con trabajo en estos días = equipo sin trabajo reciente (demanda 0)')
on conflict (clave) do nothing;

create or replace view rep.par as
select coalesce(max(valor) filter (where clave = 'plazo_reposicion_meses'), 1::numeric) as plazo,
       coalesce(max(valor) filter (where clave = 'margen_meses'), 1::numeric) as margen,
       coalesce(max(valor) filter (where clave = 'umbral_kit'), 0.5) as umbral_kit,
       coalesce(max(valor) filter (where clave = 'min_mantenimientos'), 3::numeric) as min_mant,
       coalesce(max(valor) filter (where clave = 'dias_trabado'), 30::numeric) as dias_trabado,
       coalesce(max(valor) filter (where clave = 'centro_stock'), 1002::numeric)::bigint::text as centro,
       coalesce(max(valor) filter (where clave = 'ventana_ritmo_dias'), 60::numeric)::int as ventana,
       coalesce(max(valor) filter (where clave = 'dias_sin_trabajo'), 30::numeric)::int as dias_sin_trabajo
from public.rep_parametros;

-- Ubicación IE36 y centro de abastecimiento de cada equipo (mismo criterio que ip30_insumos)
create or replace view rep.prj_ubic as
select distinct on (e.equipo) e.equipo, e.ubicacion, e.centro,
       case when e.centro is null then null else coalesce(ca.centro_repuestos, e.centro) end as centro_abast
from public.sap_equipos e
left join public.centros_abastecimiento ca on ca.centro_equipo = e.centro
where e.equipo is not null
order by e.equipo, (e.ubicacion is null), e.actualizado_en desc nulls last;

-- Ritmo de trabajo (unidad por día calendario) por equipo y modo, de cada fuente
create or replace view rep.prj_ritmo as
with p as (select ventana, dias_sin_trabajo from rep.par),
tel as (
  select t.equipo, 'h'::text as modo, 1 as prioridad, 'telemetria'::text as fuente,
         (max(t.horometro_cierre) - min(t.horometro_cierre)) / (max(t.fecha) - min(t.fecha))::numeric as ritmo,
         max(t.fecha) as ultima
  from public.telemetria_diario t cross join p
  where t.horometro_cierre is not null and t.fecha >= rep.hoy() - p.ventana
  group by t.equipo, p.dias_sin_trabajo
  having max(t.fecha) >= rep.hoy() - p.dias_sin_trabajo and max(t.fecha) - min(t.fecha) >= 14
),
pd_fin as (
  select distinct on (c.equipo, c.modo) c.equipo, c.modo, c.fecha, c.contador
  from public.pd_contador_diario c
  -- escalar (no join con p) para que el filtro baje al índice de pd_partes
  where c.fecha >= rep.hoy() - (select dias_sin_trabajo from rep.par) and c.fecha <= rep.hoy()
  order by c.equipo, c.modo, c.fecha desc
),
pd as (
  select f.equipo, f.modo, 2 as prioridad, 'parte'::text as fuente,
         (f.contador - i.contador) / (f.fecha - i.fecha)::numeric as ritmo, f.fecha as ultima
  from pd_fin f cross join p
  cross join lateral (
    select x.fecha, x.contador from (
      (select c.fecha, c.contador, 1 as pref from public.pd_contador_diario c
       where c.equipo = f.equipo and c.modo = f.modo and c.fecha <= f.fecha - p.ventana
       order by c.fecha desc limit 1)
      union all
      (select c.fecha, c.contador, 2 from public.pd_contador_diario c
       where c.equipo = f.equipo and c.modo = f.modo and c.fecha > f.fecha - p.ventana
       order by c.fecha limit 1)
    ) x order by x.pref limit 1
  ) i
  where f.fecha - i.fecha >= 14
),
gps as (
  select c.nombre_movil as equipo, m.modo, 3 as prioridad, 'gps'::text as fuente,
         sum(case when m.modo = 'h' then coalesce(c.horas_marcha, 0) else coalesce(c.distancia_km, 0) end)
           / p.ventana::numeric as ritmo,
         max(c.fecha) filter (where coalesce(c.horas_marcha, 0) + coalesce(c.distancia_km, 0) > 0) as ultima
  from public.consumo_combustible c cross join p cross join (values ('h'), ('km')) m(modo)
  where c.fecha >= rep.hoy() - p.ventana and c.fecha < rep.hoy()
    -- GPS trabado (≥ 15 h y 0 km) no cuenta, igual que Uso de equipos
    and not (coalesce(c.horas_marcha, 0) >= 15 and coalesce(c.distancia_km, 0) = 0)
  group by c.nombre_movil, m.modo, p.ventana, p.dias_sin_trabajo
  having max(c.fecha) filter (where coalesce(c.horas_marcha, 0) + coalesce(c.distancia_km, 0) > 0)
         >= rep.hoy() - p.dias_sin_trabajo
)
select * from tel
union all
-- el contador no baja (cambio de contador) ni salta más que el máximo de un día
select * from pd where ritmo >= 0 and ritmo <= case when modo = 'km' then 1500 else 24 end
union all
select * from gps;

-- Centro de repuestos efectivo (solo Repuestos; no toca centros_abastecimiento, que usa la Bandeja):
-- un centro de abastecimiento que en los últimos 12 meses abasteció menos de la mitad de las posiciones
-- TCPV de sus propios equipos se trata como 1002 (Ypané). Al 15/12/2026: 1022 97 %, 1002 87 %, 1033 56 %,
-- 1005 64 % → propios; 1034 Paracel 46 %, 1001, 1003, 1017, 1020, 1031 → 1002.
create or replace view rep.prj_centros as
select u.centro_abast as centro,
       count(*) as posiciones_12m,
       count(*) filter (where rp.centro = u.centro_abast) as posiciones_propias,
       round(count(*) filter (where rp.centro = u.centro_abast)::numeric / count(*), 2) as propio,
       case when u.centro_abast = '1002' or count(*) filter (where rp.centro = u.centro_abast)::numeric / count(*) >= 0.5
            then u.centro_abast else '1002' end as centro_repuestos
from public.sap_reservas_pos rp
join public.sap_ordenes o on o.orden = rp.orden
join public.sap_equipos s on s.equipo_sap = o.equipo_sap
join rep.prj_ubic u on u.equipo = s.equipo
where o.clase_orden = 'TCPV' and o.fecha_entrada >= rep.hoy() - 365 and u.centro_abast is not null
group by u.centro_abast;

-- Proyección por equipo: cuántos mantenimientos le tocan en el horizonte
-- (prj_ritmo y los kits se materializan una vez: como subconsulta por fila tardaba ~38 s)
create or replace view rep.prj_equipos as
with p as (select *, ((plazo + margen) * 30)::numeric as horizonte from rep.par),
seg as (select * from public.mantenimiento_seguimiento_v3()),
tel as (
  select distinct on (t.equipo) t.equipo, t.fuente, t.fecha, t.horometro_cierre
  from public.telemetria_diario t
  where t.horometro_cierre is not null and t.fecha >= rep.hoy() - 7
  order by t.equipo, t.fecha desc
),
-- "falta": misma regla que ip30_insumos
calc as (
  select s.equipo, s.periodo_unidad,
    case
      when tel.equipo is not null and coalesce(s.periodo_unidad, 'h') = 'h' and tel.fecha >= s.service_fecha
           and tel.horometro_cierre - s.service_contador >= 0
        then s.periodo - (tel.horometro_cierre - s.service_contador)
      when s.por_parte is not null and s.por_parte >= 0 and (s.periodo_unidad is null or s.pd_modo = s.periodo_unidad)
        then s.periodo - s.por_parte
    end as falta,
    case
      when tel.equipo is not null and coalesce(s.periodo_unidad, 'h') = 'h' and tel.fecha >= s.service_fecha
           and tel.horometro_cierre - s.service_contador >= 0
        then tel.fuente
      when s.por_parte is not null and s.por_parte >= 0 and (s.periodo_unidad is null or s.pd_modo = s.periodo_unidad)
        then 'parte'
    end as fuente_falta,
    s.service_fecha
  from seg s left join tel on tel.equipo = s.equipo
  where s.periodo is not null and s.service_fecha is not null
    and coalesce(s.service_contador_estado, '') <> 'pendiente' and s.service_contador is not null
),
rt_all as materialized (select * from rep.prj_ritmo),
rt1 as (select distinct on (equipo, modo) equipo, modo, ritmo, fuente, ultima from rt_all order by equipo, modo, prioridad),
rt_modo as (select distinct on (equipo) equipo, modo from rt_all order by equipo, prioridad, ultima desc),
kf as materialized (select distinct familia from rep.kit),
base as (
  select r.equipo_id, r.equipo, r.familia, e.periodo_mtto as periodo, e.periodo_mtto_unidad as unidad_periodo,
         u.ubicacion, u.centro_abast
  from rep.equipos r
  join public.equipos e on e.id = r.equipo_id
  left join rep.prj_ubic u on u.equipo = r.equipo
  where coalesce(e.tipo_equipo, '') <> 'S'
),
ord as materialized (
  select s.equipo, o.orden, o.fecha_entrada,
         exists (select 1 from public.sap_reservas_pos rp where rp.orden = o.orden) as con_reserva
  from public.sap_ordenes o join public.sap_equipos s on s.equipo_sap = o.equipo_sap
  where o.clase_orden = 'TCPV' and s.equipo is not null
),
kit_eq as (
  select distinct on (equipo) equipo, orden, fecha_entrada from ord where con_reserva order by equipo, orden desc
),
t12 as (
  select equipo, count(distinct orden) as n from ord where fecha_entrada >= rep.hoy() - 365 group by equipo
),
b2 as (
  select b.*, c.falta, c.fuente_falta,
         coalesce(b.unidad_periodo, c.periodo_unidad, rm.modo, 'h') as unidad
  from base b left join calc c on c.equipo = b.equipo
  left join rt_modo rm on rm.equipo = b.equipo
),
b3 as (
  select b2.*, rt.ritmo, rt.fuente as fuente_ritmo, rt.ultima as ultima_lectura,
         ke.orden as kit_orden, ke.fecha_entrada as kit_fecha,
         coalesce(t12.n, 0) as tcpv_12m,
         case when ke.orden is not null then 'equipo'
              when b2.familia in (select familia from kf) then 'familia' end as kit_origen
  from b2
  left join rt1 rt on rt.equipo = b2.equipo and rt.modo = b2.unidad
  left join kit_eq ke on ke.equipo = b2.equipo
  left join t12 on t12.equipo = b2.equipo
)
select b3.equipo_id, b3.equipo, b3.familia, b3.ubicacion, b3.centro_abast, b3.unidad, b3.periodo,
       b3.falta, b3.fuente_falta, round(b3.ritmo, 2) as ritmo, b3.fuente_ritmo, b3.ultima_lectura,
       p.horizonte::int as horizonte_dias,
       round(b3.ritmo * p.horizonte, 1) as trabajo_horizonte,
       case
         when b3.ritmo is null or b3.ritmo = 0 then 'sin_trabajo'
         when b3.periodo is null or b3.periodo <= 0 then 'sin_periodo'
         when b3.falta is null then 'sin_ultimo'
         else 'calculado'
       end as metodo,
       round(case
         when b3.ritmo is null or b3.ritmo = 0 then 0
         -- sin período: al ritmo de preventivas del último año
         when b3.periodo is null or b3.periodo <= 0 then b3.tcpv_12m * p.horizonte / 365.0
         -- sin último mantenimiento: proporcional (puede ser fracción)
         when b3.falta is null then b3.ritmo * p.horizonte / b3.periodo
         when b3.ritmo * p.horizonte >= greatest(b3.falta, 0)
           then 1 + floor((b3.ritmo * p.horizonte - greatest(b3.falta, 0)) / b3.periodo)
         else 0
       end, 2) as mantenimientos,
       b3.kit_origen, b3.kit_orden, b3.kit_fecha,
       (b3.kit_fecha < rep.hoy() - 365) as kit_viejo,
       b3.tcpv_12m,
       coalesce(pc.centro_repuestos, b3.centro_abast) as centro_repuestos
from b3 cross join p
left join rep.prj_centros pc on pc.centro = b3.centro_abast
where b3.kit_origen is not null;

-- ------------------------------------------------------------
-- FOTO (snapshot): calcular todo en vivo tarda ~15 s (más que el statement_timeout de 8 s de la app).
-- rep_proy_refrescar() guarda la proyección en rep.proy_* y la app lee la foto.
-- Corre por pg_cron (07:40 y 13:40 Asunción) y a mano: select rep_proy_refrescar();
-- ------------------------------------------------------------

-- mantenimiento_seguimiento_v3 (y su base) solo devuelven filas si puede_completar_ordenes().
-- Se agrega session_user = 'postgres' (pg_cron / SQL Editor) para que el refresco programado funcione.
-- Las llamadas desde la app entran con session_user = authenticator: para ellas no cambia nada.
create or replace function public.puede_completar_ordenes()
returns boolean language sql stable security definer set search_path to 'public' as $$
  select session_user = 'postgres' or exists (
    select 1 from usuarios
    where email = auth.email() and activo = true and ve_completar_ordenes = true
  )
$$;

create table if not exists rep.proy_equipos as select * from rep.prj_equipos with no data;

-- Demanda por equipo × material en el horizonte (lee la foto de equipos)
create or replace view rep.prj_demanda as
with pe as (select * from rep.proy_equipos where mantenimientos > 0),
ke as (
  select r.orden, r.material, sum(r.cantidad_necesaria) as cantidad
  from public.sap_reservas_pos r
  where r.orden in (select kit_orden from pe where kit_origen = 'equipo')
    and r.material is not null and r.cantidad_necesaria > 0
  group by r.orden, r.material
),
kf as materialized (select familia, material, cantidad_por_mantenimiento as cantidad from rep.kit)
select pe.equipo, pe.centro_repuestos as centro, ke.material, ke.cantidad as cantidad_por_mantenimiento,
       pe.mantenimientos, round(pe.mantenimientos * ke.cantidad, 2) as demanda, pe.kit_origen, pe.kit_orden
from pe join ke on pe.kit_origen = 'equipo' and ke.orden = pe.kit_orden
union all
select pe.equipo, pe.centro_repuestos, kf.material, kf.cantidad,
       pe.mantenimientos, round(pe.mantenimientos * kf.cantidad, 2), pe.kit_origen, pe.kit_orden
from pe join kf on pe.kit_origen = 'familia' and kf.familia = pe.familia;

create table if not exists rep.proy_demanda as select * from rep.prj_demanda with no data;

-- Materiales por centro de repuestos: demanda proyectada vs stock del centro (lee la foto de demanda)
create or replace view rep.prj_materiales as
with p as (select *, ((plazo + margen) * 30)::numeric as horizonte from rep.par),
dem as (
  select centro, material, sum(demanda) as demanda, count(distinct equipo) as equipos,
         count(distinct equipo) filter (where kit_origen = 'familia') as equipos_kit_familia
  from rep.proy_demanda where centro is not null group by centro, material
),
kitmat as materialized (select distinct material from rep.kit),
hist as (
  select rp.centro, rp.material,
         sum(greatest(rp.cantidad_necesaria - coalesce(rp.cantidad_pendiente, 0), 0)) as consumo_12m
  from public.sap_reservas_pos rp join public.sap_ordenes o on o.orden = rp.orden
  where o.fecha_entrada >= rep.hoy() - 365 and rp.material is not null
  group by rp.centro, rp.material
),
univ as (
  select centro, material from dem
  union
  -- materiales de kit con consumo en el centro aunque no tengan demanda proyectada
  select h.centro, h.material from hist h
  where h.consumo_12m > 0 and h.material in (select material from kitmat) and h.centro in (select centro from dem)
),
-- último corte de stock solo de los centros con demanda + 1002, por índice (sap_stock tiene ~680 mil filas)
cen as (select distinct centro from dem union select '1002'),
cortes as (
  select c.centro, (select max(s.a_fecha) from public.sap_stock s where s.centro = c.centro) as a_fecha from cen c
),
stk as (
  select s.centro, s.material, sum(s.stock_cierre) as stock
  from public.sap_stock s join cortes c on c.centro = s.centro and c.a_fecha = s.a_fecha
  where s.material in (select material from univ)
  group by s.centro, s.material
),
den as (
  select c.centro, (select s.denom_centro from public.sap_stock s
                    where s.centro = c.centro and s.a_fecha = c.a_fecha limit 1) as denom
  from cortes c
),
descr as (
  select distinct on (rp.material) rp.material, rp.descripcion, rp.unidad
  from public.sap_reservas_pos rp where rp.material in (select material from univ)
  order by rp.material, rp.actualizado_en desc nulls last
),
b as (
  select u.centro, den.denom as centro_nombre, u.material, d.descripcion, d.unidad,
         rep.tipo_material(d.descripcion) as tipo,
         coalesce(dem.demanda, 0) as demanda_horizonte,
         coalesce(dem.demanda, 0) / (p.horizonte / 30.0) as demanda_mensual,
         coalesce(h.consumo_12m, 0) as consumo_12m,
         coalesce(h.consumo_12m, 0) / 12.0 as consumo_mensual,
         coalesce(s.stock, 0) as stock,
         case when u.centro <> '1002' then coalesce(s2.stock, 0) end as stock_1002,
         coalesce(dem.equipos, 0) as equipos,
         coalesce(dem.equipos_kit_familia, 0) as equipos_kit_familia,
         p.plazo, p.margen, p.horizonte
  from univ u cross join p
  left join dem on dem.centro = u.centro and dem.material = u.material
  left join hist h on h.centro = u.centro and h.material = u.material
  left join stk s on s.centro = u.centro and s.material = u.material
  left join stk s2 on s2.centro = '1002' and s2.material = u.material
  left join den on den.centro = u.centro
  left join descr d on d.material = u.material
)
select centro, centro_nombre, material, descripcion, unidad, tipo,
       round(demanda_horizonte, 2) as demanda_horizonte, round(demanda_mensual, 2) as demanda_mensual,
       consumo_12m, round(consumo_mensual, 2) as consumo_mensual, stock, stock_1002, equipos, equipos_kit_familia,
       case when demanda_mensual > 0 then round(stock / demanda_mensual, 2) end as cobertura_meses,
       greatest(round(demanda_horizonte - stock, 2), 0) as faltante,
       case
         when demanda_mensual = 0 then 'sin_demanda'
         when stock / demanda_mensual < plazo then 'riesgo'
         when stock / demanda_mensual < plazo + margen then 'atencion'
         else 'ok'
       end as estado,
       horizonte::int as horizonte_dias
from b;

create table if not exists rep.proy_materiales as select * from rep.prj_materiales with no data;

create table if not exists rep.proy_meta (
  id bigint generated always as identity primary key,
  calculado_en timestamptz not null default now(),
  segundos numeric,
  equipos int,
  materiales int,
  por text
);

revoke all on rep.proy_equipos, rep.proy_demanda, rep.proy_materiales, rep.proy_meta from public, anon, authenticated;

create or replace function public.rep_proy_refrescar()
returns json language plpgsql security definer set search_path to 'public' as $$
declare
  t0 timestamptz := clock_timestamp();
  n_eq int; n_mat int;
begin
  if session_user <> 'postgres' and not exists (
    select 1 from usuarios where email = auth.email() and activo and ve_repuestos and ve_completar_ordenes
  ) then
    raise exception 'Sin permiso para recalcular la proyección de repuestos';
  end if;
  truncate rep.proy_equipos;
  insert into rep.proy_equipos select * from rep.prj_equipos;
  get diagnostics n_eq = row_count;
  truncate rep.proy_demanda;
  insert into rep.proy_demanda select * from rep.prj_demanda;
  truncate rep.proy_materiales;
  insert into rep.proy_materiales select * from rep.prj_materiales;
  get diagnostics n_mat = row_count;
  insert into rep.proy_meta (segundos, equipos, materiales, por)
  values (round(extract(epoch from clock_timestamp() - t0)::numeric, 1), n_eq, n_mat, coalesce(auth.email(), session_user));
  return json_build_object('ok', true, 'equipos', n_eq, 'materiales', n_mat,
                           'segundos', round(extract(epoch from clock_timestamp() - t0)::numeric, 1));
end $$;
revoke all on function public.rep_proy_refrescar() from public, anon;
grant execute on function public.rep_proy_refrescar() to authenticated;

-- Vistas públicas: leen la foto. Mismo patrón que el resto de Repuestos (dueño postgres, filtran por usuario activo)
drop view if exists public.v_rep_proy_equipos, public.v_rep_proy_demanda, public.v_rep_proy_materiales;
create view public.v_rep_proy_equipos as
select * from rep.proy_equipos where (select public.corr_usuario_activo());
create view public.v_rep_proy_demanda as
select * from rep.proy_demanda where (select public.corr_usuario_activo());
create view public.v_rep_proy_materiales as
select * from rep.proy_materiales where (select public.corr_usuario_activo());
create or replace view public.v_rep_proy_meta as
select m.calculado_en, m.segundos, m.equipos, m.materiales,
       (select horizonte_dias from rep.proy_materiales limit 1) as horizonte_dias,
       (select ventana from rep.par) as ventana_ritmo_dias
from rep.proy_meta m where (select public.corr_usuario_activo())
order by m.id desc limit 1;

revoke all on public.v_rep_proy_equipos, public.v_rep_proy_demanda, public.v_rep_proy_materiales, public.v_rep_proy_meta from anon, public;
grant select on public.v_rep_proy_equipos, public.v_rep_proy_demanda, public.v_rep_proy_materiales, public.v_rep_proy_meta to authenticated;

-- Refresco programado: 07:40 y 13:40 Asunción (servidor UTC, Paraguay UTC−3)
select cron.schedule('rep_proyeccion_refresco', '40 10,16 * * *', $$select public.rep_proy_refrescar()$$);

select public.rep_proy_refrescar();

-- ------------------------------------------------------------
-- 15/12/2026 13:50 — v_rep_resumen daba timeout en la app (57014): recalculaba rep.materiales 4 veces
-- y rep.pendientes 3 (~7,4 s medido; con las consultas en paralelo de la pantalla pasaba los 8 s).
-- Ahora cada fuente se calcula una sola vez (~2 s). Mismas columnas y mismo resultado.
-- ------------------------------------------------------------
create or replace view public.v_rep_resumen as
with m as materialized (select estado from rep.materiales),
pe as materialized (select lectura from rep.pendientes)
select (select count(*) from m where estado = 'riesgo') as materiales_riesgo,
       (select count(*) from m where estado = 'atencion') as materiales_atencion,
       (select count(*) from m where estado = 'ok') as materiales_ok,
       (select count(*) from m where estado = 'sin_consumo') as materiales_sin_consumo,
       (select count(distinct kit.familia) from rep.kit) as familias_con_kit,
       (select count(*) from rep.equipos where equipos.familia is null) as equipos_sin_familia,
       (select count(*) from pe where lectura = 'trabado') as pendientes_trabado,
       (select count(*) from pe where lectura = 'en_curso') as pendientes_en_curso,
       (select count(*) from pe where lectura = 'cerrada_sin_consumo') as pendientes_cerrada_sin_consumo,
       (select max(s.a_fecha) from public.sap_stock s where s.centro = (select centro from rep.par)) as corte_stock_ypane,
       (select max(sap_ingestas.procesado_en) from public.sap_ingestas where sap_ingestas.fuente = 'trabajo') as ordenes_procesado_en,
       (select max(sap_ingestas.procesado_en) from public.sap_ingestas where sap_ingestas.fuente = 'reservas') as reservas_procesado_en
where (select public.corr_usuario_activo());
