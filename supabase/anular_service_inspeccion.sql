-- 03/12/2026: también se pueden anular los mantenimientos que vinieron de una inspección
-- (ej. ficha cargada en el equipo equivocado: VP-GR002 682 h del 24/07 era del PS-GR002).
-- La inspección no se toca; si se edita, trg_inspeccion_service actualiza fecha/contador pero la anulación se mantiene.
create or replace function public.anular_service(p_id uuid)
returns void language plpgsql security definer set search_path to 'public' as $function$
declare
  v_usuario uuid;
begin
  if not puede_completar_ordenes() then
    raise exception 'Sin permiso para anular mantenimientos';
  end if;
  select id into v_usuario from usuarios where email = auth.email();
  update services_equipo set anulado_en = now(), anulado_por = v_usuario
   where id = p_id and origen in ('manual', 'orden_sap', 'inspeccion') and anulado_en is null;
  if not found then
    raise exception 'El mantenimiento no existe o ya estaba anulado';
  end if;
end $function$;
