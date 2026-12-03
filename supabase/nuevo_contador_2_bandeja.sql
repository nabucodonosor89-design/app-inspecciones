-- ============================================================
-- Nuevo contador — parte 2: Bandeja de preventivos (03/12/2026)
-- ip30_base_equipos: validez de lecturas en ACUMULADO; combustible como DIFERENCIA desde el mantenimiento.
--   Lecturas que devuelve (lect_h / lect_km) = escala del contador físico VIGENTE HOY (acumulado − offset actual).
--   Columnas nuevas: srv_contador_eq (mantenimiento en la escala actual), comb_ref_fecha, comb_trabajado.
-- ============================================================

drop function if exists public.ip30_base_equipos(text[]);
create function public.ip30_base_equipos(p_equipos text[])
 returns table(equipo text, equipo_id uuid, denominacion text, ubicacion text, lejana boolean, ubicacion_sin_config boolean,
   periodo numeric, periodo_unidad text, srv_fecha date, srv_contador numeric, srv_contador_estado text,
   carga_fecha date, carga_lectura numeric, pd_h_fecha date, pd_h numeric, pd_km_fecha date, pd_km numeric,
   lect_h numeric, lect_h_fecha date, lect_h_fuente text, lect_h_invalida boolean,
   lect_km numeric, lect_km_fecha date, lect_km_fuente text, lect_km_invalida boolean,
   srv_contador_eq numeric, comb_ref_fecha date, comb_trabajado numeric)
 language sql stable security definer set search_path to 'public'
as $function$
  with e as (select distinct upper(trim(x)) as equipo from unnest(p_equipos) x where coalesce(trim(x), '') <> ''),
  eq as (
    select distinct on (upper(trim(s.equipo)))
           upper(trim(s.equipo)) as equipo, s.denominacion, nullif(trim(s.ubicacion), '') as ubicacion
    from sap_equipos s join e on e.equipo = upper(trim(s.equipo))
    order by upper(trim(s.equipo)), (nullif(trim(s.ubicacion), '') is null), s.actualizado_en desc nulls last
  ),
  q as (
    select distinct on (upper(trim(q.numero_identificacion)))
           upper(trim(q.numero_identificacion)) as equipo, q.id, q.periodo_mtto, q.periodo_mtto_unidad
    from equipos q join e on e.equipo = upper(trim(q.numero_identificacion))
    order by upper(trim(q.numero_identificacion)), q.activo desc, q.periodo_mtto_actualizado_en desc nulls last
  ),
  b as (
    select e.equipo, q.id as equipo_id, eq.denominacion, eq.ubicacion,
           coalesce(u.lejana, false) as lejana,
           (eq.ubicacion is not null and u.ubicacion_sap is null) as sin_config,
           q.periodo_mtto, q.periodo_mtto_unidad, coalesce(q.periodo_mtto_unidad, 'h') as u_srv,
           s.fecha as srv_fecha, s.contador as srv_contador, s.contador_estado,
           c.fecha as carga_fecha, c.horometro as carga,
           cr.fecha as cr_fecha, cr.horometro as cr_valor,
           ph.fecha as ph_fecha, ph.contador as ph, pk.fecha as pk_fecha, pk.contador as pk
    from e
    left join eq on eq.equipo = e.equipo
    left join q on q.equipo = e.equipo
    left join insp_ubicaciones u on u.ubicacion_sap = eq.ubicacion
    left join lateral (
      select s.fecha, s.contador, s.contador_estado from services_equipo s
      where s.equipo_id = q.id and s.anulado_en is null
      order by s.fecha desc, s.created_at desc limit 1) s on true
    left join lateral (
      select c.fecha, c.horometro from sap_cargas_combustible c
      where upper(trim(c.equipo)) = e.equipo and c.horometro > 0 and c.fecha is not null
      order by c.fecha desc, c.horometro desc limit 1) c on true
    -- carga de referencia: la más cercana a la fecha del mantenimiento dentro de ±7 días (empate → la anterior)
    left join lateral (
      select c.fecha, c.horometro from sap_cargas_combustible c
      where s.fecha is not null and upper(trim(c.equipo)) = e.equipo and c.horometro > 0
        and c.fecha between s.fecha - 7 and s.fecha + 7
      order by abs(c.fecha - s.fecha), c.fecha, c.horometro limit 1) cr on true
    left join lateral (
      select p.fecha, max(p.contador_fin) as contador from pd_partes_vigentes p
      where p.valido and p.equipo = e.equipo and p.modo = 'h' and p.contador_fin is not null
      group by p.fecha order by p.fecha desc limit 1) ph on true
    left join lateral (
      select p.fecha, max(p.contador_fin) as contador from pd_partes_vigentes p
      where p.valido and p.equipo = e.equipo and p.modo = 'km' and p.contador_fin is not null
      group by p.fecha order by p.fecha desc limit 1) pk on true
  ),
  o as (
    select b.*,
      contador_offset(b.equipo, 'h', null) as off_h, contador_offset(b.equipo, 'km', null) as off_km,
      case when b.srv_contador is not null then b.srv_contador + contador_offset(b.equipo, b.u_srv, b.srv_fecha) end as srv_acum,
      case when b.ph is not null then b.ph + contador_offset(b.equipo, 'h', b.ph_fecha) end as ph_acum,
      case when b.pk is not null then b.pk + contador_offset(b.equipo, 'km', b.pk_fecha) end as pk_acum,
      -- trabajado según combustible (las dos cargas en acumulado SAP): solo con mantenimiento con contador
      case when b.srv_contador is not null and b.carga is not null and b.cr_fecha is not null
                and b.carga_fecha > b.srv_fecha and b.carga - b.cr_valor >= 0
           then b.carga - b.cr_valor end as trab
    from b
  ),
  v as (
    select o.*,
      (o.ph is not null and (o.srv_fecha is null or o.ph_fecha >= o.srv_fecha)
         and (o.srv_acum is null or o.u_srv <> 'h' or o.ph_acum >= o.srv_acum)) as ph_ok,
      (o.pk is not null and (o.srv_fecha is null or o.pk_fecha >= o.srv_fecha)
         and (o.srv_acum is null or o.u_srv <> 'km' or o.pk_acum >= o.srv_acum)) as pk_ok,
      (o.trab is not null and o.u_srv = 'h') as ch_ok,
      (o.trab is not null and o.u_srv = 'km') as ck_ok
    from o
  )
  select v.equipo, v.equipo_id, v.denominacion, v.ubicacion, v.lejana, v.sin_config,
         v.periodo_mtto, v.periodo_mtto_unidad,
         v.srv_fecha, v.srv_contador, v.contador_estado,
         v.carga_fecha, v.carga, v.ph_fecha, v.ph, v.pk_fecha, v.pk,
         case when v.ph_ok then v.ph_acum - v.off_h when v.ch_ok then v.srv_acum + v.trab - v.off_h end,
         case when v.ph_ok then v.ph_fecha when v.ch_ok then v.carga_fecha end,
         case when v.ph_ok then 'parte' when v.ch_ok then 'combustible' end,
         (not v.ph_ok and not v.ch_ok and (v.ph is not null or (v.carga is not null and v.srv_contador is not null and v.u_srv = 'h'))),
         case when v.pk_ok then v.pk_acum - v.off_km when v.ck_ok then v.srv_acum + v.trab - v.off_km end,
         case when v.pk_ok then v.pk_fecha when v.ck_ok then v.carga_fecha end,
         case when v.pk_ok then 'parte' when v.ck_ok then 'combustible' end,
         (not v.pk_ok and not v.ck_ok and (v.pk is not null or (v.carga is not null and v.srv_contador is not null and v.u_srv = 'km'))),
         v.srv_acum - case when v.u_srv = 'km' then v.off_km else v.off_h end,
         v.cr_fecha, v.trab
  from v
$function$;
revoke all on function public.ip30_base_equipos(text[]) from public, anon, authenticated;
grant execute on function public.ip30_base_equipos(text[]) to service_role;

-- ---------- ip30_calc: H, cubierta, J y lectura manual en la escala del contador vigente ----------
-- · h_calc = mantenimiento (escala actual) + período.
-- · H cargado por la encargada: está en la escala vigente cuando lo cargó (prox_cargado_en; si no, última/primera carga)
--   → se lleva a la escala actual: H + offset(fecha de carga) − offset(hoy).
-- · Lectura manual: valor + offset(fecha) − offset(hoy); válida si ≥ mantenimiento (escala actual).
CREATE OR REPLACE FUNCTION public.ip30_calc()
 RETURNS TABLE(orden bigint, equipo text, equipo_sap bigint, denominacion text, texto text, fecha_plan date, fecha_plan_anterior date, ubicacion text, lejana boolean, ubicacion_sin_config boolean, periodo numeric, periodo_unidad text, srv_fecha date, srv_contador numeric, srv_contador_estado text, h numeric, h_fuente text, h_calculado numeric, h_difiere boolean, unidad text, umbral numeric, lectura numeric, lectura_fecha date, j numeric, j_fuente text, estado_sap text, fecha_cierre date, estado_sugerido text, motivo text, estado_confirmado text, nueva_fecha date, notas text, estado_confirmado_en timestamp with time zone, confirmado_por text, sugerencia_cambio boolean, volvio boolean, pendiente boolean, en_ultimo_ip30 boolean, salio_sin_cierre boolean, falta_cierre_tecnico boolean, primera_carga timestamp with time zone, ultima_carga timestamp with time zone, origen text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  with o as (select * from ip30_ordenes),
  b as (select * from ip30_base_equipos((select array_agg(distinct o.equipo) from o))),
  x as (
    select o.*, b.denominacion, b.ubicacion, b.lejana, b.ubicacion_sin_config,
           b.periodo, b.periodo_unidad, b.srv_fecha, b.srv_contador, b.srv_contador_estado, b.srv_contador_eq,
           b.pd_h, b.pd_km, b.lect_h, b.lect_h_fecha, b.lect_h_fuente, b.lect_h_invalida,
           b.lect_km, b.lect_km_fecha, b.lect_km_fuente, b.lect_km_invalida,
           case when b.srv_contador_eq is not null and b.periodo is not null then b.srv_contador_eq + b.periodo end as h_calc,
           so.status_sistema, so.fecha_fin_real, so.orden is not null as en_trabajo,
           ev.fecha as fecha_9eql, u.nombre_completo as confirmado_por_nombre
    from o
    left join b on b.equipo = o.equipo
    left join sap_ordenes so on so.orden = o.orden
    left join lateral (
      select min((e.detectado_en at time zone 'America/Asuncion')::date) as fecha
      from sap_ordenes_eventos e
      where e.orden = o.orden and e.estado_anterior is not null and e.estado_nuevo = '9EQL') ev on true
    left join usuarios u on u.id = o.estado_confirmado_por
  ),
  y as (
    select x.*,
      coalesce(x.prox_unidad, x.periodo_unidad,
        case when x.pd_h is not null and x.pd_km is not null and coalesce(x.prox_mantto, x.h_calc) is not null
               then case when abs(x.pd_km - coalesce(x.prox_mantto, x.h_calc)) < abs(x.pd_h - coalesce(x.prox_mantto, x.h_calc)) then 'km' else 'h' end
             when x.pd_km is not null and x.pd_h is null then 'km'
             else 'h' end) as un,
      case when x.status_sistema ~ '\mCERR\M' then 'CERR' when x.status_sistema ~ '\mCTEC\M' then 'CTEC'
           when x.en_trabajo then 'abierta' else 'sin dato' end as est_sap
    from x
  ),
  y0 as (
    select y.*,
      case when y.prox_mantto is not null then
        y.prox_mantto
        + contador_offset(y.equipo, coalesce(y.prox_unidad, y.un),
                          (coalesce(y.prox_cargado_en, y.ultima_carga, y.primera_carga) at time zone 'America/Asuncion')::date)
        - contador_offset(y.equipo, coalesce(y.prox_unidad, y.un), null)
      end as prox_eq
    from y
  ),
  y1 as (
    select y0.*,
      coalesce(y0.prox_eq, y0.h_calc) as h_val0,
      case when y0.prox_mantto is not null then 'cargado' when y0.h_calc is not null then 'calculado' end as h_src0,
      case when y0.un = 'km' then y0.lect_km else y0.lect_h end as a_lect,
      case when y0.un = 'km' then y0.lect_km_fecha else y0.lect_h_fecha end as a_fecha,
      case when y0.un = 'km' then y0.lect_km_fuente else y0.lect_h_fuente end as a_fuente,
      case when y0.un = 'km' then y0.lect_km_invalida else y0.lect_h_invalida end as a_inv
    from y0
  ),
  y2 as (
    select y1.*, m.valor_eq as m_valor, m.fecha as m_fecha,
      (m.valor_eq is not null
       and (y1.srv_fecha is null or m.fecha >= y1.srv_fecha)
       and (y1.srv_contador_eq is null or coalesce(y1.periodo_unidad, 'h') <> y1.un or m.valor_eq >= y1.srv_contador_eq)
       and (y1.a_lect is null or y1.a_fecha is null or m.fecha > y1.a_fecha)) as usa_manual
    from y1
    left join lateral (
      select lm.valor + contador_offset(y1.equipo, y1.un, lm.fecha) - contador_offset(y1.equipo, y1.un, null) as valor_eq, lm.fecha
      from ip30_lecturas_manuales lm
      where lm.equipo = y1.equipo and lm.unidad = y1.un and lm.anulada_en is null
      order by lm.fecha desc, lm.id desc limit 1) m on true
  ),
  z as (
    select y2.*,
      case when y2.usa_manual then y2.m_valor else y2.a_lect end as lect,
      case when y2.usa_manual then y2.m_fecha else y2.a_fecha end as lect_fecha,
      case when y2.usa_manual then 'manual' else y2.a_fuente end as lect_fuente,
      case when y2.usa_manual then false else y2.a_inv end as lect_inv,
      ip30_umbral(y2.lejana, y2.un) as umb,
      (y2.est_sap not in ('CTEC', 'CERR')
       and y2.prox_eq is not null and y2.srv_contador_eq is not null and y2.srv_fecha is not null
       and coalesce(y2.prox_unidad, y2.un) = coalesce(y2.periodo_unidad, y2.prox_unidad, y2.un)
       and y2.srv_contador_eq >= y2.prox_eq - ip30_umbral(y2.lejana, y2.un)
       and (y2.fecha_plan is null or y2.srv_fecha >= y2.fecha_plan - 60)) as cubierta
    from y2
  ),
  z2 as (
    select z.*,
      case when z.cubierta then z.h_calc else z.h_val0 end as h_val,
      case when z.cubierta then case when z.h_calc is not null then 'calculado' end else z.h_src0 end as h_src
    from z
  ),
  w as (
    select z2.*,
      z2.h_val - z2.lect as j_val,
      case when z2.est_sap in ('CTEC', 'CERR') then 'concluido'
           when z2.cubierta then 'concluido'
           when z2.h_val is null or z2.lect is null then null
           when z2.h_val - z2.lect <= z2.umb then 'programado'
           else 'reprogramado' end as sug,
      case when z2.est_sap in ('CTEC', 'CERR') then 'cerrada en SAP'
           when z2.cubierta then format('mantenimiento registrado %s (%s) · falta cierre en SAP',
                                        to_char(z2.srv_fecha, 'DD/MM/YYYY'), rtrim(to_char(z2.srv_contador, 'FM999999990.##'), '.'))
           when z2.h_val is null then 'sin próximo mantenimiento'
           when z2.lect is null and z2.lect_inv then 'revisar contador'
           when z2.lect is null then 'sin lectura'
           when z2.h_val - z2.lect <= 0 then 'vencido'
           when z2.h_val - z2.lect <= z2.umb then 'dentro del umbral'
           else 'falta más que el umbral' end as mot
    from z2
  )
  select w.orden, w.equipo, w.equipo_sap, w.denominacion, w.texto, w.fecha_plan, w.fecha_plan_anterior,
         w.ubicacion, w.lejana, w.ubicacion_sin_config,
         w.periodo, w.periodo_unidad, w.srv_fecha, w.srv_contador, w.srv_contador_estado,
         w.h_val, w.h_src, w.h_calc,
         (not w.cubierta and w.prox_eq is not null and w.h_calc is not null and w.periodo_unidad is not distinct from w.un
          and abs(w.prox_eq - w.h_calc) >= 1),
         w.un, w.umb,
         w.lect, w.lect_fecha, w.j_val, w.lect_fuente,
         w.est_sap,
         case when w.est_sap in ('CTEC', 'CERR') then coalesce(w.fecha_fin_real, w.fecha_9eql) end,
         w.sug, w.mot,
         w.estado_confirmado, w.nueva_fecha, w.notas, w.estado_confirmado_en, w.confirmado_por_nombre,
         (w.estado_confirmado is not null and w.estado_sugerido_al_confirmar is not null
          and w.sug is distinct from w.estado_sugerido_al_confirmar),
         w.volvio,
         (w.estado_confirmado is null
          or w.volvio
          or (w.estado_sugerido_al_confirmar is not null and w.sug is distinct from w.estado_sugerido_al_confirmar)),
         w.en_ultimo_ip30,
         (not w.en_ultimo_ip30 and w.est_sap not in ('CTEC', 'CERR')
          and coalesce(w.estado_confirmado, '') not in ('concluido', 'cancelado')
          and not (w.estado_confirmado = 'reprogramado' and w.nueva_fecha > (now() at time zone 'America/Asuncion')::date)),
         (w.est_sap not in ('CTEC', 'CERR')
          and (w.estado_confirmado = 'concluido' or (w.cubierta and coalesce(w.estado_confirmado, '') <> 'cancelado'))),
         w.primera_carga, w.ultima_carga, w.origen
  from w
$function$;

-- ---------- Equipos sin orden: H = mantenimiento (escala actual) + período ----------
CREATE OR REPLACE FUNCTION public.ip30_equipos_sin_orden()
 RETURNS TABLE(equipo text, denominacion text, ubicacion text, lejana boolean, unidad text, umbral numeric, srv_fecha date, srv_contador numeric, periodo numeric, h numeric, lectura numeric, lectura_fecha date, j numeric, j_fuente text, ultima_orden bigint)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  with cand as (
    select array_agg(distinct upper(trim(q.numero_identificacion))) as eqs
    from equipos q
    where q.periodo_mtto is not null
      and exists (select 1 from services_equipo s where s.equipo_id = q.id and s.anulado_en is null and s.contador is not null)
  ),
  b as (select * from ip30_base_equipos((select eqs from cand))),
  c as (
    select b.*, b.srv_contador_eq + b.periodo as h,
           case when b.periodo_unidad = 'km' then b.lect_km else b.lect_h end as lect,
           case when b.periodo_unidad = 'km' then b.lect_km_fecha else b.lect_h_fecha end as lect_fecha,
           case when b.periodo_unidad = 'km' then b.lect_km_fuente else b.lect_h_fuente end as fuente,
           ip30_umbral(b.lejana, b.periodo_unidad) as umb
    from b where b.srv_contador is not null
  )
  select c.equipo, c.denominacion, c.ubicacion, c.lejana, c.periodo_unidad, c.umb,
         c.srv_fecha, c.srv_contador, c.periodo, c.h, c.lect, c.lect_fecha, c.h - c.lect, c.fuente,
         (select max(o.orden) from ip30_ordenes o where o.equipo = c.equipo)
  from c
  where puede_completar_ordenes()
    and c.lect is not null and c.h - c.lect <= c.umb
    and not exists (
      select 1 from ip30_ordenes o
      left join sap_ordenes so on so.orden = o.orden
      where o.equipo = c.equipo
        and coalesce(so.status_sistema, '') !~ '\m(CTEC|CERR)\M'
        and coalesce(o.estado_confirmado, '') not in ('concluido', 'cancelado'))
  order by c.h - c.lect, c.equipo
$function$;

-- ---------- Lectura manual: controles en acumulado ----------
create or replace function public.ip30_lectura_manual_cargar(p_equipo text, p_valor numeric, p_unidad text, p_fecha date)
returns bigint language plpgsql security definer set search_path to 'public' as $$
declare
  v_eq text := nullif(upper(trim(p_equipo)), '');
  v_hoy date := (now() at time zone 'America/Asuncion')::date;
  b record;
  v_acum numeric; v_srv_acum numeric; v_pd numeric; v_pd_fecha date;
  v_id bigint;
begin
  if not puede_completar_ordenes() then raise exception 'Sin permiso'; end if;
  if v_eq is null then raise exception 'Falta el equipo'; end if;
  if p_unidad not in ('h', 'km') then raise exception 'La unidad tiene que ser h o km'; end if;
  if p_valor is null or p_valor < 0 then raise exception 'El valor tiene que ser un número positivo'; end if;
  if p_fecha is null then raise exception 'Falta la fecha de la lectura'; end if;
  if p_fecha > v_hoy then raise exception 'La fecha de la lectura no puede ser futura'; end if;
  if p_fecha < date '2020-01-01' then raise exception 'Revisá el año de la fecha'; end if;
  if not exists (select 1 from equipos where upper(trim(numero_identificacion)) = v_eq) then
    raise exception 'El equipo % no está en Gestión de Equipos', v_eq;
  end if;

  -- comparaciones en acumulado (si hubo cambio de contador, se suman los contadores anteriores)
  v_acum := p_valor + contador_offset(v_eq, p_unidad, p_fecha);
  select * into b from ip30_base_equipos(array[v_eq]) limit 1;
  if found then
    if b.srv_fecha is not null and p_fecha < b.srv_fecha then
      raise exception 'La lectura es anterior al último mantenimiento (%)', to_char(b.srv_fecha, 'DD/MM/YYYY');
    end if;
    if b.srv_contador is not null and coalesce(b.periodo_unidad, p_unidad) = p_unidad then
      v_srv_acum := b.srv_contador + contador_offset(v_eq, p_unidad, b.srv_fecha);
      if v_acum < v_srv_acum then
        raise exception 'La lectura (%) es menor que el contador del último mantenimiento (% el %). Si le cambiaron el contador, registralo en 🔧 Mantenimiento → Nuevo contador',
          p_valor, b.srv_contador, to_char(b.srv_fecha, 'DD/MM/YYYY');
      end if;
    end if;
    -- el contador no baja: solo contra el último parte diario válido (no contra el combustible)
    if p_unidad = 'h' then v_pd := b.pd_h; v_pd_fecha := b.pd_h_fecha;
    else v_pd := b.pd_km; v_pd_fecha := b.pd_km_fecha; end if;
    if v_pd is not null and v_pd_fecha is not null and p_fecha >= v_pd_fecha
       and v_acum < v_pd + contador_offset(v_eq, p_unidad, v_pd_fecha) then
      raise exception 'La lectura (%) es menor que la del último parte diario del % (%): el contador no puede bajar',
        p_valor, to_char(v_pd_fecha, 'DD/MM/YYYY'), v_pd;
    end if;
  end if;

  insert into ip30_lecturas_manuales (equipo, valor, unidad, fecha, cargada_por)
  values (v_eq, p_valor, p_unidad, p_fecha, (select id from usuarios where email = auth.email()))
  returning id into v_id;
  return v_id;
end $$;
