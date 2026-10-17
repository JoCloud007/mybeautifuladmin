import { FitAddon } from '@xterm/addon-fit'
import { WebLinksAddon } from '@xterm/addon-web-links'
import { Terminal as XTerm } from '@xterm/xterm'
import { useEffect, useRef } from 'react'
import { wsUrl } from '@/lib/api'

const THEME = {
  background: '#0b0e14',
  foreground: '#c2ccdb',
  cursor: '#00d4aa',
  cursorAccent: '#0b0e14',
  selectionBackground: '#00d4aa33',
  black: '#141924',
  red: '#ff4d6d',
  green: '#00d4aa',
  yellow: '#ffb020',
  blue: '#3b9dff',
  magenta: '#a97bff',
  cyan: '#48e5c2',
  white: '#c2ccdb',
  brightBlack: '#4a5567',
  brightRed: '#ff7d95',
  brightGreen: '#48e5c2',
  brightYellow: '#ffc95c',
  brightBlue: '#74bcff',
  brightMagenta: '#c4a3ff',
  brightCyan: '#7df0d8',
  brightWhite: '#e6ecf5',
}

export type TermState = 'connecting' | 'open' | 'closed'

export const FONT_STACKS: Record<string, string> = {
  'JetBrains Mono': '"JetBrains Mono", ui-monospace, SFMono-Regular, Menlo, monospace',
  'SF Mono': 'ui-monospace, SFMono-Regular, "SF Mono", Menlo, monospace',
  Menlo: 'Menlo, Monaco, "Courier New", monospace',
  'Fira Code': '"Fira Code", "JetBrains Mono", ui-monospace, monospace',
  Système: 'monospace',
}

export interface TermPrefs {
  fontFamily: string
  fontSize: number
  lineHeight: number
  cursorStyle: 'bar' | 'block' | 'underline'
  cursorBlink: boolean
  scrollback: number
  ttl: string
  restore: boolean
}

export const DEFAULT_PREFS: TermPrefs = {
  fontFamily: 'JetBrains Mono',
  fontSize: 13,
  lineHeight: 1.25,
  cursorStyle: 'bar',
  cursorBlink: true,
  scrollback: 8000,
  ttl: '30m',
  restore: true,
}

/**
 * Vue d'une session terminal.
 *
 * Le shell vit côté API : cette vue ne fait que s'y attacher. Fermer l'onglet
 * du navigateur, changer de page ou perdre le réseau détache le client sans
 * tuer le shell — on se rattache ensuite avec `sessionId` et l'API rejoue ce
 * qui a défilé entre-temps.
 */
export function TerminalView({
  hostId,
  container,
  sessionId,
  prefs,
  active,
  onState,
  onSession,
}: {
  hostId: number
  container?: string
  sessionId?: string
  prefs: TermPrefs
  active?: boolean
  onState?: (state: TermState) => void
  onSession?: (id: string, resumed: boolean) => void
}) {
  const holder = useRef<HTMLDivElement>(null)
  const term = useRef<XTerm | null>(null)
  const socketRef = useRef<WebSocket | null>(null)
  const fitRef = useRef<FitAddon | null>(null)
  // L'identifiant de rattachement ne vaut qu'à l'ouverture : le mémoriser dans
  // une ref évite que l'identifiant renvoyé par le serveur ne relance l'effet.
  const resumeId = useRef(sessionId)

  // Les préférences purement visuelles s'appliquent à chaud : les remettre dans
  // les dépendances de l'effet reconstruirait le terminal à chaque réglage.
  useEffect(() => {
    if (!term.current) return
    term.current.options.fontFamily = FONT_STACKS[prefs.fontFamily] ?? FONT_STACKS['JetBrains Mono']
    term.current.options.fontSize = prefs.fontSize
    term.current.options.lineHeight = prefs.lineHeight
    term.current.options.cursorStyle = prefs.cursorStyle
    term.current.options.cursorBlink = prefs.cursorBlink
    term.current.options.scrollback = prefs.scrollback
  }, [prefs])

  useEffect(() => {
    if (!holder.current) return
    const xterm = new XTerm({
      theme: THEME,
      fontFamily: FONT_STACKS[prefs.fontFamily] ?? FONT_STACKS['JetBrains Mono'],
      fontSize: prefs.fontSize,
      lineHeight: prefs.lineHeight,
      cursorBlink: prefs.cursorBlink,
      cursorStyle: prefs.cursorStyle,
      scrollback: prefs.scrollback,
      allowProposedApi: true,
      macOptionIsMeta: true,
    })
    term.current = xterm
    const fit = new FitAddon()
    fitRef.current = fit
    xterm.loadAddon(fit)
    xterm.loadAddon(new WebLinksAddon())
    xterm.open(holder.current)

    // Fit synchrone si le conteneur est déjà mesurable ; sinon on retente
    // dans requestAnimationFrame. Le WebSocket doit être créé APRÈS le fit
    // pour que cols/rows envoyées au serveur soient correctes.
    let cols = xterm.cols
    let rows = xterm.rows
    try {
      fit.fit()
      cols = xterm.cols
      rows = xterm.rows
    } catch {
      /* conteneur pas encore mesurable */
    }
    requestAnimationFrame(() => {
      try {
        fit.fit()
      } catch {
        /* conteneur pas encore mesurable */
      }
    })

    onState?.('connecting')
    const socket = new WebSocket(
      wsUrl(`/ws/terminal/${hostId}`, {
        ...(container ? { container } : {}),
        ...(resumeId.current ? { session: resumeId.current } : {}),
        ttl: prefs.ttl,
        cols,
        rows,
      }),
    )
    socketRef.current = socket

    socket.onopen = () => {
      onState?.('open')
      xterm.focus()
      // Renvoyer les dimensions actuelles au cas où elles auraient changé
      // entre la création du WS et son ouverture (onglet inactif, etc.).
      socket.send(JSON.stringify({ t: 'r', cols: xterm.cols, rows: xterm.rows }))
    }

    socket.onmessage = (event) => {
      const message = JSON.parse(event.data)
      if (message.t === 'o' || message.t === 'e') xterm.write(message.d)
      else if (message.t === 'session') {
        resumeId.current = message.id
        onSession?.(message.id, message.resumed)
      }
    }

    socket.onclose = () => {
      onState?.('closed')
      xterm.write('\r\n\x1b[38;5;244m── détaché ──\x1b[0m\r\n')
    }

    const dataSub = xterm.onData((data) => {
      if (socket.readyState === WebSocket.OPEN) socket.send(JSON.stringify({ t: 'i', d: data }))
    })

    const resizeSub = xterm.onResize(() => {
      if (socket.readyState === WebSocket.OPEN) {
        socket.send(JSON.stringify({ t: 'r', cols: xterm.cols, rows: xterm.rows }))
      }
    })

    const observer = new ResizeObserver(() => {
      try {
        fit.fit()
      } catch {
        /* le conteneur est masqué */
      }
    })
    observer.observe(holder.current)

    const keepAlive = window.setInterval(() => {
      if (socket.readyState === WebSocket.OPEN) socket.send(JSON.stringify({ t: 'ping' }))
    }, 25000)

    return () => {
      window.clearInterval(keepAlive)
      observer.disconnect()
      dataSub.dispose()
      resizeSub.dispose()
      socket.onclose = null
      socket.close()
      xterm.dispose()
      term.current = null
      socketRef.current = null
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [hostId, container])

  // Changer la rétention s'applique aussi aux sessions déjà ouvertes.
  useEffect(() => {
    if (socketRef.current?.readyState === WebSocket.OPEN) {
      socketRef.current.send(JSON.stringify({ t: 'ttl', value: prefs.ttl }))
    }
  }, [prefs.ttl])

  // Quand l'onglet redevient visible, forcer un refit après que le navigateur
  // ait recalculé le layout (double rAF pour être sûr), puis renvoyer la
  // taille au serveur pour que le PTY soit à jour.
  useEffect(() => {
    if (!active || !fitRef.current || !term.current) return
    let raf1 = 0
    let raf2 = 0
    raf1 = requestAnimationFrame(() => {
      raf2 = requestAnimationFrame(() => {
        try {
          fitRef.current?.fit()
          const socket = socketRef.current
          const t = term.current
          if (socket?.readyState === WebSocket.OPEN && t) {
            socket.send(JSON.stringify({ t: 'r', cols: t.cols, rows: t.rows }))
          }
        } catch {
          /* conteneur pas encore mesurable */
        }
      })
    })
    return () => {
      cancelAnimationFrame(raf1)
      cancelAnimationFrame(raf2)
    }
  }, [active])

  return (
    <div
      ref={holder}
      className="w-full h-full [&_.xterm]:h-full [&_.xterm-screen]:!bg-transparent"
    />
  )
}
