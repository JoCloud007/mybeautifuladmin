import { useQuery, useQueryClient } from '@tanstack/react-query'
import clsx from 'clsx'
import {
  AlertTriangle,
  Cpu,
  HardDrive,
  MonitorSmartphone,
  Plus,
  RefreshCw,
  Router,
  Signal,
  Users,
  Wifi,
} from 'lucide-react'
import { useState } from 'react'
import { Page, PageHeader, SectionTitle } from '@/components/PageHeader'
import {
  Badge,
  Empty,
  Modal,
  Spinner,
  StatusDot,
  useConfirm,
  useToast,
} from '@/components/ui'
import { get, post } from '@/lib/api'
import { bytes, percent } from '@/lib/format'
import { useLive } from '@/lib/live'

export function UbiquitiPage() {
  const { data: hosts = [], isLoading } = useQuery({
    queryKey: ['ubiquiti-hosts'],
    queryFn: () => get('/hosts?kind=ubiquiti'),
  })
  const [selected, setSelected] = useState<number | null>(null)
  const [addOpen, setAddOpen] = useState(false)
  const [credForm, setCredForm] = useState({ name: '', secret: '', address: '' })
  const [credBusy, setCredBusy] = useState(false)
  const queryClient = useQueryClient()
  const confirm = useConfirm()
  const toast = useToast()
  useLive((s) => s.bump)

  const createCredential = async (e: React.FormEvent) => {
    e.preventDefault()
    if (!credForm.name.trim() || !credForm.secret.trim()) return
    setCredBusy(true)
    try {
      const payload: any = {
        name: credForm.name,
        kind: 'unifi',
        username: null,
        secret: credForm.secret,
      }
      // Si une adresse IP est fournie, on l'envoie au backend pour cibler le scan
      if (credForm.address.trim()) {
        payload.address = credForm.address.trim()
      }
      const result = await post('/credentials', payload)
      if (result.discovered?.adopted) {
        const isCloud = result.discovered.address === 'cloud'
        toast(
          <>
            <b>UniFi connecté !</b>{' '}
            {isCloud
              ? 'Connexion cloud établie via api.ui.com'
              : <>Contrôleur <span className="font-mono">{result.discovered.address}:{result.discovered.port}</span> ajouté.</>
            }
          </>,
          'ok',
        )
      } else if (result.discovered?.found) {
        toast('Contrôleur UniFi déjà enregistré', 'warn')
      } else if (result.updated) {
        toast('Clé API mise à jour — contrôleur introuvable', 'info')
      } else {
        toast('Clé API enregistrée — aucun contrôleur trouvé', 'info')
      }
      setCredForm({ name: '', secret: '', address: '' })
      setAddOpen(false)
      queryClient.invalidateQueries({ queryKey: ['credentials'] })
      queryClient.invalidateQueries({ queryKey: ['ubiquiti-hosts'] })
    } catch (exc: any) {
      toast(exc.message, 'danger')
    } finally {
      setCredBusy(false)
    }
  }

  const ubiquitiHosts = hosts.filter((h: any) => h.kind === 'ubiquiti')
  const currentId = selected ?? ubiquitiHosts[0]?.id
  const current = ubiquitiHosts.find((h: any) => h.id === currentId)

  const { data: devicesData, isLoading: devicesLoading } = useQuery({
    queryKey: ['ubiquiti-devices', currentId],
    queryFn: () => (currentId ? get(`/ubiquiti/${currentId}/devices`) : null),
    refetchInterval: 15000,
    enabled: !!currentId,
  })

  const { data: alarmsData } = useQuery({
    queryKey: ['ubiquiti-alarms', currentId],
    queryFn: () => (currentId ? get(`/ubiquiti/${currentId}/alarms`) : null),
    refetchInterval: 30000,
    enabled: !!currentId,
  })

  const restartDevice = async (mac: string, name: string) => {
    const ok = await confirm({ title: 'Redémarrer', message: `Redémarrer « ${name} » ?` })
    if (!ok) return
    try {
      await post(`/ubiquiti/${currentId}/devices/${mac}/restart`)
      toast(`Redémarrage de ${name} lancé`, 'ok')
      queryClient.invalidateQueries({ queryKey: ['ubiquiti-devices', currentId] })
    } catch (e: any) {
      toast(e.message || 'Erreur au redémarrage', 'danger')
    }
  }

  if (isLoading) {
    return (
      <Page>
        <div className="panel p-12 grid place-items-center">
          <Spinner size={22} />
        </div>
      </Page>
    )
  }

  const devices = devicesData?.devices || []
  const info = devicesData?.info || {}
  const errors = devicesData?.errors || []
  const alarms = alarmsData?.alarms || []

  const online = devices.filter((d: any) => d.state === 1)
  const offline = devices.filter((d: any) => d.state !== 1)
  const upgradable = devices.filter((d: any) => d.upgradable)

  return (
    <Page>
      <PageHeader
        title="Ubiquiti UniFi"
        subtitle={ubiquitiHosts.length > 0 ? current?.name : undefined}
        actions={
          <button className="btn-primary" onClick={() => setAddOpen(true)}>
            <Plus size={15} />
            {ubiquitiHosts.length === 0 ? 'Ajouter un contrôleur' : 'Ajouter'}
          </button>
        }
      />

      {ubiquitiHosts.length === 0 ? (
        <div className="panel">
          <Empty
            title="Aucun contrôleur UniFi"
            hint="Ajoute ton Cloud Gateway ou ton Dream Machine pour superviser tes devices UniFi."
            action={
              <button className="btn-primary" onClick={() => setAddOpen(true)}>
                <Plus size={15} />
                Ajouter
              </button>
            }
          />
        </div>
      ) : (
        <>
          {/* Résumé */}
      <div className="grid grid-cols-2 lg:grid-cols-4 gap-3 mb-4">
        <div className="panel p-3 flex items-center gap-3">
          <div className="w-9 h-9 rounded-lg bg-accent/10 grid place-items-center">
            <Router size={16} className="text-accent" />
          </div>
          <div>
            <div className="text-lg font-semibold text-mist-100">{info.devices_total ?? 0}</div>
            <div className="text-xs text-ink-500">Devices</div>
          </div>
        </div>
        <div className="panel p-3 flex items-center gap-3">
          <div className="w-9 h-9 rounded-lg bg-success/10 grid place-items-center">
            <Users size={16} className="text-success" />
          </div>
          <div>
            <div className="text-lg font-semibold text-mist-100">{info.clients_total ?? 0}</div>
            <div className="text-xs text-ink-500">Clients</div>
          </div>
        </div>
        <div className="panel p-3 flex items-center gap-3">
          <div className="w-9 h-9 rounded-lg bg-danger/10 grid place-items-center">
            <Wifi size={16} className="text-danger" />
          </div>
          <div>
            <div className="text-lg font-semibold text-mist-100">{info.devices_disconnected ?? 0}</div>
            <div className="text-xs text-ink-500">Déconnectés</div>
          </div>
        </div>
        <div className="panel p-3 flex items-center gap-3">
          <div className="w-9 h-9 rounded-lg bg-warn/10 grid place-items-center">
            <RefreshCw size={16} className="text-warn" />
          </div>
          <div>
            <div className="text-lg font-semibold text-mist-100">{info.devices_upgradable ?? 0}</div>
            <div className="text-xs text-ink-500">MàJ dispo</div>
          </div>
        </div>
      </div>

      {/* Devices */}
      <div className="panel mb-4">
        <SectionTitle right={devicesLoading ? <Spinner size={14} /> : <span className="text-xs text-ink-500">{devices.length} device(s)</span>}>
          Devices
        </SectionTitle>
        {devices.length === 0 ? (
          <Empty title="Aucun device" hint="Aucun device UniFi détecté sur ce contrôleur." />
        ) : (
          <div className="overflow-x-auto">
            <table className="w-full text-sm">
              <thead>
                <tr className="text-left text-xs text-ink-500 border-b border-ink-800">
                  <th className="py-2 pr-3">Nom</th>
                  <th className="py-2 pr-3">Type</th>
                  <th className="py-2 pr-3">Modèle</th>
                  <th className="py-2 pr-3">Statut</th>
                  <th className="py-2 pr-3">CPU</th>
                  <th className="py-2 pr-3">Mémoire</th>
                  <th className="py-2 pr-3">Clients</th>
                  <th className="py-2 pr-3">Firmware</th>
                  <th className="py-2 pr-3">IP</th>
                  <th className="py-2"></th>
                </tr>
              </thead>
              <tbody className="divide-y divide-ink-800">
                {devices.map((dev: any) => (
                  <tr key={dev.id} className="hover:bg-ink-850/50">
                    <td className="py-2 pr-3 font-medium text-mist-200">
                      <div className="flex items-center gap-2">
                        {dev.type === 'uap' && <Wifi size={14} className="text-accent" />}
                        {dev.type === 'usw' && <HardDrive size={14} className="text-accent" />}
                        {dev.type === 'ugw' && <Router size={14} className="text-accent" />}
                        {dev.type === 'udm' && <MonitorSmartphone size={14} className="text-accent" />}
                        {!['uap', 'usw', 'ugw', 'udm'].includes(dev.type) && <Signal size={14} className="text-accent" />}
                        {dev.name}
                      </div>
                    </td>
                    <td className="py-2 pr-3 text-ink-500">{dev.type?.toUpperCase()}</td>
                    <td className="py-2 pr-3 text-ink-500">{dev.model}</td>
                    <td className="py-2 pr-3">
                      <div className="flex items-center gap-1.5">
                        <StatusDot status={dev.state === 1 ? 'online' : 'offline'} />
                        <span className="text-xs">{dev.state === 1 ? 'Connecté' : 'Déconnecté'}</span>
                      </div>
                    </td>
                    <td className="py-2 pr-3">
                      {dev.live_cpu != null ? (
                        <span className={clsx(dev.live_cpu > 80 && 'text-danger')}>
                          {dev.live_cpu.toFixed(0)}%
                        </span>
                      ) : (
                        <span className="text-ink-600">—</span>
                      )}
                    </td>
                    <td className="py-2 pr-3">
                      {dev.live_mem != null ? (
                        <span className={clsx(dev.live_mem > 80 && 'text-danger')}>
                          {dev.live_mem.toFixed(0)}%
                        </span>
                      ) : (
                        <span className="text-ink-600">—</span>
                      )}
                    </td>
                    <td className="py-2 pr-3">{dev.live_clients ?? dev.clients ?? 0}</td>
                    <td className="py-2 pr-3">
                      <span className={clsx(dev.upgradable && 'text-warn')}>
                        {dev.version}
                        {dev.upgradable && ' *'}
                      </span>
                    </td>
                    <td className="py-2 pr-3 text-ink-500">{dev.ip}</td>
                    <td className="py-2 text-right">
                      <button
                        className="btn-icon"
                        title="Redémarrer"
                        onClick={() => restartDevice(dev.mac, dev.name)}
                      >
                        <RefreshCw size={13} />
                      </button>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
      </div>

      {/* Alertes et erreurs */}
      <div className="grid lg:grid-cols-2 gap-4">
        <div className="panel">
          <SectionTitle right={errors.length > 0 && <Badge tone="danger">{errors.length}</Badge>}>
            Erreurs & avertissements
          </SectionTitle>
          {errors.length === 0 ? (
            <Empty title="Tout va bien" hint="Aucun problème détecté sur les devices." />
          ) : (
            <div className="space-y-2">
              {errors.map((err: any, i: number) => (
                <div
                  key={i}
                  className={clsx(
                    'flex items-start gap-2 rounded-lg px-3 py-2 text-sm',
                    err.severity === 'critical' && 'bg-danger/10 text-danger',
                    err.severity === 'warning' && 'bg-warn/10 text-warn',
                    err.severity === 'info' && 'bg-accent/10 text-accent',
                  )}
                >
                  <AlertTriangle size={14} className="shrink-0 mt-0.5" />
                  <div>
                    <div className="font-medium">{err.message}</div>
                    <div className="text-xs opacity-70">{err.device} · {err.type}</div>
                  </div>
                </div>
              ))}
            </div>
          )}
        </div>

        <div className="panel">
          <SectionTitle right={alarms.length > 0 && <Badge tone="danger">{alarms.length}</Badge>}>
            Alertes UniFi
          </SectionTitle>
          {alarms.length === 0 ? (
            <Empty title="Aucune alerte" hint="Pas d'alerte active sur le contrôleur." />
          ) : (
            <div className="space-y-2">
              {alarms.slice(0, 20).map((alarm: any) => (
                <div
                  key={alarm.id}
                  className={clsx(
                    'flex items-start gap-2 rounded-lg px-3 py-2 text-sm',
                    alarm.severity === 'critical' && 'bg-danger/10 text-danger',
                    alarm.severity === 'high' && 'bg-warn/10 text-warn',
                    alarm.severity === 'warning' && 'bg-warn/10 text-warn',
                    alarm.severity === 'info' && 'bg-accent/10 text-accent',
                  )}
                >
                  <AlertTriangle size={14} className="shrink-0 mt-0.5" />
                  <div>
                    <div className="font-medium">{alarm.message}</div>
                    <div className="text-xs opacity-70">{alarm.device} · {alarm.type}</div>
                  </div>
                </div>
              ))}
            </div>
          )}
        </div>
      </div>
      </>
    )}

      <Modal
        open={addOpen}
        onClose={() => setAddOpen(false)}
        title="Ajouter une clé API UniFi"
        width="max-w-md"
        footer={
          <>
            <button className="btn-ghost" onClick={() => setAddOpen(false)}>Annuler</button>
            <button
              className="btn-primary"
              disabled={credBusy || !credForm.name.trim() || !credForm.secret.trim()}
              onClick={createCredential}
            >
              {credBusy ? <Spinner size={14} /> : <Plus size={15} />}
              Enregistrer
            </button>
          </>
        }
      >
        <form onSubmit={createCredential} className="space-y-4">
          <div className="space-y-1.5">
            <label>Nom de la clé</label>
            <input
              value={credForm.name}
              onChange={(e) => setCredForm({ ...credForm, name: e.target.value })}
              placeholder="ex. UniFi Cloud Gateway"
              className="w-full"
              autoFocus
            />
          </div>
          <div className="space-y-1.5">
            <label>Clé API Site Manager (cloud)</label>
            <input
              type="password"
              value={credForm.secret}
              onChange={(e) => setCredForm({ ...credForm, secret: e.target.value })}
              placeholder="Colle la clé API ici…"
              className="w-full font-mono text-sm"
            />
            <p className="text-xs text-ink-500">
              Créée sur <a href="https://unifi.ui.com/api" target="_blank" className="text-accent hover:underline">unifi.ui.com/api</a> —{' '}
              <b>pas</b> dans UniFi OS. Cette clé permet l'accès cloud depuis n'importe où.
            </p>
          </div>
          <div className="space-y-1.5">
            <label>Adresse IP locale <span className="text-ink-600">(optionnel)</span></label>
            <input
              value={credForm.address}
              onChange={(e) => setCredForm({ ...credForm, address: e.target.value })}
              placeholder="ex. 192.168.1.1 — laisser vide pour cloud"
              className="w-full font-mono text-sm"
            />
            <p className="text-xs text-ink-500">
              Laissez vide pour utiliser l'API cloud UniFi. Renseignez l'IP uniquement si vous
              préférez l'accès direct (nécessite d'être sur le même réseau).
            </p>
          </div>
        </form>
      </Modal>
    </Page>
  )
}
