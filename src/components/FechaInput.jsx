import { useEffect, useRef, useState } from 'react'

// ============================================================
// Campo de fecha que se puede escribir o PEGAR (01/12/2026) — pedido de Evelyn, 01/12/2026.
// El <input type="date"> del navegador no acepta pegar texto: la encargada copia fechas de SAP/Excel.
// Acepta dd/mm/aaaa, d/m/aa, dd.mm.aaaa, dd-mm-aaaa y aaaa-mm-dd (con o sin hora al final).
// value / onChange en ISO (aaaa-mm-dd) o '' — igual que el input nativo, así se reemplaza sin tocar la lógica.
// 📅 abre el calendario del navegador. min / max opcionales (ISO): fuera de rango avisa y devuelve ''.
// ============================================================

const pad = (n) => String(n).padStart(2, '0')
export const isoADdmm = (iso) => (iso && /^\d{4}-\d{2}-\d{2}/.test(iso) ? String(iso).slice(0, 10).split('-').reverse().join('/') : '')

export function parsearFecha(txt) {
  const t = String(txt ?? '').trim().replace(/\s+\d{1,2}:\d{2}(:\d{2})?.*$/, '')
  if (!t) return ''
  let y, m, d
  let r = t.match(/^(\d{4})[-/.](\d{1,2})[-/.](\d{1,2})$/)
  if (r) { y = +r[1]; m = +r[2]; d = +r[3] } else {
    r = t.match(/^(\d{1,2})[-/.](\d{1,2})[-/.](\d{2}|\d{4})$/)
    if (!r) return null
    d = +r[1]; m = +r[2]; y = r[3].length === 2 ? 2000 + +r[3] : +r[3]
  }
  const f = new Date(y, m - 1, d)
  if (f.getFullYear() !== y || f.getMonth() !== m - 1 || f.getDate() !== d) return null
  return `${y}-${pad(m)}-${pad(d)}`
}

export default function FechaInput({ value, onChange, min, max, style, autoFocus, ariaLabel }) {
  const [txt, setTxt] = useState(isoADdmm(value))
  const [error, setError] = useState('')
  const nativo = useRef(null)

  // si el valor cambia desde afuera (ej. «usar propuesta»), se muestra
  useEffect(() => {
    if (parsearFecha(txt) !== (value || '')) { setTxt(isoADdmm(value)); setError('') }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [value])

  function aplicar(t) {
    setTxt(t)
    const iso = parsearFecha(t)
    if (iso === '') { setError(''); onChange(''); return }
    if (iso === null) { setError(t.replace(/\D/g, '').length >= 6 ? 'Fecha no válida (dd/mm/aaaa)' : ''); onChange(''); return }
    if (min && iso < min) { setError(`No puede ser antes del ${isoADdmm(min)}`); onChange(''); return }
    if (max && iso > max) { setError(`No puede ser después del ${isoADdmm(max)}`); onChange(''); return }
    setError('')
    onChange(iso)
  }

  function abrirCalendario() {
    const el = nativo.current
    if (!el) return
    try { el.showPicker() } catch { el.focus(); el.click() }
  }

  return (
    <span style={{ display: 'inline-flex', flexDirection: 'column', gap: 2 }}>
      <span style={{ display: 'inline-flex', alignItems: 'center', gap: 4, position: 'relative' }}>
        <input type="text" inputMode="numeric" placeholder="dd/mm/aaaa" value={txt} autoFocus={autoFocus} aria-label={ariaLabel}
          onChange={(e) => aplicar(e.target.value)}
          onBlur={() => { const iso = parsearFecha(txt); if (iso) setTxt(isoADdmm(iso)) }}
          style={{ ...style, width: 120, borderColor: error ? '#b91c1c' : style?.borderColor }} />
        <button type="button" onClick={abrirCalendario} title="Elegir en el calendario"
          style={{ border: '1px solid #e5e7eb', background: 'white', borderRadius: 8, padding: '6px 8px', cursor: 'pointer', fontSize: 14 }}>📅</button>
        <input ref={nativo} type="date" tabIndex={-1} aria-hidden="true" min={min} max={max} value={value || ''}
          onChange={(e) => aplicar(isoADdmm(e.target.value))}
          style={{ position: 'absolute', right: 0, bottom: 0, width: 1, height: 1, opacity: 0, pointerEvents: 'none', border: 0, padding: 0 }} />
      </span>
      {error && <span style={{ color: '#b91c1c', fontSize: 11 }}>{error}</span>}
    </span>
  )
}
