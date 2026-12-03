import { useCallback, useEffect, useState } from 'react'
import { supabase } from '../lib/supabase'
import { toast, confirmar } from '../utils/ui'
import { hoyISO } from '../utils/fechaMantenimiento'
import FechaInput from '../components/FechaInput.jsx'

// ============================================================
// Nuevo contador (03/12/2026) — sección de la ventana 🔧 Mantenimiento
// Cuando cambian el horómetro/odómetro (o el tablero), el contador físico vuelve a cero pero SAP sigue acumulando.
// Se registra la fecha y el valor con que arrancó el nuevo; el último valor del viejo lo propone la app desde los partes.
// Con eso la app lleva el físico (lo que se ve) y el acumulado (para las cuentas del mantenimiento).
// RPC: contador_cambios_equipo / contador_cambios_sugeridos / contador_cambio_propuesta /
//      contador_cambio_cargar / contador_cambio_anular (ver supabase/nuevo_contador_*.sql)
// ============================================================

const fechaCorta = (iso) => (iso ? String(iso).slice(0, 10).split('-').reverse().join('/') : '—')
const num = (v) => (v == null ? '—' : Number(v).toLocaleString('es-PY', { maximumFractionDigits: 1 }))
const aNum = (v) => (v === '' || v == null ? null : Number(String(v).replace(',', '.')))
const input = { width: '100%', padding: '0.55rem', border: '2px solid #e5e7eb', borderRadius: '8px', fontSize: '0.95rem', boxSizing: 'border-box', marginTop: '0.25rem' }

export default function NuevoContador({ equipo, unidadDefault, onCambios }) {
  const [cambios, setCambios] = useState([])
  const [sugeridos, setSugeridos] = useState([])
  const [abierto, setAbierto] = useState(false)
  const [fecha, setFecha] = useState('')
  const [unidad, setUnidad] = useState(unidadDefault || 'h')
  const [nuevo, setNuevo] = useState('')
  const [viejo, setViejo] = useState('')
  const [propuesta, setPropuesta] = useState(null) // { viejo_fecha, viejo_valor }
  const [guardando, setGuardando] = useState(false)

  useEffect(() => { if (!abierto) setUnidad(unidadDefault || 'h') }, [unidadDefault, abierto])

  const cargar = useCallback(async () => {
    const [c, s] = await Promise.all([
      supabase.rpc('contador_cambios_equipo', { p_equipo: equipo }),
      supabase.rpc('contador_cambios_sugeridos', { p_equipo: equipo }),
    ])
    if (c.error) toast('❌ Error al cargar los cambios de contador: ' + c.error.message, 'error')
    if (s.error) console.error(s.error)
    setCambios(c.data || [])
    setSugeridos(s.data || [])
    onCambios?.((c.data || []).filter((x) => !x.anulado_en))
  }, [equipo, onCambios])
  useEffect(() => { cargar() }, [cargar])

  // Propuesta del último valor del contador viejo: último parte válido antes de la fecha del cambio
  useEffect(() => {
    if (!abierto || !fecha) { setPropuesta(null); return }
    let vivo = true
    supabase.rpc('contador_cambio_propuesta', { p_equipo: equipo, p_unidad: unidad, p_fecha: fecha }).then(({ data, error }) => {
      if (!vivo) return
      if (error) { console.error(error); return }
      const p = (data || [])[0] || null
      setPropuesta(p)
      if (p?.viejo_valor != null) setViejo((v) => (v === '' ? String(p.viejo_valor) : v))
    })
    return () => { vivo = false }
  }, [abierto, fecha, unidad, equipo])

  function usarSugerencia(g) {
    setFecha(g.fecha); setUnidad(g.unidad)
    setNuevo(String(g.valor_nuevo ?? '')); setViejo(String(g.valor_final_viejo ?? ''))
    setAbierto(true)
  }

  const vNuevo = aNum(nuevo), vViejo = aNum(viejo)
  const error = !fecha ? 'Falta la fecha del cambio'
    : vNuevo == null || !Number.isFinite(vNuevo) || vNuevo < 0 ? 'Falta el valor con que arrancó el contador nuevo'
    : vViejo == null || !Number.isFinite(vViejo) || vViejo < 0 ? 'Falta el último valor del contador viejo'
    : null

  async function guardar() {
    if (error || guardando) return
    if (vViejo <= vNuevo && !(await confirmar(`El contador viejo (${num(vViejo)}) no es mayor que el nuevo (${num(vNuevo)}). ¿Es correcto? (puede pasar con un tablero usado)`))) return
    setGuardando(true)
    const { error: e } = await supabase.rpc('contador_cambio_cargar', {
      p_equipo: equipo, p_unidad: unidad, p_fecha: fecha, p_valor_nuevo: vNuevo, p_valor_final_viejo: vViejo, p_nota: null,
    })
    setGuardando(false)
    if (e) { toast('❌ ' + e.message, 'error'); return }
    toast('✅ Cambio de contador registrado', 'success')
    setAbierto(false); setFecha(''); setNuevo(''); setViejo(''); setPropuesta(null)
    cargar()
  }

  async function anular(c) {
    if (!(await confirmar(`¿Anular el cambio de contador del ${fechaCorta(c.fecha)}? Las cuentas vuelven a tomar un solo contador.`))) return
    const { error: e } = await supabase.rpc('contador_cambio_anular', { p_id: c.id })
    if (e) { toast('❌ ' + e.message, 'error'); return }
    toast('✅ Cambio de contador anulado', 'success')
    cargar()
  }

  return (
    <div style={{ background: '#f0f9ff', border: '1px solid #bae6fd', borderRadius: '10px', padding: '0.9rem', marginBottom: '1rem' }}>
      <div style={{ display: 'flex', justifyContent: 'space-between', alignItems: 'center', gap: 8 }}>
        <div style={{ fontWeight: 600, color: '#075985', fontSize: '0.9rem' }}>Nuevo contador</div>
        {!abierto && (
          <button onClick={() => { setAbierto(true); if (!fecha) setFecha(hoyISO()) }}
            style={{ border: '1px solid #7dd3fc', background: 'white', color: '#075985', borderRadius: '6px', padding: '0.3rem 0.7rem', fontSize: '0.8rem', cursor: 'pointer' }}>
            + Registrar cambio
          </button>
        )}
      </div>
      <div style={{ fontSize: '0.75rem', color: '#6b7280', marginTop: 4 }}>
        Si le cambiaron el horómetro/odómetro: la app sigue mostrando el contador físico, pero suma los anteriores para calcular el próximo mantenimiento.
      </div>

      {sugeridos.map((g) => (
        <div key={`${g.unidad}-${g.fecha}`} style={{ background: '#fef3c7', border: '1px solid #fde68a', borderRadius: 8, padding: '0.5rem 0.65rem', marginTop: 8, fontSize: '0.8rem', color: '#92400e' }}>
          ⚠ Los partes muestran un salto el <b>{fechaCorta(g.fecha)}</b>: de {num(g.valor_final_viejo)} {g.unidad} ({fechaCorta(g.fecha_final_viejo)}) a {num(g.valor_nuevo)} {g.unidad}. ¿Le cambiaron el contador?
          <button onClick={() => usarSugerencia(g)}
            style={{ marginLeft: 8, border: '1px solid #f59e0b', background: 'white', color: '#92400e', borderRadius: 6, padding: '0.15rem 0.5rem', fontSize: '0.75rem', cursor: 'pointer' }}>
            Registrar con estos datos
          </button>
        </div>
      ))}

      {abierto && (
        <div style={{ marginTop: 10 }}>
          <div style={{ display: 'grid', gridTemplateColumns: 'repeat(auto-fit, minmax(140px, 1fr))', gap: '0.6rem' }}>
            <label style={{ fontSize: '0.8rem', color: '#374151' }}>Fecha del cambio
              <div><FechaInput value={fecha} max={hoyISO()} onChange={setFecha} style={input} ariaLabel="Fecha del cambio de contador" /></div>
            </label>
            <label style={{ fontSize: '0.8rem', color: '#374151' }}>Unidad
              <select value={unidad} onChange={(e) => setUnidad(e.target.value)} style={input}>
                <option value="h">horas</option><option value="km">km</option>
              </select>
            </label>
            <label style={{ fontSize: '0.8rem', color: '#374151' }}>Arrancó en (nuevo)
              <input inputMode="decimal" value={nuevo} onChange={(e) => setNuevo(e.target.value)} placeholder="Ej: 0" style={input} />
            </label>
            <label style={{ fontSize: '0.8rem', color: '#374151' }}>Último valor del viejo
              <input inputMode="decimal" value={viejo} onChange={(e) => setViejo(e.target.value)} placeholder="Ej: 411,2" style={input} />
              {propuesta?.viejo_valor != null && (
                <span style={{ fontSize: '0.7rem', color: '#6b7280' }}>
                  según el parte del {fechaCorta(propuesta.viejo_fecha)}: {num(propuesta.viejo_valor)}
                  {String(propuesta.viejo_valor) !== viejo && (
                    <button type="button" onClick={() => setViejo(String(propuesta.viejo_valor))}
                      style={{ marginLeft: 4, border: 'none', background: 'none', color: '#0369a1', textDecoration: 'underline', cursor: 'pointer', fontSize: '0.7rem', padding: 0 }}>usar</button>
                  )}
                </span>
              )}
            </label>
          </div>
          {error && (fecha || nuevo || viejo) && <div style={{ marginTop: 6, fontSize: '0.8rem', color: '#b91c1c' }}>{error}</div>}
          <div style={{ display: 'flex', gap: 8, marginTop: 10 }}>
            <button onClick={guardar} disabled={!!error || guardando}
              style={{ flex: 1, padding: '0.6rem', border: 'none', borderRadius: 8, fontWeight: 600, background: error || guardando ? '#7dd3fc' : '#0369a1', color: 'white', cursor: error || guardando ? 'not-allowed' : 'pointer' }}>
              {guardando ? 'Guardando…' : 'Registrar cambio de contador'}
            </button>
            <button onClick={() => setAbierto(false)} style={{ padding: '0.6rem 0.9rem', border: '1px solid #e5e7eb', borderRadius: 8, background: 'white', cursor: 'pointer' }}>Cancelar</button>
          </div>
        </div>
      )}

      {cambios.length > 0 && (
        <div style={{ marginTop: 10, display: 'flex', flexDirection: 'column', gap: 6 }}>
          {cambios.map((c) => (
            <div key={c.id} style={{ background: 'white', border: '1px solid #e5e7eb', borderRadius: 8, padding: '0.45rem 0.6rem', display: 'flex', justifyContent: 'space-between', gap: 8, alignItems: 'center', opacity: c.anulado_en ? 0.55 : 1 }}>
              <div style={{ fontSize: '0.8rem', textDecoration: c.anulado_en ? 'line-through' : undefined }}>
                <b>{fechaCorta(c.fecha)}</b>: el viejo terminó en {num(c.valor_final_viejo)} {c.unidad} · el nuevo arrancó en {num(c.valor_nuevo)} {c.unidad}
                <div style={{ fontSize: '0.7rem', color: '#6b7280' }}>
                  {c.cargado_por || '—'} · {fechaCorta(c.cargado_en)}{c.anulado_en ? ` · anulado ${fechaCorta(c.anulado_en)}${c.anulado_por ? ` por ${c.anulado_por}` : ''}` : ''}
                </div>
              </div>
              {!c.anulado_en && (
                <button onClick={() => anular(c)} style={{ border: '1px solid #fecaca', background: 'white', color: '#b91c1c', borderRadius: 6, padding: '0.25rem 0.55rem', fontSize: '0.75rem', cursor: 'pointer' }}>Anular</button>
              )}
            </div>
          ))}
        </div>
      )}
    </div>
  )
}
