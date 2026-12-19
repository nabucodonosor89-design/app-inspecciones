-- ============================================================
-- Lectura de combustible (contador físico) como fuente directa — 19/12/2026
-- Spec: Claude outputs/prompt-cowork-lectura-combustible-v1.md (definido con Andrés 18–19/12/2026)
-- Idea: el físico de una carga de combustible (sap_cargas_combustible.horometro_fisico, desde el export
-- del 18/12) se trata como un parte más: misma conversión a acumulado de la app (contador_offset),
-- mismas reglas de validez contra el mantenimiento, y manda la lectura más reciente
-- (mismo día: parte > combustible > manual).
-- Idempotente. Orden: 1) unidad SAP en la ingesta, 2) comb_lecturas + recálculo, 3) avisos,
-- 4) lectura_actual + lectura_diaria, 5) funciones de pantalla.
-- ============================================================

-- ------------------------------------------------------------
-- 1) Unidad que informa SAP (UNIDAD_ULT_MEDICION: H / KM). Solo informativa: para validar se usa
--    la unidad del período del equipo (equipos.periodo_mtto_unidad); SAP rotula mal algunos
--    (VP-CT033/034/035 vienen en km con rótulo H). Orden: período → SAP → último parte → h.
-- ------------------------------------------------------------
alter table public.sap_cargas_combustible add column if not exists unidad_sap text;

do $do$
declare d text;
begin
  d := pg_get_functiondef('public.sap_ingestar(text,text,text,jsonb)'::regprocedure);
  if position('unidad_sap' in d) > 0 then return; end if;  -- ya aplicado
  d := replace(d,
    $a$             case when r ? 'ultvalorcontador' then sap_num(r->'hkm') end as horometro_fisico,$a$,
    $a$             case when r ? 'ultvalorcontador' then sap_num(r->'hkm') end as horometro_fisico,
             case lower(sap_txt(r->'unidadultmedicion')) when 'h' then 'h' when 'km' then 'km' end as unidad_sap,$a$);
  d := replace(d,
    $a$update sap_cargas_combustible c set horometro_fisico = norm.horometro_fisico$a$,
    $a$update sap_cargas_combustible c set horometro_fisico = norm.horometro_fisico, unidad_sap = coalesce(c.unidad_sap, norm.unidad_sap)$a$);
  d := replace(d,
    $a$(equipo_sap, equipo, fecha, horometro, horometro_fisico, litros, l_por_unidad, obra, ocurrencia, ingesta_id)
    select equipo_sap, equipo, fecha, horometro, horometro_fisico, litros,$a$,
    $a$(equipo_sap, equipo, fecha, horometro, horometro_fisico, unidad_sap, litros, l_por_unidad, obra, ocurrencia, ingesta_id)
    select equipo_sap, equipo, fecha, horometro, horometro_fisico, unidad_sap, litros,$a$);
  if (length(d) - length(replace(d, 'unidad_sap', ''))) / length('unidad_sap') < 5 then
    raise exception 'No se aplicaron todos los reemplazos de unidad_sap';
  end if;
  execute d;
end $do$;

-- ------------------------------------------------------------
-- 2) Validez de cada lectura de combustible
-- ------------------------------------------------------------
create table if not exists public.comb_lecturas (
  carga_id     bigint primary key references public.sap_cargas_combustible(id) on delete cascade,
  equipo       text not null,
  unidad       text not null,
  fecha        date not null,
  fisico       numeric not null,
  acum         numeric not null,           -- físico + offset de la app (equipo_cambios_contador) a esa fecha
  estado       text not null check (estado in ('valida', 'baja', 'salto', 'desmentida')),
  motivo       text,
  ref_fecha    date,                       -- lectura válida anterior contra la que se comparó
  ref_valor    numeric,                    -- en acumulado de la app
  ref_fuente   text,
  calculado_en timestamptz not null default now()
);
create index if not exists comb_lecturas_eq_idx on public.comb_lecturas (equipo, unidad, fecha desc);
alter table public.comb_lecturas enable row level security;   -- sin políticas: solo por funciones
comment on table public.comb_lecturas is
  'Validez de las lecturas de contador físico de las cargas de combustible (19/12/2026). Se recalcula al final de cada ingesta de consumos (comb_lecturas_recalcular). Ver supabase/lectura_combustible.sql';

create or replace function public.comb_lecturas_recalcular(p_equipos text[] default null)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $f$
declare
  -- Parámetros (decisión Andrés 19/12/2026: mismos límites que pd_recalcular; tolerancia: decisión de Claude)
  c_dias  constant int     := 400;   -- ventana evaluada
  tol_h   constant numeric := 1;     -- SAP corrige tipeos de 1 unidad (VL-CN021 1.929 → 1.928)
  tol_km  constant numeric := 10;
  max_h   constant numeric := 24;    -- h por día
  max_km  constant numeric := 1500;  -- km por día
  n_ref   constant int     := 3;     -- rechazadas coherentes seguidas que pasan a ser la referencia
  r record;
  k_eq text; k_un text; tol numeric; mx numeric;
  v_ref_val numeric; v_ref_fecha date; v_ref_fuente text; v_ref_carga bigint;
  pend bigint[] := '{}'; pend_val numeric; pend_fecha date;
  est text;
  v_tot int; v_rech int;
begin
  create temp table if not exists _cl (like public.comb_lecturas including defaults) on commit drop;
  truncate _cl;

  for r in
    with c as (
      select c.id, upper(trim(c.equipo)) as equipo, c.fecha, c.horometro_fisico as fis, c.unidad_sap
      from sap_cargas_combustible c
      where c.horometro_fisico is not null and c.fecha is not null
        and c.fecha >= current_date - c_dias
        and (p_equipos is null or upper(trim(c.equipo)) = any (p_equipos))
    ), eu as (
      select e.equipo,
             coalesce(q.periodo_mtto_unidad, s.unidad_sap, pm.modo, 'h') as unidad
      from (select distinct equipo from c) e
      left join lateral (
        select q.periodo_mtto_unidad from equipos q
        where upper(trim(q.numero_identificacion)) = e.equipo
        order by q.activo desc, q.periodo_mtto_actualizado_en desc nulls last limit 1) q on true
      left join lateral (
        select c2.unidad_sap from c c2 where c2.equipo = e.equipo and c2.unidad_sap is not null
        order by c2.fecha desc limit 1) s on true
      left join lateral (
        select p.modo from pd_partes_vigentes p
        where p.valido and p.equipo = e.equipo and p.modo in ('h', 'km')
        order by p.fecha desc limit 1) pm on true
    ), off as (
      select x.equipo, x.unidad, x.fecha, x.valor_final_viejo - x.valor_nuevo as d
      from equipo_cambios_contador x where x.anulado_en is null
    ), serie as (
      select eu.equipo, eu.unidad, p.fecha, 0 as tipo, null::bigint as carga_id, max(p.contador_fin) as val, 'parte'::text as fuente
      from eu join pd_partes_vigentes p
        on p.valido and p.equipo = eu.equipo and p.modo = eu.unidad
       and p.fecha >= current_date - c_dias and p.contador_fin is not null
      group by eu.equipo, eu.unidad, p.fecha
      union all
      select eu.equipo, eu.unidad, m.fecha, 1, null, m.valor, 'manual'
      from eu join ip30_lecturas_manuales m
        on m.equipo = eu.equipo and m.unidad = eu.unidad and m.anulada_en is null and m.fecha >= current_date - c_dias
      union all
      select c.equipo, eu.unidad, c.fecha, 2, c.id, c.fis, 'combustible'
      from c join eu on eu.equipo = c.equipo
    )
    select s.*, s.val + coalesce((select sum(o.d) from off o
                                  where o.equipo = s.equipo and o.unidad = s.unidad and o.fecha <= s.fecha), 0) as acum
    from serie s
    order by s.equipo, s.unidad, s.fecha, case s.tipo when 2 then 0 when 1 then 1 else 2 end, s.val, s.carga_id  -- mismo día: la carga antes que el parte (el parte informa el cierre de la jornada)
  loop
    if r.equipo is distinct from k_eq or r.unidad is distinct from k_un then
      k_eq := r.equipo; k_un := r.unidad;
      tol := case when k_un = 'km' then tol_km else tol_h end;
      mx  := case when k_un = 'km' then max_km else max_h end;
      v_ref_val := null; v_ref_fecha := null; v_ref_fuente := null; v_ref_carga := null;
      pend := '{}'; pend_val := null; pend_fecha := null;
    end if;

    if r.tipo < 2 then   -- parte válido o lectura manual: pasan a ser la referencia
      v_ref_val := r.acum; v_ref_fecha := r.fecha; v_ref_fuente := r.fuente; v_ref_carga := null;
      pend := '{}'; pend_val := null; pend_fecha := null;
      continue;
    end if;

    est := 'valida';
    if v_ref_val is not null then
      if r.acum < v_ref_val - tol then est := 'baja';
      elsif (r.acum - v_ref_val) / greatest(r.fecha - v_ref_fecha, 1) > mx then est := 'salto';
      end if;
    end if;

    insert into _cl (carga_id, equipo, unidad, fecha, fisico, acum, estado, motivo, ref_fecha, ref_valor, ref_fuente)
    values (r.carga_id, k_eq, k_un, r.fecha, r.val, r.acum, est,
            case est when 'baja' then 'menor que la lectura anterior'
                     when 'salto' then format('sube más de %s %s por día', mx, k_un) end,
            v_ref_fecha, v_ref_val, v_ref_fuente);

    if est = 'valida' then
      v_ref_val := r.acum; v_ref_fecha := r.fecha; v_ref_fuente := 'combustible'; v_ref_carga := r.carga_id;
      pend := '{}'; pend_val := null; pend_fecha := null;
    else
      if pend_val is not null
         and r.acum >= pend_val - tol
         and (r.acum - pend_val) / greatest(r.fecha - pend_fecha, 1) <= mx then
        pend := pend || r.carga_id;
      else
        pend := array[r.carga_id];
      end if;
      pend_val := r.acum; pend_fecha := r.fecha;
      if cardinality(pend) >= n_ref then
        update _cl set estado = 'valida', motivo = format('nueva referencia (%s lecturas coherentes)', n_ref)
        where carga_id = any (pend);
        if v_ref_carga is not null then
          update _cl set estado = 'desmentida', motivo = format('desmentida por %s lecturas posteriores', n_ref)
          where carga_id = v_ref_carga;
        end if;
        v_ref_val := r.acum; v_ref_fecha := r.fecha; v_ref_fuente := 'combustible'; v_ref_carga := r.carga_id;
        pend := '{}'; pend_val := null; pend_fecha := null;
      end if;
    end if;
  end loop;

  delete from comb_lecturas where p_equipos is null or equipo = any (p_equipos);
  insert into comb_lecturas (carga_id, equipo, unidad, fecha, fisico, acum, estado, motivo, ref_fecha, ref_valor, ref_fuente)
  select carga_id, equipo, unidad, fecha, fisico, acum, estado, motivo, ref_fecha, ref_valor, ref_fuente from _cl;
  get diagnostics v_tot = row_count;
  select count(*) into v_rech from _cl where estado in ('baja', 'salto');
  return jsonb_build_object('lecturas', v_tot, 'rechazadas', v_rech);
end $f$;
revoke all on function public.comb_lecturas_recalcular(text[]) from public, anon, authenticated;

-- ------------------------------------------------------------
-- 3) Avisos: recálculo al final de cada ingesta de consumos + alertas fisico_baja / fisico_salto
--    (solo cargas creadas en las últimas 24 h; no se duplica horometro_retrocede para la misma carga)
-- ------------------------------------------------------------
do $do$
declare d text;
begin
  d := pg_get_functiondef('public.sap_generar_alertas_combustible()'::regprocedure);
  if position('comb_lecturas_recalcular' in d) > 0 then return; end if;
  d := replace(d, $a$declare n int := 0; k int;
begin
$a$, $a$declare n int := 0; k int;
begin
  -- 19/12/2026: validez de las lecturas de contador físico (ver supabase/lectura_combustible.sql)
  perform comb_lecturas_recalcular(null);
  -- Aviso por carga nueva (cargada en las últimas 24 h) con la lectura física rechazada
  insert into sap_alertas (tipo, equipo, fecha_evento, detalle)
  select 'fisico_' || cl.estado, cl.equipo, cl.fecha,
         jsonb_build_object('fisico', cl.fisico, 'anterior', cl.ref_valor, 'anterior_fecha', cl.ref_fecha,
                            'anterior_fuente', cl.ref_fuente, 'unidad', cl.unidad)
  from comb_lecturas cl join sap_cargas_combustible c on c.id = cl.carga_id
  where cl.estado in ('baja', 'salto') and c.creado_en >= now() - interval '24 hours'
  on conflict (tipo, equipo, fecha_evento) do nothing;
  get diagnostics k = row_count; n := n + k;

$a$);
  d := replace(d, $a$  where ant is not null and horometro < ant
  on conflict (tipo, equipo, fecha_evento) do nothing;$a$,
  $a$  where ant is not null and horometro < ant
    -- si ya hay aviso por la lectura física de esa carga, no se duplica (19/12/2026)
    and not exists (select 1 from sap_alertas a where a.tipo = 'fisico_baja' and a.equipo = x.equipo and a.fecha_evento = x.fecha)
  on conflict (tipo, equipo, fecha_evento) do nothing;$a$);
  if position('comb_lecturas_recalcular' in d) = 0 or position($a$a.tipo = 'fisico_baja'$a$ in d) = 0 then
    raise exception 'No se aplicaron los cambios';
  end if;
  execute d;
end $do$;

-- ------------------------------------------------------------
-- 4) Helpers de lectura
-- ------------------------------------------------------------
-- Última lectura de combustible válida por equipo y unidad (acum = acumulado de la app).
create or replace function public.comb_ultima_valida()
returns table(equipo text, unidad text, fecha date, fisico numeric, acum numeric)
language sql stable set search_path to 'public'
as $$
  select distinct on (l.equipo, l.unidad) l.equipo, l.unidad, l.fecha, l.fisico, l.acum
  from comb_lecturas l where l.estado = 'valida'
  order by l.equipo, l.unidad, l.fecha desc, l.acum desc
$$;
revoke all on function public.comb_ultima_valida() from public, anon, authenticated;

-- Contador físico por día: partes válidos (cierre de jornada) + lecturas de combustible válidas.
-- Puede haber dos filas el mismo día (una por fuente): para ritmos no hace falta elegir (rep.prj_ritmo).
create or replace view public.lectura_diaria as
select d.equipo, d.modo, d.fecha, d.contador, 'parte'::text as fuente from pd_contador_diario d
union all
select l.equipo, l.unidad, l.fecha, max(l.fisico), 'combustible' from comb_lecturas l
where l.estado = 'valida' group by l.equipo, l.unidad, l.fecha;
revoke all on public.lectura_diaria from anon, authenticated;

-- ------------------------------------------------------------
-- 5a) Bandeja: ip30_base_equipos — lectura de combustible directa
--     Manda la más reciente entre parte y combustible (mismo día: parte). La diferencia de
--     cargas («combustible (desde mtto)») queda como respaldo: fuente 'combustible_desde_mtto'.
-- ------------------------------------------------------------
do $do$
declare d text; n int;
begin
  d := pg_get_functiondef('public.ip30_base_equipos(text[])'::regprocedure);
  if position('fh_use' in d) > 0 then return; end if;
  d := replace(d,
    $a$ph.fecha as ph_fecha, ph.contador as ph, pk.fecha as pk_fecha, pk.contador as pk$a$,
    $a$ph.fecha as ph_fecha, ph.contador as ph, pk.fecha as pk_fecha, pk.contador as pk,
           fh.fecha as fh_fecha, fh.acum as fh_acum, fk.fecha as fk_fecha, fk.acum as fk_acum$a$);
  d := replace(d,
    $a$      group by p.fecha order by p.fecha desc limit 1) pk on true
  ),$a$,
    $a$      group by p.fecha order by p.fecha desc limit 1) pk on true
    -- 19/12/2026: última lectura de combustible válida (contador físico SAP, ver lectura_combustible.sql)
    left join lateral (
      select l.fecha, l.acum from comb_lecturas l
      where l.equipo = e.equipo and l.unidad = 'h' and l.estado = 'valida'
      order by l.fecha desc, l.acum desc limit 1) fh on true
    left join lateral (
      select l.fecha, l.acum from comb_lecturas l
      where l.equipo = e.equipo and l.unidad = 'km' and l.estado = 'valida'
      order by l.fecha desc, l.acum desc limit 1) fk on true
  ),$a$);
  d := replace(d,
    $a$      (o.trab is not null and o.u_srv = 'h') as ch_ok,$a$,
    $a$      (o.fh_acum is not null and (o.srv_fecha is null or o.fh_fecha >= o.srv_fecha)
         and (o.srv_acum is null or o.u_srv <> 'h' or o.fh_acum >= o.srv_acum)) as fh_ok,
      (o.fk_acum is not null and (o.srv_fecha is null or o.fk_fecha >= o.srv_fecha)
         and (o.srv_acum is null or o.u_srv <> 'km' or o.fk_acum >= o.srv_acum)) as fk_ok,
      (o.trab is not null and o.u_srv = 'h') as ch_ok,$a$);
  -- lectura h
  d := replace(d, $a$case when v.ph_ok then v.ph_acum - v.off_h when v.ch_ok$a$,
                  $a$case when v.fh_use then v.fh_acum - v.off_h when v.ph_ok then v.ph_acum - v.off_h when v.ch_ok$a$);
  d := replace(d, $a$case when v.ph_ok then v.ph_fecha when v.ch_ok or v.vh_ok then v.carga_fecha end$a$,
                  $a$case when v.fh_use then v.fh_fecha when v.ph_ok then v.ph_fecha when v.ch_ok or v.vh_ok then v.carga_fecha end$a$);
  d := replace(d, $a$case when v.ph_ok then 'parte' when v.ch_ok then 'combustible' when v.vh_ok then 'contador' end$a$,
                  $a$case when v.fh_use then 'combustible' when v.ph_ok then 'parte' when v.ch_ok then 'combustible_desde_mtto' when v.vh_ok then 'contador' end$a$);
  d := replace(d, $a$(not v.ph_ok and not v.ch_ok and not coalesce(v.vh_ok, false)$a$,
                  $a$(not v.fh_use and not v.ph_ok and not v.ch_ok and not coalesce(v.vh_ok, false)$a$);
  -- lectura km
  d := replace(d, $a$case when v.pk_ok then v.pk_acum - v.off_km when v.ck_ok$a$,
                  $a$case when v.fk_use then v.fk_acum - v.off_km when v.pk_ok then v.pk_acum - v.off_km when v.ck_ok$a$);
  d := replace(d, $a$case when v.pk_ok then v.pk_fecha when v.ck_ok or v.vk_ok then v.carga_fecha end$a$,
                  $a$case when v.fk_use then v.fk_fecha when v.pk_ok then v.pk_fecha when v.ck_ok or v.vk_ok then v.carga_fecha end$a$);
  d := replace(d, $a$case when v.pk_ok then 'parte' when v.ck_ok then 'combustible' when v.vk_ok then 'contador' end$a$,
                  $a$case when v.fk_use then 'combustible' when v.pk_ok then 'parte' when v.ck_ok then 'combustible_desde_mtto' when v.vk_ok then 'contador' end$a$);
  d := replace(d, $a$(not v.pk_ok and not v.ck_ok and not coalesce(v.vk_ok, false)$a$,
                  $a$(not v.fk_use and not v.pk_ok and not v.ck_ok and not coalesce(v.vk_ok, false)$a$);
  -- precedencia: la más reciente; mismo día, parte
  d := regexp_replace(d, '\n  from v\n\$function\$',
    E'\n  from (select v.*,\n               (v.fh_ok and (not v.ph_ok or v.fh_fecha > v.ph_fecha)) as fh_use,\n               (v.fk_ok and (not v.pk_ok or v.fk_fecha > v.pk_fecha)) as fk_use\n        from v) v\n$function$');
  n := (length(d) - length(replace(d, 'fh_use', ''))) / length('fh_use');
  if n < 5 or position('as fk_use' in d) = 0 then
    raise exception 'ip30_base_equipos: no se aplicaron todos los reemplazos (fh_use=%)', n;
  end if;
  if position('combustible_desde_mtto' in d) = 0 or position('fk_acum - v.off_km' in d) = 0 then
    raise exception 'ip30_base_equipos: faltan reemplazos';
  end if;
  execute d;
end $do$;

-- ------------------------------------------------------------
-- 5b) Lectura manual: no menor que la última lectura de combustible válida (además del parte)
-- ------------------------------------------------------------
do $do$
declare d text;
begin
  d := pg_get_functiondef('public.ip30_lectura_manual_cargar(text,numeric,text,date)'::regprocedure);
  if position('comb_lecturas' in d) > 0 then return; end if;
  d := replace(d, $a$  end if;

  insert into ip30_lecturas_manuales$a$, $a$  end if;

  -- 19/12/2026: tampoco menor que la última lectura de combustible válida a esa fecha
  select l.fecha, l.fisico, l.acum into b from comb_lecturas l
  where l.equipo = v_eq and l.unidad = p_unidad and l.estado = 'valida' and l.fecha <= p_fecha
  order by l.fecha desc, l.acum desc limit 1;
  if found and v_acum < b.acum then
    raise exception 'La lectura (%) es menor que la de la carga de combustible del % (%): el contador no puede bajar',
      p_valor, to_char(b.fecha, 'DD/MM/YYYY'), b.fisico;
  end if;

  insert into ip30_lecturas_manuales$a$);
  if position('comb_lecturas' in d) = 0 then raise exception 'lectura manual: no se aplicó'; end if;
  execute d;
end $do$;

-- ------------------------------------------------------------
-- 5c) Desde el último mantenimiento: «por combustible» con la lectura directa cuando hay físico
--     (carga_lectura / carga_fecha pasan a ser la última lectura válida, en físico vigente).
--     Sin físico: el método de diferencia de antes.
-- ------------------------------------------------------------
do $do$
declare d text;
begin
  d := pg_get_functiondef('public.mantenimiento_seguimiento_v3()'::regprocedure);
  if position('comb_ultima_valida' in d) > 0 then return; end if;
  d := replace(d, 'select t.*, pd.modo, pd.fecha, pd.contador,',
    $a$select t.equipo, t.denominacion, t.ubicacion, t.periodo, t.periodo_unidad, t.service_fecha, t.service_contador,
         t.service_inspeccion_fecha, t.service_inspector,
         /* 19/12/2026: lectura de combustible directa (físico SAP) si hay; si no, como antes */
         case when cb.fecha is not null then cb.acum - contador_offset(t.equipo, cb.unidad, null) else t.carga_lectura end,
         case when cb.fecha is not null then cb.fecha else t.carga_fecha end,
         case when cb.fecha is null then t.por_contador
              when t.service_contador is not null and cb.fecha >= t.service_fecha
                then cb.acum - (t.service_contador + contador_offset(t.equipo, cb.unidad, t.service_fecha)) end,
         t.tiene_rastreo, t.rastreo_desde, t.rastreo_completo, t.rastreo_horas, t.rastreo_ralenti, t.rastreo_km, t.rastreo_ultimo_dia,
         pd.modo, pd.fecha, pd.contador,$a$);
  d := replace(d, 'left join srv on srv.equipo = t.equipo',
    $a$left join srv on srv.equipo = t.equipo
  left join comb_ultima_valida() cb on cb.equipo = t.equipo and cb.unidad = coalesce(t.periodo_unidad, 'h')$a$);
  if position('comb_ultima_valida' in d) = 0 or position('cb.acum - contador_offset' in d) = 0 then
    raise exception 'v3: no se aplicó';
  end if;
  execute d;
end $do$;

-- ------------------------------------------------------------
-- 5d) Insumos: falta = telemetría (≤ 7 días) → lectura más reciente entre parte y combustible
-- ------------------------------------------------------------
do $do$
declare d text; i int; j int;
  v_calc text := $c$  calc as (
    -- 19/12/2026: telemetría (≤ 7 días) → la lectura más reciente entre parte y combustible (mismo día: parte)
    select s.equipo, s.periodo_unidad,
      case
        when tel.equipo is not null and coalesce(s.periodo_unidad, 'h') = 'h' and tel.fecha >= s.service_fecha
             and tel.horometro_cierre - s.service_contador >= 0
          then s.periodo - (tel.horometro_cierre - s.service_contador)
        when k.comb_ok then s.periodo - k.por_comb
        when k.parte_ok then s.periodo - s.por_parte
      end falta,
      case
        when tel.equipo is not null and coalesce(s.periodo_unidad, 'h') = 'h' and tel.fecha >= s.service_fecha
             and tel.horometro_cierre - s.service_contador >= 0
          then tel.fuente
        when k.comb_ok then 'combustible'
        when k.parte_ok then 'parte'
      end fuente
    from seg s
    left join tel on tel.equipo = s.equipo
    left join comb_ultima_valida() cb on cb.equipo = s.equipo and cb.unidad = coalesce(s.periodo_unidad, 'h')
    cross join lateral (
      select (s.por_parte is not null and s.por_parte >= 0 and (s.periodo_unidad is null or s.pd_modo = s.periodo_unidad)) as parte_ok,
             case when cb.fecha >= s.service_fecha
                  then cb.acum - (s.service_contador + contador_offset(s.equipo, cb.unidad, s.service_fecha)) end as por_comb) k0
    cross join lateral (
      select k0.parte_ok,
             k0.por_comb,
             (k0.por_comb >= 0 and (not k0.parte_ok or cb.fecha > s.pd_fecha)) is true as comb_ok) k
    where s.periodo is not null and s.service_fecha is not null
      and coalesce(s.service_contador_estado, '') <> 'pendiente' and s.service_contador is not null
  ),
$c$;
begin
  d := pg_get_functiondef('public.ip30_insumos()'::regprocedure);
  if position('comb_ultima_valida' in d) > 0 then return; end if;
  i := position('  calc as (' in d);
  j := position('  prox as (' in d);
  if i = 0 or j = 0 or j < i then raise exception 'insumos: forma inesperada'; end if;
  d := substr(d, 1, i - 1) || v_calc || substr(d, j);
  execute d;
end $do$;

-- ------------------------------------------------------------
-- 5e) Repuestos (proyección): misma «falta» que Insumos; ritmo parte+combustible
-- ------------------------------------------------------------
do $do$
declare v text; i int; j int;
  v_calc text := $c$), calc AS (
         -- 19/12/2026: misma regla que Insumos (telemetría → lectura más reciente entre parte y combustible)
         SELECT s.equipo,
            s.periodo_unidad,
                CASE
                    WHEN tel.equipo IS NOT NULL AND COALESCE(s.periodo_unidad, 'h'::text) = 'h'::text AND tel.fecha >= s.service_fecha AND (tel.horometro_cierre - s.service_contador) >= 0::numeric THEN s.periodo - (tel.horometro_cierre - s.service_contador)
                    WHEN k.comb_ok THEN s.periodo - k.por_comb
                    WHEN k.parte_ok THEN s.periodo - s.por_parte
                    ELSE NULL::numeric
                END AS falta,
                CASE
                    WHEN tel.equipo IS NOT NULL AND COALESCE(s.periodo_unidad, 'h'::text) = 'h'::text AND tel.fecha >= s.service_fecha AND (tel.horometro_cierre - s.service_contador) >= 0::numeric THEN tel.fuente
                    WHEN k.comb_ok THEN 'combustible'::text
                    WHEN k.parte_ok THEN 'parte'::text
                    ELSE NULL::text
                END AS fuente_falta,
            s.service_fecha
           FROM seg s
             LEFT JOIN tel ON tel.equipo = s.equipo
             LEFT JOIN comb_ultima_valida() cb(equipo, unidad, fecha, fisico, acum) ON cb.equipo = s.equipo AND cb.unidad = COALESCE(s.periodo_unidad, 'h'::text)
             CROSS JOIN LATERAL ( SELECT s.por_parte IS NOT NULL AND s.por_parte >= 0::numeric AND (s.periodo_unidad IS NULL OR s.pd_modo = s.periodo_unidad) AS parte_ok,
                    CASE WHEN cb.fecha >= s.service_fecha THEN cb.acum - (s.service_contador + contador_offset(s.equipo, cb.unidad, s.service_fecha)) ELSE NULL::numeric END AS por_comb) k0
             CROSS JOIN LATERAL ( SELECT k0.parte_ok, k0.por_comb,
                    ((k0.por_comb >= 0::numeric AND (NOT k0.parte_ok OR cb.fecha > s.pd_fecha)) IS TRUE) AS comb_ok) k
          WHERE s.periodo IS NOT NULL AND s.service_fecha IS NOT NULL AND COALESCE(s.service_contador_estado, ''::text) <> 'pendiente'::text AND s.service_contador IS NOT NULL
        $c$;
begin
  v := pg_get_viewdef('rep.prj_equipos'::regclass, true);
  if position('comb_ultima_valida' in v) > 0 then return; end if;
  i := position('), calc AS (' in v);
  j := position('), rt_all AS MATERIALIZED (' in v);
  if i = 0 or j = 0 or j < i then raise exception 'prj_equipos: forma inesperada'; end if;
  v := substr(v, 1, i - 1) || v_calc || substr(v, j);
  execute 'create or replace view rep.prj_equipos as ' || v;

  -- Ritmo: la serie de partes pasa a ser partes + combustible válido por día (lectura_diaria)
  v := pg_get_viewdef('rep.prj_ritmo'::regclass, true);
  if position('lectura_diaria' in v) = 0 then
    v := replace(v, 'FROM pd_contador_diario c', 'FROM lectura_diaria c');
    v := replace(v, $a$'parte'::text AS fuente$a$, $a$'parte/combustible'::text AS fuente$a$);
    if position('lectura_diaria' in v) = 0 then raise exception 'prj_ritmo: no se aplicó'; end if;
    execute 'create or replace view rep.prj_ritmo as ' || v;
  end if;
end $do$;

-- ------------------------------------------------------------
-- 5f) Fecha propuesta: ritmo de 14 días sobre partes + combustible válido
-- ------------------------------------------------------------
do $do$
declare d text;
begin
  d := pg_get_functiondef('public.ip30_fecha_propuesta()'::regprocedure);
  if position('comb_lecturas cl' in d) > 0 then return; end if;
  d := replace(d, $a$      select p.equipo, p.modo, p.fecha, max(p.contador_fin) as c
      from pd_partes_vigentes p cross join par
      where p.valido and p.contador_fin is not null and p.modo in ('h', 'km')
        and p.fecha between par.hoy - par.ventana and par.hoy
        and p.equipo in (select equipo from eqs)
      group by 1, 2, 3$a$,
  $a$      -- 19/12/2026: partes + lecturas de combustible válidas
      select l.equipo, l.modo, l.fecha, max(l.c) as c
      from (
        select p.equipo, p.modo, p.fecha, p.contador_fin as c
        from pd_partes_vigentes p cross join par
        where p.valido and p.contador_fin is not null and p.modo in ('h', 'km')
          and p.fecha between par.hoy - par.ventana and par.hoy
          and p.equipo in (select equipo from eqs)
        union all
        select cl.equipo, cl.unidad, cl.fecha, cl.fisico
        from comb_lecturas cl cross join par
        where cl.estado = 'valida' and cl.fecha between par.hoy - par.ventana and par.hoy
          and cl.equipo in (select equipo from eqs)
      ) l
      group by 1, 2, 3$a$);
  d := replace(d, $a$case when r.r_parte is not null then 'parte'$a$, $a$case when r.r_parte is not null then 'parte/combustible'$a$);
  if position('comb_lecturas cl' in d) = 0 then raise exception 'fecha propuesta: no se aplicó'; end if;
  execute d;
end $do$;

-- ------------------------------------------------------------
-- 5g) Aviso en pantalla: contador_estado_equipos suma la última carga rechazada
-- ------------------------------------------------------------
drop function if exists public.contador_estado_equipos();
create function public.contador_estado_equipos()
returns table(equipo text, ultimo_cambio date, ultimo_cambio_unidad text, sugerido_fecha date, sugerido_unidad text,
              comb_rechazo text, comb_rechazo_fecha date, comb_rechazo_fisico numeric, comb_rechazo_anterior numeric,
              comb_rechazo_anterior_fecha date, comb_rechazo_unidad text)
language sql stable security definer set search_path to 'public'
as $function$
  with ok as (select puede_completar_ordenes() v),
  c as (
    select distinct on (x.equipo) x.equipo, x.fecha, x.unidad from equipo_cambios_contador x
    where (select v from ok) and x.anulado_en is null order by x.equipo, x.fecha desc),
  s as (
    select distinct on (g.equipo) g.equipo, g.fecha, g.unidad from contador_cambios_sugeridos() g
    order by g.equipo, g.fecha desc),
  -- 19/12/2026: la última carga de combustible del equipo quedó rechazada (bajó / salto)
  r as (
    select * from (
      select distinct on (l.equipo) l.equipo, l.estado, l.fecha, l.fisico, l.unidad,
             l.ref_valor - contador_offset(l.equipo, l.unidad, null) as anterior, l.ref_fecha
      from comb_lecturas l
      where (select v from ok)
      order by l.equipo, l.fecha desc, l.carga_id desc) u
    where u.estado in ('baja', 'salto')),
  cs as (
    select coalesce(c.equipo, s.equipo) as equipo, c.fecha as cf, c.unidad as cu, s.fecha as sf, s.unidad as su
    from c full join s on s.equipo = c.equipo)
  select coalesce(cs.equipo, r.equipo), cs.cf, cs.cu, cs.sf, cs.su,
         r.estado, r.fecha, r.fisico, r.anterior, r.ref_fecha, r.unidad
  from cs full join r on r.equipo = cs.equipo
$function$;
revoke all on function public.contador_estado_equipos() from public, anon;
grant execute on function public.contador_estado_equipos() to authenticated;

-- ------------------------------------------------------------
-- 6) Primer cálculo y refresco de Repuestos
-- ------------------------------------------------------------
select comb_lecturas_recalcular(null);
select rep_proy_refrescar();

-- Fotos de referencia (19/12/2026, borrar cuando no hagan falta):
--   scratch.lc_ref_calc_20261219, lc_ref_v3_20261219, lc_ref_insumos_20261219, lc_ref_fprop_20261219,
--   lc_ref_sinorden_20261219, lc_ref_proy_20261219. Respaldo de cargas: scratch.sap_cargas_combustible_bkp_20261219.
