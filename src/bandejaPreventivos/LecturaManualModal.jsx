import { useCallback, useEffect, useState } from 'react'
import { supabase } from '../lib/supabase'
import { toast, confirmar } from '../utils/ui'
import { hoyISO } from '../utils/fechaMantenimiento'
import FechaInput from '../components/FechaInput.jsx'

// ============================================================
// Bandeja de preventivos — lectura manual del equipo (01/12/2026)
// Para cuando la encargada sabe una lectura más nueva que el último parte que llegó a la app
// (los partes entran una vez por semana). Por equipo, en h o km, con fecha.
// Vale solo mientras sea la más nueva: si después entra un parte o una carga de combustible con fecha
// posterior, manda ese dato. Se anula, no se borra. Solo cambia J en la bandeja (no toca los partes diarios).
// RPC: ip30_lectura_manual_cargar / ip30_lectura_manual_anular / ip30_lecturas_manuales_equipo
// (ver supabase/bandeja_lectura_manual.sql)
// ============================================================

const C = { azul: '#0f766e', borde: '#e5e7eb', gris: '#6b7280', rojo: '#b91c1c', verde: '#15803d', verdeBg: '#dcfce7' }
const fechaCorta = (iso) => (iso ? String(iso).slice(0, 10).split('-').reverse().join('/') : '—')
const num = (v) => (v == null ? '—' : Number(v).toLocaleString('es-PY', { maximumFractionDigits: 1 }))
const input = { padding: '8px 10px', border: `1px solid ${C.borde}`, borderRadius: 8, fontSize: 14, background: 'white', boxSizing: 'border-box' }

export default function LecturaManualModal({ fila, onCerrar }) {
  const [lista, setLista] = useState([])
  const [cargando, setCargando] = useState(true)
  const [valor, setValor] = useState('')
  const [unidad, setUnidad] = useState(fila.unidad === 'km' ? 'km' : 'h')
  const [fecha, setFecha] = useState(hoyISO())
  const [guardando, setGuardando] = useState(false)
  const [cambio, setCambio] = useState(false)

  const cargar = useCallback(async () => {
    setCargando(true)
    const { data, error } = await supabase.rpc('ip30_lecturas_manuales_equipo', { p_equipo: fila.equipo })
    if (error) toast('❌ ' + error.message, 'error')
    setLista(data || [])
    setCargando(false)
  }, [fila.equipo])
  useEffect(() => { cargar() }, [cargar])

  const v = valor === '' ? null : Number(String(valor).replace(',', '.'))
  const listo = v != null && !isNaN(v) && v >= 0 && fecha

  async function guardar() {
    if (!listo || guardando) return
    setGuardando(true)
    try {
      const { error } = await supabase.rpc('ip30_lectura_manual_cargar', { p_equipo: fila.equipo, p_valor: v, p_unidad: unidad, p_fecha: fecha })
      if (error) throw error
      toast(`✅ Lectura ${num(v)} ${unidad} del ${fechaCorta(fecha)} cargada`, 'success')
      setValor(''); setCambio(true)
      cargar()
    } catch (e) {
      toast('❌ ' + e.message, 'error')
    } finally {
      setGuardando(false)
    }
  }

  async function anular(l) {
    if (!(await confirmar(`¿Anular la lectura ${num(l.valor)} ${l.unidad} del ${fechaCorta(l.fecha)}? Deja de contar en la bandeja.`))) return
    const { error } = await supabase.rpc('ip30_lectura_manual_anular', { p_id: l.id })
    if (error) { toast('❌ ' + error.message, 'error'); return }
    toast('✅ Lectura anulada', 'success')
    setCambio(true)
    cargar()
  }

  const u = fila.unidad === 'km' ? 'km' : 'h'
  // la que está usando la bandeja: la última vigente en la unidad de la orden, si la fuente actual es manual
  const enUso = fila.j_fuente === 'manual' ? lista.find((l) => !l.anulada_en && l.unidad === u) : null
  const cerrar = () => onCerrar(cambio)

  return (
    <div onClick={cerrar} style={{ position: 'fixed', inset: 0, background: 'rgba(0,0,0,0.45)', display: 'flex', alignItems: 'center', justifyContent: 'center', padding: 16, zIndex: 1000 }}>
      <div onClick={(e) => e.stopPropagation()} style={{ background: 'white', borderRadius: 12, width: '100%', maxWidth: 560, maxHeight: '90vh', overflow: 'auto', padding: 18, boxSizing: 'border-box' }}>
        <div style={{ display: 'flex', justifyContent: 'space-between', gap: 12, marginBottom: 10 }}>
          <div>
            <h3 style={{ margin: 0, fontSize: 18 }}>✏️ Lectura manual · {fila.equipo}</h3>
            <div style={{ fontSize: 13, color: C.gris, marginTop: 2 }}>
              Hoy la bandeja usa: <b>{num(fila.lectura)} {u}</b> al {fechaCorta(fila.lectura_fecha)} ({fila.j_fuente || 'sin lectura'})
            </div>
          </div>
          <button onClick={cerrar} style={{ border: 'none', background: 'none', fontSize: 20, cursor: 'pointer', color: C.gris }} aria-label="Cerrar">✕</button>
        </div>

        <div style={{ background: '#f0fdfa', border: '1px solid #99f6e4', borderRadius: 10, padding: 12, marginBottom: 12 }}>
          <div style={{ fontSize: 12, color: C.gris, marginBottom: 8 }}>
            Vale solo mientras sea la lectura más nueva: cuando entre un parte o una carga de combustible con fecha posterior, manda ese dato.
            Solo cambia el «falta / pasó» de la bandeja; no se guarda como parte diario.
          </div>
          <div style={{ display: 'flex', gap: 8, flexWrap: 'wrap', alignItems: 'flex-end' }}>
            <label style={{ display: 'flex', flexDirection: 'column', gap: 3, fontSize: 12, color: C.gris }}>Lectura
              <span style={{ display: 'flex', gap: 4 }}>
                <input style={{ ...input, width: 110 }} inputMode="decimal" placeholder="Ej: 300" value={valor} autoFocus
                  onChange={(e) => setValor(e.target.value)} onKeyDown={(e) => e.key === 'Enter' && guardar()} />
                <select style={input} value={unidad} onChange={(e) => setUnidad(e.target.value)} aria-label="Unidad">
                  <option value="h">h</option><option value="km">km</option>
                </select>
              </span>
            </label>
            <label style={{ display: 'flex', flexDirection: 'column', gap: 3, fontSize: 12, color: C.gris }}>Fecha de la lectura
              <FechaInput style={input} value={fecha} max={hoyISO()} onChange={setFecha} ariaLabel="Fecha de la lectura" />
            </label>
            <button onClick={guardar} disabled={!listo || guardando}
              style={{ background: C.azul, color: 'white', border: 'none', borderRadius: 8, padding: '9px 16px', cursor: 'pointer', fontSize: 14, fontWeight: 600, opacity: listo && !guardando ? 1 : 0.5 }}>
              {guardando ? 'Guardando…' : 'Guardar'}
            </button>
          </div>
          {unidad !== u && <div style={{ fontSize: 12, color: '#b45309', marginTop: 6 }}>Ojo: la orden se mide en {u}; una lectura en {unidad} no cambia esta orden.</div>}
        </div>

        <div style={{ fontWeight: 600, fontSize: 14, marginBottom: 6 }}>Historial de lecturas manuales</div>
        {cargando ? <div style={{ color: C.gris, fontSize: 13 }}>Cargando…</div>
          : !lista.length ? <div style={{ color: C.gris, fontSize: 13 }}>Sin lecturas manuales.</div>
          : (
            <table style={{ width: '100%', borderCollapse: 'collapse', fontSize: 13 }}>
              <tbody>
                {lista.map((l) => (
                  <tr key={l.id} style={{ borderTop: `1px solid ${C.borde}`, color: l.anulada_en ? C.gris : undefined }}>
                    <td style={{ padding: '6px 4px', textDecoration: l.anulada_en ? 'line-through' : undefined }}><b>{num(l.valor)} {l.unidad}</b> al {fechaCorta(l.fecha)}</td>
                    <td style={{ padding: '6px 4px', fontSize: 12, color: C.gris }}>
                      {l.cargada_por || '—'} · {fechaCorta(l.cargada_en)}
                      {l.anulada_en && <> · anulada {fechaCorta(l.anulada_en)}{l.anulada_por ? ` por ${l.anulada_por}` : ''}</>}
                    </td>
                    <td style={{ padding: '6px 4px', textAlign: 'right', whiteSpace: 'nowrap' }}>
                      {enUso?.id === l.id && <span style={{ background: C.verdeBg, color: C.verde, borderRadius: 6, padding: '1px 6px', fontSize: 11, fontWeight: 600, marginRight: 6 }}>en uso</span>}
                      {!l.anulada_en && <button onClick={() => anular(l)} style={{ border: `1px solid ${C.borde}`, background: 'white', borderRadius: 6, padding: '2px 8px', cursor: 'pointer', fontSize: 12 }}>Anular</button>}
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          )}
      </div>
    </div>
  )
}
