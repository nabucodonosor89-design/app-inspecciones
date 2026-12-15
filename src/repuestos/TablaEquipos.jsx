import { useMemo, useState } from 'react'
import TablaResponsive from '../correctivos/TablaResponsive'
import Badge from './Badge'
import { C, s, METODOS, METODO, FUENTE, num, ddmm, nombreCentro } from './constantes'

// Proyección por equipo: ritmo de trabajo, cuánto falta para el próximo mantenimiento y cuántos le tocan
// en el horizonte. Lee v_rep_proy_equipos (lo carga ModuloRepuestos).
export default function TablaEquipos({ filas, horizonte, centrosNombre }) {
  const [metodos, setMetodos] = useState([]) // vacío = todos
  const [soloConMant, setSoloConMant] = useState(false)

  const porMetodo = useMemo(() => {
    const m = {}
    filas.forEach((f) => { m[f.metodo] = (m[f.metodo] || 0) + 1 })
    return m
  }, [filas])

  const visibles = useMemo(() => filas
    .filter((f) => (!metodos.length || metodos.includes(f.metodo)) && (!soloConMant || Number(f.mantenimientos) > 0))
    .sort((a, b) => Number(b.mantenimientos) - Number(a.mantenimientos)
      || (a.falta == null) - (b.falta == null) || Number(a.falta) - Number(b.falta) || a.equipo.localeCompare(b.equipo)),
  [filas, metodos, soloConMant])

  const toggle = (id) => setMetodos((prev) => (prev.includes(id) ? prev.filter((x) => x !== id) : [...prev, id]))
  const u = (f) => (f.unidad === 'km' ? 'km' : 'h')

  const columnas = [
    { key: 'equipo', label: 'Equipo', tarjeta: 'titulo', render: (f) => <b style={{ whiteSpace: 'nowrap' }}>{f.equipo}</b> },
    { key: 'ubicacion', label: 'Ubicación', render: (f) => f.ubicacion || '—' },
    { key: 'ritmo', label: 'Ritmo', render: (f) => (f.ritmo == null ? '—' : (
      <span style={{ whiteSpace: 'nowrap' }}>
        {num(f.ritmo, 1)} {u(f)}/día <span style={s.meta}>({FUENTE[f.fuente_ritmo] || f.fuente_ritmo})</span>
      </span>
    )) },
    { key: 'falta', label: 'Falta próximo', render: (f) => (f.falta == null ? '—' : (
      <span style={{ whiteSpace: 'nowrap', color: Number(f.falta) <= 0 ? C.rojo : undefined, fontWeight: Number(f.falta) <= 0 ? 700 : 400 }}>
        {Number(f.falta) <= 0 ? `pasado ${num(-f.falta, 0)}` : num(f.falta, 0)} {u(f)}
      </span>
    )) },
    { key: 'periodo', label: 'Período', render: (f) => (f.periodo == null ? '—' : `${num(f.periodo, 0)} ${u(f)}`) },
    { key: 'mantenimientos', label: `Mant. en ${horizonte || ''} d`,
      render: (f) => <b>{Number(f.mantenimientos) % 1 === 0 ? num(f.mantenimientos, 0) : num(f.mantenimientos, 2)}</b> },
    { key: 'metodo', label: 'Cálculo', render: (f) => <Badge def={METODO[f.metodo]} /> },
    { key: 'kit', label: 'Kit', render: (f) => (
      <span style={{ whiteSpace: 'nowrap' }}>
        {f.kit_origen === 'equipo' ? `orden ${f.kit_orden}` : <span style={{ color: C.ambar }}>familia</span>}
        {f.kit_viejo && <span style={{ ...s.meta, marginLeft: 4 }} title="La reserva de origen tiene más de 1 año">· vieja</span>}
      </span>
    ) },
    { key: 'centro', label: 'Repuestos de', render: (f) => (f.centro_repuestos ? nombreCentro(f.centro_repuestos, centrosNombre[f.centro_repuestos]) : '—') },
  ]

  const detalle = (f) => (
    <div style={{ display: 'grid', gap: 4, fontSize: 14 }}>
      <div><span style={s.meta}>Familia: </span>{f.familia || 'sin modelo'}</div>
      <div><span style={s.meta}>Cálculo: </span>{METODO[f.metodo]?.ayuda}</div>
      {f.trabajo_horizonte != null && (
        <div><span style={s.meta}>Trabajo esperado en {f.horizonte_dias} días: </span>{num(f.trabajo_horizonte, 0)} {u(f)}</div>
      )}
      {f.fuente_falta && <div><span style={s.meta}>«Falta» según: </span>{FUENTE[f.fuente_falta] || f.fuente_falta} (misma regla que Insumos)</div>}
      <div><span style={s.meta}>Última lectura con trabajo: </span>{ddmm(f.ultima_lectura)}</div>
      {f.kit_origen === 'equipo' && <div><span style={s.meta}>Kit: reserva de la orden {f.kit_orden} del {ddmm(f.kit_fecha)}</span></div>}
      {f.centro_abast && f.centro_abast !== f.centro_repuestos && (
        <div style={s.meta}>Su obra es del centro {f.centro_abast}, pero en el último año ese centro abasteció menos de la mitad de
          sus preventivas: se cuenta contra {f.centro_repuestos}.</div>
      )}
    </div>
  )

  return (
    <div>
      <div style={s.chips}>
        {METODOS.map((m) => (
          <button key={m.id} style={s.chipBtn(metodos.includes(m.id))} onClick={() => toggle(m.id)} title={m.ayuda}>
            {m.label} · {num(porMetodo[m.id] || 0, 0)}
          </button>
        ))}
        <button style={s.chipBtn(soloConMant)} onClick={() => setSoloConMant((v) => !v)}>Solo con mantenimiento</button>
      </div>
      <div style={{ ...s.meta, marginBottom: 6 }}>
        {num(visibles.length, 0)} equipos · ordenados por mantenimientos en el horizonte. «Sin trabajo reciente» cuenta 0:
        revisá si alguno vuelve a obra. Tocá una fila para ver el detalle.
      </div>
      <TablaResponsive filas={visibles} columnas={columnas} getKey={(f) => f.equipo} detalle={detalle}
        vacio="Sin equipos con estos filtros" />
    </div>
  )
}
