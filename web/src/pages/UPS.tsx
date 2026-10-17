import { useQuery } from '@tanstack/react-query'
import clsx from 'clsx'
import { BatteryCharging, Clock, Server, Thermometer, Zap } from 'lucide-react'
import { useState } from 'react'
import { Link } from 'react-router-dom'
import { Chart, PALETTE } from '@/components/Chart'
import { Page, PageHeader, SectionTitle } from '@/components/PageHeader'
import { Badge, Empty, Spinner, StatTile, StatusDot } from '@/components/ui'
import { get } from '@/lib/api'
import { ago, num } from '@/lib/format'
import { useLive, useSample } from '@/lib/live'

/**
 * Onduleurs (NUT).
 *
 * Un serveur NUT (upsd, port 3493) peut déclarer plusieurs onduleurs : la page
 * montre une carte par serveur puis une carte par onduleur. Les valeurs vivent
 * dans le sample publié sur « metrics.<id> » (métriques ups.*, inventaire
 * devices[], info) : la vue overview de l'API les renvoie telles quelles, le
 * flux WebSocket les rafraîchit entre deux polls.
 *
 * Lecture seule : comme l'onduleur n'est pas un ordinateur, on ne propose ni
 * action ni redémarrage — juste l'état, les jauges et l'historique.
 */

// ------------------------------------------------------------------- états
// Miroir de collectors/nut.py FLAG_RANK : drapeaux classés du moins au plus
// préoccupant, les inconnus (OFF, BYPASS, CAL…) rendant l'état illisible.
const FLAG_RANK: Record<string, number> = {
  OL: 0, HB: 0, CHRG: 0, DISCHRG: 0, READY: 0,
  OB: 2, LB: 3, FSD: 4,
}
const UNKNOWN_RANK = 1

type UpsState = 'OL' | 'OB' | 'LB' | 'FSD' | 'UNKNOWN'

const STATE_META: Record<UpsState, { label: string; tone: 'ok' | 'warn' | 'danger' | 'neutral'; color: string }> = {
  OL: { label: 'Secteur', tone: 'ok', color: '#00d4aa' },
  OB: { label: 'Sur batterie', tone: 'warn', color: '#ffb020' },
  LB: { label: 'Batterie faible', tone: 'danger', color: '#ff4d6d' },
  FSD: { label: 'Extinction forcée', tone: 'danger', color: '#ff4d6d' },
  UNKNOWN: { label: 'État inconnu', tone: 'neutral', color: '#7d8a9e' },
}

function worstFlag(status?: string | null): UpsState {
  const flags = (status ?? '').split(/[^A-Za-z]+/).filter(Boolean)
  if (!flags.length) return 'UNKNOWN'
  const worst = flags.reduce((a, b) =>
    (FLAG_RANK[b] ?? UNKNOWN_RANK) > (FLAG_RANK[a] ?? UNKNOWN_RANK) ? b : a,
  )
  return worst in FLAG_RANK ? (worst as UpsState) : 'UNKNOWN'
}

/** Le collecteur laisse passer les drapeaux bénins (HB, CHRG…) : côté écran,
 * tout ce qui n'est pas une alerte s'affiche comme « sur secteur ». */
function displayState(state?: string | null, status?: string | null): UpsState {
  const raw = state && state in FLAG_RANK ? state : worstFlag(status)
  if (raw === 'HB' || raw === 'CHRG' || raw === 'DISCHRG' || raw === 'READY') return 'OL'
  return (raw in STATE_META ? raw : 'UNKNOWN') as UpsState
}

function StateBadge({ state, status }: { state?: UpsState | string | null; status?: string | null }) {
  const resolved = displayState(state, status)
  const meta = STATE_META[resolved] ?? STATE_META.UNKNOWN
  return (
    <Badge tone={meta.tone}>
      {resolved}
      {resolved !== 'UNKNOWN' && <span className="ml-1 opacity-75">{meta.label}</span>}
    </Badge>
  )
}

/** mm:ss (h:mm:ss au-delà de l'heure) pour l'autonomie restante. */
function mmss(seconds?: number | null): string {
  if (seconds == null || !isFinite(seconds) || seconds < 0) return '—'
  const total = Math.round(seconds)
  const h = Math.floor(total / 3600)
  const m = Math.floor((total % 3600) / 60)
  const s = total % 60
  const pad = (v: number) => String(v).padStart(2, '0')
  return h > 0 ? `${h}:${pad(m)}:${pad(s)}` : `${m}:${pad(s)}`
}

/** Jauge en arc 270° : même géométrie que ui.Gauge mais couleur imposée —
 * la santé d'une batterie n'est pas monotone (100 % bon, 10 % critique),
 * le sélecteur de sévérité habituel ne convient donc pas. */
function ArcGauge({
  value,
  label,
  sub,
  color,
  format = (v: number) => `${v.toFixed(0)}%`,
  size = 92,
}: {
  value: number
  label: string
  sub?: string
  color: string
  format?: (v: number) => string
  size?: number
}) {
  const safe = Math.max(0, Math.min(100, isFinite(value) ? value : 0))
  const radius = (size - 12) / 2
  const circumference = Math.PI * radius * 1.5
  const offset = circumference * (1 - safe / 100)
  return (
    <div className="flex flex-col items-center gap-1">
      <div className="relative" style={{ width: size, height: size }}>
        <svg width={size} height={size} className="-rotate-[225deg]">
          <circle
            cx={size / 2}
            cy={size / 2}
            r={radius}
            fill="none"
            stroke="#1a202d"
            strokeWidth="7"
            strokeLinecap="round"
            strokeDasharray={`${circumference} ${Math.PI * radius * 2}`}
          />
          <circle
            cx={size / 2}
            cy={size / 2}
            r={radius}
            fill="none"
            stroke={color}
            strokeWidth="7"
            strokeLinecap="round"
            strokeDasharray={`${circumference} ${Math.PI * radius * 2}`}
            strokeDashoffset={offset}
            style={{ transition: 'stroke-dashoffset 420ms cubic-bezier(0.4,0,0.2,1), stroke 300ms' }}
          />
        </svg>
        <div className="absolute inset-0 flex flex-col items-center justify-center">
          <span className="metric-value text-lg font-semibold leading-none" style={{ color }}>
            {format(safe)}
          </span>
          {sub && <span className="text-[10px] text-ink-500 mt-0.5">{sub}</span>}
        </div>
      </div>
      <span className="metric-label">{label}</span>
    </div>
  )
}

/** Couleur de batterie : basse = mauvais (logique inverse de la sévérité usuelle). */
function chargeColor(charge: number | null | undefined): string {
  if (charge == null || !isFinite(charge)) return '#7d8a9e'
  if (charge <= 20) return '#ff4d6d'
  if (charge <= 50) return '#ffb020'
  return '#00d4aa'
}

/** Couleur de charge électrique : haute = mauvaise (comme la sévérité usuelle). */
function loadColor(load: number | null | undefined): string {
  if (load == null || !isFinite(load)) return '#7d8a9e'
  if (load >= 90) return '#ff4d6d'
  if (load >= 75) return '#ffb020'
  return '#00d4aa'
}

// -------------------------------------------------------------------- page
export function UpsPage() {
  useLive((s) => s.bump)
  const { data, isLoading } = useQuery({
    queryKey: ['ups'],
    queryFn: () => get('/ups/overview'),
    refetchInterval: 20000,
  })
  const servers: any[] = data?.ups ?? []
  const summary = data?.summary

  return (
    <Page>
      <PageHeader
        title="Onduleurs"
        subtitle="Serveurs NUT (Network UPS Tools) : état, batterie et autonomie des onduleurs"
      />

      {isLoading && (
        <div className="panel p-12 grid place-items-center">
          <Spinner size={22} />
        </div>
      )}

      {!isLoading && servers.length === 0 && (
        <div className="panel">
          <Empty
            icon={<BatteryCharging size={38} />}
            title="Aucun serveur NUT enregistré"
            hint="Ajoute un hôte de type « onduleur » (kind ups, port 3493) pointant vers ton serveur NUT — upsd expose l'état des onduleurs en lecture seule. La découverte réseau reconnaît aussi le port 3493."
            action={
              <div className="flex gap-2">
                <Link to="/hosts" className="btn-primary">
                  <Server size={15} />
                  Ajouter un serveur NUT
                </Link>
                <Link to="/discovery" className="btn-ghost">
                  Scanner le réseau
                </Link>
              </div>
            }
          />
        </div>
      )}

      {summary && servers.length > 0 && (
        <div className="grid grid-cols-2 lg:grid-cols-3 xl:grid-cols-6 gap-3 mb-5">
          <StatTile label="Serveurs NUT" value={summary.hosts_total ?? 0} icon={<Server size={20} />} />
          <StatTile
            label="En ligne"
            value={summary.hosts_online ?? 0}
            tone={summary.hosts_offline ? 'warn' : 'ok'}
            sub={`${summary.hosts_offline ?? 0} hors ligne`}
          />
          <StatTile label="Onduleurs" value={summary.devices ?? 0} icon={<BatteryCharging size={20} />} />
          <div className="panel px-4 py-3 flex items-center gap-3">
            <div className="shrink-0 opacity-70">
              <StatusDot status={summary.worst_state === 'OL' ? 'online' : undefined} size={20} />
            </div>
            <div className="min-w-0">
              <div className="metric-label truncate">État global</div>
              <div className="mt-1">
                <StateBadge state={summary.worst_state} />
              </div>
            </div>
          </div>
          <StatTile
            label="Utilisation moyenne"
            value={summary.load_avg != null ? `${num(summary.load_avg, 1)} %` : '—'}
            icon={<Zap size={20} />}
          />
          <StatTile
            label="Batterie moyenne"
            value={summary.charge_avg != null ? `${num(summary.charge_avg, 1)} %` : '—'}
            icon={<BatteryCharging size={20} />}
          />
        </div>
      )}

      <div className="grid grid-cols-1 xl:grid-cols-2 gap-5">
        {servers.map((server) => (
          <NutServerPanel key={server.id} server={server} />
        ))}
      </div>
    </Page>
  )
}

// ------------------------------------------------------ carte serveur NUT
function NutServerPanel({ server }: { server: any }) {
  const collect = server.collect ?? {}
  const info = server.info ?? {}
  const devices: any[] = server.devices ?? []
  const online = (collect.status ?? server.status) === 'online'

  return (
    <div className="space-y-4 h-full flex flex-col">
      <div className="panel p-4">
        <div className="flex flex-wrap items-center gap-3">
          <div className="w-10 h-10 rounded-lg bg-accent/12 border border-accent/25 grid place-items-center shrink-0">
            <BatteryCharging size={19} className="text-accent" />
          </div>
          <div className="min-w-0">
            <div className="flex items-center gap-2 flex-wrap">
              <StatusDot status={collect.status ?? server.status} />
              <h2 className="font-semibold text-mist-100">{server.name}</h2>
              <StateBadge state={info.status} />
              {info.device_count != null && <Badge tone="info">{info.device_count} onduleur(s)</Badge>}
              {!online && <Badge tone="danger">Hors ligne</Badge>}
            </div>
            <p className="text-[12px] text-ink-500 font-mono mt-1">
              {server.address}
              {server.port ? `:${server.port}` : ''}
              {info.server && info.server !== `${server.address}:${server.port}` && ` · ${info.server}`}
              {collect.last_seen && <span className="font-sans"> · dernière mesure {ago(collect.last_seen)}</span>}
            </p>
          </div>
          <div className="flex-1" />
          <div className="flex items-center gap-2 flex-wrap">
            {collect.poll_interval != null && (
              <span className="text-xs text-ink-600 font-mono" title="Intervalle de collecte">
                <Clock size={12} className="inline mr-1 -mt-0.5" />
                {num(collect.poll_interval, 0)} s
              </span>
            )}
            {collect.sample_age_s != null && (
              <Badge tone={collect.fresh ? 'ok' : 'warn'}>
                {collect.fresh ? 'Mesure fraîche' : `Mesure ancienne (${num(collect.sample_age_s, 0)} s)`}
              </Badge>
            )}
            <Link to={`/hosts/${server.id}`} className="btn-ghost">
              Fiche de l'hôte
            </Link>
          </div>
        </div>
        {(server.last_error || collect.last_error) && (
          <p className="text-[12px] text-danger mt-2.5 pt-2.5 border-t border-ink-800">
            {collect.last_error ?? server.last_error}
          </p>
        )}
      </div>

      {devices.length === 0 && (
        <div className="panel">
          <Empty
            icon={<BatteryCharging size={34} />}
            title={online ? 'Aucun onduleur lu sur ce serveur' : 'Serveur NUT injoignable'}
            hint={online ? undefined : server.last_error ?? collect.last_error ?? undefined}
          />
        </div>
      )}

      {devices.length > 0 && (
        <UpsPanel hostId={server.id} sample={server.live ?? {}} devices={devices} collect={collect} />
      )}
    </div>
  )
}

// ------------------------------------------------------ carte par onduleur
/**
 * Une carte par onduleur, réutilisée telle quelle par la fiche hôte
 * (pages/HostDetail.tsx) pour kind === 'ups' — comme SynologyStorage, elle se
 * nourrit seule du sample (devices[] + métriques ups.<nom>.*).
 *
 * Le sample du flux WebSocket (topic metrics.<id>) prime sur celui de
 * l'overview dès qu'il existe : la carte vit au rythme du poller.
 */
export function UpsPanel({
  hostId,
  sample = {},
  devices,
  collect,
}: {
  hostId?: number
  sample?: Record<string, any>
  /** Inventaire vu par l'API overview ; le sample WS l'emporte s'il le porte. */
  devices?: any[]
  collect?: any
}) {
  // Le flux temps réel, s'il a déjà parlé, est plus frais que le poll HTTP.
  const live = useSample(hostId)
  const merged = { ...sample, ...live }

  const allDevices: any[] = merged.devices ?? devices ?? []
  if (allDevices.length === 0) {
    return (
      <div className="panel">
        <Empty icon={<BatteryCharging size={30} />} title="Aucun onduleur détecté sur ce serveur" />
      </div>
    )
  }

  return (
    <div className="grid grid-cols-1 gap-4 flex-1">
      {allDevices.map((device) => (
        <UpsDeviceCard key={device.name} hostId={hostId} device={device} sample={merged} collect={collect} />
      ))}
    </div>
  )
}

/** La carte d'un onduleur : état, jauges, mesures, historique. */
function UpsDeviceCard({
  hostId,
  device: target,
  sample,
  collect,
}: {
  hostId?: number
  device: any
  sample: Record<string, any>
  collect?: any
}) {
  // Valeurs scalaires : clés plates ups.<nom>.<champ> du sample (flux WS et
  // overview.live), avec repli sur le device détaillé de l'overview.
  const values = pickValues(sample, target)

  const state = displayState(target.state, target.status)
  const stateMeta = STATE_META[state] ?? STATE_META.UNKNOWN
  const runtime = values.runtime
  const commAge = commAgeOf(sample, collect)

  return (
    <div className="panel p-4 space-y-3.5 h-full flex flex-col">
      <div className="flex items-center gap-2.5 flex-wrap">
        <BatteryCharging size={17} style={{ color: stateMeta.color }} className="shrink-0" />
        <h3 className="text-sm font-semibold text-mist-100 truncate">{target.name}</h3>
        <StateBadge state={target.state} status={target.status} />
        {runtime != null && (
          <Badge tone={state === 'OL' || state === 'UNKNOWN' ? 'neutral' : state === 'OB' ? 'warn' : 'danger'}>
            Autonomie {mmss(runtime)}
          </Badge>
        )}
        <span className="flex-1" />
        {commAge != null && (
          <span className="text-[11px] text-ink-600 font-mono" title="Uptime de communication — dernière mesure réussie">
            <Clock size={12} className="inline mr-1 -mt-0.5" />
            {commAge < 90 ? `il y a ${Math.round(commAge)} s` : ago(new Date(Date.now() - commAge * 1000))}
          </span>
        )}
      </div>

      {(target.model || target.mfr || target.serial) && (
        <p className="text-[11px] text-ink-600 font-mono truncate">
          {[target.mfr, target.model, target.serial && `n° ${target.serial}`].filter(Boolean).join(' · ')}
        </p>
      )}

      <div className="flex flex-wrap items-center justify-around gap-4">
        <ArcGauge
          value={values.charge ?? 0}
          label="Batterie"
          sub={values.charge_low != null ? `seuil ${num(values.charge_low, 0)} %` : undefined}
          color={chargeColor(values.charge)}
        />
        <ArcGauge value={values.load ?? 0} label="Utilisation" color={loadColor(values.load)} />
        <div className="flex flex-col items-center gap-1">
          <div className="h-[92px] flex items-center">
            <span
              className="metric-value text-2xl"
              style={{ color: runtime == null ? '#7d8a9e' : state === 'OL' ? '#c2ccdb' : stateMeta.color }}
            >
              {mmss(runtime)}
            </span>
          </div>
          <span className="metric-label">Autonomie restante</span>
        </div>
      </div>

      <div className="grid grid-cols-2 sm:grid-cols-3 gap-1.5">
        <Metric label="Tension entrée" value={values.input_voltage != null ? `${num(values.input_voltage, 1)} V` : undefined} />
        <Metric label="Tension sortie" value={values.output_voltage != null ? `${num(values.output_voltage, 1)} V` : undefined} />
        <Metric label="Puissance" value={values.power != null ? `${num(values.power, 1)} W` : undefined} hint="VA / W" />
        <Metric
          label="Température"
          value={values.temperature != null ? `${num(values.temperature, 1)} °C` : undefined}
          icon={<Thermometer size={12} className="inline mr-1 -mt-0.5" />}
        />
        <Metric label="Seuil batterie basse" value={values.charge_low != null ? `${num(values.charge_low, 0)} %` : undefined} />
        <Metric label="Autonomie min." value={values.runtime_low != null ? mmss(values.runtime_low) : undefined} />
      </div>

      {hostId != null && <UpsHistory hostId={hostId} deviceName={target.name} />}
    </div>
  )
}

function Metric({ label, value, icon, hint }: { label: string; value?: string; icon?: React.ReactNode; hint?: string }) {
  return (
    <div className="bg-ink-850 border border-ink-750 rounded-lg px-2.5 py-2">
      <div className="metric-label truncate">
        {icon}
        {label}
      </div>
      <div className={clsx('metric-value text-sm mt-0.5', !value && 'text-ink-600')}>{value ?? '—'}</div>
      {hint && <div className="text-[9px] text-ink-600">{hint}</div>}
    </div>
  )
}

/** Extrait les scalaires d'un onduleur depuis un sample (WS ou overview). */
function pickValues(sample: Record<string, any>, target: any): Record<string, number | null> {
  const keys = [
    'charge', 'charge_low', 'load', 'runtime', 'runtime_low',
    'input_voltage', 'output_voltage', 'power', 'temperature',
  ] as const
  const out: Record<string, number | null> = {}
  for (const key of keys) out[key] = null

  // 1) clés plates ups.<nom>.<champ> du sample (flux WS et overview.live)
  if (target?.name) {
    const prefix = `ups.${target.name}.`
    for (const key of keys) {
      const value = sample[prefix + key]
      if (typeof value === 'number' && isFinite(value)) out[key] = value
    }
  }
  // 2) device détaillé de l'overview (devices[]) — il complète ce que le
  //    flux WS n'a pas encore fourni en clés plates.
  for (const key of keys) {
    if (out[key] == null && typeof target?.[key] === 'number' && isFinite(target[key])) {
      out[key] = target[key]
    }
  }
  return out
}

/** Âge de la dernière mesure réussie (uptime de communication). */
function commAgeOf(sample: Record<string, any>, collect?: any): number | null {
  const ts = sample._ts
  if (typeof ts === 'number' && isFinite(ts)) return Math.max(0, Date.now() / 1000 - ts)
  if (typeof collect?.sample_age_s === 'number') return collect.sample_age_s
  return null
}

// --------------------------------------------------------------- historique
const RANGES = ['1h', '6h', '24h', '7d'] as const

/** Graphe historique charge + batterie : /api/hosts/{id}/metrics. */
function UpsHistory({ hostId, deviceName }: { hostId: number; deviceName: string }) {
  const [range, setRange] = useState<(typeof RANGES)[number]>('6h')
  const loadMetric = `ups.${deviceName}.load`
  const chargeMetric = `ups.${deviceName}.charge`

  const { data, isFetching } = useQuery({
    queryKey: ['ups-history', hostId, deviceName, range],
    queryFn: () =>
      get(
        `/hosts/${hostId}/metrics?metrics=${encodeURIComponent(loadMetric)},${encodeURIComponent(chargeMetric)}&range=${range}&points=300`,
      ),
    refetchInterval: 60000,
    enabled: hostId != null,
  })

  const seriesMap: Record<string, [number, number][]> = data?.series ?? {}
  const hasData = (seriesMap[loadMetric]?.length ?? 0) + (seriesMap[chargeMetric]?.length ?? 0) > 0

  const timestamps = [
    ...new Set([...(seriesMap[loadMetric] ?? []), ...(seriesMap[chargeMetric] ?? [])].map(([t]) => t)),
  ].sort((a, b) => a - b)
  const column = (name: string) => {
    const lookup = new Map<number, number>(seriesMap[name] ?? [])
    return timestamps.map((t) => lookup.get(t) ?? null)
  }
  const chartData = hasData ? ([timestamps, column(loadMetric), column(chargeMetric)] as any) : undefined

  return (
    <div className="pt-1 border-t border-ink-800 flex-1 flex flex-col min-h-0">
      <SectionTitle
        right={
          <span className="flex items-center gap-2">
            {isFetching && <Spinner size={12} className="text-ink-600" />}
            <span className="flex bg-ink-850 border border-ink-750 rounded-lg p-0.5">
              {RANGES.map((value) => (
                <button
                  key={value}
                  onClick={() => setRange(value)}
                  className={clsx(
                    'px-2 py-0.5 rounded-md text-[11px] font-medium transition-colors',
                    range === value ? 'bg-ink-750 text-accent' : 'text-ink-500 hover:text-mist-300',
                  )}
                >
                  {value}
                </button>
              ))}
            </span>
          </span>
        }
      >
        Historique utilisation &amp; batterie
      </SectionTitle>
      {hasData ? (
        <div className="flex-1 min-h-0 flex flex-col justify-end">
          <Chart
            data={chartData}
            height={150}
            yRange={[0, 100]}
            format={(v) => `${v.toFixed(0)}%`}
            specs={[
              { label: 'Utilisation', metric: loadMetric, color: PALETTE[3] },
              { label: 'Batterie', metric: chargeMetric, color: PALETTE[0] },
            ]}
          />
        </div>
      ) : (
        <p className="text-[12px] text-ink-600 py-3 flex-1 flex items-center">
          Pas encore d'historique persisté pour cet onduleur — les métriques ups.* s'accumulent à chaque cycle de collecte.
        </p>
      )}
    </div>
  )
}
