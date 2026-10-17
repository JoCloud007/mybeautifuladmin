import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query'
import clsx from 'clsx'
import {
  AlertTriangle,
  Boxes,
  ChevronLeft,
  ChevronRight,
  Cpu,
  Download,
  Globe,
  GripVertical,
  HeartPulse,
  MemoryStick,
  Plus,
  Radar,
  RotateCcw,
  Server,
  ShieldCheck,
  Trash2,
} from 'lucide-react'
import { useMemo, useState } from 'react'
import { Link, useNavigate } from 'react-router-dom'
import { HostCard, HostCardSkeleton } from '@/components/HostCard'
import { AddTileModal } from '@/components/AddTileModal'
import { Page, PageHeader, SectionTitle } from '@/components/PageHeader'
import { Badge, Empty, Modal, Spinner, StatusDot } from '@/components/ui'
import { get, post, put } from '@/lib/api'
import { ago, datetime, num, percent, severity } from '@/lib/format'
import { DEFAULT_LAYOUT, STAT_LABEL, TILE_TYPE_LABEL } from '@/lib/dashboards'
import type { Tile } from '@/lib/dashboards'
import { useLive } from '@/lib/live'

export function Dashboard() {
  const navigate = useNavigate()
  const queryClient = useQueryClient()
  const [editing, setEditing] = useState(false)
  const [addOpen, setAddOpen] = useState(false)
  const [resetOpen, setResetOpen] = useState(false)
  const [dragId, setDragId] = useState<string | null>(null)
  useLive((s) => s.bump)

  const layoutQuery = useQuery({
    queryKey: ['dashboard-layout'],
    queryFn: async () => {
      const data = await get('/dashboards/default')
      return (data.layout?.length ? data.layout : DEFAULT_LAYOUT) as Tile[]
    },
    staleTime: 60_000,
  })
  const { data, isLoading, refetch } = useQuery({
    queryKey: ['overview'],
    queryFn: () => get('/overview'),
    refetchInterval: 15000,
  })
  // Moteur d'analyse santé (api/app/health.py) : score moyen du parc + constats
  // critiques actifs, pour la tuile « Santé ». Même clé react-query que les
  // HostCard → un seul appel réseau pour tout le dashboard.
  const healthQuery = useQuery({
    queryKey: ['health-overview'],
    queryFn: () => get('/monitoring/health'),
    refetchInterval: 30_000,
    staleTime: 20_000,
  })
  const liveEvents = useLive((s) => s.events)

  // La tuile « Santé » fait partie du socle du tableau de bord : on la
  // réinjecte si l'enregistrement ne la contient plus (layout custom, reset…).
  const baseLayout = layoutQuery.data ?? DEFAULT_LAYOUT
  const layout = useMemo(() => withHealthTile(baseLayout), [baseLayout])

  const saveLayout = useMutation({
    mutationFn: (tiles: Tile[]) => put('/dashboards/default', { layout: tiles }),
    onSuccess: () => queryClient.invalidateQueries({ queryKey: ['dashboard-layout'] }),
  })

  const summary = data?.summary ?? {}
  const hosts = data?.hosts ?? []
  const alerts = data?.alerts ?? []
  const events = mergeEvents(liveEvents, data?.events ?? [])

  const setLayout = (tiles: Tile[]) => {
    queryClient.setQueryData(['dashboard-layout'], tiles)
    saveLayout.mutate(tiles)
  }

  const moveTile = (fromId: string, toId: string) => {
    if (fromId === toId) return
    const from = layout.findIndex((t) => t.id === fromId)
    const to = layout.findIndex((t) => t.id === toId)
    if (from < 0 || to < 0) return
    const next = [...layout]
    const [moved] = next.splice(from, 1)
    next.splice(to, 0, moved)
    setLayout(next)
  }

  /** Déplacement relatif (boutons ◀ ▶) : échange la tile avec sa voisine. */
  const shiftTile = (id: string, delta: number) => {
    const index = layout.findIndex((t) => t.id === id)
    const target = index + delta
    if (index < 0 || target < 0 || target >= layout.length) return
    const next = [...layout]
    ;[next[index], next[target]] = [next[target], next[index]]
    setLayout(next)
  }

  const removeTile = (id: string) => setLayout(layout.filter((t) => t.id !== id))

  const reset = () => {
    setResetOpen(false)
    setLayout(DEFAULT_LAYOUT)
  }

  // Normalise avant comparaison : l'API persiste `w` (et l'ordre des clés varie),
  // le layout par défaut s'en passe — sans ça, un layout par défaut renvoyé par
  // l'API passerait à tort pour personnalisé (bouton « Réinitialiser » à tort).
  // La tuile « Santé » est ignorée : injectée systématiquement ci-dessus, elle
  // ne doit pas faire passer le layout par défaut pour personnalisé.
  const canonical = (tiles: Tile[]) =>
    JSON.stringify(
      tiles
        .filter((t) => !(t.type === 'stat' && t.metric === 'health'))
        .map((t) => {
          const { w: _w, ...rest } = t
          // réordonne les clés restantes pour une comparaison stable
          return Object.fromEntries(Object.entries(rest).sort(([a], [b]) => a.localeCompare(b)))
        }),
    )
  const hasCustom = canonical(layout) !== canonical(DEFAULT_LAYOUT)

  return (
    <Page>
      <PageHeader
        title="Vue d'ensemble"
        subtitle={`${summary.hosts_online ?? 0} hôte(s) en ligne sur ${summary.hosts_total ?? 0} · flux temps réel`}
        actions={
          editing ? (
            <>
              <button className="btn-ghost" onClick={() => setAddOpen(true)}>
                <Plus size={15} />
                Ajouter une tile
              </button>
              {hasCustom && (
                <button className="btn-ghost" onClick={() => setResetOpen(true)}>
                  <RotateCcw size={15} />
                  Réinitialiser
                </button>
              )}
              <button className="btn-primary" onClick={() => setEditing(false)}>
                Terminé
              </button>
            </>
          ) : (
            <>
              <button className="btn-ghost" onClick={() => setEditing(true)}>
                <GripVertical size={15} />
                Personnaliser
              </button>
              <Link to="/discovery" className="btn-ghost">
                <Radar size={15} />
                Scanner
              </Link>
              <Link to="/hosts?add=1" className="btn-primary">
                <Plus size={15} />
                Ajouter un hôte
              </Link>
            </>
          )
        }
      />

      {editing && (
        <div className="panel border-info/25 bg-info/[0.04] px-3.5 py-2.5 mb-4 text-[13px] text-mist-300 flex items-center gap-2 flex-wrap">
          <GripVertical size={14} className="text-info" />
          Mode édition — glisse les tiles par leur poignée pour les réorganiser.
          {saveLayout.isPending && <Spinner size={13} className="text-ink-500" />}
        </div>
      )}

      {saveLayout.isError && (
        <div className="panel border-danger/25 bg-danger/[0.04] px-3.5 py-2.5 mb-4 text-[13px] text-danger">
          Échec de la sauvegarde du layout : {(saveLayout.error as any)?.message ?? 'erreur inconnue'}
        </div>
      )}

      <TileGrid
        layout={layout}
        editing={editing}
        dragId={dragId}
        onDragStart={setDragId}
        onDrop={moveTile}
        onMove={shiftTile}
        onRemove={removeTile}
      >
        {layout.map((tile) => (
          <TileContent
            key={tile.id}
            tile={tile}
            summary={summary}
            hosts={hosts}
            events={events}
            alerts={alerts}
            health={healthQuery.data}
            isLoading={isLoading}
            navigate={navigate}
            refetch={refetch}
          />
        ))}
      </TileGrid>

      <AddTileModal
        open={addOpen}
        onClose={() => setAddOpen(false)}
        onAdd={(tile: Tile) => {
          setLayout([...layout, tile])
          setAddOpen(false)
        }}
      />

      <Modal
        open={resetOpen}
        onClose={() => setResetOpen(false)}
        title="Réinitialiser la vue d'ensemble"
        width="max-w-md"
        footer={
          <>
            <button className="btn-ghost" onClick={() => setResetOpen(false)}>
              Annuler
            </button>
            <button className="btn-danger" onClick={reset}>
              Réinitialiser
            </button>
          </>
        }
      >
        <p className="text-sm text-mist-300">
          Toutes les personnalisations seront perdues et la disposition par défaut sera restaurée.
        </p>
      </Modal>
    </Page>
  )
}

// ---------------------------------------------------------------- grille de tiles
/**
 * Grille 4 colonnes. Le drag natif part UNIQUEMENT de la poignée : on pose
 * `draggable` au mousedown sur la poignée (sinon les liens/textes du contenu
 * interceptent le dragstart et rien ne bouge), et les liens du contenu sont
 * neutralisés en édition. Des boutons ◀ ▶ offrent un déplacement garanti.
 */
function TileGrid({
  layout,
  editing,
  dragId,
  onDragStart,
  onDrop,
  onMove,
  onRemove,
  children,
}: {
  layout: Tile[]
  editing: boolean
  dragId: string | null
  onDragStart: (id: string | null) => void
  onDrop: (fromId: string, toId: string) => void
  onMove: (id: string, delta: number) => void
  onRemove: (id: string) => void
  children: React.ReactNode[]
}) {
  const [armedId, setArmedId] = useState<string | null>(null)

  return (
    <div className="grid grid-cols-1 md:grid-cols-2 2xl:grid-cols-4 gap-3 items-start">
      {layout.map((tile, index) => {
        const span = Math.min(tile.w ?? 1, 4)
        const isFirst = index === 0
        const isLast = index === layout.length - 1
        return (
          <div
            key={tile.id}
            draggable={editing && armedId === tile.id}
            onDragStart={(e) => {
              onDragStart(tile.id)
              e.dataTransfer.effectAllowed = 'move'
              e.dataTransfer.setData('text/plain', tile.id) // requis par Firefox
            }}
            onDragOver={(e) => {
              if (editing && dragId && dragId !== tile.id) e.preventDefault()
            }}
            onDrop={(e) => {
              e.preventDefault()
              const from = dragId ?? e.dataTransfer.getData('text/plain')
              if (from) onDrop(from, tile.id)
              onDragStart(null)
              setArmedId(null)
            }}
            onDragEnd={() => {
              onDragStart(null)
              setArmedId(null)
            }}
            className={clsx(
              'relative rounded-xl',
              span > 1 && clsx(
                'md:col-span-2',
                span > 2 && '2xl:col-span-3',
                span > 3 && '2xl:col-span-4 md:col-span-2',
              ),
              dragId === tile.id && 'opacity-40',
            )}
          >
            {editing && (
              <div className="absolute top-2 right-2 z-10 flex items-center gap-1">
                <button
                  className="btn-icon bg-ink-850/90 border border-ink-700 hover:text-mist-100 disabled:opacity-30"
                  onClick={() => onMove(tile.id, -1)}
                  disabled={isFirst}
                  title="Déplacer vers la gauche/haut"
                >
                  <ChevronLeft size={13} />
                </button>
                <button
                  className="btn-icon bg-ink-850/90 border border-ink-700 hover:text-mist-100 disabled:opacity-30"
                  onClick={() => onMove(tile.id, +1)}
                  disabled={isLast}
                  title="Déplacer vers la droite/bas"
                >
                  <ChevronRight size={13} />
                </button>
                <button
                  className="btn-icon bg-ink-850/90 border border-ink-700 hover:text-danger"
                  onClick={() => onRemove(tile.id)}
                  title="Supprimer cette tile"
                >
                  <Trash2 size={13} />
                </button>
                <span
                  className={clsx(
                    'btn-icon border bg-ink-850/90',
                    armedId === tile.id
                      ? 'border-accent/50 text-accent cursor-grabbing'
                      : 'border-ink-700 text-ink-400 cursor-grab',
                  )}
                  title="Glisser pour déplacer"
                  onMouseDown={() => setArmedId(tile.id)}
                  onMouseUp={() => setArmedId(null)}
                  onTouchStart={() => setArmedId(tile.id)}
                >
                  <GripVertical size={13} />
                </span>
              </div>
            )}
            <div className={clsx(editing && '[&_a]:pointer-events-none [&_button]:pointer-events-none')}>
              {children[index]}
            </div>
          </div>
        )
      })}
    </div>
  )
}

// ---------------------------------------------------------------- contenu des tiles
function TileContent({
  tile,
  summary,
  hosts,
  events,
  alerts,
  health,
  isLoading,
  navigate,
  refetch,
}: {
  tile: Tile
  summary: any
  hosts: any[]
  events: any[]
  alerts: any[]
  health?: any
  isLoading: boolean
  navigate: (path: string) => void
  refetch: () => void
}) {
  if (tile.type === 'stat') {
    return <StatTileContent tile={tile} summary={summary} health={health} navigate={navigate} />
  }
  if (tile.type === 'hass-entity') {
    return <HassEntityTile tile={tile} />
  }
  if (tile.type === 'host') {
    const host = hosts.find((h) => h.id === tile.host_id)
    if (!host) {
      return (
        <div className="panel px-4 py-4">
          <div className="metric-label">Hôte introuvable</div>
          <div className="text-[11px] text-ink-600 mt-1">Il a peut-être été supprimé de l'inventaire.</div>
        </div>
      )
    }
    return <div className="max-w-sm">{<HostCard host={host} />}</div>
  }
  if (tile.type === 'hosts-group') {
    return <HostsGroupTile tile={tile} hosts={hosts} isLoading={isLoading} />
  }
  if (tile.type === 'events') {
    return <EventsTile tile={tile} events={events} alerts={alerts} refetch={refetch} />
  }
  return null
}

function StatTileContent({ tile, summary, health, navigate }: { tile: Tile; summary: any; health?: any; navigate: (p: string) => void }) {
  const metric = tile.metric ?? 'hosts'
  const target = { hosts: '/hosts', containers: '/containers', services: '/services', health: '/monitoring' }[metric]
  // GET /monitoring/health : score moyen du parc + constats critiques actifs.
  const hsum = health?.summary ?? {}
  const avg = typeof hsum.avg_score === 'number' ? hsum.avg_score : null
  const crit = typeof hsum.critical === 'number' ? hsum.critical : null
  const criticalsLabel = crit === null
    ? 'score indisponible'
    : crit > 0
      ? `${crit} constat${crit > 1 ? 's' : ''} critique${crit > 1 ? 's' : ''} actif${crit > 1 ? 's' : ''}`
      : 'aucun constat critique'
  const config: Record<string, { value: any; sub?: any; tone?: 'ok' | 'warn' | 'danger' | 'info' | 'neutral'; icon?: React.ReactNode }> = {
    hosts: {
      value: `${summary.hosts_online ?? 0}/${summary.hosts_total ?? 0}`,
      sub: summary.hosts_offline ? `${summary.hosts_offline} hors ligne` : 'tous joignables',
      tone: summary.hosts_offline ? 'danger' : 'ok',
      icon: <Server size={20} />,
    },
    cpu: {
      value: percent(summary.cpu_avg, 0),
      sub: 'sur les hôtes en ligne',
      tone: summary.cpu_avg > 85 ? 'danger' : summary.cpu_avg > 65 ? 'warn' : 'neutral',
      icon: <Cpu size={20} />,
    },
    ram: {
      value: percent(summary.mem_avg, 0),
      sub: 'sur les hôtes en ligne',
      tone: summary.mem_avg > 88 ? 'danger' : summary.mem_avg > 70 ? 'warn' : 'neutral',
      icon: <MemoryStick size={20} />,
    },
    containers: {
      value: `${summary.containers_running ?? 0}/${summary.containers_total ?? 0}`,
      sub: 'actifs',
      icon: <Boxes size={20} />,
    },
    services: {
      value: `${summary.services?.up ?? 0}`,
      sub: summary.services?.down ? `${summary.services.down} en panne` : 'tous en ligne',
      tone: summary.services?.down ? 'danger' : 'ok',
      icon: <Globe size={20} />,
    },
    updates: {
      value: summary.updates_pending ?? 0,
      sub: 'paquets en attente',
      tone: summary.updates_pending ? 'warn' : 'ok',
      icon: <Download size={20} />,
    },
    health: {
      value: avg !== null ? num(avg, 0) : '—',
      sub: criticalsLabel,
      tone: avg !== null ? scoreSeverity(avg).tone : 'neutral',
      icon: <HeartPulse size={20} />,
    },
  }
  const cfg = config[metric] ?? config.hosts
  return (
    <div
      onClick={() => target && navigate(target)}
      className={clsx('panel px-4 py-3 flex items-center gap-3', target && 'cursor-pointer panel-hover')}
    >
      {cfg.icon && <div className="shrink-0 opacity-70">{cfg.icon}</div>}
      <div className="min-w-0">
        <div className="metric-label truncate">{tile.title ?? STAT_LABEL[metric] ?? metric}</div>
        <div className={clsx('metric-value text-xl font-semibold leading-tight', toneClass(cfg.tone))}>{cfg.value}</div>
        {cfg.sub && <div className="text-[11px] text-ink-500 truncate mt-0.5">{cfg.sub}</div>}
      </div>
    </div>
  )
}

function toneClass(tone?: string) {
  return {
    ok: 'text-accent',
    warn: 'text-warn',
    danger: 'text-danger',
    info: 'text-info',
  }[tone ?? ''] ?? 'text-mist-100'
}

/** Score santé 0–100 (100 = parc sain) : palette severity() inversée
 * (avertissement ≤ 80, critique ≤ 50 — mêmes seuils que la page Monitoring). */
function scoreSeverity(score: number) {
  const n = Math.max(0, Math.min(100, score))
  return severity(100 - n, 20, 50)
}

/** La tuile « Santé » (stat metric=health) est une pièce maîtresse du socle :
 * réinjectée après le dernier bloc de statistiques si l'enregistrement ne la
 * contient plus — sans modifier le layout persisté de l'utilisateur. */
function withHealthTile(tiles: Tile[]): Tile[] {
  if (tiles.some((t) => t.type === 'stat' && t.metric === 'health')) return tiles
  let lastStat = -1
  tiles.forEach((t, i) => {
    if (t.type === 'stat') lastStat = i
  })
  const tile: Tile = { id: 'stat-health', type: 'stat', metric: 'health', title: 'Santé' }
  const next = [...tiles]
  next.splice(lastStat + 1, 0, tile)
  return next
}

/** Tile capteur Home Assistant : état live d'une entité, par ex. « Outdoor Meter 00 ». */
function HassEntityTile({ tile }: { tile: Tile }) {
  const live = useLive((s) => s.bump)
  const entity = useEntity(tile.host_id, tile.entity_id)

  if (!entity) {
    return (
      <div className="panel px-4 py-4">
        <div className="metric-label">Capteur Home Assistant</div>
        <div className="text-sm text-ink-500 mt-1 font-mono break-all">{tile.entity_id}</div>
        <div className="text-[11px] text-ink-600 mt-1">
          {live ? '' : ''}En attente de données du hub…
        </div>
      </div>
    )
  }

  const unavailable = !entity.available
  const numeric = Number(entity.state)
  const isNumeric = entity.state !== null && entity.state !== '' && !Number.isNaN(numeric)

  return (
    <div className={clsx('panel px-4 py-3 flex items-center gap-3', unavailable && 'opacity-60 border-danger/20')}>
      <StatusDot status={unavailable ? 'offline' : 'online'} />
      <div className="min-w-0">
        <div className="metric-label truncate">{tile.title ?? entity.name}</div>
        <div className={clsx('metric-value text-2xl font-semibold leading-tight', unavailable ? 'text-danger' : 'text-mist-100')}>
          {isNumeric ? num(numeric, 1) : entity.state}
          {entity.unit ? <span className="text-sm text-ink-500 ml-1">{entity.unit}</span> : null}
        </div>
        <div className="text-[11px] text-ink-500 truncate mt-0.5">
          {entity.changed ? ago(entity.changed) : tile.entity_id}
        </div>
      </div>
    </div>
  )
}

/** Lit l'entité depuis le flux live du hub, sinon depuis /home (données API). */
function useEntity(hostId?: number, entityId?: string) {
  const { data } = useQuery({
    queryKey: ['home'],
    queryFn: () => get('/home'),
    refetchInterval: 20000,
    enabled: !!hostId && !!entityId,
  })
  return useMemo(() => {
    if (!hostId || !entityId) return null
    const sample = useLive.getState().samples[hostId] ?? {}
    const liveEntity = (sample.entities ?? []).find((e: any) => e.entity_id === entityId)
    if (liveEntity) return liveEntity
    const hub = (data?.hubs ?? []).find((h: any) => h.id === hostId)
    return hub?.entities?.find((e: any) => e.entity_id === entityId) ?? null
  }, [hostId, entityId, data])
}

function HostsGroupTile({ tile, hosts, isLoading }: { tile: Tile; hosts: any[]; isLoading: boolean }) {
  const kind = tile.metric // optionnel : filtre par type
  const filtered = kind ? hosts.filter((h) => h.kind === kind) : hosts
  const grouped = groupByKind(filtered)

  return (
    <div className="space-y-4">
      {isLoading && (
        <div className="grid gap-3 grid-cols-[repeat(auto-fill,minmax(260px,1fr))]">
          {[0, 1, 2, 3].map((i) => (
            <HostCardSkeleton key={i} />
          ))}
        </div>
      )}

      {!isLoading && filtered.length === 0 && (
        <div className="panel">
          <Empty
            icon={<Server size={38} />}
            title="Aucun hôte enregistré"
            hint="Lance un scan du réseau pour détecter automatiquement tes serveurs Linux, Proxmox, NAS Synology et endpoints Ollama."
            action={
              <Link to="/discovery" className="btn-primary">
                <Radar size={15} />
                Scanner le réseau
              </Link>
            }
          />
        </div>
      )}

      {grouped.map(([groupKind, list]) => (
        <section key={groupKind}>
          <SectionTitle right={<span className="text-xs text-ink-500">{list.length}</span>}>
            {KIND_TITLE[groupKind] ?? groupKind}
          </SectionTitle>
          <div className="grid gap-3 grid-cols-[repeat(auto-fill,minmax(260px,1fr))]">
            {list.map((host: any) => (
              <HostCard key={host.id} host={host} />
            ))}
          </div>
        </section>
      ))}
    </div>
  )
}

function EventsTile({ tile, events, alerts, refetch }: { tile: Tile; events: any[]; alerts: any[]; refetch: () => void }) {
  return (
    <div className="space-y-4">
      {alerts.length > 0 && (
        <div className="panel border-danger/25 bg-danger/[0.04] p-3.5">
          <SectionTitle
            right={
              <Link to="/events" className="text-xs text-mist-400 hover:text-mist-100">
                Tout voir
              </Link>
            }
          >
            <span className="flex items-center gap-2 text-danger">
              <AlertTriangle size={15} />
              {alerts.length} alerte{alerts.length > 1 ? 's' : ''} active{alerts.length > 1 ? 's' : ''}
            </span>
          </SectionTitle>
          <div className="space-y-1.5">
            {alerts.slice(0, 4).map((alert: any) => (
              <AlertRow key={alert.id} alert={alert} onAck={() => post(`/alerts/${alert.id}/ack`).then(() => refetch())} />
            ))}
          </div>
        </div>
      )}

      <aside className="panel p-3.5">
        <SectionTitle
          right={
            <Link to="/events" className="text-xs text-mist-400 hover:text-mist-100">
              Journal
            </Link>
          }
        >
          {tile.title ?? 'Activité récente'}
        </SectionTitle>
        {events.length === 0 ? (
          <p className="text-sm text-ink-500 py-6 text-center">Rien à signaler.</p>
        ) : (
          <ol className="space-y-0.5 max-h-[62vh] overflow-y-auto -mr-1.5 pr-1.5">
            {events.slice(0, 40).map((event: any, index: number) => (
              <li key={index} className="flex gap-2.5 py-1.5 border-b border-ink-800/60 last:border-0">
                <span className="mt-1.5">
                  <StatusDot
                    status={event.level === 'critical' ? 'offline' : event.level === 'warning' ? 'warning' : 'unknown'}
                    size={6}
                  />
                </span>
                <div className="min-w-0 flex-1">
                  <p className="text-[13px] text-mist-300 leading-snug break-words">{event.message}</p>
                  <p className="text-[10px] text-ink-600 mt-0.5">
                    {event.host_name && <span className="text-ink-500">{event.host_name} · </span>}
                    {ago(event.time)}
                  </p>
                </div>
              </li>
            ))}
          </ol>
        )}
      </aside>
    </div>
  )
}

function AlertRow({ alert, onAck }: { alert: any; onAck: () => void }) {
  return (
    <div className="flex items-center gap-2.5 text-sm bg-ink-850/60 rounded-lg px-3 py-2">
      <Badge tone={alert.severity === 'critical' ? 'danger' : 'warn'}>{alert.severity}</Badge>
      <span className="flex-1 min-w-0 truncate text-mist-200">{alert.message}</span>
      <span className="text-[11px] text-ink-600 hidden sm:block">{datetime(alert.started_at)}</span>
      <button onClick={onAck} className="btn-ghost py-1 px-2 text-xs" title="Acquitter">
        <ShieldCheck size={13} />
      </button>
    </div>
  )
}

const KIND_TITLE: Record<string, string> = {
  linux: 'Serveurs Linux',
  proxmox: 'Hyperviseurs Proxmox',
  synology: 'NAS Synology',
  docker: 'Hôtes Docker',
  generic: 'Autres équipements',
}
const ORDER = ['proxmox', 'linux', 'synology', 'docker', 'generic', 'homeassistant', 'ipmi', 'pbs', 'ups']

function groupByKind(hosts: any[]): [string, any[]][] {
  const map = new Map<string, any[]>()
  for (const host of hosts) {
    const list = map.get(host.kind) ?? []
    list.push(host)
    map.set(host.kind, list)
  }
  return [...map.entries()].sort((a, b) => ORDER.indexOf(a[0]) - ORDER.indexOf(b[0]))
}

/** Fusionne le flux WebSocket et l'historique API, sans doublon. */
function mergeEvents(live: any[], stored: any[]) {
  const normalized = live.map((e) => ({ ...e, time: e.time }))
  const seen = new Set(normalized.map((e) => `${e.message}`))
  return [...normalized, ...stored.filter((e) => !seen.has(e.message))]
}
