-- ============================================================
-- Nuevo contador — parte 3 (03/12/2026). Aplicar DESPUÉS de las partes 1 y 2.
-- Cambia expresiones puntuales dentro de las definiciones vigentes (falla si no encuentra el texto).
--  · mantenimiento_seguimiento: por_contador = trabajado según combustible (última carga − carga más cercana al
--    mantenimiento, ±7 días). RESPALDO (decisión Andrés 03/12/2026): si no hay carga cerca, el método viejo
--    (última carga − contador del mtto) solo sin cambio de contador registrado ni salto en los partes y entre 0 y 2 períodos.
--  · mantenimiento_seguimiento_v3: por_parte en acumulado.
--  · ip30_base_equipos: el mismo respaldo (fuente 'contador'); el control de saltos va en lote (contador_saltos).
-- ============================================================
do $mig$
declare d text; n text;
begin
  -- ---- mantenimiento_seguimiento ----
  d := pg_get_functiondef('public.mantenimiento_seguimiento()'::regprocedure);
  n := replace(d,
    '  -- Una sola pasada sobre consumo_combustible',
    E'  -- 03/12/2026 (nuevo contador): carga de referencia = la más cercana al mantenimiento dentro de ±7 días (empate → la anterior)\r\n'
    || E'  carga_ref as (\r\n'
    || E'    select distinct on (s.equipo) s.equipo, c.fecha, c.horometro\r\n'
    || E'    from srv s join sap_cargas_combustible c on upper(trim(c.equipo)) = s.equipo\r\n'
    || E'    where s.fecha is not null and c.horometro > 0 and c.fecha between s.fecha - 7 and s.fecha + 7\r\n'
    || E'    order by s.equipo, abs(c.fecha - s.fecha), c.fecha, c.horometro\r\n'
    || E'  ),\r\n'
    || E'  sal_ms as (select * from contador_saltos(array(select s.equipo from srv s where not exists (select 1 from carga_ref r where r.equipo = s.equipo)))),\r\n'
    || '  -- Una sola pasada sobre consumo_combustible');
  if n = d then raise exception 'ms: no encontré el CTE de consumo_combustible'; end if; d := n;
  n := replace(d,
    'case when s.contador is not null and c.lectura is not null then c.lectura - s.contador end,',
    'case when s.contador is not null and c.lectura is not null and cr.fecha is not null and c.fecha > s.fecha and c.lectura - cr.horometro >= 0 then c.lectura - cr.horometro
              /* respaldo con el valor (03/12/2026): sin carga ±7 días del mtto, sin cambio de contador registrado ni sugerido, entre 0 y 2 períodos */
              when s.contador is not null and c.lectura is not null and cr.fecha is null and c.fecha > s.fecha
                   and c.lectura - s.contador >= 0 and c.lectura - s.contador <= 2 * coalesce(per.periodo_mtto, 1e12)
                then case when not exists (select 1 from equipo_cambios_contador x where x.anulado_en is null and x.equipo = u.equipo)
                           and not exists (select 1 from sal_ms where sal_ms.equipo = u.equipo)
                          then c.lectura - s.contador end end,');
  if n = d then raise exception 'ms: no encontré por_contador'; end if; d := n;
  n := replace(d, 'left join carga c on c.equipo = u.equipo', E'left join carga c on c.equipo = u.equipo\r\n  left join carga_ref cr on cr.equipo = u.equipo');
  if n = d then raise exception 'ms: no encontré el join de carga'; end if;
  execute n;

  -- ---- mantenimiento_seguimiento_v3: por_parte en acumulado ----
  d := pg_get_functiondef('public.mantenimiento_seguimiento_v3()'::regprocedure);
  n := replace(d, 'then pd.contador - t.service_contador end,',
    '/* en acumulado (nuevo contador, 03/12/2026) */ then (pd.contador + contador_offset(t.equipo, coalesce(pd.modo, t.periodo_unidad, ''h''), pd.fecha)) - (t.service_contador + contador_offset(t.equipo, coalesce(pd.modo, t.periodo_unidad, ''h''), t.service_fecha)) end,');
  if n = d then raise exception 'v3: no encontré por_parte'; end if;
  execute n;

  -- ---- ip30_base_equipos: respaldo con el valor ----
  d := pg_get_functiondef('public.ip30_base_equipos(text[])'::regprocedure);
  n := replace(d, 'then b.carga - b.cr_valor end as trab',
    'then b.carga - b.cr_valor end as trab,
      case when b.srv_contador is not null and b.carga is not null and b.cr_fecha is null and b.carga_fecha > b.srv_fecha
                and b.carga - b.srv_contador >= 0 and b.carga - b.srv_contador <= 2 * coalesce(b.periodo_mtto, 1e12)
           then true end as val_cand');
  if n = d then raise exception 'base: no encontré trab'; end if; d := n;
  n := replace(d, '  v as (
    select o.*,',
    '  sal as (select * from contador_saltos(array(select o.equipo from o where o.val_cand))),
  o2 as (
    select o.*,
      (o.val_cand
       and not exists (select 1 from equipo_cambios_contador x where x.anulado_en is null and x.equipo = o.equipo)
       and not exists (select 1 from sal where sal.equipo = o.equipo)) as val_ok
    from o
  ),
  v as (
    select o.*,');
  if n = d then raise exception 'base: no encontré v'; end if; d := n;
  n := replace(d, '(o.trab is not null and o.u_srv = ''h'') as ch_ok,', '(o.trab is not null and o.u_srv = ''h'') as ch_ok, (o.val_ok and o.u_srv = ''h'') as vh_ok, (o.val_ok and o.u_srv = ''km'') as vk_ok,');
  if n = d then raise exception 'base: no encontré ch_ok'; end if; d := n;
  n := replace(d, '    from o
  )
  select v.equipo', '    from o2 o
  )
  select v.equipo');
  if n = d then raise exception 'base: no encontré from o'; end if; d := n;
  n := replace(d,
    'case when v.ph_ok then v.ph_acum - v.off_h when v.ch_ok then v.srv_acum + v.trab - v.off_h end,
         case when v.ph_ok then v.ph_fecha when v.ch_ok then v.carga_fecha end,
         case when v.ph_ok then ''parte'' when v.ch_ok then ''combustible'' end,
         (not v.ph_ok and not v.ch_ok and',
    'case when v.ph_ok then v.ph_acum - v.off_h when v.ch_ok then v.srv_acum + v.trab - v.off_h when v.vh_ok then v.carga end,
         case when v.ph_ok then v.ph_fecha when v.ch_ok or v.vh_ok then v.carga_fecha end,
         case when v.ph_ok then ''parte'' when v.ch_ok then ''combustible'' when v.vh_ok then ''contador'' end,
         (not v.ph_ok and not v.ch_ok and not coalesce(v.vh_ok, false) and');
  if n = d then raise exception 'base: no encontré lect_h'; end if; d := n;
  n := replace(d,
    'case when v.pk_ok then v.pk_acum - v.off_km when v.ck_ok then v.srv_acum + v.trab - v.off_km end,
         case when v.pk_ok then v.pk_fecha when v.ck_ok then v.carga_fecha end,
         case when v.pk_ok then ''parte'' when v.ck_ok then ''combustible'' end,
         (not v.pk_ok and not v.ck_ok and',
    'case when v.pk_ok then v.pk_acum - v.off_km when v.ck_ok then v.srv_acum + v.trab - v.off_km when v.vk_ok then v.carga end,
         case when v.pk_ok then v.pk_fecha when v.ck_ok or v.vk_ok then v.carga_fecha end,
         case when v.pk_ok then ''parte'' when v.ck_ok then ''combustible'' when v.vk_ok then ''contador'' end,
         (not v.pk_ok and not v.ck_ok and not coalesce(v.vk_ok, false) and');
  if n = d then raise exception 'base: no encontré lect_km'; end if;
  execute n;
end $mig$;
