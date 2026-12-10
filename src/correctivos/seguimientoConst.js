// Constantes del seguimiento por orden/aviso (ver supabase/correctivos_seguimiento.sql)
import { C } from './constantes'

// Lista fija: tiene que coincidir con el CHECK de corr_novedades.situacion
export const SITUACIONES = [
  { id: 'diagnostico', label: 'Diagnóstico', fg: C.gris, bg: '#f3f4f6' },
  { id: 'esperando_cotizacion', label: 'Esperando cotización', fg: C.ambar, bg: C.ambarBg },
  { id: 'esperando_aprobacion', label: 'Esperando aprobación', fg: C.ambar, bg: C.ambarBg },
  { id: 'esperando_repuesto', label: 'Esperando repuesto', fg: C.rojo, bg: C.rojoBg },
  { id: 'en_reparacion', label: 'En reparación', fg: C.azul, bg: C.azulBg },
  { id: 'en_traslado', label: 'En traslado', fg: '#6d28d9', bg: '#ede9fe' },
  { id: 'listo_para_liberar', label: 'Listo para liberar', fg: C.verde, bg: C.verdeBg },
]
export const SITUACION_POR_ID = Object.fromEntries(SITUACIONES.map((x) => [x.id, x]))

export const ALERTAS = {
  sin_seguimiento: { label: 'Sin seguimiento', fg: C.ambar, bg: C.ambarBg, ayuda: 'No tiene novedades hace más de 3 días.' },
  compromiso_vencido: { label: 'Compromiso vencido', fg: '#fff', bg: C.rojo, ayuda: 'La fecha compromiso de la última novedad ya pasó.' },
  cerrada_sap_con_seguimiento: { label: 'Cerrada en SAP', fg: C.rojo, bg: C.rojoBg, ayuda: 'La orden está cerrada en SAP pero el seguimiento sigue abierto: terminarlo o pedir que se reabra la orden.' },
  otes_con_trabajo: { label: '0TES con trabajo', fg: C.rojo, bg: C.rojoBg, ayuda: 'La orden no está liberada en SAP (0TES) pero la reparación está en curso: pedir que se libere.' },
  equipo_distinto: { label: 'Equipo distinto en SAP', fg: C.rojo, bg: C.rojoBg, ayuda: 'El equipo del mantenimiento no coincide con el de la orden en SAP. Si está mal en la app, corregí el equipo del mantenimiento (el seguimiento se corrige solo); si está mal en SAP, pedí que lo corrijan.' },
  falta_mantenimiento: { label: 'Falta mantenimiento', fg: C.ambar, bg: C.ambarBg, ayuda: 'Se dio de alta en la app hace más de 3 días y todavía no tiene un mantenimiento registrado: registrarlo en Mantenimientos (y elegir este reporte si es de un residente).' },
  terminado_abierta_sap: { label: 'Terminado, abierta en SAP', fg: C.azul, bg: C.azulBg, ayuda: 'Se terminó en la app pero la orden sigue abierta en SAP: pedir el cierre.' },
  ubicacion_distinta: { label: 'Ubicación SAP distinta', fg: C.ambar, bg: C.ambarBg, ayuda: 'Lo reportó un residente de otra obra: corregir la ubicación técnica del equipo en SAP (IE36).' },
}

export const refOrden = (r) => (r.orden ? `Orden ${r.orden}` : r.aviso ? `Aviso ${r.aviso}` : 'Sin aviso')
// Hilo reportado sin N° de aviso (lo completa el encargado con corr_seg_completar_aviso)
export const esSinAviso = (r) => !r.orden && !r.aviso && !r.sin_hilo

// "Qué la frena" calculado desde SAP (corr.par_ordenes). En Seguimiento es solo una etiqueta secundaria:
// manda la situación cargada a mano.
export const FRENOS = {
  compras: 'Compras',
  traslado: 'Traslado',
  retirar: 'Retirar de depósito',
  liberar: 'Liberar orden',
  definir_repuestos: 'Definir repuestos',
  ejecutar: 'Ejecutar reparación',
  generar_orden: 'Generar orden',
}

// Alertas que ponen un equipo arriba de todo en la lista
export const ALERTAS_ROJAS = ['compromiso_vencido', 'cerrada_sap_con_seguimiento', 'otes_con_trabajo', 'equipo_distinto']
