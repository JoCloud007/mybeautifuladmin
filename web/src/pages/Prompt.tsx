import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query'
import clsx from 'clsx'
import {
  MessageSquare,
  MoreHorizontal,
  Pencil,
  Plus,
  Send,
  Sparkles,
  Square,
  Trash2,
  Wrench,
} from 'lucide-react'
import { useEffect, useRef, useState } from 'react'
import { useNavigate, useParams } from 'react-router-dom'
import { Page, PageHeader } from '@/components/PageHeader'
import {
  Badge,
  Empty,
  Modal,
  Spinner,
  useConfirm,
  useToast,
} from '@/components/ui'
import { del, get, post, sse } from '@/lib/api'

interface Session {
  id: number
  title: string
  endpoint_id: number
  model: string
  endpoint_name: string
  endpoint_kind: string
  created_at: string
  updated_at: string
}

interface Message {
  id: number
  role: 'user' | 'assistant' | 'tool'
  content: string
  tool_calls?: any[]
  tool_results?: any[]
  stats?: any
  created_at: string
}

interface StreamChunk {
  type: 'content' | 'tool_call' | 'tool_result' | 'done' | 'error' | 'finished'
  content?: string
  name?: string
  arguments?: any
  output?: string
  error?: string
}

export function PromptPage() {
  const { id } = useParams<{ id: string }>()
  const navigate = useNavigate()
  const queryClient = useQueryClient()
  const toast = useToast()
  const confirm = useConfirm()
  const scroller = useRef<HTMLDivElement>(null)
  const abortRef = useRef<AbortController | null>(null)

  const [input, setInput] = useState('')
  const [streaming, setStreaming] = useState(false)
  const [streamMessages, setStreamMessages] = useState<Message[]>([])
  const [newSessionOpen, setNewSessionOpen] = useState(false)
  const [editingSession, setEditingSession] = useState<Session | null>(null)

  const sessionId = id ? Number(id) : null

  const { data: sessions = [] } = useQuery<Session[]>({
    queryKey: ['prompt-sessions'],
    queryFn: () => get('/prompt/sessions'),
  })

  const { data: endpointsData } = useQuery({
    queryKey: ['ai-overview'],
    queryFn: () => get('/ai/overview'),
  })

  const { data: sessionDetail, isLoading: sessionLoading } = useQuery<{ messages: Message[] } & Session>({
    queryKey: ['prompt-session', sessionId],
    queryFn: () => get(`/prompt/sessions/${sessionId}`),
    enabled: !!sessionId,
  })

  const endpoints = endpointsData?.endpoints ?? []

  const messages = sessionDetail?.messages ?? []
  const allMessages = streaming ? streamMessages : messages

  useEffect(() => {
    if (scroller.current) {
      scroller.current.scrollTop = scroller.current.scrollHeight
    }
  }, [allMessages, streaming])

  const createSession = useMutation({
    mutationFn: (body: { title: string; endpoint_id: number; model: string }) =>
      post('/prompt/sessions', body),
    onSuccess: (data: Session) => {
      queryClient.invalidateQueries({ queryKey: ['prompt-sessions'] })
      navigate(`/prompt/${data.id}`)
      setNewSessionOpen(false)
    },
    onError: (err: any) => toast(err.message, 'danger'),
  })

  const deleteSession = useMutation({
    mutationFn: (sid: number) => del(`/prompt/sessions/${sid}`),
    onSuccess: () => {
      queryClient.invalidateQueries({ queryKey: ['prompt-sessions'] })
      if (sessionId) navigate('/prompt')
    },
    onError: (err: any) => toast(err.message, 'danger'),
  })

  const renameSession = useMutation({
    mutationFn: ({ sid, title }: { sid: number; title: string }) =>
      post(`/prompt/sessions/${sid}`, { title }),
    onSuccess: () => {
      queryClient.invalidateQueries({ queryKey: ['prompt-sessions'] })
      queryClient.invalidateQueries({ queryKey: ['prompt-session', sessionId] })
      setEditingSession(null)
    },
    onError: (err: any) => toast(err.message, 'danger'),
  })

  const handleDelete = async (sid: number) => {
    const ok = await confirm({
      title: 'Supprimer cette conversation ?',
      message: 'Elle sera définitivement effacée.',
      danger: true,
      confirmLabel: 'Supprimer',
    })
    if (ok) deleteSession.mutate(sid)
  }

  const sendMessage = async () => {
    if (!input.trim() || !sessionId || streaming) return

    const userMsg: Message = {
      id: -Date.now(),
      role: 'user',
      content: input.trim(),
      created_at: new Date().toISOString(),
    }

    setStreamMessages([...messages, userMsg])
    setInput('')
    setStreaming(true)
    abortRef.current = new AbortController()

    try {
      const assistantMsg: Message = {
        id: -Date.now() - 1,
        role: 'assistant',
        content: '',
        created_at: new Date().toISOString(),
      }
      let currentMsgs = [...messages, userMsg, assistantMsg]

      for await (const chunk of sse(
        `/prompt/sessions/${sessionId}/chat`,
        { content: userMsg.content },
        abortRef.current.signal,
      )) {
        const c = chunk as StreamChunk
        if (c.type === 'error') {
          toast(c.error || 'Erreur', 'danger')
          break
        }
        if (c.type === 'content' && c.content) {
          assistantMsg.content += c.content
          const assistantIdx = currentMsgs.findIndex((m) => m.id === assistantMsg.id)
          if (assistantIdx !== -1) {
            currentMsgs = [
              ...currentMsgs.slice(0, assistantIdx),
              { ...assistantMsg },
              ...currentMsgs.slice(assistantIdx + 1),
            ]
          }
          setStreamMessages(currentMsgs)
        }
        if (c.type === 'tool_call') {
          const toolMsg: Message = {
            id: -Date.now() - Math.random(),
            role: 'tool',
            content: `🔧 ${c.name}…`,
            created_at: new Date().toISOString(),
          }
          currentMsgs = [...currentMsgs, toolMsg]
          setStreamMessages(currentMsgs)
        }
        if (c.type === 'tool_result') {
          const resultMsg: Message = {
            id: -Date.now() - Math.random(),
            role: 'tool',
            content: `✓ ${c.name}`,
            created_at: new Date().toISOString(),
          }
          currentMsgs = [...currentMsgs, resultMsg]
          setStreamMessages(currentMsgs)
        }
        if (c.type === 'done') {
          break
        }
      }

      queryClient.invalidateQueries({ queryKey: ['prompt-session', sessionId] })
    } catch (exc: any) {
      if (exc.name !== 'AbortError') toast(exc.message, 'danger')
    } finally {
      setStreaming(false)
      setStreamMessages([])
      abortRef.current = null
    }
  }

  const stop = () => abortRef.current?.abort()

  const currentEndpoint = endpoints.find((e: any) => e.id === sessionDetail?.endpoint_id)
  const currentModels = currentEndpoint?.models ?? []

  return (
    <Page>
      <div className="flex flex-1 min-h-0 -m-3 sm:-m-5 h-[calc(100vh-3.5rem)]">
        {/* Sidebar */}
        <aside className="w-64 border-r border-ink-800 bg-ink-950/40 flex flex-col shrink-0">
          <div className="p-3 border-b border-ink-800">
            <button
              className="btn-primary w-full justify-center"
              onClick={() => setNewSessionOpen(true)}
            >
              <Plus size={15} />
              Nouvelle conversation
            </button>
          </div>
          <div className="flex-1 overflow-y-auto p-2 space-y-1">
            {sessions.length === 0 && (
              <p className="text-xs text-ink-500 text-center py-6">
                Aucune conversation. Crée-en une pour commencer.
              </p>
            )}
            {sessions.map((s) => (
              <div
                key={s.id}
                className={clsx(
                  'group flex items-center gap-2 rounded-lg px-2.5 py-2 text-sm cursor-pointer transition-colors',
                  s.id === sessionId
                    ? 'bg-accent/10 text-accent font-medium'
                    : 'text-mist-400 hover:text-mist-100 hover:bg-ink-800',
                )}
                onClick={() => navigate(`/prompt/${s.id}`)}
              >
                <MessageSquare size={14} className="shrink-0" />
                <span className="truncate flex-1">{s.title}</span>
                {s.id === sessionId && (
                  <div className="flex items-center gap-1 opacity-0 group-hover:opacity-100">
                    <button
                      className="btn-icon p-1"
                      onClick={(e) => {
                        e.stopPropagation()
                        setEditingSession(s)
                      }}
                    >
                      <Pencil size={12} />
                    </button>
                    <button
                      className="btn-icon p-1 text-danger"
                      onClick={(e) => {
                        e.stopPropagation()
                        handleDelete(s.id)
                      }}
                    >
                      <Trash2 size={12} />
                    </button>
                  </div>
                )}
              </div>
            ))}
          </div>
        </aside>

        {/* Main chat area */}
        <div className="flex-1 flex flex-col min-w-0">
          {sessionId && sessionDetail ? (
            <>
              <PageHeader
                title={sessionDetail.title}
                subtitle={`${sessionDetail.endpoint_name} · ${sessionDetail.model}`}
                actions={
                  <div className="flex items-center gap-2">
                    <select
                      value={sessionDetail.model}
                      onChange={async (e) => {
                        await post(`/prompt/sessions/${sessionId}`, { model: e.target.value })
                        queryClient.invalidateQueries({ queryKey: ['prompt-session', sessionId] })
                      }}
                      className="text-xs py-1 font-mono"
                      disabled={streaming}
                    >
                      {currentModels.map((m: any) => (
                        <option key={m.name} value={m.name}>
                          {m.name}
                        </option>
                      ))}
                    </select>
                  </div>
                }
              />

              <div
                ref={scroller}
                className="flex-1 overflow-y-auto p-4 space-y-4"
              >
                {allMessages.length === 0 && (
                  <div className="flex flex-col items-center justify-center h-full text-center space-y-4">
                    <div className="w-16 h-16 rounded-2xl bg-accent/10 border border-accent/20 grid place-items-center">
                      <Sparkles size={28} className="text-accent" />
                    </div>
                    <div>
                      <h3 className="text-lg font-semibold text-mist-100">Prompt Agent</h3>
                      <p className="text-sm text-ink-500 mt-1 max-w-md">
                        Discute avec l'assistant intelligent de ton infrastructure. Il peut consulter
                        l'état de tes hôtes, tes conteneurs, tes services et exécuter des actions.
                      </p>
                    </div>
                  </div>
                )}

                {allMessages.map((msg, index) => (
                  <MessageBubble key={`${msg.id}-${index}`} message={msg} />
                ))}

                {streaming && (
                  <div className="flex items-center gap-2 text-xs text-ink-500">
                    <Spinner size={12} />
                    L'agent réfléchit…
                  </div>
                )}
              </div>

              <div className="border-t border-ink-800 p-3 bg-ink-950/40">
                <div className="flex items-end gap-2 max-w-4xl mx-auto">
                  <textarea
                    value={input}
                    onChange={(e) => setInput(e.target.value)}
                    onKeyDown={(e) => {
                      if (e.key === 'Enter' && !e.shiftKey) {
                        e.preventDefault()
                        sendMessage()
                      }
                    }}
                    rows={2}
                    placeholder="Pose une question sur ton infrastructure…"
                    className="flex-1 resize-none text-sm"
                    disabled={streaming}
                  />
                  {streaming ? (
                    <button className="btn-danger h-[38px]" onClick={stop}>
                      <Square size={14} />
                    </button>
                  ) : (
                    <button
                      className="btn-primary h-[38px]"
                      onClick={sendMessage}
                      disabled={!input.trim()}
                    >
                      <Send size={15} />
                    </button>
                  )}
                </div>
              </div>
            </>
          ) : (
            <div className="flex-1 flex flex-col items-center justify-center text-center p-8">
              <Empty
                icon={<MessageSquare size={36} />}
                title="Prompt Agent"
                hint="Sélectionne une conversation ou crée-en une nouvelle pour discuter avec l'assistant de ton infrastructure."
                action={
                  <button className="btn-primary" onClick={() => setNewSessionOpen(true)}>
                    <Plus size={15} />
                    Nouvelle conversation
                  </button>
                }
              />
            </div>
          )}
        </div>
      </div>

      <NewSessionModal
        open={newSessionOpen}
        onClose={() => setNewSessionOpen(false)}
        endpoints={endpoints}
        onCreate={(data) => createSession.mutate(data)}
        busy={createSession.isPending}
      />

      <RenameModal
        open={editingSession !== null}
        session={editingSession}
        onClose={() => setEditingSession(null)}
        onRename={(title) =>
          editingSession && renameSession.mutate({ sid: editingSession.id, title })
        }
        busy={renameSession.isPending}
      />
    </Page>
  )
}

function MessageBubble({ message }: { message: Message }) {
  if (message.role === 'tool') {
    return (
      <div className="flex items-center gap-2 text-xs text-ink-500 py-1">
        <Wrench size={12} />
        <span>{message.content}</span>
      </div>
    )
  }

  const isUser = message.role === 'user'
  return (
    <div className={clsx('flex', isUser ? 'justify-end' : 'justify-start')}>
      <div
        className={clsx(
          'rounded-xl px-4 py-3 max-w-[85%] text-[13px] leading-relaxed whitespace-pre-wrap break-words',
          isUser
            ? 'bg-accent/12 border border-accent/25 text-mist-100'
            : 'bg-ink-800 border border-ink-750 text-mist-200',
        )}
      >
        {message.content || <Spinner size={13} className="text-ink-500" />}
      </div>
    </div>
  )
}

function NewSessionModal({
  open,
  onClose,
  endpoints,
  onCreate,
  busy,
}: {
  open: boolean
  onClose: () => void
  endpoints: any[]
  onCreate: (data: { title: string; endpoint_id: number; model: string }) => void
  busy: boolean
}) {
  const [title, setTitle] = useState('Nouvelle conversation')
  const [endpointId, setEndpointId] = useState('')
  const [model, setModel] = useState('')

  const selectedEndpoint = endpoints.find((e: any) => String(e.id) === endpointId)

  useEffect(() => {
    if (open && endpoints.length > 0 && !endpointId) {
      const first = endpoints[0]
      setEndpointId(String(first.id))
      setModel(first.models?.[0]?.name ?? '')
    }
  }, [open, endpoints, endpointId])

  useEffect(() => {
    if (selectedEndpoint) {
      const models = selectedEndpoint.models ?? []
      if (!models.find((m: any) => m.name === model)) {
        setModel(models[0]?.name ?? '')
      }
    }
  }, [selectedEndpoint, model])

  const submit = () => {
    if (!endpointId || !model) return
    onCreate({ title: title || 'Nouvelle conversation', endpoint_id: Number(endpointId), model })
  }

  return (
    <Modal
      open={open}
      onClose={onClose}
      title="Nouvelle conversation"
      footer={
        <>
          <button className="btn-ghost" onClick={onClose} disabled={busy}>
            Annuler
          </button>
          <button className="btn-primary" onClick={submit} disabled={busy || !endpointId || !model}>
            {busy ? <Spinner /> : <Plus size={15} />}
            Créer
          </button>
        </>
      }
    >
      <div className="space-y-4">
        <div className="space-y-1.5">
          <label>Titre</label>
          <input value={title} onChange={(e) => setTitle(e.target.value)} className="w-full" />
        </div>
        <div className="space-y-1.5">
          <label>Endpoint</label>
          <select value={endpointId} onChange={(e) => setEndpointId(e.target.value)} className="w-full">
            <option value="">— choisir —</option>
            {endpoints.map((e: any) => (
              <option key={e.id} value={e.id}>
                {e.name} ({e.kind_label})
              </option>
            ))}
          </select>
        </div>
        <div className="space-y-1.5">
          <label>Modèle</label>
          <select value={model} onChange={(e) => setModel(e.target.value)} className="w-full font-mono">
            <option value="">— choisir —</option>
            {(selectedEndpoint?.models ?? []).map((m: any) => (
              <option key={m.name} value={m.name}>
                {m.name}
              </option>
            ))}
          </select>
        </div>
      </div>
    </Modal>
  )
}

function RenameModal({
  open,
  session,
  onClose,
  onRename,
  busy,
}: {
  open: boolean
  session: Session | null
  onClose: () => void
  onRename: (title: string) => void
  busy: boolean
}) {
  const [title, setTitle] = useState('')

  useEffect(() => {
    if (session) setTitle(session.title)
  }, [session])

  return (
    <Modal
      open={open}
      onClose={onClose}
      title="Renommer"
      footer={
        <>
          <button className="btn-ghost" onClick={onClose} disabled={busy}>
            Annuler
          </button>
          <button className="btn-primary" onClick={() => onRename(title)} disabled={busy || !title.trim()}>
            {busy ? <Spinner /> : <Pencil size={15} />}
            Renommer
          </button>
        </>
      }
    >
      <input value={title} onChange={(e) => setTitle(e.target.value)} className="w-full" />
    </Modal>
  )
}
