-- ============================================================
-- Desde el último mantenimiento: columna proximo_contador (03/12/2026, pedido de Evelyn)
-- Contador al que toca el próximo mantenimiento = último + período (CALCULADO, no el H de la orden SAP),
-- en la escala del contador físico vigente (si hubo cambio de contador). Aplicar después de nuevo_contador_3_*.sql.
-- ============================================================
do $mig$
declare d text; n text;
begin
  d := pg_get_functiondef('public.mantenimiento_seguimiento_v3()'::regprocedure);
  if position('proximo_contador' in d) > 0 then return; end if;   -- ya aplicado
  n := replace(d, 'service_orden bigint)', 'service_orden bigint, proximo_contador numeric)');
  if n = d then raise exception 'no encontré el RETURNS'; end if; d := n;
  n := replace(d, 'case when t.service_fecha is not null then srv.orden end',
    'case when t.service_fecha is not null then srv.orden end,
         /* próximo mantenimiento calculado, en el contador físico vigente (03/12/2026) */
         case when t.service_contador is not null and t.periodo is not null
              then t.service_contador + contador_offset(t.equipo, coalesce(t.periodo_unidad, ''h''), t.service_fecha)
                   - contador_offset(t.equipo, coalesce(t.periodo_unidad, ''h''), null) + t.periodo end');
  if n = d then raise exception 'no encontré service_orden en el select'; end if;
  drop function public.mantenimiento_seguimiento_v3();
  execute n;
  revoke all on function public.mantenimiento_seguimiento_v3() from public, anon;
  grant execute on function public.mantenimiento_seguimiento_v3() to authenticated, service_role;
end $mig$;
