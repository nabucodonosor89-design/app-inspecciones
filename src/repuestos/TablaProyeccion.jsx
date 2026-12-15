import { useMemo, useState } from 'react'
import TablaResponsive from '../correctivos/TablaResponsive'
import Badge from './Badge'
import {
  C, s, ESTADOS_PROY, ESTADO_PROY, ESTADOS_DEFECTO, TIPOS, num, cant, nombreCentro, ordenProyeccion,
} from './constantes'

// Materiales por centro de repuestos: demanda proyectada (según el trabajo de cada equipo) vs stock del centro.
// Lee v_rep_proy_materiales y v_rep_proy_demanda (los carga ModuloRepuestos).
export default function TablaProyeccion({ filas, demanda, equipos, centros, centro, onCentro, horizonte }) {
  const [estados, setEstados] = useState(ESTADOS_DEFECTO)
  const [tipos, setTipos] = useState([]) // vacío = todos

  const toggle = (set) => (id) => set((prev) => (prev.includes(id) ? prev.filter((x) => x !== id) : [...prev, id]))

  const delCentro = useMemo(() => filas.filter((f) => f.centro === centro), [filas, centro])

  const porEstado = useMemo(() => {
    const m = {}
    delCentro.forEach((f) => { if (!tipos.length || tipos.includes(f.tipo)) m[f.estado] = (m[f.estado] || 0) + 1 })
    return m
  }, [delCentro, tipos])
  const porTipo = useMemo(() => {
    const m = {}
    delCentro.forEach((f) => { if (!estados.length || estados.includes(f.estado)) m[f.tipo] = (m[f.tipo] || 0) + 1 })
    return m
  }, [delCentro, estados])

  const visibles = useMemo(() => delCentro
    .filter((f) => (!estados.length || estados.includes(f.estado)) && (!tipos.length || tipos.includes(f.tipo)))
    .sort(ordenProyeccion), [delCentro, estados, tipos])

  // Detalle: equipos que generan la demanda de cada material en el centro
  const demandaPor = useMemo(() => {
    const m = new Map()
    demanda.forEach((d) => {
      const k = `${d.centro}|${d.material}`
      if (!m.has(k)) m.set(k, [])
      m.get(k).push(d)
    })
    m.forEach((lista) => lista.sort((a, b) => Number(b.demanda) - Number(a.demanda)))
    return m
  }, [demanda])
  const eqPor = useMemo(() => new Map(equipos.map((e) => [e.equipo, e])), [equipos])

  const columnas = [
    { key: 'material', label: 'Material', tarjeta: 'titulo', render: (f) => <b style={{ whiteSpace: 'nowrap' }}>{f.material}</b> },
    { key: 'descripcion', label: 'Descripción' },
    { key: 'tipo', label: 'Tipo' },
    { key: 'demanda_horizonte', label: `Necesario ${horizonte || ''} d`, render: (f) => cant(f.demanda_horizonte, f.unidad) },
    { key: 'stock', label: 'Stock', render: (f) => cant(f.stock, f.unidad) },
    { key: 'faltante', label: 'Faltante',
      render: (f) => (Number(f.faltante) > 0 ? <b style={{ color: C.rojo }}>{cant(f.faltante, f.unidad)}</b> : '—') },
    { key: 'cobertura_meses', label: 'Cobertura (meses)',
      render: (f) => (f.cobertura_meses == null ? '—' : num(f.cobertura_meses, 1)) },
    { key: 'estado', label: 'Estado', render: (f) => <Badge def={ESTADO_PROY[f.estado]} /> },
    { key: 'consumo', label: 'Por mes: proy. / hist.', render: (f) => (
      <span style={{ whiteSpace: 'nowrap' }}>
        {num(f.demanda_mensual, 1)} <span style={s.meta}>/ {num(f.consumo_mensual, 1)}</span>
      </span>
    ) },
    { key: 'equipos', label: 'Equipos', render: (f) => num(f.equipos, 0) },
  ]

  const detalle = (f) => {
    const lista = demandaPor.get(`${f.centro}|${f.material}`) || []
    return (
      <div style={{ display: 'grid', gap: 8 }}>
        <div style={{ display: 'flex', gap: 16, flexWrap: 'wrap' }}>
          {f.stock_1002 != null && (
            <span><span style={s.meta}>Stock en 1002 Ypané: </span>{cant(f.stock_1002, f.unidad)}</span>
          )}
          <span><span style={s.meta}>Consumo 12 meses en este centro (todas las órdenes): </span>{cant(f.consumo_12m, f.unidad)}</span>
        </div>
        {lista.length === 0 ? (
          <div style={s.meta}>Ningún equipo con mantenimiento proyectado lo usa en el horizonte.</div>
        ) : (
          <div style={s.scroll}>
            <table style={{ ...s.tabla, fontSize: 13 }}>
              <thead>
                <tr>
                  {['Equipo', 'Ubicación', 'Mant. en el horizonte', 'Por mant.', 'Necesario', 'Kit'].map((h) => (
                    <th key={h} style={s.th}>{h}</th>
                  ))}
                </tr>
              </thead>
              <tbody>
                {lista.map((d) => {
                  const e = eqPor.get(d.equipo)
                  return (
                    <tr key={d.equipo}>
                      <td style={s.td}><b>{d.equipo}</b></td>
                      <td style={s.td}>{e?.ubicacion || '—'}</td>
                      <td style={s.td}>{num(d.mantenimientos, 2)}</td>
                      <td style={s.td}>{cant(d.cantidad_por_mantenimiento, f.unidad)}</td>
                      <td style={s.td}>{cant(d.demanda, f.unidad)}</td>
                      <td style={s.td}>
                        {d.kit_origen === 'equipo' ? `orden ${d.kit_orden}` : <span style={{ color: C.ambar }}>kit de la familia</span>}
                        {e?.kit_viejo && <span style={{ ...s.meta, marginLeft: 6 }}>· reserva de hace más de 1 año</span>}
                      </td>
                    </tr>
                  )
                })}
              </tbody>
            </table>
          </div>
        )}
      </div>
    )
  }

  return (
    <div>
      <div style={s.chips}>
        {centros.map((c) => (
          <button key={c.centro} style={s.chipBtn(centro === c.centro)} onClick={() => onCentro(c.centro)}>
            {nombreCentro(c.centro, c.nombre)} · {num(c.alertas, 0)}
          </button>
        ))}
      </div>
      <div style={s.chips}>
        {ESTADOS_PROY.map((e) => (
          <button key={e.id} style={s.chipBtn(estados.includes(e.id))} onClick={() => toggle(setEstados)(e.id)}>
            {e.label} · {num(porEstado[e.id] || 0, 0)}
          </button>
        ))}
      </div>
      <div style={{ ...s.chips, flexWrap: 'nowrap', overflowX: 'auto', paddingBottom: 2 }}>
        <button style={{ ...s.chipBtn(!tipos.length), flex: '0 0 auto' }} onClick={() => setTipos([])}>Todos los tipos</button>
        {TIPOS.filter((t) => porTipo[t]).map((t) => (
          <button key={t} style={{ ...s.chipBtn(tipos.includes(t)), flex: '0 0 auto' }} onClick={() => toggle(setTipos)(t)}>
            {t} · {num(porTipo[t], 0)}
          </button>
        ))}
      </div>
      <div style={{ ...s.meta, marginBottom: 6 }}>
        {num(visibles.length, 0)} materiales · «Necesario» = mantenimientos que les tocan a los equipos en los próximos {horizonte || '—'} días
        según cómo vienen trabajando × su kit. Ordenados por cobertura (menor primero). Tocá una fila para ver los equipos.
      </div>
      <TablaResponsive filas={visibles} columnas={columnas} getKey={(f) => `${f.centro}|${f.material}`} detalle={detalle}
        vacio="Sin materiales con estos filtros" />
    </div>
  )
}
