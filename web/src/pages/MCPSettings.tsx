import { useQuery, useQueryClient } from '@tanstack/react-query'
import clsx from 'clsx'
import { Bot, Info, Plus, Save, Trash2 } from 'lucide-react'
import { useEffect, useState } from 'react'
import { Page, PageHeader, SectionTitle } from '@/components/PageHeader'
import { Badge, Empty, Modal, Spinner, useConfirm, useToast } from '@/components/ui'
import { del, get, patch, post, put } from '@/lib/api'
import { datetime } from '@/lib/format'

interface Policy {
  id: number
  name: string
  description: string | null
  read_only: boolean
  restrictions: Record<string, Record<string, boolean>>
  enabled: boolean
  created_at: string
  updated_at: string
}

const RESTRICTION_GROUPS: { key: string; label: string; items: { key: string; label: string }[] }[] = [
  {
    key: 'hosts',
    label: 'Hôtes',
    items: [
      { key: 'allow_create', label: 'Créer des hôtes' },
      { key: 'allow_update', label: 'Modifier des hôtes' },
      { key: 'allow_delete', label: 'Supprimer des hôtes' },
      { key: 'allow_power', label: 'Actions power (reboot, shutdown)' },
      { key: 'allow_exec', label: 'Exécuter des commandes SSH' },
      { key: 'allow_upgrade', label: 'Mise à jour automatique' },
    ],
  },
  {
    key: 'proxmox',
    label: 'Proxmox',
    items: [
      { key: 'allow_guest_power', label: 'Power VM/LXC (start/stop/reboot)' },
      { key: 'allow_config', label: 'Modifier config VM/LXC' },
      { key: 'allow_snapshots', label: 'Créer des snapshots' },
      { key: 'allow_delete_snapshots', label: 'Supprimer des snapshots' },
      { key: 'allow_rollback', label: 'Rollback snapshot' },
      { key: 'allow_clone', label: 'Cloner VM/LXC' },
      { key: 'allow_migrate', label: 'Migrer VM/LXC' },
    ],
  },
  {
    key: 'docker',
    label: 'Docker',
    items: [
      { key: 'allow_container_action', label: 'Start/stop/restart conteneurs' },
      { key: 'allow_compose_update', label: 'Docker compose pull + up -d' },
      { key: 'allow_prune', label: 'Docker system prune' },
    ],
  },
  {
    key: 'services',
    label: 'Services web',
    items: [
      { key: 'allow_manage', label: 'CRUD services web' },
    ],
  },
  {
    key: 'ai',
    label: 'IA',
    items: [
      { key: 'allow_chat', label: 'Chat avec modèles' },
      { key: 'allow_pull', label: 'Télécharger des modèles' },
      { key: 'allow_delete_model', label: 'Supprimer des modèles' },
    ],
  },
  {
    key: 'credentials',
    label: 'Identifiants',
    items: [
      { key: 'allow_manage', label: 'Gérer les identifiants' },
    ],
  },
  {
    key: 'inventory',
    label: 'Inventaire',
    items: [
      { key: 'allow_manage', label: 'Gérer l\'inventaire' },
    ],
  },
]

export function MCPSettingsPage() {
  const [addOpen, setAddOpen] = useState(false)
  const [editing, setEditing] = useState<Policy | null>(null)
  const queryClient = useQueryClient()
  const confirm = useConfirm()
  const toast = useToast()

  const { data: policies = [], isLoading } = useQuery({
    queryKey: ['mcp-policies'],
    queryFn: () => get('/mcp/policies'),
  })

  const remove = async (policy: Policy) => {
    if (policy.name === 'default') {
      toast('La policy « default » ne peut pas être supprimée', 'warn')
      return
    }
    const ok = await confirm({
      title: 'Supprimer cette policy ?',
      message: (
        <>
          <b className="text-mist-100">{policy.name}</b> sera définitivement supprimée.
        </>
      ),
      confirmLabel: 'Supprimer',
      danger: true,
    })
    if (!ok) return
    await del(`/mcp/policies/${policy.id}`)
    toast('Policy supprimée', 'ok')
    queryClient.invalidateQueries({ queryKey: ['mcp-policies'] })
  }

  return (
    <Page>
      <PageHeader
        title="MCP Server"
        subtitle="Configuration des capabilities du serveur MCP — contrôle ce que les assistants IA peuvent faire"
      />

      <div className="panel p-3.5 flex items-start gap-2.5 border-info/20 bg-info/[0.03] mb-4">
        <Info size={16} className="text-info shrink-0 mt-0.5" />
        <p className="text-[13px] text-mist-300 leading-relaxed">
          Le MCP server expose l'API de MyBeautifulAdmin aux assistants IA (Claude Desktop, Cursor,
          Windsurf…). Les policies définissent ce qui est autorisé : mode read-only, restrictions par
          domaine. Le MCP server récupère la policy active au démarrage.
        </p>
      </div>

      <ServerConfigSection />

      <div className="flex justify-end mb-4">
        <button className="btn-primary" onClick={() => setAddOpen(true)}>
          <Plus size={15} />
          Nouvelle policy
        </button>
      </div>

      {isLoading && (
        <div className="panel p-10 grid place-items-center">
          <Spinner size={20} />
        </div>
      )}

      {!isLoading && policies.length === 0 && (
        <div className="panel">
          <Empty
            icon={<Bot size={34} />}
            title="Aucune policy"
            hint="Crée une policy pour définir les capabilities du MCP server."
            action={
              <button className="btn-primary" onClick={() => setAddOpen(true)}>
                <Plus size={15} />
                Créer
              </button>
            }
          />
        </div>
      )}

      {policies.length > 0 && (
        <div className="space-y-3">
          {policies.map((policy: Policy) => (
            <div
              key={policy.id}
              className={clsx(
                'panel p-4 space-y-3',
                policy.enabled && 'border-l-2 border-l-accent',
              )}
            >
              <div className="flex items-start justify-between gap-3">
                <div className="min-w-0">
                  <div className="flex items-center gap-2">
                    <span className="text-sm font-medium text-mist-100">{policy.name}</span>
                    {policy.enabled && <Badge tone="ok">Active</Badge>}
                    {policy.read_only && <Badge tone="warn">Read-only</Badge>}
                    {policy.name === 'default' && <Badge tone="info">Défaut</Badge>}
                  </div>
                  {policy.description && (
                    <p className="text-xs text-ink-500 mt-0.5">{policy.description}</p>
                  )}
                </div>
                <div className="flex items-center gap-1 shrink-0">
                  <button className="btn-ghost py-1 px-2 text-xs" onClick={() => setEditing(policy)}>
                    Modifier
                  </button>
                  <button
                    className="btn-icon hover:text-danger"
                    onClick={() => remove(policy)}
                    title="Supprimer"
                  >
                    <Trash2 size={14} />
                  </button>
                </div>
              </div>

              <div className="flex flex-wrap gap-1.5">
                {RESTRICTION_GROUPS.map((group) => {
                  const groupRestr = policy.restrictions?.[group.key] ?? {}
                  const allowed = group.items.filter((i) => groupRestr[i.key] !== false)
                  const blocked = group.items.filter((i) => groupRestr[i.key] === false)
                  if (policy.read_only) {
                    return (
                      <span
                        key={group.key}
                        className="text-[11px] px-2 py-0.5 rounded bg-warn/10 text-warn border border-warn/20"
                      >
                        {group.label}: RO
                      </span>
                    )
                  }
                  return (
                    <span key={group.key} className="text-[11px] px-2 py-0.5 rounded bg-ink-800 border border-ink-700 text-ink-400">
                      {group.label}: {allowed.length}/{group.items.length}
                      {blocked.length > 0 && ` (${blocked.length} bloqué${blocked.length > 1 ? 's' : ''})`}
                    </span>
                  )
                })}
              </div>

              <div className="text-[11px] text-ink-500">
                Modifiée {datetime(policy.updated_at)}
              </div>
            </div>
          ))}
        </div>
      )}

      <PolicyModal open={addOpen} onClose={() => setAddOpen(false)} />
      <PolicyModal open={!!editing} policy={editing} onClose={() => setEditing(null)} />
    </Page>
  )
}

function ServerConfigSection() {
  const [editing, setEditing] = useState(false)
  const [busy, setBusy] = useState(false)
  const toast = useToast()
  const queryClient = useQueryClient()

  const { data: config, isLoading } = useQuery({
    queryKey: ['mcp-config'],
    queryFn: () => get('/mcp/config'),
  })

  const [form, setForm] = useState({ port: 3000, transport: 'stdio', host: '0.0.0.0' })

  useEffect(() => {
    if (config) setForm({ port: config.port, transport: config.transport, host: config.host })
  }, [config])

  const save = async () => {
    setBusy(true)
    try {
      await put('/mcp/config', form)
      toast('Configuration enregistrée', 'ok')
      queryClient.invalidateQueries({ queryKey: ['mcp-config'] })
      setEditing(false)
    } catch (exc: any) {
      toast(exc.message, 'danger')
    } finally {
      setBusy(false)
    }
  }

  if (isLoading) {
    return (
      <div className="panel p-6 grid place-items-center mb-4">
        <Spinner size={20} />
      </div>
    )
  }

  return (
    <div className="panel p-4 space-y-3 mb-4">
      <div className="flex items-center justify-between">
        <SectionTitle>Configuration du serveur</SectionTitle>
        {!editing && (
          <button className="btn-ghost text-xs py-1 px-2" onClick={() => setEditing(true)}>
            Modifier
          </button>
        )}
      </div>

      {editing ? (
        <div className="space-y-3">
          <div className="grid grid-cols-1 sm:grid-cols-3 gap-3">
            <div className="space-y-1.5">
              <label>Port</label>
              <input
                type="number"
                min={1}
                max={65535}
                value={form.port}
                onChange={(e) => setForm({ ...form, port: Number(e.target.value) })}
                className="w-full font-mono"
              />
            </div>
            <div className="space-y-1.5">
              <label>Transport</label>
              <select
                value={form.transport}
                onChange={(e) => setForm({ ...form, transport: e.target.value })}
                className="w-full"
              >
                <option value="stdio">stdio (Claude Desktop, Cursor…)</option>
                <option value="http">HTTP/SSE (port réseau)</option>
              </select>
            </div>
            <div className="space-y-1.5">
              <label>Host</label>
              <input
                value={form.host}
                onChange={(e) => setForm({ ...form, host: e.target.value })}
                placeholder="0.0.0.0"
                className="w-full font-mono"
              />
            </div>
          </div>
          <p className="text-[11px] text-ink-500">
            Le changement de port ou de transport nécessite un redémarrage du conteneur MCP.
          </p>
          <div className="flex justify-end gap-2">
            <button className="btn-ghost" onClick={() => setEditing(false)} disabled={busy}>
              Annuler
            </button>
            <button className="btn-primary" onClick={save} disabled={busy}>
              {busy ? <Spinner /> : <Save size={15} />}
              Enregistrer
            </button>
          </div>
        </div>
      ) : (
        <div className="space-y-3">
          <div className="grid grid-cols-1 sm:grid-cols-3 gap-3 text-sm">
            <div>
              <span className="metric-label block">Port</span>
              <span className="text-mist-100 font-mono">{config?.port ?? 3000}</span>
            </div>
            <div>
              <span className="metric-label block">Transport</span>
              <Badge tone={config?.transport === 'http' ? 'ok' : 'neutral'}>
                {config?.transport === 'http' ? 'HTTP/SSE' : 'stdio'}
              </Badge>
            </div>
            <div>
              <span className="metric-label block">Host</span>
              <span className="text-mist-100 font-mono">{config?.host ?? '0.0.0.0'}</span>
            </div>
          </div>

          <div className="panel p-3 bg-accent/[0.03] border-accent/20 space-y-2">
            <div className="text-xs font-medium text-mist-100">
              {config?.transport === 'http' ? 'Connexion HTTP' : 'Connexion stdio'}
            </div>
            {config?.transport === 'http' ? (
              <div className="space-y-1 text-[12px] text-mist-300 leading-relaxed">
                <p>
                  Le MCP server écoute sur <code className="font-mono text-mist-100">http://{config?.host ?? '0.0.0.0'}:{config?.port ?? 3000}</code>.
                </p>
                <p>
                  Configure ton client MCP (Claude Desktop, Cursor…) avec l'URL
                  <code className="font-mono text-mist-100"> http://&lt;host&gt;:{config?.port ?? 3000}</code>.
                </p>
              </div>
            ) : (
              <div className="space-y-1 text-[12px] text-mist-300 leading-relaxed">
                <p>
                  Le MCP server communique via <b>stdin/stdout</b>. Il est conçu pour être démarré
                  par le client MCP (Claude Desktop, Cursor, Windsurf…).
                </p>
                <p>
                  Dans la config du client, ajoute la commande :<br />
                  <code className="font-mono text-mist-100 text-[11px]">
                    docker compose -f /chemin/vers/mba/docker-compose.yml run --rm mcp
                  </code>
                </p>
              </div>
            )}
          </div>
        </div>
      )}
    </div>
  )
}

function PolicyModal({
  open,
  policy,
  onClose,
}: {
  open: boolean
  policy?: Policy | null
  onClose: () => void
}) {
  const editMode = !!policy
  const [form, setForm] = useState({
    name: '',
    description: '',
    read_only: false,
    enabled: true,
    restrictions: {} as Record<string, Record<string, boolean>>,
  })
  const [busy, setBusy] = useState(false)
  const queryClient = useQueryClient()
  const toast = useToast()

  useState(() => {
    if (!open) return
    setForm(
      policy
        ? {
            name: policy.name,
            description: policy.description ?? '',
            read_only: policy.read_only,
            enabled: policy.enabled,
            restrictions: policy.restrictions ?? {},
          }
        : {
            name: '',
            description: '',
            read_only: false,
            enabled: true,
            restrictions: {},
          },
    )
  })

  const setRestriction = (group: string, key: string, value: boolean) => {
    setForm((prev) => ({
      ...prev,
      restrictions: {
        ...prev.restrictions,
        [group]: {
          ...prev.restrictions[group],
          [key]: value,
        },
      },
    }))
  }

  const submit = async (event: React.FormEvent) => {
    event.preventDefault()
    if (!form.name.trim()) {
      toast('Le nom est obligatoire', 'warn')
      return
    }
    setBusy(true)
    try {
      const payload = {
        name: form.name,
        description: form.description || null,
        read_only: form.read_only,
        enabled: form.enabled,
        restrictions: form.restrictions,
      }
      if (editMode) await patch(`/mcp/policies/${policy!.id}`, payload)
      else await post('/mcp/policies', payload)
      toast(editMode ? 'Policy mise à jour' : 'Policy créée', 'ok')
      queryClient.invalidateQueries({ queryKey: ['mcp-policies'] })
      onClose()
    } catch (exc: any) {
      toast(exc.message, 'danger')
    } finally {
      setBusy(false)
    }
  }

  return (
    <Modal
      open={open}
      onClose={onClose}
      title={editMode ? `Modifier « ${policy?.name} »` : 'Nouvelle policy'}
      width="max-w-2xl"
      footer={
        <>
          <button className="btn-ghost" onClick={onClose}>
            Annuler
          </button>
          <button className="btn-primary" form="mcp-form" type="submit" disabled={busy}>
            {busy ? <Spinner /> : <Save size={15} />}
            {editMode ? 'Enregistrer' : 'Créer'}
          </button>
        </>
      }
    >
      <form id="mcp-form" onSubmit={submit} className="space-y-4 max-h-[70vh] overflow-y-auto pr-1">
        <div className="space-y-1.5">
          <label>Nom</label>
          <input
            value={form.name}
            onChange={(e) => setForm({ ...form, name: e.target.value })}
            placeholder="policy-production"
            required
            className="w-full"
          />
        </div>

        <div className="space-y-1.5">
          <label>Description</label>
          <input
            value={form.description}
            onChange={(e) => setForm({ ...form, description: e.target.value })}
            placeholder="Policy pour l'environnement de production"
            className="w-full"
          />
        </div>

        <div className="flex items-center gap-4">
          <label className="flex items-center gap-2.5 cursor-pointer">
            <input
              type="checkbox"
              checked={form.read_only}
              onChange={(e) => setForm({ ...form, read_only: e.target.checked })}
            />
            <span className="text-sm text-mist-100 normal-case tracking-normal font-normal">
              Mode read-only global
            </span>
          </label>
          <label className="flex items-center gap-2.5 cursor-pointer">
            <input
              type="checkbox"
              checked={form.enabled}
              onChange={(e) => setForm({ ...form, enabled: e.target.checked })}
            />
            <span className="text-sm text-mist-100 normal-case tracking-normal font-normal">
              Active
            </span>
          </label>
        </div>

        {form.read_only && (
          <div className="panel p-3 bg-warn/[0.03] border-warn/20">
            <p className="text-[13px] text-warn leading-relaxed">
              En mode read-only, toutes les mutations (création, modification, suppression, actions)
              sont bloquées. Seules les lectures sont autorisées.
            </p>
          </div>
        )}

        {!form.read_only && (
          <div className="space-y-4">
            <SectionTitle>Restrictions par domaine</SectionTitle>
            {RESTRICTION_GROUPS.map((group) => (
              <div key={group.key} className="panel p-3 space-y-2">
                <div className="text-sm font-medium text-mist-100">{group.label}</div>
                <div className="grid grid-cols-1 sm:grid-cols-2 gap-1.5">
                  {group.items.map((item) => (
                    <label
                      key={item.key}
                      className={clsx(
                        'flex items-center gap-2.5 rounded-lg px-3 py-2 cursor-pointer border transition-colors',
                        (form.restrictions[group.key]?.[item.key] ?? true)
                          ? 'bg-accent/[0.07] border-accent/30'
                          : 'bg-ink-850 border-ink-750 hover:border-ink-600',
                      )}
                    >
                      <input
                        type="checkbox"
                        checked={form.restrictions[group.key]?.[item.key] ?? true}
                        onChange={(e) => setRestriction(group.key, item.key, e.target.checked)}
                      />
                      <span className="text-[13px] text-mist-200 normal-case tracking-normal font-normal">
                        {item.label}
                      </span>
                    </label>
                  ))}
                </div>
              </div>
            ))}
          </div>
        )}
      </form>
    </Modal>
  )
}
