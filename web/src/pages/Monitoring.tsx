import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query'
import clsx from 'clsx'
import {
  Activity, AlertTriangle, Check, Clock, Cpu, Fan, Gauge as GaugeIcon, HardDrive, History,
  Link2, Plus, Power, Save, Settings2, ShieldCheck, Skull, Thermometer, Trash2, Zap,
} from 'lucide-react'
import { useMemo, useState } from 'react'
import type { ReactNode } from 'react'
import { Chart, LiveChart, PALETTE } from '@/components/Chart'
import { Page, PageHeader, SectionTitle } from '@/components/PageHeader'
import {
  Badge, Bar, Empty, Gauge, Spinner, StatTile, StatusDot, Tabs, TagFilter, useLocalState, useToast,
} from '@/components/ui'
import { del, get, patch, post } from '@/lib/api'
import { ago, bitrate, datetime, duration, num, percent, severity } from '@/lib/format'
import { useLive } from '@/lib/live'

type Tab = 'live' | 'compare' | 'sensors' | 'checks' | 'logs' | 'mounts' | 'process'

const RANGES = ['15m', '1h', '6h', '24h', '7d', '30d'] as const

// ------------------------------------------------- santé : helpers partagés
/** Familles de constats du moteur de santé (api/app/health.py). */
const HEALTH_FAMILIES = [
  ['log', 'Journal'],
  ['mount', 'Montages'],
  ['process', 'Processus'],
  ['backup', 'Sauvegardes'],
] as const

const HEALTH_SEVERITIES = ['critical', 'warning', 'info'] as const

const SEV_STYLE: Record<string, { label: string; tone: 'danger' | 'warn' | 'info'; color: string }> = {
  critical: { label: 'critique', tone: 'danger', color: '#ff4d6d' },
  warning: { label: 'avertissement', tone: 'warn', color: '#ffb020' },
  info: { label: 'info', tone: 'info', color: '#3b9dff' },
}

function sevBadge(value?: string) {
  const style = SEV_STYLE[value ?? ''] ?? SEV_STYLE.info
  return <Badge tone={style.tone}>{style.label}</Badge>
}

/** Couleur d'un score 0–100 (100 = sain) : seuils 80 / 50 via severity(). */
function scoreSeverity(score: unknown, warn = 80, crit = 50) {
  const n = typeof score === 'number' && Number.isFinite(score)
    ? Math.max(0, Math.min(100, score))
    : 100
  // severity() classe du plus haut vers le pire (danger si ≥ crit) : on
  // inverse le score pour réutiliser la palette sans dupliquer les seuils.
  return severity(100 - n, 100 - warn, 100 - crit)
}

/** Requête /monitoring/series pour un lot d'hôtes/métriques. */
async function fetchSeries(hostIds: number[], metrics: string[], range = '7d', points = 336) {
  if (hostIds.length === 0 || metrics.length === 0) return null
  const query = [
    `hosts=${hostIds.join(',')}`,
    `metrics=${metrics.map(encodeURIComponent).join(',')}`,
    `range=${range}`,
    `points=${points}`,
  ].join('&')
  return get(`/monitoring/series?${query}`)
}

/** Union des timestamps d'une réponse /series, triée. */
function seriesTimestamps(series: Record<string, any[]>): number[] {
  return [...new Set(Object.values(series).flatMap((pts) => pts.map((p) => p[0] as number)))]
    .sort((a, b) => a - b)
}

/** Aligne une seule série (hostId, metric) — fallback quand le préfixe
 * générique ne renvoie rien. */
function alignSingle(data: any, hostId: number, metric: string,
                     label: string): { data: any; specs: any[] } | null {
  const points: any[] = data?.series?.[`${hostId}:${metric}`] ?? []
  if (points.length === 0) return null
  return {
    data: [points.map((p) => p[0] as number), points.map((p) => p[1] as number)] as any,
    specs: [{ label, color: PALETTE[0], fill: true }],
  }
}

/** Réaligne la réponse /series en données uPlot + specs, série par série. */
function alignSeries(data: any, hostIds: number[], metricPrefix: string,
                     limitPerHost = 6): { data: any; specs: any[] } | null {
  const series: Record<string, any[]> = data?.series ?? {}
  const timestamps = seriesTimestamps(series)
  if (timestamps.length === 0) return null
  const columns: (number | null)[][] = []
  const specs: { label: string; color: string; fill: boolean }[] = []
  for (const hostId of hostIds) {
    const keys = Object.keys(series)
      .filter((key) => key.startsWith(`${hostId}:${metricPrefix}`))
      .slice(0, limitPerHost)
    for (const key of keys) {
      const lookup = new Map<number, number>(series[key] ?? [])
      if (lookup.size === 0) continue
      const hostLabel = data?.hosts?.[hostId] ?? `#${hostId}`
      const suffix = key.slice(`${hostId}:`.length).replace(metricPrefix, '').replace(/^\.?/, '')
      columns.push(timestamps.map((t) => lookup.get(t) ?? null))
      specs.push({
        label: suffix ? `${hostLabel} · ${suffix}` : hostLabel,
        color: PALETTE[(columns.length - 1) % PALETTE.length],
        fill: columns.length === 1,
      })
    }
  }
  if (columns.length === 0) return null
  return { data: [timestamps, ...columns] as any, specs }
}

/** Formatteur adapté à l'unité déclarée dans le catalogue. */
function formatterFor(unit: string) {
  if (unit === '%') return (v: number) => `${v.toFixed(0)} %`
  if (unit === 'B/s') return (v: number) => bitrate(Math.abs(v))
  if (unit === '°C') return (v: number) => `${v.toFixed(1)} °C`
  if (unit === 'W') return (v: number) => `${v.toFixed(0)} W`
  return (v: number) => (Math.abs(v) >= 100 ? v.toFixed(0) : v.toFixed(2))
}

export function MonitoringPage() {
  const [tab, setTab] = useState<Tab>('live')

  return (
    <Page>
      <PageHeader
        title="Monitoring"
        subtitle="Temps réel, comparaison, capteurs, et santé du parc : journal, montages, sauvegardes et processus"
      />
      <div className="mb-4">
        <Tabs<Tab>
          active={tab}
          onChange={setTab}
          tabs={[
            { id: 'live', label: 'Temps réel' },
            { id: 'compare', label: 'Comparer' },
            { id: 'sensors', label: 'Capteurs' },
            { id: 'checks', label: 'Checks' },
            { id: 'logs', label: 'Logs & anomalies' },
            { id: 'mounts', label: 'Montages & backups' },
            { id: 'process', label: 'Processus' },
          ]}
        />
      </div>
      {tab === 'live' && <LiveWall />}
      {tab === 'compare' && <CompareView />}
      {tab === 'sensors' && <SensorsView />}
      {tab === 'checks' && <ChecksView />}
      {tab === 'logs' && <LogsView />}
      {tab === 'mounts' && <MountsView />}
      {tab === 'process' && <ProcessView />}
    </Page>
  )
}

// ------------------------------------------------------------- mur temps réel
const WALL_METRICS = [
  { metric: 'cpu.usage', label: 'Processeur', unit: '%', max: 100, color: PALETTE[0] },
  { metric: 'mem.percent', label: 'Mémoire', unit: '%', max: 100, color: PALETTE[1] },
  { metric: 'net.rx', label: 'Réseau ↓', unit: 'B/s', color: PALETTE[2] },
  { metric: 'disk.read', label: 'Disque ↓', unit: 'B/s', color: PALETTE[5] },
] as const

function LiveWall() {
  const [density, setDensity] = useLocalState<'compact' | 'detailed'>('mba.monDensity', 'compact')
  const [tagFilter, setTagFilter] = useLocalState<string[]>('mba.monTags', [])
  const { data: allHosts = [] } = useQuery({
    queryKey: ['hosts'],
    queryFn: () => get('/hosts'),
    refetchInterval: 30000,
  })
  useLive((s) => s.bump)
  const samples = useLive.getState().samples

  const tags = useMemo(() => {
    const counts = new Map<string, number>()
    for (const host of allHosts) for (const tag of host.tags ?? []) counts.set(tag, (counts.get(tag) ?? 0) + 1)
    return [...counts.entries()]
      .map(([tag, count]) => ({ tag, count }))
      .sort((a, b) => b.count - a.count || a.tag.localeCompare(b.tag))
  }, [allHosts])

  const hosts = tagFilter.length
    ? allHosts.filter((host: any) => tagFilter.some((tag) => (host.tags ?? []).includes(tag)))
    : allHosts
  const online = hosts.filter((h: any) => h.status === 'online')

  if (allHosts.length === 0) {
    return (
      <div className="panel">
        <Empty icon={<Activity size={38} />} title="Aucun hôte supervisé" />
      </div>
    )
  }

  return (
    <div className="space-y-4">
      <div className="flex items-center gap-2">
        <div className="flex bg-ink-850 border border-ink-750 rounded-lg p-0.5">
          {(
            [
              ['compact', 'Compact'],
              ['detailed', 'Détaillé'],
            ] as const
          ).map(([value, label]) => (
            <button
              key={value}
              onClick={() => setDensity(value)}
              className={clsx(
                'px-2.5 py-1 rounded-md text-xs font-medium transition-colors',
                density === value ? 'bg-ink-750 text-accent' : 'text-ink-500 hover:text-mist-300',
              )}
            >
              {label}
            </button>
          ))}
        </div>
        <span className="text-xs text-ink-600">
          {online.length} machine(s) en ligne · flux direct
        </span>
        <TagFilter tags={tags} selected={tagFilter} onChange={setTagFilter} className="ml-auto" />
      </div>

      <div
        className={clsx(
          'grid gap-3',
          density === 'compact'
            ? 'grid-cols-[repeat(auto-fill,minmax(340px,1fr))]'
            : 'grid-cols-1 xl:grid-cols-2',
        )}
      >
        {hosts.map((host: any) => {
          const sample = samples[host.id] ?? {}
          const offline = host.status === 'offline'
          return (
            <div key={host.id} className={clsx('panel p-3.5 space-y-3', offline && 'opacity-60')}>
              <div className="flex items-center gap-2">
                <StatusDot status={host.status} />
                <span className="text-sm font-medium text-mist-100 truncate flex-1">{host.name}</span>
                <Badge>{host.kind}</Badge>
                {sample['temp.cpu'] !== undefined && (
                  <span
                    className="metric-value text-xs"
                    style={{ color: severity(sample['temp.cpu'], 70, 85).color }}
                  >
                    {num(sample['temp.cpu'], 0)}°
                  </span>
                )}
              </div>

              {offline ? (
                <p className="text-xs text-danger py-3 text-center">Hôte injoignable</p>
              ) : (
                <>
                  <div className="grid grid-cols-2 gap-2.5">
                    {(['cpu.usage', 'mem.percent'] as const).map((metric) => (
                      <div key={metric} className="space-y-1">
                        <div className="flex justify-between">
                          <span className="metric-label">{metric === 'cpu.usage' ? 'CPU' : 'RAM'}</span>
                          <span className="metric-value text-[11px]">{percent(sample[metric], 0)}</span>
                        </div>
                        <Bar value={sample[metric] ?? 0} height={3} />
                      </div>
                    ))}
                  </div>

                  <div className={clsx('grid gap-3', density === 'detailed' ? 'grid-cols-2' : 'grid-cols-1')}>
                    {WALL_METRICS.slice(0, density === 'detailed' ? 4 : 1).map((spec) => (
                      <div key={spec.metric}>
                        {density === 'detailed' && (
                          <div className="metric-label mb-0.5">{spec.label}</div>
                        )}
                        <LiveChart
                          hostId={host.id}
                          height={density === 'detailed' ? 90 : 64}
                          showLegend={false}
                          showAxes={density === 'detailed'}
                          format={formatterFor(spec.unit)}
                          yRange={'max' in spec && spec.max ? [0, spec.max] : undefined}
                          specs={[{ label: spec.label, metric: spec.metric, color: spec.color }]}
                        />
                      </div>
                    ))}
                  </div>
                </>
              )}
            </div>
          )
        })}
      </div>
    </div>
  )
}

// ------------------------------------------------------------------ comparer
function CompareView() {
  const [selectedHosts, setSelectedHosts] = useLocalState<number[]>('mba.cmpHosts', [])
  const [selectedMetrics, setSelectedMetrics] = useLocalState<string[]>('mba.cmpMetrics', [
    'cpu.usage',
    'mem.percent',
  ])
  const [range, setRange] = useState<(typeof RANGES)[number]>('6h')

  const { data: catalog } = useQuery({ queryKey: ['mon-catalog'], queryFn: () => get('/monitoring/catalog') })
  const hosts = catalog?.hosts ?? []

  // À défaut de choix explicite, on compare tout ce qui est en ligne.
  const activeHosts = selectedHosts.length ? selectedHosts : hosts.map((h: any) => h.id)

  const { data, isFetching } = useQuery({
    queryKey: ['mon-series', activeHosts, selectedMetrics, range],
    queryFn: () =>
      get(
        `/monitoring/series?hosts=${activeHosts.join(',')}&metrics=${selectedMetrics.join(',')}&range=${range}&points=400`,
      ),
    enabled: activeHosts.length > 0 && selectedMetrics.length > 0,
    refetchInterval: 60000,
  })

  const charts = useMemo(() => {
    if (!data) return []
    return selectedMetrics.map((metric) => {
      const entry = (catalog?.catalog ?? []).find((c: any) => c.metric === metric)
      const perHost = activeHosts
        .map((hostId: number) => ({
          hostId,
          name: data.hosts?.[hostId] ?? `#${hostId}`,
          points: data.series?.[`${hostId}:${metric}`] ?? [],
        }))
        .filter((s: any) => s.points.length > 0)

      const timestamps = [...new Set(perHost.flatMap((s: any) => s.points.map((p: any) => p[0])))].sort(
        (a, b) => (a as number) - (b as number),
      ) as number[]

      const columns = perHost.map((s: any) => {
        const lookup = new Map<number, number>(s.points)
        return timestamps.map((t) => lookup.get(t) ?? null)
      })

      return {
        metric,
        label: entry?.label ?? metric,
        unit: entry?.unit ?? '',
        max: entry?.max,
        data: [timestamps, ...columns] as any,
        specs: perHost.map((s: any, index: number) => ({
          label: s.name,
          color: PALETTE[index % PALETTE.length],
          fill: perHost.length === 1,
        })),
      }
    })
  }, [data, selectedMetrics, activeHosts, catalog])

  const toggleHost = (id: number) =>
    setSelectedHosts(
      selectedHosts.includes(id) ? selectedHosts.filter((h) => h !== id) : [...selectedHosts, id],
    )

  const hostTags = useMemo(() => {
    const counts = new Map<string, number>()
    for (const host of hosts) for (const tag of host.tags ?? []) counts.set(tag, (counts.get(tag) ?? 0) + 1)
    return [...counts.entries()]
      .map(([tag, count]) => ({ tag, count }))
      .sort((a, b) => b.count - a.count || a.tag.localeCompare(b.tag))
  }, [hosts])

  /** Recliquer sur la même étiquette remet la sélection à zéro (= tout comparer). */
  const selectByTag = (tag: string) => {
    const ids = hosts.filter((h: any) => (h.tags ?? []).includes(tag)).map((h: any) => h.id)
    const already =
      ids.length === selectedHosts.length && ids.every((id: number) => selectedHosts.includes(id))
    setSelectedHosts(already ? [] : ids)
  }
  const toggleMetric = (metric: string) =>
    setSelectedMetrics(
      selectedMetrics.includes(metric)
        ? selectedMetrics.filter((m) => m !== metric)
        : [...selectedMetrics, metric],
    )

  return (
    <div className="space-y-4">
      <div className="panel p-4 space-y-3">
        {/* Comparer « toute la prod » d'un clic plutôt que machine par machine. */}
        {hostTags.length > 0 && (
          <div className="space-y-1.5">
            <label>Sélectionner par étiquette</label>
            <div className="flex flex-wrap gap-1.5">
              {hostTags.map((entry) => (
                <button
                  key={entry.tag}
                  onClick={() => selectByTag(entry.tag)}
                  className="chip border-ink-700 bg-ink-850 text-mist-400 hover:text-accent hover:border-accent/30 transition-colors"
                >
                  {entry.tag}
                  <span className="text-ink-500 ml-0.5">{entry.count}</span>
                </button>
              ))}
            </div>
          </div>
        )}

        <div className="space-y-1.5">
          <label>Machines</label>
          <div className="flex flex-wrap gap-1.5">
            {hosts.map((host: any) => {
              const active = selectedHosts.includes(host.id) || selectedHosts.length === 0
              return (
                <button
                  key={host.id}
                  onClick={() => toggleHost(host.id)}
                  className={clsx(
                    'chip transition-colors flex items-center gap-1.5',
                    selectedHosts.includes(host.id)
                      ? 'border-accent/40 bg-accent/10 text-accent'
                      : 'border-ink-700 bg-ink-850 text-mist-400 hover:text-mist-200',
                  )}
                  title={`${host.metrics.length} métriques disponibles`}
                >
                  <StatusDot status={host.status} size={5} />
                  {host.name}
                  {selectedHosts.includes(host.id) && <Check size={11} />}
                </button>
              )
            })}
            {selectedHosts.length > 0 && (
              <button
                className="chip border-ink-700 bg-ink-850 text-mist-400 hover:text-danger"
                onClick={() => setSelectedHosts([])}
              >
                Tout
              </button>
            )}
          </div>
          {selectedHosts.length === 0 && (
            <p className="text-[11px] text-ink-600">Aucune sélection : toutes les machines sont comparées.</p>
          )}
        </div>

        <div className="space-y-1.5">
          <label>Métriques</label>
          <div className="flex flex-wrap gap-1.5">
            {(catalog?.catalog ?? []).map((entry: any) => (
              <button
                key={entry.metric}
                onClick={() => toggleMetric(entry.metric)}
                className={clsx(
                  'chip transition-colors',
                  selectedMetrics.includes(entry.metric)
                    ? 'border-accent/40 bg-accent/10 text-accent'
                    : 'border-ink-700 bg-ink-850 text-mist-400 hover:text-mist-200',
                )}
              >
                {entry.label}
                {entry.unit && <span className="text-ink-500 ml-0.5">{entry.unit}</span>}
              </button>
            ))}
          </div>
        </div>

        <div className="flex items-center gap-2">
          <div className="flex bg-ink-850 border border-ink-750 rounded-lg p-0.5">
            {RANGES.map((value) => (
              <button
                key={value}
                onClick={() => setRange(value)}
                className={clsx(
                  'px-2.5 py-1 rounded-md text-xs font-medium transition-colors',
                  range === value ? 'bg-ink-750 text-accent' : 'text-ink-500 hover:text-mist-300',
                )}
              >
                {value}
              </button>
            ))}
          </div>
          {isFetching && <Spinner size={14} className="text-ink-500" />}
          {data?.bucket && <span className="text-xs text-ink-600">résolution {data.bucket} s</span>}
        </div>
      </div>

      {selectedMetrics.length === 0 && (
        <div className="panel">
          <Empty icon={<GaugeIcon size={34} />} title="Choisis au moins une métrique" />
        </div>
      )}

      <div className="grid grid-cols-1 xl:grid-cols-2 gap-4">
        {charts.map((chart) => (
          <div key={chart.metric} className="panel p-4">
            <div className="flex items-baseline justify-between mb-1">
              <h3 className="text-sm font-semibold text-mist-200">{chart.label}</h3>
              <span className="text-[10px] text-ink-600 font-mono">{chart.unit}</span>
            </div>
            {chart.specs.length === 0 ? (
              <p className="text-xs text-ink-600 py-8 text-center">Pas de données sur cette période.</p>
            ) : (
              <Chart
                height={200}
                data={chart.data}
                specs={chart.specs}
                format={formatterFor(chart.unit)}
                yRange={chart.max ? [0, chart.max] : undefined}
              />
            )}
          </div>
        ))}
      </div>
    </div>
  )
}

// ------------------------------------------------------------------ capteurs
function SensorsView() {
  const [kindFilter, setKindFilter] = useState<'all' | 'temperature' | 'fan' | 'power'>('all')
  const [selected, setSelected] = useState<{ hostId: number; metric: string; label: string } | null>(null)
  useLive((s) => s.bump)

  const { data, isLoading } = useQuery({
    queryKey: ['sensors'],
    queryFn: () => get('/monitoring/sensors'),
    refetchInterval: 10000,
  })

  const readings = (data?.readings ?? []).filter(
    (r: any) => kindFilter === 'all' || r.kind === kindFilter,
  )
  const summary = data?.summary ?? {}

  const byHost = useMemo(() => {
    const map = new Map<string, any[]>()
    for (const reading of readings) {
      map.set(reading.host_name, [...(map.get(reading.host_name) ?? []), reading])
    }
    return [...map.entries()]
  }, [readings])

  if (isLoading) {
    return (
      <div className="panel p-12 grid place-items-center">
        <Spinner size={22} />
      </div>
    )
  }

  if ((data?.readings ?? []).length === 0) {
    return (
      <div className="panel">
        <Empty
          icon={<Thermometer size={38} />}
          title="Aucun capteur relevé"
          hint="Les températures sont lues via /sys (thermal_zone, hwmon), SMART sur les disques, l'API DSM sur les NAS et le BMC sur les serveurs équipés d'IPMI."
        />
      </div>
    )
  }

  return (
    <div className="space-y-4">
      <div className="grid grid-cols-2 lg:grid-cols-4 gap-3">
        <StatTile
          label="Point le plus chaud"
          value={summary.hottest ? `${num(summary.hottest.value, 0)} °C` : '—'}
          sub={summary.hottest ? `${summary.hottest.label} · ${summary.hottest.host_name}` : undefined}
          tone={
            (summary.hottest?.value ?? 0) >= 85 ? 'danger' : (summary.hottest?.value ?? 0) >= 70 ? 'warn' : 'ok'
          }
          icon={<Thermometer size={20} />}
        />
        <StatTile
          label="Sondes thermiques"
          value={summary.temperatures ?? 0}
          sub={summary.critical ? `${summary.critical} en alerte` : 'toutes nominales'}
          tone={summary.critical ? 'danger' : summary.warning ? 'warn' : 'ok'}
          icon={<GaugeIcon size={20} />}
        />
        <StatTile label="Ventilateurs" value={summary.fans ?? 0} icon={<Fan size={20} />} />
        <StatTile
          label="Consommation"
          value={summary.power_total ? `${summary.power_total} W` : '—'}
          sub="capteurs de puissance"
          icon={<Zap size={20} />}
        />
      </div>

      <div className="flex flex-wrap gap-1.5">
        {(
          [
            ['all', 'Tous'],
            ['temperature', 'Températures'],
            ['fan', 'Ventilateurs'],
            ['power', 'Puissance'],
          ] as const
        ).map(([value, label]) => (
          <button
            key={value}
            onClick={() => setKindFilter(value)}
            className={clsx(
              'chip transition-colors',
              kindFilter === value
                ? 'border-accent/40 bg-accent/10 text-accent'
                : 'border-ink-700 bg-ink-850 text-mist-400 hover:text-mist-200',
            )}
          >
            {label}
          </button>
        ))}
      </div>

      {byHost.map(([hostName, items]) => (
        <section key={hostName}>
          <SectionTitle right={<span className="text-xs text-ink-500">{items.length} capteurs</span>}>
            {hostName}
          </SectionTitle>
          <div className="grid gap-2 grid-cols-[repeat(auto-fill,minmax(190px,1fr))]">
            {items.map((reading: any) => (
              <button
                key={reading.metric}
                onClick={() =>
                  setSelected({ hostId: reading.host_id, metric: reading.metric, label: reading.label })
                }
                className={clsx(
                  'panel panel-hover p-3 text-left space-y-2',
                  reading.critical && 'border-danger/40',
                  reading.warning && 'border-warn/30',
                )}
              >
                <div className="flex items-center gap-1.5">
                  {reading.kind === 'temperature' && <Thermometer size={12} className="text-ink-500" />}
                  {reading.kind === 'fan' && <Fan size={12} className="text-ink-500" />}
                  {reading.kind === 'power' && <Zap size={12} className="text-ink-500" />}
                  <span className="metric-label truncate flex-1">{reading.label}</span>
                </div>
                <div
                  className="metric-value text-xl"
                  style={{
                    color:
                      reading.kind === 'temperature'
                        ? severity(reading.value, 70, 85).color
                        : '#c2ccdb',
                  }}
                >
                  {reading.kind === 'temperature'
                    ? `${num(reading.value, 1)} °C`
                    : reading.kind === 'fan'
                      ? `${num(reading.value, 0)} rpm`
                      : `${num(reading.value, 1)} W`}
                </div>
                {reading.kind === 'temperature' && (
                  <Bar value={Math.min(100, (reading.value / 100) * 100)} height={3} warn={70} crit={85} />
                )}
              </button>
            ))}
          </div>
        </section>
      ))}

      {selected && (
        <div className="panel p-4">
          <SectionTitle
            right={
              <button className="btn-icon" onClick={() => setSelected(null)}>
                ✕
              </button>
            }
          >
            {selected.label} — évolution
          </SectionTitle>
          <LiveChart
            hostId={selected.hostId}
            height={200}
            window={600}
            format={(v) => v.toFixed(1)}
            specs={[{ label: selected.label, metric: selected.metric, color: PALETTE[4] }]}
          />
        </div>
      )}
    </div>
  )
}

// ---------------------------------------------------- logs & anomalies
type FindingFilters = {
  host: number | null
  family: string | null
  severity: string | null
  active: boolean
  days: number
}

const FINDING_DAYS = [1, 7, 30, 90, 180] as const

function filterChip(active: boolean, onClick: () => void, children: ReactNode, key?: string) {
  return (
    <button
      key={key}
      onClick={onClick}
      className={clsx(
        'chip transition-colors',
        active
          ? 'border-accent/40 bg-accent/10 text-accent'
          : 'border-ink-700 bg-ink-850 text-mist-400 hover:text-mist-200',
      )}
    >
      {children}
    </button>
  )
}

// ------------------------------------------------------------------ checks
/** Badges d'état d'un check, palette Nagios. */
const CHECK_STATES: Record<string, { label: string; tone: 'ok' | 'warn' | 'danger' | 'neutral' }> = {
  ok: { label: 'OK', tone: 'ok' },
  warning: { label: 'WARN', tone: 'warn' },
  critical: { label: 'CRIT', tone: 'danger' },
  unknown: { label: 'UNKN', tone: 'neutral' },
}

const CHECK_FAMILIES = [
  ['mount', 'Montages'], ['process', 'Processus'], ['backup', 'Sauvegardes'],
  ['log', 'Journal'], ['service', 'Services'], ['disk', 'Disques'],
  ['network', 'Réseau'], ['material', 'Matériel'], ['ups', 'Onduleurs'], ['custom', 'Perso'],
] as const

function checkStateBadge(state?: string) {
  const entry = CHECK_STATES[state ?? ''] ?? CHECK_STATES.unknown
  return <Badge tone={entry.tone}>{entry.label}</Badge>
}

interface CheckDraft {
  name: string
  command: string
  host_mode: 'all' | 'hosts'
  host_ids: number[]
  interval_s: number
  timeout_s: number
  warn_pattern: string
  crit_pattern: string
  notify: boolean
  enabled: boolean
}

const EMPTY_DRAFT: CheckDraft = {
  name: '', command: '', host_mode: 'all', host_ids: [], interval_s: 60, timeout_s: 10,
  warn_pattern: '', crit_pattern: '', notify: true, enabled: true,
}

function ChecksView() {
  const [editing, setEditing] = useState<any | null>(null) // check existant
  const [creating, setCreating] = useState(false)
  const [detailId, setDetailId] = useState<number | null>(null)
  const queryClient = useQueryClient()
  const toast = useToast()

  const { data, isLoading } = useQuery({
    queryKey: ['checks'],
    queryFn: () => get('/checks'),
    refetchInterval: 15000,
  })
  const { data: hosts = [] } = useQuery({
    queryKey: ['hosts'],
    queryFn: () => get('/hosts'),
    refetchInterval: 30000,
  })

  const runCheck = useMutation({
    mutationFn: (id: number) => post(`/checks/${id}/run`),
    onSuccess: () => {
      queryClient.invalidateQueries({ queryKey: ['checks'] })
      toast('Check exécuté.', 'ok')
    },
    onError: (error: any) => toast(error?.message ?? 'Exécution impossible', 'danger'),
  })
  const ackCheck = useMutation({
    mutationFn: ({ id, result_key }: { id: number; result_key?: string }) =>
      post(`/checks/${id}/ack`, result_key ? { result_key } : undefined),
    onSuccess: () => toast('Check acquitté (1 h de silence).', 'ok'),
    onError: (error: any) => toast(error?.message ?? 'Acquittement impossible', 'danger'),
  })
  const toggleCheck = useMutation({
    mutationFn: ({ id, enabled }: { id: number; enabled: boolean }) =>
      patch(`/checks/${id}`, { enabled }),
    onSuccess: () => queryClient.invalidateQueries({ queryKey: ['checks'] }),
    onError: (error: any) => toast(error?.message ?? 'Modification impossible', 'danger'),
  })
  const deleteCheck = useMutation({
    mutationFn: (id: number) => del(`/checks/${id}`),
    onSuccess: () => {
      queryClient.invalidateQueries({ queryKey: ['checks'] })
      setEditing(null)
      toast('Check supprimé.', 'ok')
    },
    onError: (error: any) => toast(error?.message ?? 'Suppression impossible', 'danger'),
  })

  const checks: any[] = data?.checks ?? []
  const summary = data?.summary ?? { ok: 0, warning: 0, critical: 0, unknown: 0 }
  const detail = detailId != null ? checks.find((c) => c.id === detailId) ?? null : null

  return (
    <div className="space-y-4">
      {/* bandeau résumé façon Nagios */}
      <div className="grid grid-cols-2 lg:grid-cols-5 gap-3">
        <StatTile label="OK" value={num(summary.ok ?? 0)}
          tone={summary.critical ? undefined : 'ok'} icon={<Check size={20} />} />
        <StatTile label="WARNING" value={num(summary.warning ?? 0)}
          tone={(summary.warning ?? 0) > 0 ? 'warn' : 'ok'} icon={<AlertTriangle size={20} />} />
        <StatTile label="CRITICAL" value={num(summary.critical ?? 0)}
          tone={(summary.critical ?? 0) > 0 ? 'danger' : 'ok'} icon={<ShieldCheck size={20} />} />
        <StatTile label="UNKNOWN" value={num(summary.unknown ?? 0)}
          icon={<History size={20} />} />
        <StatTile label="Checks" value={num(checks.length)}
          sub={`${checks.filter((c) => c.kind === 'builtin').length} intégrés · ${checks.filter((c) => c.kind === 'custom').length} perso`}
          icon={<Activity size={20} />} />
      </div>

      <div className="flex items-center gap-2">
        <span className="text-xs text-ink-600">Famille</span>
        <div className="flex flex-wrap gap-1.5">
          {CHECK_FAMILIES.filter(([value]) => checks.some((c) => c.family === value)).map(
            ([value, label]) => (
              <span key={value} className="chip border-ink-700 bg-ink-850 text-mist-400">
                {label} <span className="text-ink-500">{checks.filter((c) => c.family === value).length}</span>
              </span>
            ))}
        </div>
        <button className="btn-primary ml-auto flex items-center gap-1.5" onClick={() => setCreating(true)}>
          <Plus size={14} /> Nouveau check
        </button>
      </div>

      {isLoading ? (
        <div className="panel p-12 grid place-items-center"><Spinner size={22} /></div>
      ) : checks.length === 0 ? (
        <div className="panel">
          <Empty
            icon={<Check size={38} />}
            title="Aucun check"
            hint="Les checks intégrés (montages, processus, sauvegardes, journal…) sont créés au démarrage de l'API."
          />
        </div>
      ) : (
        <div className="panel overflow-x-auto">
          <table className="w-full text-xs">
            <thead>
              <tr className="text-left text-ink-600 border-b border-ink-750">
                <th className="px-3 py-2">État</th>
                <th className="px-3 py-2">Check</th>
                <th className="px-3 py-2">Hôte(s)</th>
                <th className="px-3 py-2">Dernier résultat</th>
                <th className="px-3 py-2">Durée</th>
                <th className="px-3 py-2 text-right">Actions</th>
              </tr>
            </thead>
            <tbody>
              {checks.map((check) => {
                const worst = check.results?.[0]
                return (
                  <tr key={check.id}
                    className={clsx('border-b border-ink-800/60 hover:bg-ink-850/40',
                      !check.enabled && 'opacity-50')}>
                    <td className="px-3 py-2">{checkStateBadge(check.state)}</td>
                    <td className="px-3 py-2">
                      <button className="text-left hover:text-accent" onClick={() => setDetailId(check.id)}>
                        <span className="font-medium text-mist-100">{check.name}</span>
                      </button>
                      <div className="flex items-center gap-1.5 mt-0.5">
                        <Badge>{CHECK_FAMILIES.find(([f]) => f === check.family)?.[1] ?? check.family}</Badge>
                        {check.kind === 'builtin'
                          ? <Badge tone="info">intégré</Badge>
                          : <Badge tone="violet">perso</Badge>}
                        <span className="text-[10px] text-ink-600">toutes les {check.interval_s} s</span>
                      </div>
                    </td>
                    <td className="px-3 py-2 text-ink-500">
                      {check.host_mode === 'all' && check.kind === 'custom'
                        ? 'tout le parc'
                        : (check.results ?? []).map((r: any) => r.host_name ?? '—').join(', ') || '—'}
                    </td>
                    <td className="px-3 py-2 max-w-[320px]">
                      <div className="truncate" title={worst?.output}>{worst?.output ?? 'pas encore exécuté'}</div>
                      <div className="text-[10px] text-ink-600">
                        {worst?.time ? `il y a ${ago(worst.time)}` : '—'}
                      </div>
                    </td>
                    <td className="px-3 py-2 text-ink-500">
                      {worst?.duration_ms != null ? `${num(worst.duration_ms / 1000, 1)} s` : '—'}
                    </td>
                    <td className="px-3 py-2 text-right whitespace-nowrap">
                      <button className="btn-icon" title="Exécuter maintenant"
                        onClick={() => runCheck.mutate(check.id)}><Activity size={13} /></button>
                      {(check.state === 'warning' || check.state === 'critical') && (
                        <button className="btn-icon" title="Acquitter (1 h)"
                          onClick={() => ackCheck.mutate({ id: check.id })}>
                          <AlertTriangle size={13} />
                        </button>
                      )}
                      {check.kind === 'builtin' ? (
                        <button className="btn-icon" title={check.enabled ? 'Désactiver' : 'Activer'}
                          onClick={() => toggleCheck.mutate({ id: check.id, enabled: !check.enabled })}>
                          <Power size={13} />
                        </button>
                      ) : (
                        <>
                          <button className="btn-icon" title="Éditer"
                            onClick={() => setEditing(check)}><Settings2 size={13} /></button>
                          <button className="btn-icon" title="Supprimer"
                            onClick={() => deleteCheck.mutate(check.id)}><Trash2 size={13} /></button>
                        </>
                      )}
                    </td>
                  </tr>
                )
              })}
            </tbody>
          </table>
        </div>
      )}

      {/* détail d'un check : historique 24 h */}
      {detail && (
        <CheckDetailModal check={detail} onClose={() => setDetailId(null)} />
      )}

      {(creating || editing) && (
        <CheckEditorModal
          check={editing}
          hosts={hosts}
          onClose={() => { setCreating(false); setEditing(null) }}
          onSaved={() => {
            queryClient.invalidateQueries({ queryKey: ['checks'] })
            setCreating(false)
            setEditing(null)
          }}
        />
      )}
    </div>
  )
}

/** Détail : historique 24 h du check (bandes colorées par état, par cible). */
function CheckDetailModal({ check, onClose }: { check: any; onClose: () => void }) {
  const { data } = useQuery({
    queryKey: ['check-history', check.id],
    queryFn: () => get(`/checks/${check.id}/history?range=24h`),
    refetchInterval: 30000,
  })
  const history: any[] = data?.history ?? []
  const byKey = useMemo(() => {
    const map = new Map<string, any[]>()
    for (const row of history) map.set(row.result_key, [...(map.get(row.result_key) ?? []), row])
    return [...map.entries()].slice(0, 8)
  }, [history])
  const colors: Record<string, string> = {
    ok: '#43d17c', warning: '#ffb020', critical: '#ff4d6d', unknown: '#5b677a',
  }

  return (
    <div className="fixed inset-0 z-50 grid place-items-center bg-black/60 p-4" onClick={onClose}>
      <div className="panel p-5 w-full max-w-2xl space-y-3 max-h-[85vh] overflow-y-auto"
        onClick={(e) => e.stopPropagation()}>
        <SectionTitle right={<button className="btn-icon" onClick={onClose} aria-label="Fermer">✕</button>}>
          {check.name}
        </SectionTitle>
        <div className="flex items-center gap-2 flex-wrap">
          {checkStateBadge(check.state)}
          <Badge>{check.kind === 'builtin' ? 'intégré' : 'perso'}</Badge>
          <span className="text-[11px] text-ink-500">
            intervalle {check.interval_s} s · timeout {check.timeout_s} s
          </span>
        </div>
        {check.kind === 'custom' && (
          <code className="block text-[11px] bg-ink-900 rounded-lg px-3 py-2 font-mono text-mist-300 break-all">
            {check.command}
          </code>
        )}
        {byKey.length === 0 ? (
          <p className="text-xs text-ink-600 py-4 text-center">Pas encore d'historique sur 24 h.</p>
        ) : byKey.map(([key, rows]) => (
          <div key={key} className="space-y-1">
            <div className="text-[11px] text-ink-600">{key}</div>
            <div className="flex gap-0.5 h-4 rounded overflow-hidden">
              {rows.map((row, index) => (
                <div key={index}
                  className="flex-1 min-w-[3px]"
                  title={`${datetime(row.t * 1000)} — ${row.state}`}
                  style={{ background: colors[row.state] ?? colors.unknown }} />
              ))}
            </div>
          </div>
        ))}
        <div className="space-y-1">
          {(check.results ?? []).slice(0, 6).map((r: any) => (
            <div key={r.result_key} className="flex items-center gap-2 text-[11px] px-3 py-1.5 rounded-lg bg-ink-850/60">
              {checkStateBadge(r.state)}
              <span className="text-mist-300">{r.host_name ?? 'global'}</span>
              <span className="text-ink-600 truncate flex-1" title={r.output}>{r.output}</span>
              <span className="text-ink-500 shrink-0">{r.time ? ago(r.time) : ''}</span>
            </div>
          ))}
        </div>
      </div>
    </div>
  )
}

/** Création / édition d'un check personnalisé, avec aperçu avant enregistrement. */
function CheckEditorModal({ check, hosts, onClose, onSaved }: {
  check: any | null
  hosts: any[]
  onClose: () => void
  onSaved: () => void
}) {
  const isEdit = !!check
  const [draft, setDraft] = useState<CheckDraft>(isEdit ? {
    name: check.name, command: check.command ?? '', host_mode: check.host_mode ?? 'all',
    host_ids: check.host_ids ?? [], interval_s: check.interval_s, timeout_s: check.timeout_s,
    warn_pattern: check.warn_pattern ?? '', crit_pattern: check.crit_pattern ?? '',
    notify: check.notify ?? true, enabled: check.enabled ?? true,
  } : EMPTY_DRAFT)
  const [preview, setPreview] = useState<any | null>(null)
  const [previewing, setPreviewing] = useState(false)
  const toast = useToast()

  const save = async () => {
    if (!draft.name.trim() || !draft.command.trim()) {
      toast('Nom et commande requis.', 'danger')
      return
    }
    try {
      if (isEdit) {
        await patch(`/checks/${check.id}`, draft)
      } else {
        await post('/checks', draft)
      }
      onSaved()
    } catch (error: any) {
      toast(error?.message ?? 'Enregistrement impossible', 'danger')
    }
  }

  const runPreview = async () => {
    setPreviewing(true)
    try {
      const result = await post('/checks/preview', {
        command: draft.command, timeout_s: draft.timeout_s,
        warn_pattern: draft.warn_pattern || undefined,
        crit_pattern: draft.crit_pattern || undefined,
        host_id: draft.host_ids[0] ?? hosts[0]?.id,
      })
      setPreview(result)
    } catch (error: any) {
      toast(error?.message ?? 'Aperçu impossible', 'danger')
    } finally {
      setPreviewing(false)
    }
  }

  const field = (label: string, node: ReactNode) => (
    <label className="block space-y-1">
      <span className="text-[11px] text-ink-500">{label}</span>
      {node}
    </label>
  )

  return (
    <div className="fixed inset-0 z-50 grid place-items-center bg-black/60 p-4" onClick={onClose}>
      <div className="panel p-5 w-full max-w-3xl space-y-3 max-h-[90vh] overflow-y-auto"
        onClick={(e) => e.stopPropagation()}>
        <SectionTitle right={<button className="btn-icon" onClick={onClose} aria-label="Fermer">✕</button>}>
          {isEdit ? `Éditer « ${check.name} »` : 'Nouveau check personnalisé'}
        </SectionTitle>

        <div className="grid sm:grid-cols-2 gap-3">
          {field('Nom', <input className="input w-full" value={draft.name}
            onChange={(e) => setDraft({ ...draft, name: e.target.value })}
            placeholder="NFS media joignable" />)}
          {field('Commande SSH (exit 0 = OK · 1 = WARN · 2 = CRIT)',
            <input className="input w-full font-mono text-xs" value={draft.command}
              onChange={(e) => setDraft({ ...draft, command: e.target.value })}
              placeholder="timeout 3 ls /mnt/media && echo OK" />)}
        </div>

        <div className="grid sm:grid-cols-3 gap-3">
          {field('Fréquence (s)', <input type="number" min={10} max={3600} className="input w-full"
            value={draft.interval_s}
            onChange={(e) => setDraft({ ...draft, interval_s: Number(e.target.value) })} />)}
          {field('Timeout (s)', <input type="number" min={1} max={60} className="input w-full"
            value={draft.timeout_s}
            onChange={(e) => setDraft({ ...draft, timeout_s: Number(e.target.value) })} />)}
          {field('Notifications', (
            <select className="input w-full" value={draft.notify ? '1' : '0'}
              onChange={(e) => setDraft({ ...draft, notify: e.target.value === '1' })}>
              <option value="1">sur transition d'état</option>
              <option value="0">jamais</option>
            </select>
          ))}
        </div>

        <div className="grid sm:grid-cols-2 gap-3">
          {field('Regex → WARNING (optionnel)', <input className="input w-full font-mono text-xs"
            value={draft.warn_pattern}
            onChange={(e) => setDraft({ ...draft, warn_pattern: e.target.value })}
            placeholder="stale|timeout" />)}
          {field('Regex → CRITICAL (optionnel)', <input className="input w-full font-mono text-xs"
            value={draft.crit_pattern}
            onChange={(e) => setDraft({ ...draft, crit_pattern: e.target.value })}
            placeholder="FAILED|unreachable" />)}
        </div>

        <div className="space-y-1.5">
          <span className="text-[11px] text-ink-500">Cibles</span>
          <div className="flex items-center gap-2">
            <button
              className={clsx('chip', draft.host_mode === 'all'
                ? 'border-accent/40 bg-accent/10 text-accent'
                : 'border-ink-700 bg-ink-850 text-mist-400')}
              onClick={() => setDraft({ ...draft, host_mode: 'all', host_ids: [] })}>
              tout le parc
            </button>
            <button
              className={clsx('chip', draft.host_mode === 'hosts'
                ? 'border-accent/40 bg-accent/10 text-accent'
                : 'border-ink-700 bg-ink-850 text-mist-400')}
              onClick={() => setDraft({ ...draft, host_mode: 'hosts' })}>
              sélection
            </button>
          </div>
          {draft.host_mode === 'hosts' && (
            <div className="flex flex-wrap gap-1.5">
              {hosts.map((h: any) => (
                <button key={h.id}
                  className={clsx('chip',
                    draft.host_ids.includes(h.id)
                      ? 'border-accent/40 bg-accent/10 text-accent'
                      : 'border-ink-700 bg-ink-850 text-mist-400')}
                  onClick={() => setDraft({
                    ...draft,
                    host_ids: draft.host_ids.includes(h.id)
                      ? draft.host_ids.filter((id) => id !== h.id)
                      : [...draft.host_ids, h.id],
                  })}>
                  {h.name}
                </button>
              ))}
            </div>
          )}
        </div>

        <div className="panel p-3 space-y-2 bg-ink-900/60">
          <div className="flex items-center gap-2">
            <span className="text-[11px] text-ink-500 flex-1">Aperçu (exécution test)</span>
            <button className="btn-secondary text-xs" disabled={!draft.command || previewing}
              onClick={runPreview}>
              {previewing ? 'Exécution…' : 'Tester'}
            </button>
          </div>
          {preview && (
            <div className="text-[11px] space-y-1">
              <div className="flex items-center gap-2">
                {checkStateBadge(preview.state)}
                <span className="text-ink-500">exit {preview.exit_code}</span>
              </div>
              <pre className="text-[10px] font-mono text-mist-400 whitespace-pre-wrap max-h-32 overflow-y-auto">
                {preview.output || '(sortie vide)'}
              </pre>
            </div>
          )}
        </div>

        <div className="flex gap-2 justify-end">
          <button className="btn-secondary" onClick={onClose}>Annuler</button>
          <button className="btn-primary" onClick={save}>
            {isEdit ? 'Enregistrer' : 'Créer le check'}
          </button>
        </div>
      </div>
    </div>
  )
}

function LogsView() {
  const [filters, setFilters] = useState<FindingFilters>(
    { host: null, family: null, severity: null, active: true, days: 7 })
  const [selectedId, setSelectedId] = useState<number | null>(null)
  const queryClient = useQueryClient()
  const toast = useToast()

  const params = new URLSearchParams({
    active: String(filters.active),
    days: String(filters.days),
    limit: '200',
  })
  if (filters.host) params.set('host', String(filters.host))
  if (filters.family) params.set('family', filters.family)
  if (filters.severity) params.set('severity', filters.severity)

  const { data, isLoading, isFetching } = useQuery({
    queryKey: ['health-findings', filters],
    queryFn: () => get(`/monitoring/health/findings?${params.toString()}`),
    refetchInterval: 30000,
  })
  const { data: overview } = useQuery({
    queryKey: ['health-overview', filters.days],
    queryFn: () => get(`/monitoring/health?days=${filters.days}`),
    refetchInterval: 60000,
  })
  const { data: hosts = [] } = useQuery({
    queryKey: ['hosts'],
    queryFn: () => get('/hosts'),
  })

  const ack = useMutation({
    mutationFn: (id: number) => post(`/monitoring/health/findings/${id}/ack`),
    onSuccess: () => {
      queryClient.invalidateQueries({ queryKey: ['health-findings'] })
      queryClient.invalidateQueries({ queryKey: ['health-overview'] })
      toast('Constat acquitté : le moteur de santé se tait tant qu\'il reparle.', 'ok')
    },
    onError: (error: any) => toast(error?.message ?? 'Acquittement impossible', 'danger'),
  })

  const findings: any[] = data?.findings ?? []
  const selected = findings.find((f) => f.id === selectedId) ?? null
  const hostName = (id: number) => hosts.find((h: any) => h.id === id)?.name ?? `#${id}`
  // Les hôtes réellement concernés par des constats alimentent la courbe.
  const findingsHosts = useMemo(
    () => [...new Set(findings.map((f) => f.host_id))].sort((a, b) => a - b),
    [findings])

  return (
    <div className="grid gap-4 xl:grid-cols-[1fr_380px] items-start">
      <div className="space-y-4 min-w-0">
        <div className="panel p-4 space-y-3">
          <div className="flex flex-wrap items-center gap-1.5">
            <span className="text-xs text-ink-600 mr-1">Hôte</span>
            {filterChip(filters.host === null, () => setFilters({ ...filters, host: null }), 'Tous')}
            {hosts.map((h: any) => filterChip(
              filters.host === h.id,
              () => setFilters({ ...filters, host: h.id }),
              <span className="flex items-center gap-1.5">
                <StatusDot status={h.status} size={5} />
                {h.name}
              </span>,
              String(h.id),
            ))}
          </div>
          <div className="flex flex-wrap items-center gap-1.5">
            <span className="text-xs text-ink-600 mr-1">Famille</span>
            {filterChip(!filters.family, () => setFilters({ ...filters, family: null }), 'Toutes')}
            {HEALTH_FAMILIES.map(([value, label]) => filterChip(
              filters.family === value,
              () => setFilters({ ...filters, family: value }),
              label,
              value,
            ))}
          </div>
          <div className="flex flex-wrap items-center gap-1.5">
            <span className="text-xs text-ink-600 mr-1">Sévérité</span>
            {filterChip(!filters.severity, () => setFilters({ ...filters, severity: null }), 'Toutes')}
            {HEALTH_SEVERITIES.map((value) => filterChip(
              filters.severity === value,
              () => setFilters({ ...filters, severity: value }),
              SEV_STYLE[value].label,
              value,
            ))}
          </div>
          <div className="flex flex-wrap items-center gap-1.5">
            <span className="text-xs text-ink-600 mr-1">État</span>
            {filterChip(filters.active, () => setFilters({ ...filters, active: true }), 'Actifs')}
            {filterChip(!filters.active, () => setFilters({ ...filters, active: false }), 'Historique résolu')}
            <span className="text-xs text-ink-600 mx-1">Période</span>
            {FINDING_DAYS.map((value) => filterChip(
              filters.days === value,
              () => setFilters({ ...filters, days: value }),
              `${value} j`,
              String(value),
            ))}
            <span className="ml-auto text-xs text-ink-600 flex items-center gap-1.5">
              {isFetching && <Spinner size={13} />}
              {num(data?.total ?? 0)} constat(s)
            </span>
          </div>
        </div>

        {isLoading ? (
          <div className="panel p-12 grid place-items-center"><Spinner size={22} /></div>
        ) : findings.length === 0 ? (
          <div className="panel">
            <Empty
              icon={<ShieldCheck size={38} />}
              title="Aucun constat sur cette sélection"
              hint="Le moteur de santé (sonde groupée) alimente cette timeline à chaque passage : journal en erreur, montages, processus bloqués, sauvegardes."
            />
          </div>
        ) : (
          <div className="panel p-4">
            <div className="relative ml-2 border-l border-ink-750 space-y-1">
              {findings.map((finding) => (
                <button
                  key={`${finding.id}:${finding.time}`}
                  onClick={() => setSelectedId(finding.id)}
                  className={clsx(
                    'relative w-full text-left pl-5 pr-3 py-2.5 rounded-lg transition-colors',
                    selectedId === finding.id ? 'bg-ink-800' : 'hover:bg-ink-850/60',
                    finding.acknowledged_at && filters.active && 'opacity-60',
                  )}
                >
                  <span
                    className="absolute -left-[5px] top-1/2 -translate-y-1/2 w-2.5 h-2.5 rounded-full border-2 border-ink-900"
                    style={{ background: (SEV_STYLE[finding.severity] ?? SEV_STYLE.info).color }}
                  />
                  <div className="flex items-center gap-2 flex-wrap">
                    {sevBadge(finding.severity)}
                    <span className="text-sm font-medium text-mist-100 truncate">{finding.title}</span>
                    <Badge>{HEALTH_FAMILIES.find(([f]) => f === finding.family)?.[1] ?? finding.family}</Badge>
                    <span className="text-[11px] text-ink-500">{hostName(finding.host_id)}</span>
                    <span className="ml-auto text-[11px] text-ink-500 flex items-center gap-1">
                      <Clock size={11} />
                      ×{num(finding.count)} · {ago(finding.last_seen)}
                    </span>
                  </div>
                  <div className="text-[11px] text-ink-600 mt-0.5 truncate font-mono">{finding.signature}</div>
                </button>
              ))}
            </div>
          </div>
        )}
      </div>

      <div className="space-y-4 min-w-0">
        <div className="panel p-4 space-y-2">
          <SectionTitle right={<span className="text-[10px] text-ink-600">7 jours</span>}>
            <span className="flex items-center gap-1.5"><AlertTriangle size={14} className="text-warn" /> Erreurs / heure</span>
          </SectionTitle>
          <ErrorsPerHourChart hostIds={findingsHosts} />
        </div>

        <div className="panel p-4 space-y-2">
          <SectionTitle>Top signatures ({filters.days} j)</SectionTitle>
          {(overview?.top_signatures ?? []).slice(0, 5).map((entry: any) => (
            <button
              key={entry.signature}
              onClick={() => setFilters({ ...filters, family: null })}
              className="w-full text-left panel px-3 py-2 space-y-1 hover:border-accent/30 transition-colors"
            >
              <div className="flex items-center gap-2">
                {sevBadge(entry.severity)}
                <span className="text-xs text-mist-200 truncate flex-1 font-mono">{entry.signature}</span>
                <span className="text-xs font-semibold" style={{ color: (SEV_STYLE[entry.severity] ?? SEV_STYLE.info).color }}>
                  ×{num(entry.occurrences)}
                </span>
              </div>
              <div className="text-[10px] text-ink-600">
                {HEALTH_FAMILIES.find(([f]) => f === entry.family)?.[1] ?? entry.family} · dernière occurrence {ago(entry.last_seen)}
              </div>
            </button>
          ))}
          {(overview?.top_signatures ?? []).length === 0 && (
            <p className="text-xs text-ink-600 py-3 text-center">Aucune signature sur la période.</p>
          )}
        </div>

        {selected ? (
          <div className="panel p-4 space-y-3 xl:sticky xl:top-4">
            <SectionTitle
              right={
                <button className="btn-icon" onClick={() => setSelectedId(null)} aria-label="Fermer">
                  ✕
                </button>
              }
            >
              Détail du constat
            </SectionTitle>
            <div className="flex items-center gap-2 flex-wrap">
              {sevBadge(selected.severity)}
              <Badge>{HEALTH_FAMILIES.find(([f]) => f === selected.family)?.[1] ?? selected.family}</Badge>
              {selected.acknowledged_at && <Badge tone="info">acquitté</Badge>}
              {selected.resolved_at && <Badge tone="ok">résolu</Badge>}
            </div>
            <h3 className="text-sm font-semibold text-mist-100">{selected.title}</h3>
            <p className="text-xs text-mist-300 leading-relaxed whitespace-pre-wrap">{selected.detail || '—'}</p>
            <div className="text-[11px] text-ink-500 space-y-1">
              <div>Hôte : <span className="text-mist-300">{hostName(selected.host_id)}</span></div>
              <div>Première occurrence : <span className="text-mist-300">{datetime(selected.first_seen)}</span></div>
              <div>Dernière occurrence : <span className="text-mist-300">{datetime(selected.last_seen)} ({ago(selected.last_seen)})</span></div>
              <div>Occurrences : <span className="text-mist-300">×{num(selected.count)}</span></div>
              {selected.source_ref && (
                <div>Source : <span className="text-mist-300 font-mono break-all">{selected.source_ref}</span></div>
              )}
              <div>Signature : <span className="text-mist-300 font-mono break-all">{selected.signature}</span></div>
            </div>
            {selected.source_ref?.startsWith('journal:') && (
              <p className="text-[11px] text-ink-600">
                Extrait issu du journal (journalctl -p err / dmesg) relu à chaque sonde : l'extrait brut reste
                visible dans l'onglet logs de l'hôte tant que la ligne est dans la fenêtre de 24 h.
              </p>
            )}
            <button
              className="btn-primary w-full"
              disabled={!!selected.acknowledged_at || ack.isPending}
              onClick={() => ack.mutate(selected.id)}
            >
              {selected.acknowledged_at
                ? `Acquitté le ${datetime(selected.acknowledged_at)}`
                : ack.isPending ? 'Acquittement…' : 'Acquitter'}
            </button>
          </div>
        ) : (
          <div className="panel p-4">
            <p className="text-xs text-ink-600 text-center py-2">
              Sélectionne un constat dans la timeline pour voir le détail et l'acquitter.
            </p>
          </div>
        )}
      </div>
    </div>
  )
}

/** Courbe « erreurs / heure » : compteur health.log_error_count de la sonde,
 * agrégé par heure sur 7 jours via /monitoring/series (composant Chart). */
function ErrorsPerHourChart({ hostIds }: { hostIds: number[] }) {
  const { data } = useQuery({
    queryKey: ['health-errors', hostIds],
    queryFn: () => fetchSeries(hostIds, ['health.log_error_count'], '7d', 168),
    enabled: hostIds.length > 0,
    refetchInterval: 120000,
  })
  const aligned = useMemo(() => alignSeries(data, hostIds, 'health.log_error_count'),
    [data, hostIds])
  if (!aligned) {
    return (
      <p className="text-xs text-ink-600 py-6 text-center">
        Pas encore d'historique : la sonde de santé publie ce compteur à chaque passage.
      </p>
    )
  }
  return (
    <Chart
      height={150}
      data={aligned.data}
      specs={aligned.specs}
      format={(v) => `${v.toFixed(0)}/h`}
      yRange={[0, null]}
    />
  )
}

// ------------------------------------------------------- montages & backups
const BACKUP_BADGES: Record<string, { label: string; tone: 'ok' | 'warn' | 'danger' | 'neutral' }> = {
  ok: { label: 'OK', tone: 'ok' },
  late: { label: 'LATE', tone: 'warn' },
  failed: { label: 'FAILED', tone: 'danger' },
  unknown: { label: 'NEVER', tone: 'neutral' },
}

/** Pastille OK / KO / STALE d'un montage réseau. */
function MountDot({ status }: { status?: string }) {
  const label = status || 'KO'
  const dot = label === 'OK' ? 'online' : label === 'STALE' ? 'warning' : 'offline'
  const color = label === 'OK' ? 'text-accent' : label === 'STALE' ? 'text-warn' : 'text-danger'
  return (
    <span className="inline-flex items-center gap-1.5 shrink-0">
      <StatusDot status={dot} />
      <span className={clsx('text-[11px] font-mono font-semibold', color)}>{label}</span>
    </span>
  )
}

/** Sparkline 7 j du score de montage (métriques health.mount_score.* ;
 * à défaut, score santé global health.score de l'hôte). */
function MountScoreSpark({ hostId, mounts }: { hostId: number; mounts: any[] }) {
  const metrics = useMemo(() => {
    // Seuls les noms compatibles avec la grammaire des métriques côté API
    // ([A-Za-z0-9._/-], espaces comprises) : un point de montage exotique
    // ferait rejeter toute la requête /series.
    const valid = (mounts ?? [])
      .map((m) => String(m.mount ?? ''))
      .filter((name) => name && /^[A-Za-z0-9._/\-]+$/.test(name))
      .slice(0, 6)
      .map((name) => `health.mount_score.${name}`)
    return [...valid, 'health.score']
  }, [mounts])
  const { data } = useQuery({
    queryKey: ['health-mount-scores', hostId, metrics],
    queryFn: () => fetchSeries([hostId], metrics, '7d', 336),
    refetchInterval: 120000,
  })
  // Priorité aux séries par montage (health.mount_score.<point>) ; à défaut,
  // on retombe sur le score santé global de l'hôte (health.score).
  const aligned = useMemo(
    () => alignSeries(data, [hostId], 'health.mount_score.')
      ?? alignSingle(data, hostId, 'health.score', 'Score santé (7 j)'),
    [data, hostId])
  if (!aligned) return null
  return (
    <Chart
      className="w-full"
      height={54}
      data={aligned.data}
      specs={aligned.specs}
      showLegend={false}
      showAxes={false}
      format={(v) => v.toFixed(0)}
      yRange={[0, 100]}
    />
  )
}

function MountsView() {
  const [onlyIssues, setOnlyIssues] = useState(false)
  const { data, isLoading } = useQuery({
    queryKey: ['health-mounts'],
    queryFn: () => get('/monitoring/health/mounts'),
    refetchInterval: 30000,
  })
  const { data: backups } = useQuery({
    queryKey: ['health-backups'],
    queryFn: () => get('/monitoring/health/backups'),
    refetchInterval: 60000,
  })
  const { data: mountFindings } = useQuery({
    queryKey: ['health-findings', 'mounts-view'],
    queryFn: () => get('/monitoring/health/findings?family=mount&active=true&days=7&limit=100'),
    refetchInterval: 60000,
  })

  const findingsByHost = useMemo(() => {
    const map = new Map<number, any[]>()
    for (const finding of mountFindings?.findings ?? []) {
      map.set(finding.host_id, [...(map.get(finding.host_id) ?? []), finding])
    }
    return map
  }, [mountFindings])

  const hosts: any[] = data?.hosts ?? []
  const visible = onlyIssues
    ? hosts.filter((h) => h.summary.ko > 0 || (findingsByHost.get(h.host_id)?.length ?? 0) > 0)
    : hosts

  if (isLoading) {
    return <div className="panel p-12 grid place-items-center"><Spinner size={22} /></div>
  }

  return (
    <div className="space-y-4">
      <div className="flex items-center gap-2">
        {filterChip(onlyIssues, () => setOnlyIssues(!onlyIssues), 'Uniquement les problèmes')}
        <span className="text-xs text-ink-600 ml-auto">
          {num(data?.summary?.mounts ?? 0)} montage(s) · {num(data?.summary?.ko ?? 0)} KO ·{' '}
          {num(data?.summary?.stale ?? 0)} stale
        </span>
      </div>

      {visible.length === 0 ? (
        <div className="panel">
          <Empty
            icon={<HardDrive size={38} />}
            title={onlyIssues ? 'Aucun montage en défaut' : 'Aucun montage réseau suivi'}
            hint="La sonde de santé teste les montages NFS/CIFS/SSHFS/9p (stat + lecture) à chaque passage et maintient un score glissant sur 7 jours."
          />
        </div>
      ) : (
        visible.map((host) => {
          const worst = host.summary.worst_score
          const hostFindings = findingsByHost.get(host.host_id) ?? []
          return (
            <section key={host.host_id} className="panel p-4 space-y-3">
              <div className="flex items-center gap-2 flex-wrap">
                <StatusDot status={host.status} />
                <h3 className="text-sm font-semibold text-mist-100">{host.host_name}</h3>
                <Badge>{host.summary.mounts} montage(s)</Badge>
                {host.summary.ko > 0 && <Badge tone="danger">{host.summary.ko} KO</Badge>}
                {worst !== null && worst !== undefined && (
                  <span
                    className="text-xs font-semibold ml-auto"
                    style={{ color: scoreSeverity(worst).color }}
                  >
                    pire score {num(worst, 1)}
                  </span>
                )}
              </div>

              <MountScoreSpark hostId={host.host_id} mounts={host.mounts} />

              <div className="grid gap-2 grid-cols-[repeat(auto-fill,minmax(300px,1fr))]">
                {host.mounts.map((mount: any) => {
                  const score = typeof mount.score === 'number' ? mount.score : null
                  return (
                    <div
                      key={mount.mount}
                      className={clsx(
                        'panel p-3 flex items-center gap-3',
                        mount.status !== 'OK' && 'border-danger/30',
                      )}
                    >
                      <div className="min-w-0 flex-1 space-y-1">
                        <div className="flex items-center gap-2">
                          <MountDot status={mount.status} />
                          <span className="text-xs font-mono text-mist-200 truncate" title={mount.mount}>
                            {mount.mount}
                          </span>
                        </div>
                        <div className="text-[10px] text-ink-600 truncate">
                          {[mount.fstype, mount.device].filter(Boolean).join(' · ') || '—'}
                          {mount.consecutive_ko > 0 && ` · ${mount.consecutive_ko} échec(s) consécutif(s)`}
                        </div>
                        {mount.error && mount.status !== 'OK' && (
                          <div className="text-[10px] text-danger truncate" title={mount.error}>{mount.error}</div>
                        )}
                        <div className="text-[10px] text-ink-500">
                          ratio OK 7 j : {percent((mount.ok_ratio_7d ?? 0) * 100, 0)}
                          {mount.last_ok && ` · dernier OK ${ago(mount.last_ok)}`}
                        </div>
                        {hostFindings
                          .filter((f: any) => mount.mount && f.signature.includes(mount.mount.split('/').pop() ?? ''))
                          .slice(0, 1)
                          .map((f: any) => (
                            <div key={f.id} className="flex items-center gap-1 text-[10px] text-warn">
                              <AlertTriangle size={10} /> {f.title}
                            </div>
                          ))}
                      </div>
                      {score !== null && (
                        <Gauge
                          value={100 - score}
                          warn={20}
                          crit={50}
                          size={78}
                          label="score 7 j"
                          format={(v) => `${(100 - v).toFixed(0)}`}
                          sub={`seuils 80/50 · ${scoreSeverity(score).tone === 'ok' ? 'sain' : scoreSeverity(score).tone === 'warn' ? 'fragile' : 'défaillant'}`}
                        />
                      )}
                    </div>
                  )
                })}
              </div>
            </section>
          )
        })
      )}

      <BackupsSection data={backups} />
    </div>
  )
}

function BackupsSection({ data }: { data: any }) {
  const hosts: any[] = data?.hosts ?? []
  if (hosts.length === 0) {
    return (
      <div className="panel">
        <Empty
          icon={<Save size={38} />}
          title="Aucune chaîne de sauvegarde détectée"
          hint="Les tâches PBS, Proxmox (vzdump), Hyper Backup (DSM) et les outils pilotés par cron (rsync, restic, borg) alimentent cette section via meta.health.backups_state."
        />
      </div>
    )
  }
  const totals = data?.summary ?? {}
  return (
    <section className="space-y-3">
      <SectionTitle right={
        <span className="text-xs text-ink-600">
          {num(totals.tasks ?? 0)} tâche(s) · {num(totals.ok ?? 0)} OK · {num(totals.late ?? 0)} LATE ·{' '}
          {num(totals.failed ?? 0)} FAILED · {num(totals.unknown ?? 0)} NEVER
        </span>
      }>
        <span className="flex items-center gap-1.5"><Save size={15} /> Sauvegardes</span>
      </SectionTitle>
      {hosts.map((host) => (
        <div key={host.host_id} className="panel p-4 space-y-2">
          <div className="flex items-center gap-2 flex-wrap">
            <StatusDot status={host.status} />
            <h3 className="text-sm font-semibold text-mist-100">{host.host_name}</h3>
            <Badge>RPO {num(host.rpo_hours, 0)} h</Badge>
            {host.summary.failed > 0 && <Badge tone="danger">{host.summary.failed} FAILED</Badge>}
            {host.summary.late > 0 && <Badge tone="warn">{host.summary.late} LATE</Badge>}
            {host.summary.failed === 0 && host.summary.late === 0 && host.summary.ok > 0
              && <Badge tone="ok">chaîne à l'heure</Badge>}
          </div>
          <div className="space-y-1">
            {host.tasks.map((task: any) => {
              const badge = BACKUP_BADGES[task.status] ?? BACKUP_BADGES.unknown
              const late = task.status !== 'ok' && task.status !== 'failed'
                && task.age_hours != null && task.rpo_hours != null && task.age_hours > task.rpo_hours
              return (
                <div
                  key={task.key}
                  className="flex items-center gap-3 px-3 py-2 rounded-lg bg-ink-850/60 text-xs"
                >
                  <Badge tone={badge.tone}>{badge.label}</Badge>
                  <span className="text-mist-200 font-medium truncate">{task.label}</span>
                  {task.source && (
                    <span className="text-ink-600 font-mono truncate hidden sm:inline" title={task.source}>
                      {task.source}
                    </span>
                  )}
                  <span className="ml-auto text-ink-500 shrink-0 flex items-center gap-1">
                    <Clock size={11} />
                    {task.last_success
                      ? `${datetime(task.last_success)} · il y a ${num(task.age_hours, 1)} h`
                      : 'jamais réussie'}
                  </span>
                  {late && (
                    <Badge tone="warn">RPO dépassé (+{num((task.age_hours ?? 0) - task.rpo_hours, 1)} h)</Badge>
                  )}
                </div>
              )
            })}
          </div>
          {(host.findings ?? []).slice(0, 3).map((f: any) => (
            <div key={f.id} className="flex items-center gap-2 text-[11px] text-warn">
              <AlertTriangle size={11} /> {f.title} · {ago(f.last_seen)}
            </div>
          ))}
        </div>
      ))}
    </section>
  )
}

// ----------------------------------------------------------------- processus
/** Regroupe les zombies par processus parent (ppid) : compteur + noms. */
function zombiesByParentOf(zombies: any[]): [number, { count: number; comms: string[] }][] {
  const map = new Map<number, { count: number; comms: string[] }>()
  for (const z of zombies ?? []) {
    const entry = map.get(z.ppid) ?? { count: 0, comms: [] }
    entry.count += 1
    if (z.comm && !entry.comms.includes(z.comm)) entry.comms.push(z.comm)
    map.set(z.ppid, entry)
  }
  return [...map.entries()]
}

function ProcessView() {
  const [includeHistory, setIncludeHistory] = useState(false)
  const { data, isLoading } = useQuery({
    queryKey: ['health-processes'],
    queryFn: () => get('/monitoring/health/processes'),
    refetchInterval: 15000,
  })
  // Historique des freezes : constats famille process, actifs ou résolus.
  const { data: procFindings } = useQuery({
    queryKey: ['health-process-findings', includeHistory],
    queryFn: () => get(
      `/monitoring/health/findings?family=process&active=${includeHistory}&days=30&limit=60`),
    refetchInterval: 30000,
  })
  // Findings mount actifs : servent au badge « corrélation » (même hôte).
  const { data: mountFindings } = useQuery({
    queryKey: ['health-findings', 'process-view-mounts'],
    queryFn: () => get('/monitoring/health/findings?family=mount&active=true&days=7&limit=100'),
    refetchInterval: 60000,
  })

  const mountByHost = useMemo(() => {
    const map = new Map<number, any[]>()
    for (const finding of mountFindings?.findings ?? []) {
      map.set(finding.host_id, [...(map.get(finding.host_id) ?? []), finding])
    }
    return map
  }, [mountFindings])

  const hosts: any[] = data?.hosts ?? []
  const liveFindings: any[] = data?.findings ?? []
  const findings: any[] = procFindings?.findings ?? []
  const summary = data?.summary ?? {}

  if (isLoading) {
    return <div className="panel p-12 grid place-items-center"><Spinner size={22} /></div>
  }

  return (
    <div className="space-y-4">
      <div className="grid grid-cols-2 lg:grid-cols-4 gap-3">
        <StatTile
          label="Processus en D"
          value={num(summary.d_state ?? 0)}
          sub={`${num(summary.hosts_with_suspects ?? 0)} machine(s) concernée(s)`}
          tone={(summary.d_state ?? 0) > 0 ? 'warn' : 'ok'}
          icon={<Cpu size={20} />}
        />
        <StatTile
          label="Zombies"
          value={num(summary.zombies ?? 0)}
          sub="processus non récupérés"
          tone={(summary.zombies ?? 0) > 5 ? 'danger' : 'ok'}
          icon={<Skull size={20} />}
        />
        <StatTile
          label="Constats process"
          value={num(summary.findings ?? 0)}
          sub="stall, freeze, zombies"
          tone={(summary.findings ?? 0) > 0 ? 'warn' : 'ok'}
          icon={<History size={20} />}
        />
        <StatTile
          label="Corrélations montages"
          value={num([...mountByHost.keys()].filter((id) => hosts.some((h) => h.host_id === id)).length)}
          sub="hôtes avec montage KO + suspects"
          icon={<Link2 size={20} />}
        />
      </div>

      {hosts.length === 0 && findings.length === 0 ? (
        <div className="panel">
          <Empty
            icon={<Cpu size={38} />}
            title="Aucun suspect processus"
            hint="La sonde relève les processus en D (wchan) et les zombies à chaque passage ; les freezes et stalls I/O apparaissent ici dès qu'ils durent."
          />
        </div>
      ) : (
        hosts.map((host) => {
          const suspects = [...(host.d_state ?? [])].sort(
            (a: any, b: any) => (b.etimes ?? 0) - (a.etimes ?? 0))
          const stalled = liveFindings.some(
            (f) => f.host_id === host.host_id && f.signature === 'process.load_stall')
          const regressing = host.d_state_peak_24h != null
            && host.d_state_count >= host.d_state_peak_24h && host.d_state_count > 0
          const zombiesByParent = zombiesByParentOf(host.zombies)
          const correlated = mountByHost.get(host.host_id) ?? []
          return (
            <section key={host.host_id} className="panel p-4 space-y-3">
              <div className="flex items-center gap-2 flex-wrap">
                <h3 className="text-sm font-semibold text-mist-100">{host.host_name}</h3>
                <Badge>{num(host.d_state_count)} en D</Badge>
                <Badge>{num(host.zombie_count)} zombie(s)</Badge>
                {stalled && <Badge tone="danger">CPU incohérent avec le load (stall I/O)</Badge>}
                {regressing && <Badge tone="warn">régression : pic 24 h atteint</Badge>}
                {correlated.length > 0 && (
                  <Badge tone="violet" className="gap-1">
                    <Link2 size={11} /> corrélation : {correlated[0].title}
                  </Badge>
                )}
                {host.sampled && (
                  <span className="ml-auto text-[11px] text-ink-600">relevé {ago(host.sampled)}</span>
                )}
              </div>

              {suspects.length > 0 && (
                <div className="space-y-1">
                  <div className="text-[11px] text-ink-600">Top suspects (D le plus ancien d'abord)</div>
                  {suspects.slice(0, 5).map((proc: any) => (
                    <div
                      key={proc.pid}
                      className="flex items-center gap-3 px-3 py-1.5 rounded-lg bg-ink-850/60 text-xs"
                    >
                      <span className="font-mono text-ink-500 w-16 shrink-0">PID {proc.pid}</span>
                      <span className="font-medium text-mist-200 truncate flex-1">{proc.comm}</span>
                      <span className="font-mono text-ink-500 truncate hidden sm:inline">wchan: {proc.wchan || '?'}</span>
                      <span
                        className="shrink-0"
                        style={{ color: (proc.etimes ?? 0) >= 600 ? '#ff4d6d' : (proc.etimes ?? 0) >= 60 ? '#ffb020' : '#c2ccdb' }}
                        title={`${duration(proc.etimes)} en D`}
                      >
                        {duration(proc.etimes)}
                      </span>
                      <span className="text-ink-600 shrink-0" title="processus parent">← PPID {proc.ppid}</span>
                    </div>
                  ))}
                </div>
              )}

              {zombiesByParent.length > 0 && (
                <div className="space-y-1">
                  <div className="text-[11px] text-ink-600">Zombies par parent</div>
                  {zombiesByParent.map(([ppid, entry]) => (
                    <div key={ppid} className="flex items-center gap-3 px-3 py-1.5 rounded-lg bg-ink-850/60 text-xs">
                      <Skull size={12} className="text-warn shrink-0" />
                      <span className="text-mist-200 font-mono">PPID {ppid}</span>
                      <span className="text-ink-500 truncate">{entry.comms.join(', ')}</span>
                      <span className="ml-auto text-mist-300 font-semibold shrink-0">×{entry.count}</span>
                    </div>
                  ))}
                </div>
              )}
            </section>
          )
        })
      )}

      <section className="panel p-4 space-y-2">
        <SectionTitle right={filterChip(
          includeHistory,
          () => setIncludeHistory(!includeHistory),
          includeHistory ? 'inclure l\'historique résolu' : 'historique résolu masqué',
        )}>
          <span className="flex items-center gap-1.5"><History size={15} /> Historique des freezes</span>
        </SectionTitle>
        {findings.length === 0 ? (
          <p className="text-xs text-ink-600 py-3 text-center">Aucun constat processus sur 30 jours.</p>
        ) : (
          <div className="space-y-1">
            {findings.map((finding) => {
              const correlated = (mountByHost.get(finding.host_id) ?? []).length > 0
              return (
                <div key={`${finding.id}:${finding.time}`} className="flex items-center gap-2.5 px-3 py-2 rounded-lg bg-ink-850/60 text-xs flex-wrap">
                  {sevBadge(finding.severity)}
                  <span className="text-mist-200 font-medium">{finding.title}</span>
                  {finding.resolved_at && <Badge tone="ok">résolu</Badge>}
                  {finding.acknowledged_at && <Badge tone="info">acquitté</Badge>}
                  {correlated && (
                    <Badge tone="violet" className="gap-1"><Link2 size={11} /> corrélation montage</Badge>
                  )}
                  <span className="ml-auto text-ink-500 shrink-0">
                    ×{num(finding.count)} · vu {ago(finding.last_seen)} · 1re fois {datetime(finding.first_seen)}
                  </span>
                </div>
              )
            })}
          </div>
        )}
      </section>
    </div>
  )
}
