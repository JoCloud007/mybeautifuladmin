import { useQuery } from '@tanstack/react-query'
import clsx from 'clsx'
import { Activity, Boxes, ChevronRight, Download, Globe, HeartPulse, House, LayoutGrid, MemoryStick, Search, Server } from 'lucide-react'
import { useMemo, useState } from 'react'
import { Badge, Empty, Modal, Spinner } from '@/components/ui'
import { get } from '@/lib/api'
import type { Tile } from '@/lib/dashboards'
import { TILE_TYPE_LABEL } from '@/lib/dashboards'

const STAT_ICONS: Record<string, React.ReactNode> = {
  hosts: <Server size={14} />,
  cpu: <Activity size={14} />,
  ram: <MemoryStick size={14} />,
  containers: <Boxes size={14} />,
  services: <Globe size={14} />,
  updates: <Download size={14} />,
  health: <HeartPulse size={14} />,
}

/** Sélecteur de nouvelle tile : type → source. Deux étapes, recherche incluse. */
export function AddTileModal({
  open,
  onClose,
  onAdd,
}: {
  open: boolean
  onClose: () => void
  onAdd: (tile: Tile) => void
}) {
  const [step, setStep] = useState<'type' | 'source'>('type')
  const [type, setType] = useState<Tile['type'] | null>(null)
  const [wide, setWide] = useState(1)

  const reset = () => {
    setStep('type')
    setType(null)
    setWide(1)
  }

  const close = () => {
    reset()
    onClose()
  }

  const add = (tile: Tile) => {
    // Le journal d'activité est plafonné à 2 colonnes : toute largeur choisie
    // avant la sélection du type est ignorée pour ce type.
    const width = tile.type === 'events' ? Math.min(wide, 2) : wide
    onAdd({ ...tile, w: width })
    reset()
  }

  const chooseType = (t: Tile['type']) => {
    setType(t)
    if (t === 'events') {
      add({ id: `events-${Date.now()}`, type: 'events' })
    } else {
      setStep('source')
    }
  }

  return (
    <Modal
      open={open}
      onClose={close}
      title={type ? `Ajouter — ${TILE_TYPE_LABEL[type]}` : 'Ajouter une tile'}
      width="max-w-xl"
      footer={
        step === 'source' ? (
          <button className="btn-ghost" onClick={() => setStep('type')}>
            Retour
          </button>
        ) : undefined
      }
    >
      {step === 'type' && (
        <div className="space-y-2">
          <TypeRow
            icon={<Activity size={16} />}
            title="Statistique"
            hint="Hôtes, CPU, RAM, conteneurs, services, mises à jour"
            onClick={() => chooseType('stat')}
          />
          <TypeRow
            icon={<House size={16} />}
            title="Capteur Home Assistant"
            hint="État d'une entité, par ex. « Outdoor Meter 00 »"
            onClick={() => chooseType('hass-entity')}
          />
          <TypeRow
            icon={<LayoutGrid size={16} />}
            title="Groupe d'hôtes"
            hint="Les cartes d'un type de machine (ou de tous)"
            onClick={() => chooseType('hosts-group')}
          />
          <TypeRow
            icon={<Server size={16} />}
            title="Hôte individuel"
            hint="La carte d'un seul serveur, NAS, onduleur…"
            onClick={() => chooseType('host')}
          />
          <TypeRow
            icon={<Activity size={16} />}
            title="Journal d'activité"
            hint="Alertes actives et derniers évènements"
            onClick={() => chooseType('events')}
          />
        </div>
      )}

      {step === 'source' && type === 'stat' && (
        <StatPicker onPick={(metric) => add({ id: `stat-${metric}-${Date.now()}`, type: 'stat', metric })} />
      )}
      {step === 'source' && type === 'hass-entity' && (
        <HassPicker onPick={(host_id, entity_id, name) =>
          add({ id: `hass-${host_id}-${Date.now()}`, type: 'hass-entity', host_id, entity_id, title: name })}
        />
      )}
      {step === 'source' && type === 'hosts-group' && (
        <HostsGroupPicker onPick={(kind) =>
          add({ id: `hosts-${kind ?? 'all'}-${Date.now()}`, type: 'hosts-group', metric: kind ?? undefined })}
        />
      )}
      {step === 'source' && type === 'host' && (
        <HostPicker onPick={(host_id: number, name: string) =>
          add({ id: `host-${host_id}-${Date.now()}`, type: 'host', host_id, title: name })}
        />
      )}

      <div className="flex items-center gap-3 mt-4 pt-3 border-t border-ink-800">
        <span className="text-sm text-mist-300 normal-case tracking-normal font-normal">Largeur</span>
        <div className="flex items-center gap-1">
          {[1, 2, 3, 4].map((value) => (
            <button
              key={value}
              onClick={() => setWide(value)}
              disabled={type === 'events' && value > 2}
              className={clsx(
                'w-8 h-8 rounded-lg text-xs font-medium transition-colors',
                wide === value
                  ? 'bg-accent/15 border border-accent/40 text-accent'
                  : 'bg-ink-850 border border-ink-750 text-mist-400 hover:text-mist-100',
                type === 'events' && value > 2 && 'opacity-30',
              )}
            >
              {value}
            </button>
          ))}
        </div>
        <span className="text-[11px] text-ink-600">colonnes sur 4</span>
      </div>
    </Modal>
  )
}

function TypeRow({ icon, title, hint, onClick }: { icon: React.ReactNode; title: string; hint: string; onClick: () => void }) {
  return (
    <button
      onClick={onClick}
      className="w-full flex items-center gap-3 bg-ink-850 border border-ink-750 rounded-lg px-3.5 py-3 hover:border-accent/40 hover:bg-ink-800 transition-colors text-left"
    >
      <div className="text-info">{icon}</div>
      <div className="min-w-0 flex-1">
        <div className="text-sm font-medium text-mist-100">{title}</div>
        <div className="text-[11px] text-ink-500">{hint}</div>
      </div>
      <ChevronRight size={15} className="text-ink-600" />
    </button>
  )
}

function StatPicker({ onPick }: { onPick: (metric: string) => void }) {
  const { data } = useQuery({ queryKey: ['dashboards-catalog'], queryFn: () => get('/dashboards/catalog'), enabled: true })
  const stats = data?.stat_metrics ?? ['hosts', 'cpu', 'ram', 'containers', 'services', 'updates']
  return (
    <div className="grid grid-cols-2 gap-2">
      {stats.map((metric: string) => (
        <button
          key={metric}
          onClick={() => onPick(metric)}
          className="flex items-center gap-2.5 bg-ink-850 border border-ink-750 rounded-lg px-3 py-2.5 hover:border-accent/40 transition-colors text-sm text-mist-200"
        >
          <span className="text-info">{STAT_ICONS[metric] ?? <Activity size={14} />}</span>
          {metric}
        </button>
      ))}
    </div>
  )
}

function HassPicker({ onPick }: { onPick: (hostId: number, entityId: string, name?: string) => void }) {
  const [query, setQuery] = useState('')
  const [hubId, setHubId] = useState<number | null>(null)

  const { data, isLoading } = useQuery({
    queryKey: ['dashboards-catalog'],
    queryFn: () => get('/dashboards/catalog'),
  })
  const hubs: any[] = data?.hubs ?? []
  const hub = hubs.find((h) => h.id === hubId) ?? hubs[0]
  const entities: any[] = hub?.entities ?? []

  const filtered = useMemo(() => {
    const needle = query.trim().toLowerCase()
    if (!needle) return entities.slice(0, 60)
    return entities
      .filter((e) => `${e.name} ${e.entity_id}`.toLowerCase().includes(needle))
      .slice(0, 60)
  }, [entities, query])

  if (isLoading) {
    return <div className="py-10 grid place-items-center"><Spinner size={20} /></div>
  }

  if (hubs.length === 0) {
    return (
      <Empty
        icon={<House size={30} />}
        title="Aucun hub Home Assistant"
        hint="Ajoute d'abord une instance Home Assistant depuis la page Domotique."
      />
    )
  }

  return (
    <div className="space-y-3">
      {hubs.length > 1 && (
        <select value={hub?.id} onChange={(e) => setHubId(Number(e.target.value))} className="w-full">
          {hubs.map((h) => (
            <option key={h.id} value={h.id}>{h.name}</option>
          ))}
        </select>
      )}
      <div className="relative">
        <Search size={14} className="absolute left-2.5 top-1/2 -translate-y-1/2 text-ink-500 pointer-events-none" />
        <input
          value={query}
          onChange={(e) => setQuery(e.target.value)}
          placeholder="Nom ou entity_id…"
          className="pl-8 py-1.5 w-full"
          autoFocus
        />
      </div>
      <div className="max-h-72 overflow-y-auto space-y-1 -mr-1 pr-1">
        {filtered.map((entity) => (
          <button
            key={entity.entity_id}
            onClick={() => onPick(hub.id, entity.entity_id, entity.name)}
            className="w-full flex items-center gap-2.5 bg-ink-850 border border-ink-750 rounded-lg px-3 py-2 hover:border-accent/40 transition-colors text-left"
          >
            <StatusMiniDot status={entity.available ? 'online' : 'offline'} />
            <div className="min-w-0 flex-1">
              <div className="text-[13px] text-mist-100 truncate">{entity.name}</div>
              <div className="text-[10px] text-ink-600 truncate font-mono">{entity.entity_id}</div>
            </div>
            <span className="text-xs text-mist-300 shrink-0">
              {entity.state}
              {entity.unit ? ` ${entity.unit}` : ''}
            </span>
            <Badge>{entity.domain}</Badge>
          </button>
        ))}
        {filtered.length === 0 && (
          <p className="text-sm text-ink-500 text-center py-6">Aucune entité trouvée.</p>
        )}
      </div>
    </div>
  )
}

function HostPicker({ onPick }: { onPick: (hostId: number, name: string) => void }) {
  const [query, setQuery] = useState('')
  const { data } = useQuery({ queryKey: ['dashboards-catalog'], queryFn: () => get('/dashboards/catalog') })
  const hosts: any[] = data?.hosts ?? []

  const filtered = useMemo(() => {
    const needle = query.trim().toLowerCase()
    if (!needle) return hosts
    return hosts.filter((h) => h.name.toLowerCase().includes(needle))
  }, [hosts, query])

  return (
    <div className="space-y-3">
      <div className="relative">
        <Search size={14} className="absolute left-2.5 top-1/2 -translate-y-1/2 text-ink-500 pointer-events-none" />
        <input
          value={query}
          onChange={(e) => setQuery(e.target.value)}
          placeholder="Nom de l'hôte…"
          className="pl-8 py-1.5 w-full"
          autoFocus
        />
      </div>
      <div className="max-h-72 overflow-y-auto space-y-1 -mr-1 pr-1">
        {filtered.map((host) => (
          <button
            key={host.id}
            onClick={() => onPick(host.id, host.name)}
            className="w-full flex items-center gap-2.5 bg-ink-850 border border-ink-750 rounded-lg px-3 py-2 hover:border-accent/40 transition-colors text-left"
          >
            <StatusMiniDot status={host.status} />
            <div className="min-w-0 flex-1">
              <div className="text-[13px] text-mist-100 truncate">{host.name}</div>
            </div>
            <Badge>{host.kind}</Badge>
          </button>
        ))}
        {filtered.length === 0 && (
          <p className="text-sm text-ink-500 text-center py-6">Aucun hôte trouvé.</p>
        )}
      </div>
    </div>
  )
}

function HostsGroupPicker({ onPick }: { onPick: (kind: string | null) => void }) {
  const { data } = useQuery({ queryKey: ['dashboards-catalog'], queryFn: () => get('/dashboards/catalog') })
  const kinds: any[] = data?.host_kinds ?? []
  return (
    <div className="space-y-2">
      <button
        onClick={() => onPick(null)}
        className="w-full flex items-center gap-2.5 bg-ink-850 border border-ink-750 rounded-lg px-3 py-2.5 hover:border-accent/40 transition-colors text-sm text-mist-200"
      >
        <LayoutGrid size={14} className="text-info" />
        Tous les hôtes
      </button>
      {kinds.map((k) => (
        <button
          key={k.kind}
          onClick={() => onPick(k.kind)}
          className="w-full flex items-center gap-2.5 bg-ink-850 border border-ink-750 rounded-lg px-3 py-2.5 hover:border-accent/40 transition-colors text-sm text-mist-200"
        >
          <Server size={14} className="text-info" />
          <span className="flex-1 text-left">{k.kind}</span>
          <Badge>{k.count}</Badge>
        </button>
      ))}
    </div>
  )
}

function StatusMiniDot({ status }: { status: string }) {
  return (
    <span
      className={clsx('w-2 h-2 rounded-full shrink-0', status === 'online' ? 'bg-accent' : 'bg-danger')}
    />
  )
}
