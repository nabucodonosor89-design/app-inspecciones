import { useEffect, useMemo, useState, useCallback } from 'react'
import { supabase } from './lib/supabase'
import { toast } from './utils/ui'
import ServicesEquipoModal from './ServicesEquipoModal.jsx'

// ============================================================
// DESDE EL ÚLTIMO SERVICE — solo lectura
// Equipos que trabajan (carga de combustible o uso en rastreo en 6 meses, o mantenimiento cargado)
// con el último mantenimiento (ficha de mantenimiento cargada en la inspección) y el trabajo
// desde entonces por tres fuentes, para que la encargada de preventivo compare y decida:
//   · por combustible: contador físico de la última carga válida − contador del mantenimiento (19/12/2026)
//   · por rastreo (Monitor): horas de marcha, ralentí y km sumados desde el día siguiente al mantenimiento
//   · por parte diario (Jotform): último contador válido de los partes − contador del mantenimiento
// Con período de mantenimiento cargado (Gestión de Equipos) muestra cuánto falta / cuánto se pasó.
// Datos: RPC mantenimiento_seguimiento_v3 / service_frescura (ver supabase/services_equipo_orden_sap.sql)
// Mantenimientos creados desde una orden SAP (bandeja de preventivos) pueden venir sin contador ("falta contador")
// o con contador estimado (parte diario del día del cierre).
// ============================================================

const C = {
  acento: '#7c3aed', acentoBg: '#ede9fe', fondo: '#f9fafb', borde: '#e5e7eb', gris: '#6b7280', texto: '#111827',
  rojo: '#b91c1c', rojoBg: '#fee2e2', ambar: '#b45309', ambarBg: '#fef3c7', verde: '#15803d', verdeBg: '#dcfce7',
}
// Aviso de próximo mantenimiento: ámbar cuando 0 < falta ≤ umbral; rojo cuando falta ≤ 0
const UMBRAL_AVISO_H = 50   // período por horas
const UMBRAL_AVISO_KM = 700 // período por km
const s = {
  wrap: { maxWidth: 1250, margin: '0 auto', padding: '16px 16px 48px' },
  header: { display: 'flex', alignItems: 'center', gap: 12, flexWrap: 'wrap', marginBottom: 12 },
  boton: { background: 'white', border: `1px solid ${C.borde}`, borderRadius: 8, padding: '8px 14px', cursor: 'pointer', fontSize: 14 },
  input: { padding: '8px 10px', border: `1px solid ${C.borde}`, borderRadius: 8, fontSize: 14, background: 'white', minWidth: 0 },
  th: { position: 'sticky', top: 0, background: '#f3f4f6', textAlign: 'left', padding: '8px 10px', fontSize: 12, whiteSpace: 'nowrap', borderBottom: `1px solid ${C.borde}`, zIndex: 1 },
  td: { padding: '8px 10px', fontSize: 13, borderBottom: `1px solid ${C.borde}`, verticalAlign: 'top' },
  sub: { fontSize: 11, color: C.gris, marginTop: 2 },
}
const PAGINA = 1000
// Equipos sin mantenimiento preventivo. Solución temporal: a futuro reemplazar por un campo en la tabla de equipos.
const EXCLUIDOS_MTTO = ['VP-SC001', 'MC-MO008', 'MC-MO009'] // IDs técnicos
const estaExcluido = (r) => EXCLUIDOS_MTTO.includes(String(r.equipo || '').trim().toUpperCase())

const fechaCorta = (iso) => (iso ? String(iso).slice(0, 10).split('-').reverse().join('/') : '—')
const num = (v, dec = 0) => (v == null ? '—' : Number(v).toLocaleString('es-PY', { maximumFractionDigits: dec }))

// Para ordenar: mayor trabajo conocido desde el mantenimiento (contador o motor del rastreo)
function trabajo(r) {
  const vals = []
  if (r.por_contador != null && (!r.carga_fecha || !r.service_fecha || r.carga_fecha >= r.service_fecha)) vals.push(Number(r.por_contador))
  if (r.rastreo_horas != null) vals.push(Number(r.rastreo_horas) + Number(r.rastreo_ralenti || 0))
  if (r.por_parte != null) vals.push(Number(r.por_parte))
  return vals.length ? Math.max(...vals) : -1
}

// Estado de un chip de "falta" según su propio valor y la unidad del período
function estadoFalta(falta, unidad) {
  if (falta <= 0) return 'rojo'
  return falta <= (unidad === 'km' ? UMBRAL_AVISO_KM : UMBRAL_AVISO_H) ? 'ambar' : 'verde'
}
const COLOR_ESTADO = {
  rojo: { background: C.rojoBg, color: C.rojo },
  ambar: { background: C.ambarBg, color: C.ambar },
  verde: { background: C.verdeBg, color: C.verde },
}

// Cuánto falta para el próximo mantenimiento, por cada fuente (null si no se puede calcular)
// · un por_contador o por_parte negativo (lectura menor que el contador del mantenimiento) no entra
// · con rastreo incompleto (arranca después del mantenimiento) el rastreo se muestra pero no define el color
// · con el contador del mantenimiento pendiente no se calcula (solo se sabe la fecha)
function proximo(r) {
  if (!r.periodo || !r.service_fecha) return null
  if (r.service_contador_estado === 'pendiente') return { fuentes: [], estado: 'sin', peor: null, faltaContador: true }
  const p = Number(r.periodo)
  const fuentes = []
  const cargaAnterior = r.carga_fecha && r.carga_fecha < r.service_fecha
  if (r.por_contador != null && !cargaAnterior && Number(r.por_contador) >= 0) fuentes.push({ fuente: 'combustible', falta: p - Number(r.por_contador), cuenta: true })
  if (r.tiene_rastreo && r.rastreo_horas != null) {
    const usado = r.periodo_unidad === 'km' ? Number(r.rastreo_km || 0) : Number(r.rastreo_horas || 0) + Number(r.rastreo_ralenti || 0)
    fuentes.push({ fuente: 'rastreo', falta: p - usado, cuenta: r.rastreo_completo !== false })
  }
  if (r.por_parte != null && Number(r.por_parte) >= 0 && (!r.periodo_unidad || r.pd_modo === r.periodo_unidad)) fuentes.push({ fuente: 'parte', falta: p - Number(r.por_parte), cuenta: true })
  const validas = fuentes.filter((x) => x.cuenta)
  if (!validas.length) return { fuentes, estado: 'sin', peor: null }
  const peor = Math.min(...validas.map((x) => x.falta))
  // el equipo toma el estado de su peor fuente (todas comparten la unidad del período)
  const estado = estadoFalta(peor, r.periodo_unidad)
  return { fuentes, estado, peor }
}
const RANGO_ESTADO = { rojo: 0, ambar: 1, verde: 2, sin: 3 }
// Próximos: al menos un chip en aviso o vencido (= estado del equipo rojo o ámbar)
const esProximo = (r) => r._px?.estado === 'rojo' || r._px?.estado === 'ambar'

function CeldaProximo({ r, px }) {
  if (!r.periodo) return <span style={{ color: C.gris }}>sin período</span>
  const u = r.periodo_unidad === 'km' ? 'km' : 'h'
  // 03/12/2026 (pedido de Evelyn): contador al que toca el próximo (último + período, en el contador físico vigente)
  const cab = (
    <div style={s.sub}>
      {r.proximo_contador != null && <><b style={{ color: C.texto }}>próximo a las {num(r.proximo_contador, 1)} {u}</b> · </>}
      cada {num(r.periodo)} {u}
    </div>
  )
  if (!r.service_fecha) return <>{cab}<span style={{ color: C.gris }}>falta el último mantenimiento</span></>
  if (px?.faltaContador) return <>{cab}<span style={{ color: C.ambar, fontWeight: 600 }}>falta contador</span></>
  if (!px || !px.fuentes.length) return <>{cab}<span style={{ color: C.gris }}>sin datos de uso</span></>
  return (
    <>
      {cab}
      {px.fuentes.map((f) => (
        <div key={f.fuente} style={{ display: 'flex', gap: 6, alignItems: 'baseline', marginBottom: 2 }}>
          <span style={{ ...COLOR_ESTADO[estadoFalta(f.falta, r.periodo_unidad)],
            borderRadius: 10, padding: '1px 8px', fontWeight: 700, whiteSpace: 'nowrap' }}>
            {f.falta < 0 ? `pasado ${num(-f.falta, 1)} ${u}` : `falta ${num(f.falta, 1)} ${u}`}
          </span>
          <span style={{ fontSize: 11, color: C.gris }}>
            {f.fuente}: trabajado {num(Number(r.periodo) - f.falta, 1)} {u}{f.cuenta ? '' : ' (no cuenta: faltan días)'}
          </span>
        </div>
      ))}
    </>
  )
}

function CeldaService({ r }) {
  if (!r.service_fecha) return <span style={{ color: C.gris }}>sin dato</span>
  return (
    <>
      <div>
        {r.service_contador_estado === 'pendiente'
          ? <b style={{ color: C.ambar }}>falta contador</b>
          : <b>{num(r.service_contador, 1)}</b>} · {fechaCorta(r.service_fecha)}
        {r.service_contador_estado === 'estimado' && <span style={{ fontSize: 11, background: C.ambarBg, color: C.ambar, borderRadius: 8, padding: '0 6px', marginLeft: 4 }}>estimado</span>}
      </div>
      {r.service_orden && <div style={s.sub}>orden {r.service_orden}</div>}
      <div style={s.sub}>cargado {fechaCorta(r.service_inspeccion_fecha)}{r.service_inspector ? ` · ${r.service_inspector}` : ''}</div>
    </>
  )
}

// Nuevo contador: chip si los partes muestran un salto sin registrar; texto si ya hay un cambio registrado
function AvisoContador({ est, onAbrir }) {
  if (!est) return null
  return (
    <>
      {est.sugerido_fecha && (
        <button onClick={onAbrir} title={`Los partes muestran un salto hacia atrás el ${fechaCorta(est.sugerido_fecha)}. Abrí 🔧 para confirmarlo.`}
          style={{ border: 'none', background: C.ambarBg, color: C.ambar, borderRadius: 6, padding: '1px 6px', fontSize: 11, fontWeight: 600, cursor: 'pointer', marginTop: 3 }}>
          ¿cambio de contador?
        </button>
      )}
      {est.ultimo_cambio && <div style={{ ...s.sub, color: '#075985' }}>contador cambiado el {fechaCorta(est.ultimo_cambio)}</div>}
      {est.comb_rechazo && (
        // 19/12/2026: la última carga de combustible quedó rechazada (supabase/lectura_combustible.sql)
        <div><span title={`Carga del ${fechaCorta(est.comb_rechazo_fecha)}: ${num(est.comb_rechazo_fisico, 1)} ${est.comb_rechazo_unidad}. Lectura anterior: ${num(est.comb_rechazo_anterior, 1)} ${est.comb_rechazo_unidad} (${fechaCorta(est.comb_rechazo_anterior_fecha)}). No se usa; si llegan 3 cargas seguidas coherentes pasan a ser la referencia.`}
          style={{ background: C.rojoBg, color: C.rojo, borderRadius: 6, padding: '1px 6px', fontSize: 11, fontWeight: 600, display: 'inline-block', marginTop: 3 }}>
          combustible rechazado: {est.comb_rechazo === 'baja' ? 'bajó' : 'salto'}
        </span></div>
      )}
    </>
  )
}

function CeldaContador({ r }) {
  if (r.service_contador_estado === 'pendiente') return <span style={{ color: C.ambar }}>falta contador</span>
  if (r.carga_lectura == null) return <span style={{ color: C.gris }}>sin carga con contador</span>
  const anterior = r.service_fecha && r.carga_fecha && r.carga_fecha < r.service_fecha
  const negativo = r.por_contador != null && Number(r.por_contador) < 0
  return (
    <>
      {r.por_contador != null && !anterior && (
        <div style={{ fontWeight: 700, color: negativo ? C.rojo : C.texto }}>+{num(r.por_contador, 1)}</div>
      )}
      <div style={s.sub}>última carga {fechaCorta(r.carga_fecha)}: {num(r.carga_lectura, 1)}</div>
      {anterior && <div style={{ ...s.sub, color: C.ambar }}>la carga es anterior al mantenimiento</div>}
      {r.por_contador == null && !anterior && r.service_fecha && <div style={{ ...s.sub, color: C.ambar }}>sin carga cerca del mantenimiento</div>}
      {negativo && !anterior && <div style={{ ...s.sub, color: C.rojo }}>menor que el contador del mantenimiento: revisar</div>}
    </>
  )
}

function CeldaRastreo({ r }) {
  if (!r.tiene_rastreo) return <span style={{ color: C.gris }}>sin rastreo</span>
  if (!r.service_fecha) return <span style={{ color: C.gris }}>con rastreo · falta el mantenimiento</span>
  const motor = Number(r.rastreo_horas || 0) + Number(r.rastreo_ralenti || 0)
  return (
    <>
      <div style={{ fontWeight: 700 }}>{num(motor, 1)} h motor</div>
      <div style={s.sub}>{num(r.rastreo_horas, 1)} h marcha · {num(r.rastreo_ralenti, 1)} h ralentí · {num(r.rastreo_km, 0)} km</div>
      <div style={s.sub}>hasta {fechaCorta(r.rastreo_ultimo_dia)}</div>
      {r.rastreo_completo === false && (
        <div style={{ ...s.sub, color: C.ambar }}>el rastreo arranca el {fechaCorta(r.rastreo_desde)}: faltan días</div>
      )}
    </>
  )
}

function CeldaParte({ r }) {
  if (r.service_contador_estado === 'pendiente') return <span style={{ color: C.ambar }}>falta contador</span>
  if (r.pd_contador == null) return <span style={{ color: C.gris }}>sin partes</span>
  const u = r.pd_modo === 'km' ? 'km' : 'h'
  const anterior = r.service_fecha && r.pd_fecha < r.service_fecha
  const otraUnidad = r.periodo_unidad && r.pd_modo !== r.periodo_unidad
  const negativo = r.por_parte != null && Number(r.por_parte) < 0
  return (
    <>
      {r.por_parte != null && (
        <div style={{ fontWeight: 700, color: negativo ? C.rojo : C.texto }}>+{num(r.por_parte, 1)} {u}</div>
      )}
      <div style={s.sub}>último parte {fechaCorta(r.pd_fecha)}: {num(r.pd_contador, 1)} {u}</div>
      {anterior && <div style={{ ...s.sub, color: C.ambar }}>el parte es anterior al mantenimiento</div>}
      {otraUnidad && <div style={{ ...s.sub, color: C.ambar }}>los partes miden en {u} y el período en {r.periodo_unidad}</div>}
      {negativo && <div style={{ ...s.sub, color: C.rojo }}>menor que el contador del mantenimiento: revisar</div>}
    </>
  )
}

export default function DesdeUltimoService({ onVolver }) {
  const [filas, setFilas] = useState([])
  const [frescura, setFrescura] = useState(null)
  const [cargando, setCargando] = useState(true)
  const [busqueda, setBusqueda] = useState('')
  const [ubicacion, setUbicacion] = useState('')
  const [dato, setDato] = useState('todos') // todos | con | prox | sin | sinper | pend
  const [equipoModal, setEquipoModal] = useState(null) // equipo de la app (tabla equipos) para cargar mantenimiento/período
  const [abriendo, setAbriendo] = useState('')
  const [contEstado, setContEstado] = useState(new Map()) // cambios de contador registrados / sugeridos por equipo

  const cargar = useCallback(async () => {
    setCargando(true)
    try {
      const todas = []
      for (let desde = 0; ; desde += PAGINA) {
        const { data, error } = await supabase.rpc('mantenimiento_seguimiento_v3').range(desde, desde + PAGINA - 1)
        if (error) throw error
        todas.push(...(data || []))
        if (!data || data.length < PAGINA) break
      }
      const f = await supabase.rpc('service_frescura')
      if (f.error) throw f.error
      // Nuevo contador: cambios registrados y saltos sugeridos (si falla, la pantalla funciona igual)
      supabase.rpc('contador_estado_equipos').then(({ data, error }) => {
        if (error) { console.error(error); return }
        setContEstado(new Map((data || []).map((x) => [x.equipo, x])))
      })
      setFilas(todas.filter((r) => !estaExcluido(r)))
      setFrescura((f.data || [])[0] || null)
    } catch (e) {
      console.error(e)
      toast('❌ Error al cargar: ' + e.message, 'error')
    } finally {
      setCargando(false)
    }
  }, [])
  useEffect(() => { cargar() }, [cargar])

  // La fila viene por ID técnico (SAP); la ventana necesita el equipo de la app (Gestión de Equipos)
  async function abrirCarga(r) {
    setAbriendo(r.equipo)
    const { data, error } = await supabase.from('equipos')
      .select('id, numero_identificacion, denominacion')
      .ilike('numero_identificacion', r.equipo)
      .order('activo', { ascending: false })
      .limit(1)
    setAbriendo('')
    if (error) { toast('❌ ' + error.message, 'error'); return }
    if (!data?.length) { toast(`⚠️ ${r.equipo} no está dado de alta en Gestión de Equipos: hay que crearlo ahí primero`, 'warning'); return }
    setEquipoModal(data[0])
  }

  const ubicaciones = useMemo(
    () => [...new Set(filas.map((r) => r.ubicacion).filter(Boolean))].sort((a, b) => a.localeCompare(b)),
    [filas])

  const conService = useMemo(() => filas.filter((r) => r.service_fecha).length, [filas])
  const sinPeriodo = useMemo(() => filas.filter((r) => !r.periodo).length, [filas])
  const contadorPendiente = useMemo(() => filas.filter((r) => r.service_contador_estado === 'pendiente').length, [filas])
  const ultimoParte = useMemo(() => filas.reduce((m, r) => (r.pd_fecha && r.pd_fecha > m ? r.pd_fecha : m), ''), [filas])

  // Búsqueda + ubicación (base de la tabla y del contador de Próximos)
  const base = useMemo(() => {
    const q = busqueda.trim().toLowerCase()
    return filas
      .filter((r) => !ubicacion || r.ubicacion === ubicacion)
      .filter((r) => !q || [r.equipo, r.denominacion, r.ubicacion].some((v) => (v || '').toLowerCase().includes(q)))
      .map((r) => ({ ...r, _t: trabajo(r), _px: proximo(r) }))
  }, [filas, busqueda, ubicacion])

  const proximos = useMemo(() => base.filter(esProximo).length, [base])

  const vista = useMemo(() => {
    return base
      .filter((r) => dato === 'todos' || (dato === 'con' ? !!r.service_fecha : dato === 'sin' ? !r.service_fecha : dato === 'prox' ? esProximo(r)
        : dato === 'pend' ? r.service_contador_estado === 'pendiente' : !r.periodo))
      .sort((a, b) => {
        // primero los vencidos (rojo), después los próximos (ámbar), y dentro de cada uno el que más se pasó / menos le falta
        const ea = RANGO_ESTADO[a._px?.estado ?? 'sin'], eb = RANGO_ESTADO[b._px?.estado ?? 'sin']
        if (ea !== eb) return ea - eb
        if (a._px?.peor != null && b._px?.peor != null && a._px.peor !== b._px.peor) return a._px.peor - b._px.peor
        const sa = a.service_fecha ? 1 : 0, sb = b.service_fecha ? 1 : 0
        if (sa !== sb) return sb - sa          // primero los que tienen mantenimiento
        if (b._t !== a._t) return b._t - a._t  // más trabajo acumulado primero
        return a.equipo.localeCompare(b.equipo)
      })
  }, [base, dato])

  return (
    <div style={{ minHeight: '100vh', background: C.fondo, color: C.texto }}>
      {equipoModal && (
        <ServicesEquipoModal equipo={equipoModal} onCerrar={() => { setEquipoModal(null); cargar() }} />
      )}
      <div style={s.wrap}>
        <div style={s.header}>
          <button style={s.boton} onClick={onVolver} aria-label="Volver">←</button>
          <div style={{ flex: 1, minWidth: 200 }}>
            <h2 style={{ margin: 0, fontSize: 20 }}>Desde el último mantenimiento</h2>
            {frescura && (
              <div style={{ fontSize: 12, color: C.gris }}>
                rastreo al {fechaCorta(frescura.rastreo)} · consumos SAP al {fechaCorta(frescura.consumos)} · IE36 al {fechaCorta(frescura.ie36)}{ultimoParte ? ` · partes al ${fechaCorta(ultimoParte)}` : ''}
              </div>
            )}
          </div>
          <button style={{ ...s.boton, color: C.acento, fontWeight: 600 }} onClick={cargar} disabled={cargando}>
            {cargando ? 'Cargando…' : '↻ Refrescar'}
          </button>
        </div>

        <p style={{ color: C.gris, fontSize: 13, marginTop: 0 }}>
          El último mantenimiento sale de la ficha de mantenimiento de las inspecciones o de la carga en Gestión de Equipos (🔧 Mantenimiento). El trabajo desde entonces se muestra
          por tres fuentes para comparar: <b>por combustible</b> (contador físico de la última carga de combustible válida menos el contador del mantenimiento; las cargas sin contador físico, antes del 18/12/2026, usan la diferencia con la carga más cercana al mantenimiento, ±7 días),{' '}
          <b>por rastreo</b> (horas de motor y km de Monitor desde el día siguiente al mantenimiento) y{' '}
          <b>por parte diario</b> (último contador válido de los partes de Jotform menos el contador del mantenimiento).
        </p>

        <div style={{ display: 'flex', gap: 8, flexWrap: 'wrap', marginBottom: 10 }}>
          <input style={{ ...s.input, flex: '1 1 200px' }} placeholder="Buscar equipo, denominación…" value={busqueda} onChange={(e) => setBusqueda(e.target.value)} />
          <select style={{ ...s.input, flex: '1 1 200px' }} value={ubicacion} onChange={(e) => setUbicacion(e.target.value)}>
            <option value="">Todas las ubicaciones</option>
            {ubicaciones.map((u) => <option key={u} value={u}>{u}</option>)}
          </select>
          <div style={{ display: 'flex', border: `1px solid ${C.borde}`, borderRadius: 8, overflow: 'hidden', flexWrap: 'wrap' }}>
            {[['todos', `Todos (${filas.length})`], ['con', `Con mantenimiento (${conService})`], ['prox', `Próximos (${proximos})`], ['sin', `Sin mantenimiento (${filas.length - conService})`], ['sinper', `Sin período (${sinPeriodo})`], ['pend', `Contador pendiente (${contadorPendiente})`]].map(([k, l]) => (
              <button key={k} onClick={() => setDato(k)}
                style={{ border: 'none', padding: '8px 12px', fontSize: 13, cursor: 'pointer', background: dato === k ? C.acento : 'white', color: dato === k ? 'white' : C.texto }}>
                {l}
              </button>
            ))}
          </div>
        </div>

        <div style={{ overflow: 'auto', maxHeight: '70vh', border: `1px solid ${C.borde}`, borderRadius: 8, background: 'white' }}>
          <table style={{ borderCollapse: 'collapse', width: '100%', minWidth: 1220 }}>
            <thead>
              <tr>
                {['', 'Equipo', 'Ubicación', 'Próximo mantenimiento', 'Último mantenimiento', 'Por combustible', 'Por rastreo', 'Por parte diario'].map((h) => <th key={h} style={s.th}>{h}</th>)}
              </tr>
            </thead>
            <tbody>
              {vista.map((r) => (
                <tr key={r.equipo}>
                  <td style={{ ...s.td, width: 1 }}>
                    <button onClick={() => abrirCarga(r)} disabled={abriendo === r.equipo} title="Cargar último mantenimiento o período"
                      style={{ border: 'none', background: C.acento, color: 'white', borderRadius: 6, padding: '6px 10px', fontSize: 12, fontWeight: 600, cursor: 'pointer', whiteSpace: 'nowrap' }}>
                      {abriendo === r.equipo ? '…' : '🔧 Cargar'}
                    </button>
                  </td>
                  <td style={s.td}>
                    <div style={{ fontWeight: 600 }}>{r.equipo}</div>
                    {r.denominacion && <div style={s.sub}>{r.denominacion.replace(/^\S+\s+/, '').trim()}</div>}
                    <AvisoContador est={contEstado.get(r.equipo)} onAbrir={() => abrirCarga(r)} />
                  </td>
                  <td style={{ ...s.td, fontSize: 12 }}>{r.ubicacion || '—'}</td>
                  <td style={s.td}><CeldaProximo r={r} px={r._px} /></td>
                  <td style={s.td}><CeldaService r={r} /></td>
                  <td style={s.td}><CeldaContador r={r} /></td>
                  <td style={s.td}><CeldaRastreo r={r} /></td>
                  <td style={s.td}><CeldaParte r={r} /></td>
                </tr>
              ))}
              {!vista.length && (
                <tr><td colSpan={8} style={{ ...s.td, textAlign: 'center', color: C.gris, padding: 24 }}>
                  {cargando ? 'Cargando…' : 'No hay equipos con ese filtro.'}
                </td></tr>
              )}
            </tbody>
          </table>
        </div>
        {conService === 0 && !cargando && (
          <p style={{ fontSize: 13, color: C.ambar, background: C.ambarBg, padding: '8px 12px', borderRadius: 8 }}>
            Todavía no hay mantenimientos cargados: se van sumando con la ficha de mantenimiento de las inspecciones y con la carga en Gestión de Equipos.
          </p>
        )}
      </div>
    </div>
  )
}
