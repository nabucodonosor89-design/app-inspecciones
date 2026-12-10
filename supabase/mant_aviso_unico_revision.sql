-- ============================================================
-- Revisión de lo existente antes de corregir (mant_aviso_unico.sql, 10/12/2026)
-- SOLO LECTURA: no modifica datos. Las correcciones las decide Andrés con David caso por caso
-- (corregir el equipo del mantenimiento en la app, o pedir la corrección en SAP).
-- Correr en el SQL Editor de Supabase.
-- ============================================================

-- 1. Avisos cargados en mantenimientos de más de un equipo (al 10/12/2026: 15).
--    Mientras existan, el aviso queda bloqueado para altas nuevas en cualquiera de los dos equipos.
with dup as (
  select corr_norm(numero_aviso) as aviso_n
  from mantenimientos
  where corr_norm(numero_aviso) is not null
  group by 1
  having count(distinct equipo_id) > 1
)
select d.aviso_n as aviso,
       e.numero_identificacion as equipo_app,
       v.equipo_sap,
       m.estado,
       m.numero_orden,
       m.created_at::date as cargado,
       m.descripcion_averia,
       m.id as mantenimiento_id
from dup d
join mantenimientos m on corr_norm(m.numero_aviso) = d.aviso_n
join equipos e on e.id = m.equipo_id
left join corr.mant_vs_sap v on v.id = m.id
order by d.aviso_n, m.created_at;

-- 2. Correctivos de los últimos 6 meses cuyo equipo no coincide con el equipo real de SAP
--    (al 10/12/2026: 23; sin revisar en total: ver mant_equipo_sap_distintos()).
select v.equipo_app, v.equipo_sap, v.sap_orden, v.aviso_n as aviso, v.estado,
       v.created_at::date as cargado, v.revisado, v.id as mantenimiento_id
from corr.mant_vs_sap v
where v.distinto and v.created_at >= now() - interval '6 months'
order by v.revisado, v.created_at desc;
