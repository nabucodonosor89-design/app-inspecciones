-- ============================================================
-- sap_ingestar — consumos: formato de TI del 18/12/2026 (tercer cambio en 8 días)
-- Cambios del export:
--   * Encabezados en MAYÚSCULAS y pegados: FECHA, EQUIPO, DESCRIPCIONDELEQUIPO, HKM, DIFULTIMACARGA, CONSUMO,
--     COMBUSTIBLE, OBRA, FECHA_ULT_MEDICION, ULT_MEDICION, ULT_VALOR_CONTADOR (nueva), UNIDAD_ULT_MEDICION.
--   * FECHA como texto aaaammdd (20261202).
--   * HKM pasó a ser el contador FÍSICO (lo que marca el tablero). El acumulado SAP (lo que guardábamos en
--     horometro) = HKM + (ULT_MEDICION − ULT_VALOR_CONTADOR). Verificado contra 25 equipos con cambio de contador
--     ya cargados en la base: 25/25 exactos.
--   * Litros sin escala (igual que el formato del 15/12).
-- Decisiones (Andrés, 18–19/12/2026):
--   * Se guarda el físico en la columna nueva horometro_fisico (Evelyn programa con el físico y el combustible es la
--     única lectura diaria automática; el parte se carga a mano una vez por semana).
--   * horometro sigue siendo el acumulado (todas las cuentas van en acumulado).
--   * Encabezados tolerantes: minúsculas, sin espacios, _, / ni puntos.
--   * Formatos de "una fila por equipo" (15/12 en adelante): si ya existe la carga (equipo_sap + fecha + litros ±0,02)
--     no se inserta otra (evita duplicar cargas viejas con un acumulado distinto cuando hubo un cambio de contador entre
--     la carga y la última medición, p. ej. PS-CP003 carga 17/04, medición 01/08); solo se completa horometro_fisico.
--   * Formato viejo (encabezado 'hkm' en minúsculas): litros × 1.000.000, sin físico, igual que antes.
-- ============================================================

-- 0) Respaldo
create table if not exists scratch.sap_cargas_combustible_bkp_20261219 as select * from public.sap_cargas_combustible;

-- 1) Columna nueva
alter table public.sap_cargas_combustible add column if not exists horometro_fisico numeric;
comment on column public.sap_cargas_combustible.horometro_fisico is
  'Contador físico (tablero) según SAP: HKM del export de consumos desde el 18/12/2026. horometro = acumulado SAP. NULL = sin dato.';

-- 2) sap_fecha: acepta aaaammdd (texto o número de 8 dígitos). Antes eso daba NULL (número > 100000).
create or replace function public.sap_fecha(v jsonb, p_swap boolean default false)
 returns date language plpgsql immutable parallel safe set search_path to 'public'
as $function$
declare t text; d date; p text[]; n numeric;
begin
  if v is null or jsonb_typeof(v) = 'null' then return null; end if;
  t := trim(v #>> '{}');
  if t = '' then return null; end if;
  -- aaaammdd (18/12/2026, export de consumos)
  if t ~ '^(19|20)\d{2}(0[1-9]|1[0-2])(0[1-9]|[12]\d|3[01])(\.0+)?$' then
    begin
      return to_date(left(t, 8), 'YYYYMMDD');
    exception when others then return null;
    end;
  end if;
  if jsonb_typeof(v) = 'number' then
    n := t::numeric;
  else
    if t ~ '^\d+(\.\d+)?$' then
      n := t::numeric;
    elsif t ~ '^\d{1,2}/\d{1,2}/\d{4}' then
      p := regexp_match(t, '^(\d{1,2})/(\d{1,2})/(\d{4})');
      if p[2]::int between 1 and 12 and p[1]::int between 1 and 31 then
        return make_date(p[3]::int, p[2]::int, least(p[1]::int, extract(day from (make_date(p[3]::int, p[2]::int, 1) + interval '1 month - 1 day'))::int));
      end if;
      return null;
    elsif t ~ '^\d{4}-\d{2}-\d{2}' then
      d := left(t, 10)::date;
    else
      return null;
    end if;
  end if;
  if n is not null then
    if n < 1 or n > 100000 then return null; end if;
    d := date '1899-12-30' + floor(n)::int;
  end if;
  if p_swap and extract(day from d) <= 12 then
    d := make_date(extract(year from d)::int, extract(day from d)::int, extract(month from d)::int);
  end if;
  return d;
end $function$;

-- 3) sap_ingestar: rama consumos (empalme sobre la función viva; el resto queda igual)
do $do$
declare d text; i int; j int; k int;
  v_check_old text := $a$not (p_rows->0 ? 'hkm' or p_rows->0 ? 'h/km') then$a$;
  v_check_new text := $a$not exists (select 1 from jsonb_object_keys(p_rows->0) kk where regexp_replace(lower(kk), '[[:space:]_/.]', '', 'g') = 'hkm') then$a$;
  v_bloque text := $b$
    -- 18/12/2026: encabezados normalizados; HKM = físico; acumulado = HKM + (ULT_MEDICION − ULT_VALOR_CONTADOR).
    -- Ver supabase/sap_ingestar_consumos_formato_18_12.sql
    with n as (
      select (select jsonb_object_agg(regexp_replace(lower(k), '[[:space:]_/.]', '', 'g'), v) from jsonb_each(r0) e(k, v)) as r,
             (r0 ? 'hkm') as viejo   -- formato viejo: encabezado 'hkm' en minúsculas, litros × 1.000.000
      from jsonb_array_elements(p_rows) r0
    ), raw as (
      select sap_num(r->'equipo')::bigint                    as equipo_sap,
             sap_txt(r->'descripciondelequipo')              as descr,
             sap_fecha(r->'fecha')                           as fecha,
             sap_num(r->'hkm') + case when r ? 'ultvalorcontador'
                                      then coalesce(sap_num(r->'ultmedicion') - sap_num(r->'ultvalorcontador'), 0)
                                      else 0 end              as horometro,          -- acumulado SAP
             case when r ? 'ultvalorcontador' then sap_num(r->'hkm') end as horometro_fisico,
             round(case when viejo then sap_num(r->'combustible') / 1000000.0
                        else sap_num(r->'combustible') end, 2) as litros,
             sap_num(r->'consumo')                           as l_por_unidad,
             sap_txt(r->'obra')                              as obra,
             not viejo                                       as una_fila_por_equipo
      from n
    ), norm as (
      select raw.*,
             coalesce(e.equipo, split_part(raw.descr, ' ', 1)) as equipo,
             row_number() over (partition by raw.equipo_sap, raw.fecha, raw.horometro, raw.litros) as ocurrencia
      from raw left join sap_equipos e on e.equipo_sap = raw.equipo_sap
      where raw.equipo_sap is not null and raw.fecha is not null and raw.litros is not null
    ), fis as (   -- carga ya existente: solo se completa el físico
      update sap_cargas_combustible c set horometro_fisico = norm.horometro_fisico
      from norm
      where norm.una_fila_por_equipo and norm.horometro_fisico is not null and c.horometro_fisico is null
        and c.equipo_sap = norm.equipo_sap and c.fecha = norm.fecha and abs(c.litros - norm.litros) <= 0.02
      returning c.id
    )
    insert into sap_cargas_combustible (equipo_sap, equipo, fecha, horometro, horometro_fisico, litros, l_por_unidad, obra, ocurrencia, ingesta_id)
    select equipo_sap, equipo, fecha, horometro, horometro_fisico, litros, l_por_unidad, obra, ocurrencia, v_ing from norm
    where not (norm.una_fila_por_equipo and exists (
            select 1 from sap_cargas_combustible c
            where c.equipo_sap = norm.equipo_sap and c.fecha = norm.fecha and abs(c.litros - norm.litros) <= 0.02))
    on conflict (equipo_sap, fecha, horometro, litros, ocurrencia) do nothing;
    get diagnostics v_nuevas = row_count;
    $b$;
begin
  d := pg_get_functiondef('public.sap_ingestar(text,text,text,jsonb)'::regprocedure);
  if position(v_check_old in d) = 0 then raise exception 'No encontré el control de formato'; end if;
  d := replace(d, v_check_old, v_check_new);
  d := replace(d, $a$'formato de consumos distinto: falta la columna hkm (o h/km); no se cargó nada'$a$,
                  $a$'formato de consumos distinto: falta la columna HKM (con cualquier escritura); no se cargó nada'$a$);
  i := position($a$elsif p_fuente = 'consumos' then$a$ in d);
  if i = 0 then raise exception 'No encontré la rama consumos'; end if;
  i := i + length($a$elsif p_fuente = 'consumos' then$a$);
  j := position($a$get diagnostics v_nuevas = row_count;$a$ in substr(d, i));
  k := position($a$v_alert := sap_generar_alertas_combustible();$a$ in substr(d, i));
  if j = 0 or k = 0 or j > k then raise exception 'Bloque consumos con forma inesperada'; end if;
  d := substr(d, 1, i - 1) || v_bloque || substr(d, i + j - 1 + length($a$get diagnostics v_nuevas = row_count;$a$));
  if position('horometro_fisico' in d) = 0 or position(v_check_new in d) = 0 then
    raise exception 'No se aplicaron todos los cambios';
  end if;
  execute d;
end $do$;
