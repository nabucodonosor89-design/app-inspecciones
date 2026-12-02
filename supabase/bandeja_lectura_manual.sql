-- ============================================================
-- Bandeja de preventivos — lectura manual (01/12/2026)
-- Pedido de Evelyn: los partes diarios llegan a la app una vez por semana (export de Jotform que hace Andrés;
-- no hay acceso a Jotform). Ella a veces sabe una lectura más nueva (caso VP-CV044: la app tenía 186,5 h del 22/11).
--
-- Reglas (aprobadas por Andrés):
--  * Por EQUIPO (ID técnico), con valor, unidad (h/km) y fecha de la lectura; quién y cuándo la cargó.
--  * Vale solo mientras sea la más nueva: si hay un parte/carga de combustible con fecha POSTERIOR, manda el automático.
--    (misma fecha → manda el automático)
--  * No vale si es anterior al último mantenimiento o menor que su contador (misma regla que para los partes).
--  * Vive solo en la bandeja (ip30_calc → J, sugerido, fecha propuesta). No toca pd_partes ni otros módulos;
--    Insumos y Equipos sin orden no la usan.
--  * Se anula, no se borra ni se edita.
-- ============================================================

create table if not exists public.ip30_lecturas_manuales (
  id bigserial primary key,
  equipo text not null,                         -- ID técnico (VP-CV044)
  valor numeric not null check (valor >= 0),
  unidad text not null check (unidad in ('h', 'km')),
  fecha date not null,                          -- fecha de la lectura
  cargada_por uuid,
  cargada_en timestamptz not null default now(),
  anulada_en timestamptz,
  anulada_por uuid
);
create index if not exists ip30_lecturas_manuales_eq_idx
  on public.ip30_lecturas_manuales (equipo, unidad, fecha desc, id desc) where anulada_en is null;
alter table public.ip30_lecturas_manuales enable row level security;   -- sin políticas: todo por RPC
revoke all on public.ip30_lecturas_manuales from anon, authenticated;

-- ---------- cargar ----------
create or replace function public.ip30_lectura_manual_cargar(p_equipo text, p_valor numeric, p_unidad text, p_fecha date)
returns bigint language plpgsql security definer set search_path to 'public' as $$
declare
  v_eq text := nullif(upper(trim(p_equipo)), '');
  v_hoy date := (now() at time zone 'America/Asuncion')::date;
  b record;
  v_pd numeric; v_pd_fecha date;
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

  select * into b from ip30_base_equipos(array[v_eq]) limit 1;
  if found then
    if b.srv_fecha is not null and p_fecha < b.srv_fecha then
      raise exception 'La lectura es anterior al último mantenimiento (%)', to_char(b.srv_fecha, 'DD/MM/YYYY');
    end if;
    if b.srv_contador is not null and coalesce(b.periodo_unidad, p_unidad) = p_unidad and p_valor < b.srv_contador then
      raise exception 'La lectura (%) es menor que el contador del último mantenimiento (%)', p_valor, b.srv_contador;
    end if;
    -- el contador no baja: se compara SOLO con el último parte diario válido (no con la carga de combustible) — 02/12/2026
    if p_unidad = 'h' then v_pd := b.pd_h; v_pd_fecha := b.pd_h_fecha;
    else v_pd := b.pd_km; v_pd_fecha := b.pd_km_fecha; end if;
    if v_pd is not null and v_pd_fecha is not null and p_fecha >= v_pd_fecha and p_valor < v_pd then
      raise exception 'La lectura (%) es menor que la del último parte diario del % (%): el contador no puede bajar',
        p_valor, to_char(v_pd_fecha, 'DD/MM/YYYY'), v_pd;
    end if;
  end if;

  insert into ip30_lecturas_manuales (equipo, valor, unidad, fecha, cargada_por)
  values (v_eq, p_valor, p_unidad, p_fecha, (select id from usuarios where email = auth.email()))
  returning id into v_id;
  return v_id;
end $$;

-- ---------- anular ----------
create or replace function public.ip30_lectura_manual_anular(p_id bigint)
returns void language plpgsql security definer set search_path to 'public' as $$
begin
  if not puede_completar_ordenes() then raise exception 'Sin permiso'; end if;
  update ip30_lecturas_manuales
     set anulada_en = now(), anulada_por = (select id from usuarios where email = auth.email())
   where id = p_id and anulada_en is null;
  if not found then raise exception 'La lectura no existe o ya estaba anulada'; end if;
end $$;

-- ---------- listar (historial de un equipo + lecturas automáticas para comparar) ----------
create or replace function public.ip30_lecturas_manuales_equipo(p_equipo text)
returns table(id bigint, valor numeric, unidad text, fecha date, cargada_en timestamptz, cargada_por text,
              anulada_en timestamptz, anulada_por text)
language sql stable security definer set search_path to 'public' as $$
  select m.id, m.valor, m.unidad, m.fecha, m.cargada_en, uc.nombre_completo, m.anulada_en, ua.nombre_completo
  from ip30_lecturas_manuales m
  left join usuarios uc on uc.id = m.cargada_por
  left join usuarios ua on ua.id = m.anulada_por
  where puede_completar_ordenes() and m.equipo = upper(trim(p_equipo))
  order by m.fecha desc, m.id desc
$$;

revoke all on function public.ip30_lectura_manual_cargar(text, numeric, text, date) from public, anon;
revoke all on function public.ip30_lectura_manual_anular(bigint) from public, anon;
revoke all on function public.ip30_lecturas_manuales_equipo(text) from public, anon;
grant execute on function public.ip30_lectura_manual_cargar(text, numeric, text, date) to authenticated;
grant execute on function public.ip30_lectura_manual_anular(bigint) to authenticated;
grant execute on function public.ip30_lecturas_manuales_equipo(text) to authenticated;

-- ---------- ip30_calc: la lectura manual entra en J si es la más nueva y válida ----------
-- Cambios respecto de la versión anterior: CTE y2 (lectura automática en la unidad de la orden + última manual
-- válida del equipo en esa unidad) y z toma lect/lect_fecha/lect_fuente/lect_inv de y2. j_fuente = 'manual'.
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
           b.periodo, b.periodo_unidad, b.srv_fecha, b.srv_contador, b.srv_contador_estado,
           b.pd_h, b.pd_km, b.lect_h, b.lect_h_fecha, b.lect_h_fuente, b.lect_h_invalida,
           b.lect_km, b.lect_km_fecha, b.lect_km_fuente, b.lect_km_invalida,
           case when b.srv_contador is not null and b.periodo is not null then b.srv_contador + b.periodo end as h_calc,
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
      coalesce(x.prox_mantto, x.h_calc) as h_val0,
      case when x.prox_mantto is not null then 'cargado' when x.h_calc is not null then 'calculado' end as h_src0,
      coalesce(x.prox_unidad, x.periodo_unidad,
        case when x.pd_h is not null and x.pd_km is not null and coalesce(x.prox_mantto, x.h_calc) is not null
               then case when abs(x.pd_km - coalesce(x.prox_mantto, x.h_calc)) < abs(x.pd_h - coalesce(x.prox_mantto, x.h_calc)) then 'km' else 'h' end
             when x.pd_km is not null and x.pd_h is null then 'km'
             else 'h' end) as un,
      case when x.status_sistema ~ '\mCERR\M' then 'CERR' when x.status_sistema ~ '\mCTEC\M' then 'CTEC'
           when x.en_trabajo then 'abierta' else 'sin dato' end as est_sap
    from x
  ),
  y1 as (
    select y.*,
      case when y.un = 'km' then y.lect_km else y.lect_h end as a_lect,
      case when y.un = 'km' then y.lect_km_fecha else y.lect_h_fecha end as a_fecha,
      case when y.un = 'km' then y.lect_km_fuente else y.lect_h_fuente end as a_fuente,
      case when y.un = 'km' then y.lect_km_invalida else y.lect_h_invalida end as a_inv
    from y
  ),
  y2 as (
    select y1.*, m.valor as m_valor, m.fecha as m_fecha,
      (m.valor is not null
       and (y1.srv_fecha is null or m.fecha >= y1.srv_fecha)
       and (y1.srv_contador is null or coalesce(y1.periodo_unidad, y1.un) <> y1.un or m.valor >= y1.srv_contador)
       and (y1.a_lect is null or y1.a_fecha is null or m.fecha > y1.a_fecha)) as usa_manual
    from y1
    left join lateral (
      select lm.valor, lm.fecha from ip30_lecturas_manuales lm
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
      -- orden cubierta por un mantenimiento ya registrado (services_equipo, mismo dato que Desde el último mantenimiento)
      (y2.est_sap not in ('CTEC', 'CERR')
       and y2.prox_mantto is not null and y2.srv_contador is not null and y2.srv_fecha is not null
       and coalesce(y2.prox_unidad, y2.un) = coalesce(y2.periodo_unidad, y2.prox_unidad, y2.un)
       and y2.srv_contador >= y2.prox_mantto - ip30_umbral(y2.lejana, y2.un)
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
         (not w.cubierta and w.prox_mantto is not null and w.h_calc is not null and w.periodo_unidad is not distinct from w.un
          and abs(w.prox_mantto - w.h_calc) >= 1),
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
         -- falta cierre técnico: concluida por la encargada, o con mantenimiento registrado, y SAP sin cerrar
         (w.est_sap not in ('CTEC', 'CERR')
          and (w.estado_confirmado = 'concluido' or (w.cubierta and coalesce(w.estado_confirmado, '') <> 'cancelado'))),
         w.primera_carga, w.ultima_carga, w.origen
  from w
$function$;
