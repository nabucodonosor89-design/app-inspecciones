-- ============================================================
-- Mantenimientos: un aviso = un equipo, y el seguimiento sigue al mantenimiento (10/12/2026)
-- Spec: prompt-cowork-mantenimiento-aviso-unico-v1.md
--
-- Caso que lo originó: aviso 10016165 cargado primero en VL-CN045 (equivocado) y después
-- en VL-CN054; el hilo de seguimiento quedó en VL-CN045.
--
-- 1. Bloqueo: un aviso no puede estar en mantenimientos de dos equipos distintos (trigger).
-- 2. mant_validar_aviso(): validación previa para el formulario (duplicado, equipo SAP, reportes de residentes).
-- 3. El hilo sigue al mantenimiento: corr_seg_alinear_equipo() (trigger + sync).
-- 4. Indicador "equipo no coincide con SAP" (equipo REAL de SAP = equipo_sap → sap_equipos.equipo,
--    NO sap_ordenes.equipo que a veces trae el centro de costo) + revisiones.
-- 5. Alerta falta_mantenimiento y equipo_distinto recalculado en corr_seg_listar().
-- 6. mant_vincular_reporte(): asociar un reporte de residente al registrar el mantenimiento.
-- 7. Resumen diario: bloques "Equipo no coincide con SAP" y "Falta mantenimiento".
-- Idempotente.
-- ============================================================

-- ------------------------------------------------------------
-- 0. Índices de apoyo
-- ------------------------------------------------------------
create index if not exists mantenimientos_aviso_n_idx on public.mantenimientos (public.corr_norm(numero_aviso));
create index if not exists mantenimientos_orden_n_idx on public.mantenimientos (public.corr_norm(numero_orden));

-- ------------------------------------------------------------
-- 1. Revisiones del indicador (una revisión vale mientras el par app/SAP sea el mismo)
-- ------------------------------------------------------------
create table if not exists public.mant_equipo_sap_revisiones (
  id bigserial primary key,
  mantenimiento_id uuid not null references public.mantenimientos(id) on delete cascade,
  equipo_app text not null,
  equipo_sap text not null,
  nota text,
  revisado_por uuid references public.usuarios(id),
  revisado_en timestamptz not null default now()
);
create index if not exists mant_equipo_sap_revisiones_mant_idx on public.mant_equipo_sap_revisiones (mantenimiento_id);
alter table public.mant_equipo_sap_revisiones enable row level security;
revoke all on public.mant_equipo_sap_revisiones from anon, authenticated;
comment on table public.mant_equipo_sap_revisiones is
  'Mantenimientos cuyo equipo no coincide con el de SAP y alguien marcó "Revisado, es correcto". Vale solo para ese par (equipo_app, equipo_sap). Solo por RPC.';

-- ------------------------------------------------------------
-- 2. Mantenimiento correctivo vs equipo real de SAP (privado)
-- ------------------------------------------------------------
create or replace view corr.mant_vs_sap as
select m.id,
       m.equipo_id,
       e.numero_identificacion as equipo_app,
       m.estado,
       m.created_at,
       m.updated_at,
       public.corr_norm(m.numero_aviso) as aviso_n,
       public.corr_norm(m.numero_orden) as orden_n,
       so.orden as sap_orden,
       se.equipo as equipo_sap,
       (se.equipo is not null and upper(se.equipo) <> upper(e.numero_identificacion)) as distinto,
       exists (select 1 from public.mant_equipo_sap_revisiones r
               where r.mantenimiento_id = m.id and r.equipo_app = e.numero_identificacion and r.equipo_sap = se.equipo) as revisado
from public.mantenimientos m
join public.equipos e on e.id = m.equipo_id
left join lateral (
  select x.orden, x.equipo_sap from (
    select s.orden, s.equipo_sap, 1 as pr, s.fecha_entrada from public.sap_ordenes s
     where public.corr_norm(s.orden::text) = public.corr_norm(m.numero_orden)
    union all
    select s.orden, s.equipo_sap, 2 as pr, s.fecha_entrada from public.sap_ordenes s
     where public.corr_norm(s.aviso::text) = public.corr_norm(m.numero_aviso)
  ) x
  order by x.pr, x.fecha_entrada desc nulls last, x.orden desc
  limit 1
) so on true
left join public.sap_equipos se on se.equipo_sap = so.equipo_sap
where m.tipo_mantenimiento = 'Correctivo';

-- ------------------------------------------------------------
-- 3. Bloqueo de aviso duplicado en otro equipo
-- ------------------------------------------------------------
create or replace function public.mant_aviso_unico_trg()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_a text := corr_norm(new.numero_aviso);
  r record;
begin
  if v_a is null then return new; end if;
  if tg_op = 'UPDATE' and corr_norm(old.numero_aviso) is not distinct from v_a and old.equipo_id = new.equipo_id then
    return new;  -- no cambió aviso ni equipo: los duplicados viejos no bloquean otras ediciones
  end if;
  select m.id, e.numero_identificacion as eq, m.estado into r
  from mantenimientos m join equipos e on e.id = m.equipo_id
  where corr_norm(m.numero_aviso) = v_a and m.id <> new.id and m.equipo_id <> new.equipo_id
  order by (m.estado <> 'Taller Salida') desc, m.created_at desc
  limit 1;
  if found then
    raise exception 'AVISO_DUPLICADO|%|%|%', r.id, r.eq, r.estado
      using hint = format('El aviso %s ya está cargado en %s (%s). Un aviso es de un solo equipo: corregí el equipo de ese mantenimiento.', v_a, r.eq, r.estado);
  end if;
  return new;
end $$;

drop trigger if exists trg_mant_aviso_unico on public.mantenimientos;
create trigger trg_mant_aviso_unico
  before insert or update of numero_aviso, equipo_id on public.mantenimientos
  for each row execute function public.mant_aviso_unico_trg();

-- ------------------------------------------------------------
-- 4. El hilo sigue al mantenimiento
-- ------------------------------------------------------------
create or replace function public.corr_seg_alinear_equipo(p_aviso text default null, p_orden text default null)
returns int language plpgsql security definer set search_path = public as $$
declare r record; n int := 0;
begin
  for r in
    with mv as materialized (
      select v.id, v.equipo_app, v.aviso_n, v.orden_n, v.estado, v.created_at
      from corr.mant_vs_sap v
      where (p_aviso is null and p_orden is null) or v.aviso_n = p_aviso or v.orden_n = p_orden
    ),
    mv_av as (select distinct on (aviso_n) * from mv where aviso_n is not null
              order by aviso_n, (estado <> 'Taller Salida') desc, created_at desc),
    mv_or as (select distinct on (orden_n) * from mv where orden_n is not null
              order by orden_n, (estado <> 'Taller Salida') desc, created_at desc)
    select s.id, s.equipo as eq_viejo,
           coalesce(a.equipo_app, b.equipo_app) as eq_nuevo,
           coalesce(a.id, b.id) as mant_id
    from corr_seguimientos s
    left join mv_av a on a.aviso_n = s.aviso::text
    left join mv_or b on b.orden_n = s.orden::text
    where not s.terminado
      and coalesce(a.id, b.id) is not null
      and upper(s.equipo) is distinct from upper(coalesce(a.equipo_app, b.equipo_app))
  loop
    update corr_seguimientos s
       set equipo = r.eq_nuevo,
           ubicacion = coalesce((select i.ubicacion from corr.par_inventario i where i.equipo = r.eq_nuevo), s.ubicacion),
           actualizado_en = now()
     where s.id = r.id;
    insert into corr_seguimientos_log (accion, seguimiento_id, equipo, detalle)
    values ('equipo_corregido', r.id, r.eq_nuevo, format('de %s a %s · mantenimiento %s', r.eq_viejo, r.eq_nuevo, r.mant_id));
    n := n + 1;
  end loop;
  return n;
end $$;
revoke execute on function public.corr_seg_alinear_equipo(text, text) from public, anon, authenticated;

create or replace function public.mant_alinear_hilo_trg()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  begin
    perform corr_seg_alinear_equipo(corr_norm(new.numero_aviso), corr_norm(new.numero_orden));
    if tg_op = 'UPDATE' and (corr_norm(old.numero_aviso) is distinct from corr_norm(new.numero_aviso)
                             or corr_norm(old.numero_orden) is distinct from corr_norm(new.numero_orden)) then
      perform corr_seg_alinear_equipo(corr_norm(old.numero_aviso), corr_norm(old.numero_orden));
    end if;
  exception when others then
    raise warning 'mant_alinear_hilo_trg: %', sqlerrm;  -- nunca impedir guardar el mantenimiento
  end;
  return null;
end $$;

drop trigger if exists trg_mant_alinear_hilo on public.mantenimientos;
create trigger trg_mant_alinear_hilo
  after insert or update of equipo_id, numero_aviso, numero_orden, estado on public.mantenimientos
  for each row execute function public.mant_alinear_hilo_trg();

-- En la sync de cada 2 h, antes de actualizar ubicaciones (paso d)
do $do$
declare d text := pg_get_functiondef('public.corr_sync_seguimientos'::regproc);
begin
  if position('corr_seg_alinear_equipo' in d) > 0 then return; end if;
  if position('  -- d) Ubicación actual del equipo (IE36)' in d) = 0 then
    raise exception 'No encontré el paso d) en corr_sync_seguimientos: revisar a mano';
  end if;
  execute replace(d, '  -- d) Ubicación actual del equipo (IE36)',
    E'  -- c2) El hilo sigue al mantenimiento de la app (mant_aviso_unico.sql)\n  perform corr_seg_alinear_equipo();\n\n  -- d) Ubicación actual del equipo (IE36)');
end $do$;

-- ------------------------------------------------------------
-- 5. Validación previa del formulario de Mantenimiento
-- ------------------------------------------------------------
create or replace function public.mant_validar_aviso(p_id uuid, p_equipo_id uuid, p_aviso text, p_orden text)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare
  v_a text := corr_norm(p_aviso);
  v_o text := corr_norm(p_orden);
  v_eq text;
  v_dup jsonb;
  v_sap jsonb;
  v_rep jsonb;
begin
  if not corr_usuario_activo() then raise exception 'Usuario no habilitado'; end if;
  select numero_identificacion into v_eq from equipos where id = p_equipo_id;

  if v_a is not null then
    select jsonb_build_object('id', m.id, 'equipo', e.numero_identificacion, 'estado', m.estado, 'created_at', m.created_at)
      into v_dup
    from mantenimientos m join equipos e on e.id = m.equipo_id
    where corr_norm(m.numero_aviso) = v_a and (p_id is null or m.id <> p_id) and m.equipo_id <> p_equipo_id
    order by (m.estado <> 'Taller Salida') desc, m.created_at desc
    limit 1;
  end if;

  if v_a is not null or v_o is not null then
    select jsonb_build_object('orden', x.orden, 'equipo_sap', q.equipo)
      into v_sap
    from (
      select s.orden, s.equipo_sap, 1 as pr, s.fecha_entrada from sap_ordenes s where corr_norm(s.orden::text) = v_o
      union all
      select s.orden, s.equipo_sap, 2, s.fecha_entrada from sap_ordenes s where corr_norm(s.aviso::text) = v_a
      order by 3, 4 desc nulls last, 1 desc
      limit 1
    ) x
    join sap_equipos q on q.equipo_sap = x.equipo_sap
    where upper(q.equipo) <> upper(coalesce(v_eq, ''));
  end if;

  select coalesce(jsonb_agg(jsonb_build_object(
           'id', s.id, 'descripcion', s.descripcion, 'reportado_por', u.nombre_completo, 'creado_en', s.creado_en)
           order by s.creado_en desc), '[]'::jsonb)
    into v_rep
  from corr_seguimientos s
  left join usuarios u on u.id = coalesce(s.reportado_por, s.creado_por)
  where s.origen = 'residente' and not s.terminado and s.aviso is null and s.orden is null
    and upper(s.equipo) = upper(coalesce(v_eq, ''));

  return jsonb_build_object('duplicado', v_dup, 'sap', v_sap, 'reportes', v_rep);
end $$;
revoke execute on function public.mant_validar_aviso(uuid, uuid, text, text) from public, anon;
grant execute on function public.mant_validar_aviso(uuid, uuid, text, text) to authenticated;

-- ------------------------------------------------------------
-- 6. Vincular un reporte de residente al mantenimiento recién registrado
-- ------------------------------------------------------------
create or replace function public.mant_vincular_reporte(p_mantenimiento_id uuid, p_hilo_id uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_u uuid := corr_seg_usuario();
  m record;
  s corr_seguimientos%rowtype;
  t corr_seguimientos%rowtype;
  v_aviso bigint;
  v_orden bigint;
  v_n int;
begin
  if v_u is null then raise exception 'Usuario no habilitado'; end if;

  select mm.id, corr_norm(mm.numero_aviso) as aviso_n, corr_norm(mm.numero_orden) as orden_n, e.numero_identificacion as eq
    into m
  from mantenimientos mm join equipos e on e.id = mm.equipo_id
  where mm.id = p_mantenimiento_id;
  if not found then raise exception 'Mantenimiento inexistente'; end if;
  if m.aviso_n is null or m.aviso_n !~ '^1\d{7}$' then raise exception 'El mantenimiento no tiene un aviso válido'; end if;
  v_aviso := m.aviso_n::bigint;
  v_orden := case when m.orden_n ~ '^\d{1,18}$' then m.orden_n::bigint end;

  select * into s from corr_seguimientos where id = p_hilo_id for update;
  if not found then raise exception 'Reporte inexistente'; end if;
  if s.origen <> 'residente' or s.aviso is not null or s.orden is not null then
    raise exception 'Ese reporte ya tiene aviso u orden';
  end if;
  if s.terminado then raise exception 'El reporte está terminado'; end if;
  if upper(s.equipo) <> upper(m.eq) then
    raise exception 'El reporte es de % y el mantenimiento de %', s.equipo, m.eq;
  end if;

  select * into t from corr_seguimientos
  where id <> p_hilo_id and (aviso = v_aviso or (v_orden is not null and orden = v_orden))
  order by (aviso = v_aviso) desc nulls last
  limit 1
  for update;

  if not found then
    update corr_seguimientos set aviso = v_aviso, actualizado_en = now() where id = p_hilo_id;
    insert into corr_seguimientos_log (accion, seguimiento_id, equipo, detalle)
    values ('vincula_mantenimiento', p_hilo_id, s.equipo, format('reporte vinculado al mantenimiento %s (aviso %s)', p_mantenimiento_id, v_aviso));
    perform corr_sync_seguimientos();
    return jsonb_build_object('id', p_hilo_id, 'fusionado', false);
  end if;

  if t.terminado then
    raise exception 'El aviso % ya tiene un seguimiento terminado: pedí que lo reabran', v_aviso;
  end if;
  if upper(t.equipo) <> upper(s.equipo) then
    raise exception 'El aviso % ya tiene seguimiento con el equipo % (el reporte es de %)', v_aviso, t.equipo, s.equipo;
  end if;

  update corr_novedades set seguimiento_id = t.id where seguimiento_id = s.id;
  get diagnostics v_n = row_count;
  update corr_seguimientos
     set reportado_por = coalesce(reportado_por, s.reportado_por, s.creado_por),
         descripcion = coalesce(nullif(trim(descripcion), ''), s.descripcion),
         actualizado_en = now()
   where id = t.id;
  update corr_seguimientos
     set terminado = true, terminado_por = v_u, terminado_en = now(), actualizado_en = now(),
         motivo_termino = format('Fusionado con el seguimiento del aviso %s (al registrar el mantenimiento)', v_aviso)
   where id = s.id;
  insert into corr_seguimientos_log (accion, seguimiento_id, equipo, detalle)
  values ('fusiona', t.id, s.equipo, format('reporte %s (sin aviso) → aviso %s al registrar el mantenimiento · %s novedades movidas', s.id, v_aviso, v_n));
  return jsonb_build_object('id', t.id, 'fusionado', true, 'novedades_movidas', v_n);
end $$;
revoke execute on function public.mant_vincular_reporte(uuid, uuid) from public, anon;
grant execute on function public.mant_vincular_reporte(uuid, uuid) to authenticated;

-- ------------------------------------------------------------
-- 7. Indicador: lista y "Revisado, es correcto"
-- ------------------------------------------------------------
create or replace function public.mant_equipo_sap_distintos()
returns table(mantenimiento_id uuid, equipo_app text, equipo_sap text, sap_orden bigint, numero_aviso text,
              numero_orden text, estado text, created_at timestamp, nuevo boolean)
language plpgsql stable security definer set search_path = public as $$
begin
  if not corr_usuario_activo() then raise exception 'Usuario no habilitado'; end if;
  return query
  select v.id, v.equipo_app, v.equipo_sap, v.sap_orden, v.aviso_n, v.orden_n, v.estado, v.created_at,
         greatest(v.created_at, coalesce(v.updated_at, v.created_at)) >= (now() at time zone 'UTC') - interval '24 hours'
  from corr.mant_vs_sap v
  where v.distinto and not v.revisado
  order by (v.estado <> 'Taller Salida') desc, v.created_at desc;
end $$;
revoke execute on function public.mant_equipo_sap_distintos() from public, anon;
grant execute on function public.mant_equipo_sap_distintos() to authenticated;

create or replace function public.mant_equipo_sap_marcar_revisado(p_mantenimiento_id uuid, p_nota text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v record;
begin
  if not correctivos_puede_gestionar() then
    raise exception 'Solo admin o el encargado de correctivos pueden marcarlo como revisado';
  end if;
  select * into v from corr.mant_vs_sap where id = p_mantenimiento_id;
  if not found or not v.distinto then raise exception 'Ese mantenimiento no tiene diferencia con SAP'; end if;
  if v.revisado then return jsonb_build_object('ok', true, 'ya_revisado', true); end if;
  insert into mant_equipo_sap_revisiones (mantenimiento_id, equipo_app, equipo_sap, nota, revisado_por)
  values (v.id, v.equipo_app, v.equipo_sap, nullif(trim(p_nota), ''), corr_seg_usuario());
  return jsonb_build_object('ok', true);
end $$;
revoke execute on function public.mant_equipo_sap_marcar_revisado(uuid, text) from public, anon;
grant execute on function public.mant_equipo_sap_marcar_revisado(uuid, text) to authenticated;

-- ------------------------------------------------------------
-- 8. corr_seg_listar(): equipo_distinto con el equipo real de SAP, falta_mantenimiento,
--    columnas nuevas mantenimiento_id y equipo_sap_real (al final)
-- ------------------------------------------------------------
drop function if exists public.corr_seg_listar();
create function public.corr_seg_listar()
 RETURNS TABLE(id uuid, equipo text, denominacion text, orden bigint, aviso bigint, origen text, descripcion text, ubicacion text, zona text, status_usuario text, status_sistema text, abierta_sap boolean, fecha_entrada date, dias_abierta integer, terminado boolean, terminado_en timestamp with time zone, motivo_termino text, creado_en timestamp with time zone, cant_novedades integer, ult_texto text, ult_situacion text, ult_responsable text, ult_compromiso date, ult_autor text, ult_fecha timestamp with time zone, dias_sin_novedad integer, alertas text[], mantenimiento_id uuid, equipo_sap_real text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  with par as (select dias_sin_seguimiento d from corr_seg_parametros limit 1),
  mv as materialized (
    select v.id, v.equipo_sap, v.distinto, v.revisado, v.aviso_n, v.orden_n, v.estado, v.created_at
    from corr.mant_vs_sap v
  ),
  mv_av as (select distinct on (aviso_n) * from mv where aviso_n is not null
            order by aviso_n, (estado <> 'Taller Salida') desc, created_at desc),
  mv_or as (select distinct on (orden_n) * from mv where orden_n is not null
            order by orden_n, (estado <> 'Taller Salida') desc, created_at desc),
  base as (
    select s.*, o.status_usuario, o.status_sistema, o.abierta, o.fecha_entrada,
           inv.denominacion as den,
           (select z.nombre from insp_ubicaciones iu join insp_zonas z on z.id = iu.zona_id where iu.ubicacion_sap = s.ubicacion limit 1) as zona,
           (s.reportado_por is not null and not s.terminado
              and exists (select 1 from corr_seg_ubicaciones_de(s.reportado_por))
              and coalesce(s.ubicacion, '') not in (select corr_seg_ubicaciones_de(s.reportado_por))) as ubic_distinta,
           coalesce(ma.id, mo.id) as mant_id,
           case when ma.id is not null then ma.equipo_sap else mo.equipo_sap end as mant_eq_sap,
           case when ma.id is not null then ma.distinto and not ma.revisado else coalesce(mo.distinto and not mo.revisado, false) end as mant_distinto,
           sr.equipo as sr_equipo,
           n.*
    from corr_seguimientos s
    left join corr.ordenes o on o.orden = s.orden
    left join corr.par_inventario inv on inv.equipo = s.equipo
    left join mv_av ma on ma.aviso_n = s.aviso::text
    left join mv_or mo on mo.orden_n = s.orden::text
    -- hilos dados de alta en la app sin mantenimiento: equipo real de SAP de su orden o aviso
    left join lateral (
      select q.equipo from (
        select x.orden, x.equipo_sap, 1 as pr, x.fecha_entrada from sap_ordenes x where s.orden is not null and x.orden = s.orden
        union all
        select x.orden, x.equipo_sap, 2, x.fecha_entrada from sap_ordenes x where s.aviso is not null and corr_norm(x.aviso::text) = s.aviso::text
        order by 3, 4 desc nulls last, 1 desc
        limit 1
      ) so join sap_equipos q on q.equipo_sap = so.equipo_sap
    ) sr on s.origen in ('manual', 'residente')
    left join lateral (
      select count(*) over () ::int as cant, nv.texto, nv.situacion, r.nombre as resp, nv.fecha_compromiso,
             u.nombre_completo as autor_nombre, nv.creado_en as nfecha
      from corr_novedades nv
      left join corr_responsables r on r.id = nv.responsable_id
      left join usuarios u on u.id = nv.autor
      where nv.seguimiento_id = s.id
      order by nv.creado_en desc limit 1
    ) n on true
    where (not s.terminado or s.terminado_en >= now() - interval '7 days')
      and (corr_seg_puede_ver(s.ubicacion) or corr_seg_participa(s.id))
  )
  select b.id, b.equipo, b.den, b.orden, b.aviso, b.origen, b.descripcion, b.ubicacion, b.zona,
         b.status_usuario, b.status_sistema, b.abierta, b.fecha_entrada,
         (corr_hoy() - coalesce(b.fecha_entrada, (b.creado_en at time zone 'America/Asuncion')::date))::int,
         b.terminado, b.terminado_en, b.motivo_termino, b.creado_en,
         coalesce(b.cant, 0), b.texto, b.situacion, b.resp, b.fecha_compromiso, b.autor_nombre, b.nfecha,
         (corr_hoy() - (coalesce(b.nfecha, b.creado_en) at time zone 'America/Asuncion')::date)::int,
         array_remove(array[
           case when not b.terminado and coalesce(b.nfecha, b.creado_en) < now() - make_interval(days => (select d from par)) then 'sin_seguimiento' end,
           case when not b.terminado and b.fecha_compromiso < corr_hoy() then 'compromiso_vencido' end,
           case when not b.terminado and b.orden is not null and b.abierta = false then 'cerrada_sap_con_seguimiento' end,
           case when not b.terminado and b.status_usuario = '0TES' and b.situacion in ('en_reparacion','esperando_repuesto','listo_para_liberar') then 'otes_con_trabajo' end,
           case when b.mant_id is not null and b.mant_distinto then 'equipo_distinto'
                when b.mant_id is null and b.sr_equipo is not null and upper(b.sr_equipo) <> upper(b.equipo) then 'equipo_distinto' end,
           case when not b.terminado and b.origen in ('manual', 'residente') and b.mant_id is null
                     and b.creado_en < now() - make_interval(days => (select d from par)) then 'falta_mantenimiento' end,
           case when b.terminado and b.abierta = true then 'terminado_abierta_sap' end,
           case when b.ubic_distinta then 'ubicacion_distinta' end
         ], null),
         b.mant_id,
         coalesce(b.mant_eq_sap, b.sr_equipo)
  from base b
$function$;
revoke execute on function public.corr_seg_listar() from public, anon;
grant execute on function public.corr_seg_listar() to authenticated, service_role;

-- equipo_distinto pasa a ser alerta roja en Correctivos → Seguimiento
do $do$
declare
  d text := pg_get_functiondef('public.corr_equipos_seguimiento'::regproc);
  v_old text := $x$(h.alertas && array['compromiso_vencido','cerrada_sap_con_seguimiento','otes_con_trabajo'])$x$;
  v_new text := $x$(h.alertas && array['compromiso_vencido','cerrada_sap_con_seguimiento','otes_con_trabajo','equipo_distinto'])$x$;
begin
  if position(v_new in d) > 0 then return; end if;
  if position(v_old in d) = 0 then raise exception 'No encontré las alertas rojas en corr_equipos_seguimiento: revisar a mano'; end if;
  execute replace(d, v_old, v_new);
end $do$;

-- ------------------------------------------------------------
-- 9. Resumen diario (Telegram 08:00): dos bloques nuevos antes del pie
-- ------------------------------------------------------------
do $do$
declare
  d text := pg_get_functiondef('public.corr_resumen_diario'::regproc);
  v_pie text := $x$  t := t || E'\nDetalle: app → Correctivos → Seguimiento.';$x$;
  v_nuevo text := $x$  -- Equipo no coincide con SAP (mant_aviso_unico.sql): total sin revisar; se listan los abiertos y los nuevos (24 h)
  select count(*),
         string_agg(format('• %s%s · %s · app %s / SAP %s', case when x.nuevo then '🆕 ' else '' end,
                           coalesce('orden ' || x.sap_orden, 'aviso ' || x.aviso_n), corr_html(x.estado),
                           corr_html(x.equipo_app), corr_html(x.equipo_sap)), E'\n' order by x.nuevo desc, x.created_at desc)
           filter (where x.nuevo or x.estado <> 'Taller Salida')
  into n, v_lineas
  from (select v.*, greatest(v.created_at, coalesce(v.updated_at, v.created_at)) >= (now() at time zone 'UTC') - interval '24 hours' as nuevo
        from corr.mant_vs_sap v where v.distinto and not v.revisado) x;
  if n > 0 then
    t := t || E'\n' || format('<b>Equipo no coincide con SAP (%s sin revisar)</b>', n) || E'\n' || left(coalesce(v_lineas, '— solo completados'), 600) || E'\n';
  end if;

  -- Falta mantenimiento: hilos dados de alta en la app sin mantenimiento hace más de v_dias días
  select count(*), string_agg(format('• %s · %s · desde %s', corr_html(s.equipo), coalesce('aviso ' || s.aviso, 'sin aviso'),
                                     to_char(s.creado_en at time zone 'America/Asuncion', 'DD/MM')), E'\n' order by s.creado_en)
  into n, v_lineas
  from corr_seguimientos s
  where not s.terminado and s.origen in ('manual', 'residente')
    and s.creado_en < now() - make_interval(days => v_dias)
    and not exists (select 1 from mantenimientos m
                    where m.tipo_mantenimiento = 'Correctivo'
                      and ((s.aviso is not null and corr_norm(m.numero_aviso) = s.aviso::text)
                        or (s.orden is not null and corr_norm(m.numero_orden) = s.orden::text)));
  if n > 0 then
    t := t || E'\n' || format('<b>Falta mantenimiento (%s)</b>', n) || E'\n' || left(v_lineas, 600) || E'\n';
  end if;

$x$;
begin
  if position('Equipo no coincide con SAP' in d) > 0 then return; end if;
  if position(v_pie in d) = 0 then raise exception 'No encontré el pie de corr_resumen_diario: revisar a mano'; end if;
  execute replace(d, v_pie, v_nuevo || v_pie);
end $do$;
