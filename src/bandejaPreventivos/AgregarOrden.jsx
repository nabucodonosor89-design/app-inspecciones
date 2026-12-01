import { useEffect, useState } from 'react'
import { supabase } from '../lib/supabase'
import { toast } from '../utils/ui'
import FechaInput from '../components/FechaInput.jsx'

// ============================================================
// Bandeja de preventivos — «+ Agregar orden» (carga manual, 30/11/2026)
// Para órdenes que no vinieron en el IP30 (adelantadas o generadas con IP10). Se cargan después de
// generarlas en SAP, con el N° de orden. RPC ip30_agregar_orden (ver supabase/bandeja_carga_manual.sql).
// Mientras la orden no venga en un IP30, subir un IP30 no la manda a «Revisar».
// ============================================================

const C = { azul: '#0f766e', borde: '#e5e7eb', gris: '#6b7280', rojo: '#b91c1c' }
const st = {
  card: { background: 'white', border: `1px solid ${C.azul}`, borderRadius: 12, padding: 14, marginBottom: 12 },
  fila: { display: 'flex', gap: 8, flexWrap: 'wrap', alignItems: 'flex-end' },
  campo: { display: 'flex', flexDirection: 'column', gap: 3, fontSize: 12, color: C.gris },
  input: { padding: '8px 10px', border: `1px solid ${C.borde}`, borderRadius: 8, fontSize: 14, background: 'white', minWidth: 0 },
  primario: { background: C.azul, color: 'white', border: 'none', borderRadius: 8, padding: '9px 16px', cursor: 'pointer', fontSize: 14, fontWeight: 600 },
  boton: { background: 'white', border: `1px solid ${C.borde}`, borderRadius: 8, padding: '8px 14px', cursor: 'pointer', fontSize: 14 },
}
const hoyISO = () => { const d = new Date(); return `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}-${String(d.getDate()).padStart(2, '0')}` }

export default function AgregarOrden({ onCerrar, onAgregada }) {
  const [orden, setOrden] = useState('')
  const [equipo, setEquipo] = useState('')
  const [fecha, setFecha] = useState(hoyISO())
  const [texto, setTexto] = useState('')
  const [equipos, setEquipos] = useState([])
  const [guardando, setGuardando] = useState(false)

  useEffect(() => {
    supabase.from('equipos').select('numero_identificacion').order('numero_identificacion')
      .then(({ data, error }) => {
        if (error) { console.error(error); return }
        setEquipos([...new Set((data || []).map((e) => e.numero_identificacion).filter(Boolean))])
      })
  }, [])

  const nro = Number(orden.replace(/\D/g, ''))
  const ordenOk = nro >= 40000000 && nro <= 49999999
  const equipoNorm = equipo.trim().toUpperCase()
  const equipoOk = !equipos.length || equipos.some((e) => e.toUpperCase() === equipoNorm)
  const listo = ordenOk && equipoNorm && equipoOk && fecha

  async function guardar() {
    if (!listo || guardando) return
    setGuardando(true)
    try {
      const { data, error } = await supabase.rpc('ip30_agregar_orden', {
        p_orden: nro, p_equipo: equipoNorm, p_fecha_plan: fecha, p_texto: texto.trim() || null,
      })
      if (error) throw error
      if (data?.existe) {
        toast(`⚠️ La orden ${nro} ya está en la bandeja`, 'advertencia')
        onAgregada(nro)
        return
      }
      toast(`✅ Orden ${nro} agregada a la bandeja`, 'exito')
      onAgregada(nro)
    } catch (e) {
      console.error(e)
      toast('❌ ' + e.message, 'error')
    } finally {
      setGuardando(false)
    }
  }

  return (
    <div style={st.card}>
      <div style={{ fontWeight: 700, marginBottom: 4 }}>Agregar orden a mano</div>
      <div style={{ fontSize: 12, color: C.gris, marginBottom: 10 }}>
        Para una orden que no vino en el IP30 (adelantada o generada con IP10). Tiene que existir en SAP.
        Hasta que aparezca en un IP30, no se marca como «salió del IP30».
      </div>
      <div style={st.fila}>
        <label style={st.campo}>N° de orden
          <input style={{ ...st.input, width: 130 }} inputMode="numeric" placeholder="4xxxxxxx" value={orden}
            onChange={(e) => setOrden(e.target.value)} autoFocus />
        </label>
        <label style={st.campo}>Equipo
          <input style={{ ...st.input, width: 150 }} list="agregar-orden-equipos" placeholder="VL-CN081" value={equipo}
            onChange={(e) => setEquipo(e.target.value)} />
          <datalist id="agregar-orden-equipos">{equipos.map((e) => <option key={e} value={e} />)}</datalist>
        </label>
        <label style={st.campo}>Fecha plan
          <FechaInput style={st.input} value={fecha} onChange={setFecha} ariaLabel="Fecha plan" />
        </label>
        <label style={{ ...st.campo, flex: '1 1 220px' }}>Texto (opcional — si está en SAP se toma de ahí)
          <input style={st.input} value={texto} onChange={(e) => setTexto(e.target.value)} />
        </label>
      </div>
      {orden && !ordenOk && <div style={{ color: C.rojo, fontSize: 12, marginTop: 6 }}>El N° de orden tiene 8 dígitos y empieza con 4.</div>}
      {equipoNorm && !equipoOk && <div style={{ color: C.rojo, fontSize: 12, marginTop: 6 }}>El equipo {equipoNorm} no está en Gestión de Equipos.</div>}
      <div style={{ display: 'flex', gap: 8, marginTop: 10 }}>
        <button style={{ ...st.primario, opacity: listo && !guardando ? 1 : 0.5 }} disabled={!listo || guardando} onClick={guardar}>
          {guardando ? 'Guardando…' : 'Agregar a la bandeja'}
        </button>
        <button style={st.boton} onClick={onCerrar}>Cancelar</button>
      </div>
    </div>
  )
}
