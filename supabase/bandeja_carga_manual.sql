-- ============================================================
-- Bandeja de preventivos — carga manual de órdenes (30/11/2026)
-- Pedido de Evelyn: agregar a la bandeja una orden que no vino en el IP30
-- (adelantada, o generada con IP10 porque el equipo trabajó más de lo que el plan previó).
-- Siempre se carga DESPUÉS de generarla en SAP, con el N° de orden.
--
-- Reglas:
--  * origen = 'manual', con quién y cuándo la cargó (cargada_por / primera_carga).
--  * Entra como orden vigente (en_ultimo_ip30 = true): sale en las listas para enviar y se trata
--    como cualquier otra (sugerencia, H/J, confirmar, reservas, insumos).
--  * Mientras NUNCA haya venido en un IP30 (visto_en_ip30 = false), subir un IP30 donde no está
--    NO la marca como ausente → no cae en «Revisar / salió del IP30 sin cierre».
--    Cuando aparece en un IP30, ip30_subir pone visto_en_ip30 = true y desde ahí se comporta igual que las demás.
--  * Equipo por ID técnico (equipos.numero_identificacion); el N° SAP sale de sap_equipos.
--  * Si la orden ya está en sap_ordenes: tiene que ser TCPV y del mismo equipo; el texto se toma de SAP si no se escribe.
-- ============================================================

alter table public.ip30_ordenes drop constraint if exists ip30_ordenes_origen_check;
alter table public.ip30_ordenes add constraint ip30_ordenes_origen_check check (origen in ('ip30', 'planilla', 'manual'));
alter table public.ip30_ordenes add column if not exists visto_en_ip30 boolean not null default true;
alter table public.ip30_ordenes add column if not exists cargada_por uuid;

-- ---------- alta manual ----------
create or replace function public.ip30_agregar_orden(p_orden bigint, p_equipo text, p_fecha_plan date, p_texto text default null)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare
  v_equipo text := nullif(upper(trim(p_equipo)), '');
  v_equipo_sap bigint;
  v_sap record;
  v_usuario uuid;
  v_texto text := nullif(trim(p_texto), '');
begin
  if not puede_completar_ordenes() then raise exception 'Sin permiso para cargar órdenes'; end if;
  if p_orden is null or p_orden < 40000000 or p_orden > 49999999 then
    raise exception 'El N° de orden tiene que ser de 8 dígitos y empezar con 4';
  end if;
  if v_equipo is null then raise exception 'Falta el equipo'; end if;
  if p_fecha_plan is null then raise exception 'Falta la fecha plan'; end if;
  if exists (select 1 from ip30_ordenes where orden = p_orden) then
    return jsonb_build_object('ok', false, 'existe', true, 'orden', p_orden);
  end if;
  if not exists (select 1 from equipos where upper(trim(numero_identificacion)) = v_equipo) then
    raise exception 'El equipo % no está en Gestión de Equipos', v_equipo;
  end if;

  select s.equipo_sap into v_equipo_sap from sap_equipos s
   where upper(trim(s.equipo)) = v_equipo and s.equipo_sap is not null
   order by s.actualizado_en desc nulls last limit 1;

  -- si la ingesta ya trajo la orden, tiene que coincidir
  select o.clase_orden, o.equipo_sap, o.texto into v_sap from sap_ordenes o where o.orden = p_orden;
  if found then
    if v_sap.clase_orden is not null and v_sap.clase_orden <> 'TCPV' then
      raise exception 'En SAP la orden % es clase %, no preventiva (TCPV)', p_orden, v_sap.clase_orden;
    end if;
    if v_sap.equipo_sap is not null and v_equipo_sap is not null and v_sap.equipo_sap <> v_equipo_sap then
      raise exception 'En SAP la orden % es de otro equipo (%)', p_orden,
        coalesce((select upper(trim(s.equipo)) from sap_equipos s where s.equipo_sap = v_sap.equipo_sap
                   order by s.actualizado_en desc nulls last limit 1), v_sap.equipo_sap::text);
    end if;
    v_texto := coalesce(v_texto, nullif(trim(v_sap.texto), ''));
  end if;

  select id into v_usuario from usuarios where email = auth.email();

  insert into ip30_ordenes (orden, equipo, equipo_sap, clase, fecha_plan, texto, ultima_carga,
                            en_ultimo_ip30, visto_en_ip30, origen, cargada_por)
  values (p_orden, v_equipo, v_equipo_sap, 'TCPV', p_fecha_plan, v_texto, now(),
          true, false, 'manual', v_usuario);

  return jsonb_build_object('ok', true, 'orden', p_orden, 'equipo', v_equipo,
                            'equipo_sap', v_equipo_sap, 'en_sap', v_sap is not null);
end $$;

revoke all on function public.ip30_agregar_orden(bigint, text, date, text) from public, anon;
grant execute on function public.ip30_agregar_orden(bigint, text, date, text) to authenticated;

-- ---------- ip30_subir: no marcar ausentes las manuales que todavía no vinieron en un IP30 ----------
create or replace function public.ip30_subir(p_filas jsonb, p_archivo text)
 returns jsonb language plpgsql security definer set search_path to 'public' as $function$
declare
  v_usuario uuid;
  v_filas int; v_nuevas int; v_act int; v_aus int; v_ign int;
  v_carga bigint;
  v_in jsonb;
begin
  if not puede_completar_ordenes() then raise exception 'Sin permiso para subir el IP30'; end if;
  if p_filas is null or jsonb_typeof(p_filas) <> 'array' or jsonb_array_length(p_filas) = 0 then
    raise exception 'El archivo no trae órdenes';
  end if;
  select id into v_usuario from usuarios where email = auth.email();

  -- filas ya resueltas (equipo por N° SAP) y solo TCPV (sin clase = se asume TCPV)
  select count(*), count(*) filter (where f.clase is not null and f.clase <> 'TCPV'),
         coalesce(jsonb_agg(to_jsonb(f)) filter (where f.clase is null or f.clase = 'TCPV'), '[]'::jsonb)
    into v_filas, v_ign, v_in
  from ip30_parsear_filas(p_filas) f;

  select count(*) filter (where o.orden is null), count(*) filter (where o.orden is not null)
    into v_nuevas, v_act
  from jsonb_to_recordset(v_in) as i(orden bigint) left join ip30_ordenes o on o.orden = i.orden;
  select count(*) into v_aus from ip30_ordenes o
   where o.en_ultimo_ip30 and o.visto_en_ip30
     and not exists (select 1 from jsonb_to_recordset(v_in) as i(orden bigint) where i.orden = o.orden);

  update ip30_ordenes o set
    equipo = coalesce(i.equipo, o.equipo),
    equipo_sap = coalesce(i.equipo_sap, o.equipo_sap),
    clase = coalesce(i.clase, o.clase),
    texto = coalesce(i.texto, o.texto),
    fecha_plan_anterior = case when i.fecha_plan is distinct from o.fecha_plan and o.fecha_plan is not null then o.fecha_plan else o.fecha_plan_anterior end,
    -- una reprogramada que vuelve con otra fecha plan se revisa de nuevo (el estado no se pisa)
    -- coalesce: sin estado confirmado (NULL) cuenta como "no reprogramada" (fix 30/11/2026)
    volvio = coalesce(o.volvio, false) or coalesce(o.estado_confirmado = 'reprogramado' and o.fecha_plan is not null and i.fecha_plan is distinct from o.fecha_plan, false),
    fecha_plan = coalesce(i.fecha_plan, o.fecha_plan),
    ultima_carga = now(),
    en_ultimo_ip30 = true,
    visto_en_ip30 = true
  from jsonb_to_recordset(v_in) as i(orden bigint, equipo_sap bigint, equipo text, clase text, fecha_plan date, texto text)
  where i.orden = o.orden;

  insert into ip30_ordenes (orden, equipo, equipo_sap, clase, fecha_plan, texto, ultima_carga, en_ultimo_ip30, origen)
  select i.orden, i.equipo, i.equipo_sap, coalesce(i.clase, 'TCPV'), i.fecha_plan, i.texto, now(), true, 'ip30'
  from jsonb_to_recordset(v_in) as i(orden bigint, equipo_sap bigint, equipo text, clase text, fecha_plan date, texto text)
  where not exists (select 1 from ip30_ordenes o where o.orden = i.orden);

  -- las manuales que nunca vinieron en un IP30 siguen vigentes (no caen en Revisar)
  update ip30_ordenes o set en_ultimo_ip30 = false
  where o.en_ultimo_ip30 and o.visto_en_ip30
    and not exists (select 1 from jsonb_to_recordset(v_in) as i(orden bigint) where i.orden = o.orden);

  insert into ip30_cargas (archivo, subido_por, n_filas, n_nuevas, n_actualizadas, n_ausentes, n_ignoradas)
  values (p_archivo, v_usuario, v_filas, v_nuevas, v_act, v_aus, v_ign) returning id into v_carga;

  return jsonb_build_object('carga_id', v_carga, 'filas', v_filas, 'nuevas', v_nuevas, 'actualizadas', v_act,
                            'ausentes', v_aus, 'ignoradas', v_ign);
end $function$;
