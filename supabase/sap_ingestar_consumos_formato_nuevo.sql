-- ============================================================
-- sap_ingestar — consumos: acepta el formato nuevo de TI (15/12/2026)
-- Formato nuevo (desde ~10/12/2026): una fila por equipo con su ÚLTIMA carga; columnas
--   fecha, equipo, descripcion del equipo, h/km, dif ultima carga, consumo, combustible, obra,
--   ULT_MEDICION, FECHA_ULT_MEDICION, UNIDAD_ULT_MEDICION.
--   `h/km` reemplaza a `hkm` y `combustible` viene en LITROS (el viejo venía × 1.000.000).
-- Verificado contra cargas del 03/12 ya cargadas con el formato viejo: fecha, horómetro, litros y obra idénticos.
-- Limitación: solo la última carga por equipo → se pierden las cargas intermedias entre exports
--   (afecta los totales de litros; no la última lectura de horómetro). Pedido a TI: volver al export completo.
-- Cambio aplicado sobre la función viva (reemplazos de texto, el resto queda igual):
-- ============================================================
do $do$
declare d text; o text;
begin
  d := pg_get_functiondef('public.sap_ingestar(text,text,text,jsonb)'::regprocedure);
  o := d;
  d := replace(d, $a$not (p_rows->0 ? 'hkm') then$a$, $a$not (p_rows->0 ? 'hkm' or p_rows->0 ? 'h/km') then$a$);
  d := replace(d, $a$'formato de consumos distinto: falta la columna hkm; no se cargó nada'$a$, $a$'formato de consumos distinto: falta la columna hkm (o h/km); no se cargó nada'$a$);
  d := replace(d, $a$sap_num(r->'hkm')                                 as horometro,$a$,
                  $a$coalesce(sap_num(r->'hkm'), sap_num(r->'h/km')) as horometro,  -- formato nuevo de TI (15/12/2026): h/km$a$);
  d := replace(d, $a$round(sap_num(r->'combustible') / 1000000.0, 2)   as litros,$a$,
                  $a$round(case when r ? 'hkm' then sap_num(r->'combustible') / 1000000.0  -- formato viejo: litros × 1.000.000
                               else sap_num(r->'combustible') end, 2) as litros,  -- formato nuevo: litros$a$);
  if d = o or position($a$r ? 'hkm' then$a$ in d) = 0 or position($a$sap_num(r->'h/km')$a$ in d) = 0
     or position($a$p_rows->0 ? 'h/km'$a$ in d) = 0 then
    raise exception 'No se aplicaron todos los reemplazos';
  end if;
  execute d;
end $do$;

-- Reproceso del archivo consumos_15_12_2026.xlsx (ingesta 24001, rechazado a las 07:08): se enviaron a mano
-- las 156 filas con fecha >= 01/12 → 145 nuevas, 11 ya estaban. Última carga en la base: 14/12/2026.
-- Alerta nueva: horometro_retrocede VP-CV044 (9.254 → 5.526 el 13/12).
