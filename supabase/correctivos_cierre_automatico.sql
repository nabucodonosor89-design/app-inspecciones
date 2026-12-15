-- ============================================================
-- CORRECTIVOS — Cierre automático por orden cerrada en SAP (12/12/2026, decisión de Andrés)
-- Cambia la regla del 13/11/2026 («cerrada en SAP con seguimiento abierto queda con alerta»).
--  1. Un hilo de seguimiento cuya orden está cerrada en SAP (CTEC, CERR o 9EQL = corr.ordenes.abierta false)
--     se termina solo: motivo «Orden cerrada en SAP (cierre automático)», terminado_por null, log 'terminado_auto'.
--     Nunca por ausencia de la orden en el export (si la orden no está en sap_ordenes, no se toca).
--  2. Si alguien lo reabre, queda no_autocerrar = true y la sync no lo vuelve a cerrar mientras la orden
--     siga cerrada. Si la orden vuelve a aparecer abierta en SAP, la marca se limpia.
--  3. corr_sync_sap (R1 asigna orden, R4 Espera → Entrada, R2 Taller Salida, R3 ubicación) pasa a correr en serio por pg_cron
--     cada 2 h (minuto 15). Antes nunca se había activado (solo 1 dry run el 12/10/2026).
--     R2: fecha de liberación = fecha fin real SAP → día de la transición real a 9EQL (sap_ordenes_eventos,
--     estado_anterior no nulo) → día de la última ingesta de órdenes. R2 ya no loguea los que están en Salida.
-- Idempotente.
-- ============================================================

alter table public.corr_seguimientos add column if not exists no_autocerrar boolean not null default false;
comment on column public.corr_seguimientos.no_autocerrar is
  'true = reabierto a mano con la orden cerrada en SAP: la sync no lo vuelve a terminar mientras la orden siga cerrada.';

-- Reabrir marca el hilo para que la sync no lo vuelva a cerrar
create or replace function public.corr_seg_reabrir(p_id uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not correctivos_puede_gestionar() then raise exception 'Solo el encargado puede reabrir un seguimiento'; end if;
  update corr_seguimientos set terminado = false, terminado_por = null, terminado_en = null,
    motivo_termino = null, no_autocerrar = true, actualizado_en = now()
  where id = p_id and terminado;
end $$;

-- Paso nuevo de la sync de seguimientos: termina hilos con la orden cerrada en SAP
create or replace function public.corr_seg_cerrar_por_sap()
returns int language plpgsql security definer set search_path = public as $$
declare n int;
begin
  -- la orden volvió a estar abierta → se limpia la marca de reabierto
  update corr_seguimientos s set no_autocerrar = false
  from corr.ordenes o
  where o.orden = s.orden and o.abierta and s.no_autocerrar;

  with c as (
    update corr_seguimientos s
       set terminado = true, terminado_por = null, terminado_en = now(),
           motivo_termino = 'Orden cerrada en SAP (cierre automático)', actualizado_en = now()
      from corr.ordenes o
     where o.orden = s.orden and not o.abierta
       and not s.terminado and not s.no_autocerrar
    returning s.id, s.equipo, s.orden, o.status_sistema, o.status_usuario
  ), l as (
    insert into corr_seguimientos_log (accion, seguimiento_id, equipo, detalle)
    select 'terminado_auto', id, equipo,
           format('orden %s cerrada en SAP (%s / %s)', orden, coalesce(status_sistema,''), coalesce(status_usuario,''))
    from c returning 1
  ) select count(*) into n from l;
  return n;
end $$;
revoke execute on function public.corr_seg_cerrar_por_sap() from public, anon, authenticated;

create or replace function public.corr_sync_seguimientos()
returns jsonb language plpgsql security definer set search_path = public as $function$
declare
  v_creados int := 0; v_vinculados int := 0; v_manual_app int := 0; v_terminados int := 0; r record;
begin
  -- c) Avisos de la app (mantenimientos en taller) sin orden y sin hilo → hilo manual
  with nuevos as (
    insert into corr_seguimientos (equipo, aviso, origen, descripcion, ubicacion, creado_por)
    select distinct on (corr_norm(m.numero_aviso)::bigint)
           e.numero_identificacion, corr_norm(m.numero_aviso)::bigint, 'manual', m.descripcion_averia,
           coalesce(i.ubicacion, 'COMPLEJO YPANE'), null
    from mantenimientos m
    join equipos e on e.id = m.equipo_id
    left join corr.par_inventario i on i.equipo = e.numero_identificacion
    where m.estado <> 'Taller Salida'
      and corr_norm(m.numero_orden) is null
      and corr_norm(m.numero_aviso) ~ '^1\d{7}$'
      and e.numero_identificacion is not null
      and not exists (select 1 from corr_seguimientos t where t.aviso = corr_norm(m.numero_aviso)::bigint)
    order by corr_norm(m.numero_aviso)::bigint, m.created_at desc
    on conflict do nothing
    returning 1
  ) select count(*) into v_manual_app from nuevos;

  -- a) Avisos manuales sin orden: vincular con la orden correctiva SAP de ese aviso
  for r in
    select s.id, s.equipo, s.aviso, o.orden, o.equipo as equipo_sap
    from corr_seguimientos s
    join lateral (
      select x.orden, x.equipo from corr.ordenes x
      where x.es_correctiva and x.aviso = s.aviso
        and not exists (select 1 from corr_seguimientos t where t.orden = x.orden)
      order by x.fecha_entrada desc nulls last limit 1
    ) o on true
    where s.orden is null and s.aviso is not null
  loop
    update corr_seguimientos set orden = r.orden, actualizado_en = now() where id = r.id;
    insert into corr_seguimientos_log (accion, seguimiento_id, equipo, detalle)
    values ('vincula_orden', r.id, r.equipo, format('aviso %s → orden %s%s', r.aviso, r.orden,
      case when r.equipo_sap is distinct from r.equipo then format(' (en SAP el equipo es %s)', r.equipo_sap) else '' end));
    v_vinculados := v_vinculados + 1;
  end loop;

  -- b) Órdenes correctivas abiertas en SAP sin hilo
  with nuevas as (
    insert into corr_seguimientos (equipo, orden, aviso, origen, descripcion, ubicacion)
    select o.equipo, o.orden,
           case when o.aviso is null
                  or exists (select 1 from corr_seguimientos t where t.aviso = o.aviso)
                  or row_number() over (partition by o.aviso order by o.fecha_entrada desc nulls last, o.orden desc) > 1
                then null else o.aviso end,
           'sap', o.texto, coalesce(i.ubicacion, o.ubicacion)
    from corr.ordenes o
    left join corr.par_inventario i on i.equipo = o.equipo
    where o.es_correctiva and o.abierta and o.equipo is not null
      and not exists (select 1 from corr_seguimientos t where t.orden = o.orden)
    on conflict do nothing
    returning 1
  ) select count(*) into v_creados from nuevas;

  -- c2) El hilo sigue al mantenimiento de la app (mant_aviso_unico.sql)
  perform corr_seg_alinear_equipo();

  -- d) Ubicación actual del equipo (IE36)
  update corr_seguimientos s set ubicacion = i.ubicacion
  from corr.par_inventario i
  where i.equipo = s.equipo and not s.terminado and i.ubicacion is not null
    and s.ubicacion is distinct from i.ubicacion;

  -- e) Cierre automático: orden cerrada en SAP (12/12/2026)
  v_terminados := corr_seg_cerrar_por_sap();

  insert into corr_seguimientos_log (accion, detalle)
  values ('sync', format('creados %s · vinculados %s · avisos app %s · terminados por SAP %s',
                         v_creados, v_vinculados, v_manual_app, v_terminados));

  return jsonb_build_object('creados', v_creados, 'vinculados', v_vinculados, 'avisos_app', v_manual_app,
                            'terminados_sap', v_terminados);
end $function$;

-- corr_sync_sap: R2 con fecha de liberación mejorada y sin loguear los que ya están en Salida
create or replace function public.corr_sync_sap(p_dry_run boolean default true)
returns jsonb language plpgsql security definer set search_path = public as $function$
declare
  v_ts      timestamptz := now();
  v_res     text := case when p_dry_run then 'omitido_dry_run' else 'aplicado' end;
  v_f_ing   date;
  r         record;
  n_r1      int := 0; n_r1_amb int := 0;
  n_r2      int := 0;
  n_r4      int := 0;
  n_r3      int := 0; n_r3_amb int := 0;
begin
  select (max(procesado_en) at time zone 'America/Asuncion')::date into v_f_ing
  from sap_ingestas where fuente = 'trabajo';

  begin
    -- R1 — Asignar N° de orden a avisos (solo si hay exactamente una orden correctiva abierta)
    for r in
      select a.id, a.equipo, a.numero_aviso, count(o.orden) as n_abiertas, min(o.orden) as orden
      from corr.app a
      join corr.ordenes o on o.aviso_n = a.aviso_n and o.es_correctiva and o.abierta
      where a.orden_n is null and a.aviso_n is not null
      group by a.id, a.equipo, a.numero_aviso
    loop
      if r.n_abiertas = 1 then
        if not p_dry_run then
          update mantenimientos set numero_orden = r.orden::text
          where id = r.id and corr_norm(numero_orden) is null;
        end if;
        insert into corr.sync_log (ejecutado_en, dry_run, regla, tabla, registro_id, equipo, campo, valor_anterior, valor_nuevo, resultado, detalle)
        values (v_ts, p_dry_run, 'R1', 'mantenimientos', r.id::text, r.equipo, 'numero_orden', null, r.orden::text, v_res,
                'Aviso ' || r.numero_aviso);
        n_r1 := n_r1 + 1;
      else
        insert into corr.sync_log (ejecutado_en, dry_run, regla, tabla, registro_id, equipo, campo, valor_anterior, valor_nuevo, resultado, detalle)
        values (v_ts, p_dry_run, 'R1', 'mantenimientos', r.id::text, r.equipo, 'numero_orden', null, null, 'omitido_ambiguo',
                'Aviso ' || r.numero_aviso || ' tiene ' || r.n_abiertas || ' órdenes abiertas');
        n_r1_amb := n_r1_amb + 1;
      end if;
    end loop;

    -- R4 — Taller Espera → Taller Entrada cuando ya existe el par aviso–orden con la orden abierta (12/12/2026)
    --      Solo correctivos (corr.app). Nunca hacia atrás. Fecha de ingreso a taller solo si está vacía:
    --      fecha de creación de la orden SAP (sap_ordenes.fecha_entrada) → día de la última ingesta de órdenes.
    for r in
      select a.id, a.equipo, a.orden_cruzada, m.fecha_ingreso_taller as f_actual,
             coalesce(so.fecha_entrada, v_f_ing) as f_ing,
             case when so.fecha_entrada is not null then ' (creación de la orden SAP)' else ' (fecha de ingesta)' end as origen_fecha
      from corr.app a
      join mantenimientos m on m.id = a.id
      join sap_ordenes so on so.orden = a.orden_cruzada
      where a.estado = 'Taller Espera' and a.cruza and a.orden_abierta
    loop
      if not p_dry_run then
        update mantenimientos
           set estado = 'Taller Entrada',
               fecha_ingreso_taller = coalesce(fecha_ingreso_taller, r.f_ing),
               numero_orden = coalesce(nullif(trim(numero_orden), ''), r.orden_cruzada::text)
         where id = r.id and estado = 'Taller Espera';
      end if;
      insert into corr.sync_log (ejecutado_en, dry_run, regla, tabla, registro_id, equipo, campo, valor_anterior, valor_nuevo, resultado, detalle)
      values (v_ts, p_dry_run, 'R4', 'mantenimientos', r.id::text, r.equipo, 'estado', 'Taller Espera', 'Taller Entrada', v_res,
              'Orden ' || r.orden_cruzada || ' abierta en SAP'
              || case when r.f_actual is null then '; ingreso ' || to_char(r.f_ing, 'DD/MM/YYYY') || r.origen_fecha
                      else '; ingreso ya cargado ' || to_char(r.f_actual, 'DD/MM/YYYY') end);
      n_r4 := n_r4 + 1;
    end loop;

    -- R2 — Taller Salida para correctivos cuya orden SAP cruzada está cerrada (nunca por ausencia)
    for r in
      select a.id, a.equipo, a.estado, a.orden_cruzada, a.orden_n,
             coalesce(so.fecha_fin_real, ev.f_9eql, v_f_ing) as f_lib,
             case when so.fecha_fin_real is not null then ' (fecha fin real SAP)'
                  when ev.f_9eql is not null then ' (día en que la ingesta detectó 9EQL)'
                  else ' (fecha de ingesta: SAP sin fecha fin real)' end as origen_fecha
      from corr.app a
      join sap_ordenes so on so.orden = a.orden_cruzada
      left join lateral (
        select (min(e.detectado_en) at time zone 'America/Asuncion')::date as f_9eql
        from sap_ordenes_eventos e
        where e.orden = so.orden and e.estado_nuevo = '9EQL' and e.estado_anterior is not null
      ) ev on true
      where a.cruza and not a.orden_abierta
        and a.estado in ('Taller Espera','Taller Entrada')
    loop
      if not p_dry_run then
        update mantenimientos
           set estado = 'Taller Salida',
               fecha_liberacion = r.f_lib,
               numero_orden = coalesce(nullif(trim(numero_orden), ''), r.orden_cruzada::text)
         where id = r.id and estado in ('Taller Espera','Taller Entrada');
      end if;
      insert into corr.sync_log (ejecutado_en, dry_run, regla, tabla, registro_id, equipo, campo, valor_anterior, valor_nuevo, resultado, detalle)
      values (v_ts, p_dry_run, 'R2', 'mantenimientos', r.id::text, r.equipo, 'estado', r.estado, 'Taller Salida', v_res,
              'Orden ' || r.orden_cruzada || ' cerrada en SAP; liberación ' || to_char(r.f_lib, 'DD/MM/YYYY') || r.origen_fecha);
      n_r2 := n_r2 + 1;
    end loop;

    -- R3 — Ubicación del equipo según SAP (sap_equipos.ubicacion, IE36)
    for r in
      with s as (
        select trim(equipo) as equipo, count(distinct trim(ubicacion)) as n_ubic, min(trim(ubicacion)) as ubicacion
        from sap_equipos
        where nullif(trim(equipo), '') is not null and nullif(trim(ubicacion), '') is not null
        group by trim(equipo)
      )
      select e.id, e.numero_identificacion as equipo, e.ubicacion_actual, s.ubicacion, s.n_ubic
      from equipos e join s on s.equipo = e.numero_identificacion
      where s.ubicacion is distinct from e.ubicacion_actual
    loop
      if r.n_ubic = 1 then
        if not p_dry_run then
          update equipos set ubicacion_actual = r.ubicacion, updated_at = now() where id = r.id;
        end if;
        insert into corr.sync_log (ejecutado_en, dry_run, regla, tabla, registro_id, equipo, campo, valor_anterior, valor_nuevo, resultado, detalle)
        values (v_ts, p_dry_run, 'R3', 'equipos', r.id::text, r.equipo, 'ubicacion_actual', r.ubicacion_actual, r.ubicacion, v_res, null);
        n_r3 := n_r3 + 1;
      else
        insert into corr.sync_log (ejecutado_en, dry_run, regla, tabla, registro_id, equipo, campo, valor_anterior, valor_nuevo, resultado, detalle)
        values (v_ts, p_dry_run, 'R3', 'equipos', r.id::text, r.equipo, 'ubicacion_actual', r.ubicacion_actual, null, 'omitido_ambiguo',
                'El equipo figura ' || r.n_ubic || ' veces en sap_equipos con ubicaciones distintas');
        n_r3_amb := n_r3_amb + 1;
      end if;
    end loop;

    insert into corr.sync_log (ejecutado_en, dry_run, regla, resultado, detalle)
    values (v_ts, p_dry_run, 'RUN', 'ok',
            format('R1=%s (ambiguos %s) · R4=%s · R2=%s · R3=%s (ambiguos %s)', n_r1, n_r1_amb, n_r4, n_r2, n_r3, n_r3_amb));

  exception when others then
    insert into corr.sync_log (ejecutado_en, dry_run, regla, resultado, detalle)
    values (v_ts, p_dry_run, 'ERROR', 'error', sqlstate || ': ' || sqlerrm);
    return jsonb_build_object('ok', false, 'dry_run', p_dry_run, 'error', sqlerrm);
  end;

  return jsonb_build_object('ok', true, 'dry_run', p_dry_run, 'ejecutado_en', v_ts,
    'R1_asignar_orden', n_r1, 'R1_ambiguos', n_r1_amb, 'R4_a_entrada', n_r4, 'R2_liberados', n_r2,
    'R3_ubicaciones', n_r3, 'R3_ambiguos', n_r3_amb);
end;
$function$;
revoke execute on function public.corr_sync_sap(boolean) from public, anon, authenticated;
grant execute on function public.corr_sync_sap(boolean) to service_role;

-- pg_cron: corr_sync_sap en serio cada 2 h, minuto 15 (antes de corr_sync_seguimientos, minuto 20)
select cron.unschedule('corr_sync_sap') where exists (select 1 from cron.job where jobname = 'corr_sync_sap');
select cron.schedule('corr_sync_sap', '15 */2 * * *', $$select public.corr_sync_sap(false)$$);
