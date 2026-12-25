import SwiftUI
import UIKit

/// Console texte d'un invité Proxmox : le port série d'une VM, le tty d'un
/// conteneur.
///
/// Le rendu et la barre de touches sont ceux du terminal SSH de l'app — même
/// émulateur `TerminalEmulator`, mêmes préférences, mêmes touches — parce que
/// c'est le même geste : lire un shell d'administration. Seul le transport
/// change (`PVETerminalConnection` parle à `termproxy` via l'API).
struct PVEConsoleView: View {
    let hostID: Int
    let kind: GuestKind
    let vmid: Int
    var node: String?
    /// Lien vers la console native de Proxmox, quand la fiche l'a reçu : dernier
    /// recours si `termproxy` refuse d'ouvrir le canal.
    var consoleURL: String?

    @Environment(SessionStore.self) private var session

    @State private var connection = PVETerminalConnection()
    @State private var isKeyboardActive = false
    @State private var controlArmed = false

    /// Marge de chaque côté du canevas, retirée du calcul des colonnes.
    private static let horizontalInset: CGFloat = 6

    private var prefs: TerminalPrefs { TerminalPrefsStore.shared.prefs }

    private var metrics: PVETerminalMetrics {
        let prefs = self.prefs
        let font = prefs.font(size: prefs.fontSize)
        let boldFont = prefs.font(size: prefs.fontSize, bold: true)
        let width = Double(("M" as NSString).size(withAttributes: [.font: font]).width)
        return PVETerminalMetrics(font: font, boldFont: boldFont, charWidth: width,
                                  lineHeight: Double(font.lineHeight) * prefs.lineSpacing)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            consoleCanvas
            keyBar
        }
        .background(Color.terminalBackground)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .task {
            guard let profile = session.activeProfile else { return }
            connection.emulator.setScrollbackLimit(prefs.scrollbackLines)
            connection.connect(profile: profile, hostID: hostID, kind: kind, vmid: vmid,
                               node: node)
        }
        .onDisappear { connection.disconnect() }
    }

    // MARK: - En-tête

    private var header: some View {
        HStack(spacing: 8) {
            StatusBadge(text: connection.statusLabel, color: statusColor,
                        symbol: statusSymbol)
            Text("\(kind.label) \(vmid)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(Color.terminalForeground.opacity(0.6))
            Spacer(minLength: 6)
            if let url = consoleURL.flatMap(URL.init(string:)) {
                Link(destination: url) {
                    Label("Ouvrir dans Proxmox", systemImage: "arrow.up.right.square")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Color.terminalForeground)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color.white.opacity(0.06))
    }

    private var statusColor: Color {
        switch connection.phase {
        case .open: Palette.ok
        case .connecting: Palette.warn
        case .idle, .closed: Palette.danger
        }
    }

    private var statusSymbol: String {
        switch connection.phase {
        case .open: "checkmark.circle.fill"
        case .connecting: "clock.arrow.circlepath"
        case .idle, .closed: "xmark.octagon.fill"
        }
    }

    // MARK: - Canevas

    private var consoleCanvas: some View {
        let size = metrics
        return GeometryReader { geometry in
            // La marge sort du calcul : la compter donnerait une ou deux colonnes
            // de trop, et la dernière serait rognée au lieu d'être repliée.
            let usableWidth = geometry.size.width - Self.horizontalInset * 2
            let columns = max(20, Int(usableWidth / size.charWidth))
            let rows = max(6, Int(geometry.size.height / size.lineHeight))

            ScrollViewReader { proxy in
                ScrollView([.vertical]) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(connection.emulator.displayLines(includingScrollback: true)) { line in
                            PVETerminalLine(line: line, font: size.font, boldFont: size.boldFont,
                                            charWidth: size.charWidth, lineHeight: size.lineHeight,
                                            cursor: line.isCursorLine ? cursor() : nil)
                                .id(line.id)
                        }
                        // Ancre de bas de page : viser la dernière ligne ne suffit
                        // pas quand elle est vide.
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Self.horizontalInset)
                    .padding(.vertical, 4)
                }
                .scrollDismissesKeyboard(.never)
                .onChange(of: connection.emulator.revision) { _, _ in
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            }
            .onChange(of: columns) { _, _ in connection.resize(columns: columns, rows: rows) }
            .onChange(of: rows) { _, _ in connection.resize(columns: columns, rows: rows) }
            .task(id: "\(columns)x\(rows)") {
                connection.resize(columns: columns, rows: rows)
            }
            .overlay {
                switch connection.phase {
                case .connecting:
                    ProgressView()
                        .controlSize(.large)
                        .tint(.white)
                case .closed(let reason):
                    if let reason {
                        Text(reason)
                            .font(.footnote)
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.white.opacity(0.85))
                            .padding(12)
                            .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 10))
                            .padding(12)
                    }
                default:
                    EmptyView()
                }
            }
            .background(
                PVEKeyboardCapture(isActive: $isKeyboardActive) { text in
                    guard !controlArmed else {
                        if let character = text.first {
                            connection.sendKey(.control(character))
                        }
                        controlArmed = false
                        return
                    }
                    connection.send(text)
                } onDeleteBackward: {
                    connection.sendKey(.backspace)
                } onSpecialKey: { key in
                    connection.sendKey(key)
                }
            )
            .contentShape(Rectangle())
            .onTapGesture { isKeyboardActive = true }
        }
    }

    private func cursor() -> PVETerminalCursor? {
        let emulator = connection.emulator
        guard emulator.isCursorVisible else { return nil }
        return PVETerminalCursor(column: emulator.cursorColumn,
                                 style: prefs.cursorStyle,
                                 blinks: prefs.cursorBlinks)
    }

    // MARK: - Barre de touches

    private var keyBar: some View {
        VStack(spacing: 0) {
            Divider().overlay(Color.white.opacity(0.12))
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    PVEKeyCap(label: "^", isArmed: controlArmed) { controlArmed.toggle() }
                    PVEKeyCap(label: "esc") { connection.sendKey(.escape) }
                    PVEKeyCap(label: "⇥") { connection.sendKey(.tab) }
                    Divider().frame(height: 22).overlay(Color.white.opacity(0.15))
                    PVEKeyCap(label: "←") { connection.sendKey(.left) }
                    PVEKeyCap(label: "↓") { connection.sendKey(.down) }
                    PVEKeyCap(label: "↑") { connection.sendKey(.up) }
                    PVEKeyCap(label: "→") { connection.sendKey(.right) }
                    Divider().frame(height: 22).overlay(Color.white.opacity(0.15))
                    PVEKeyCap(label: "^C") { connection.sendKey(.control("C")) }
                    PVEKeyCap(label: "^D") { connection.sendKey(.control("D")) }
                    PVEKeyCap(label: "^Z") { connection.sendKey(.control("Z")) }
                    PVEKeyCap(label: "^L") { connection.sendKey(.control("L")) }
                    PVEKeyCap(label: "⇞") { connection.sendKey(.pageUp) }
                    PVEKeyCap(label: "⇟") { connection.sendKey(.pageDown) }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            }
            .background(Color(.sRGB, red: 0.09, green: 0.11, blue: 0.14, opacity: 1))
        }
    }
}

// MARK: - Métriques de rendu

/// Tout ce que le rendu d'une ligne a besoin de savoir, résolu une fois.
private struct PVETerminalMetrics {
    let font: UIFont
    let boldFont: UIFont
    let charWidth: Double
    let lineHeight: Double
}

private struct PVETerminalCursor {
    let column: Int
    let style: TerminalCursorStyle
    let blinks: Bool
}

/// Une ligne de console, en fragments de style homogène — la même découpe que
/// l'écran de terminal SSH, sans quoi un `htop` ne se lirait pas pareil.
private struct PVETerminalLine: View {
    let line: TerminalDisplayLine
    let font: UIFont
    let boldFont: UIFont
    let charWidth: Double
    let lineHeight: Double
    let cursor: PVETerminalCursor?

    var body: some View {
        ZStack(alignment: .leading) {
            HStack(spacing: 0) {
                ForEach(Array(line.runs.enumerated()), id: \.offset) { _, run in
                    Text(run.text)
                        .font(Font(run.style.bold ? boldFont : font))
                        .italic(run.style.italic)
                        .underline(run.style.underline)
                        .foregroundStyle(foreground(run.style))
                        .background(background(run.style))
                        .opacity(run.style.faint ? 0.6 : 1)
                }
            }

            if let cursor {
                TerminalCursorView(style: cursor.style, blinks: cursor.blinks,
                                   charWidth: charWidth, lineHeight: lineHeight)
                    .offset(x: Double(cursor.column) * charWidth)
            }
        }
        .frame(height: lineHeight, alignment: .leading)
        .textSelection(.enabled)
    }

    private func foreground(_ style: TerminalStyle) -> Color {
        let source = style.inverse ? style.background : style.foreground
        if style.inverse, case .default = source { return Color.terminalBackground }
        return source.color(isBackground: false, bold: style.bold) ?? Color.terminalForeground
    }

    private func background(_ style: TerminalStyle) -> Color {
        let source = style.inverse ? style.foreground : style.background
        if style.inverse, case .default = source { return Color.terminalForeground }
        return source.color(isBackground: true, bold: false) ?? .clear
    }
}

private struct PVEKeyCap: View {
    let label: String
    var isArmed: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 13, weight: .medium, design: .monospaced))
                .foregroundStyle(isArmed ? Color.terminalBackground : Color.terminalForeground)
                .frame(minWidth: 34, minHeight: 30)
                .background(isArmed ? Color.accentColor : Color.white.opacity(0.09),
                            in: RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Capture clavier

/// Capte les frappes sans `TextField` : un champ imposerait son édition
/// (autocorrection, composition) là où une console veut chaque octet tel quel.
private struct PVEKeyboardCapture: UIViewRepresentable {
    @Binding var isActive: Bool
    let onText: (String) -> Void
    let onDeleteBackward: () -> Void
    let onSpecialKey: (TerminalKey) -> Void

    func makeUIView(context: Context) -> KeyInputView {
        let view = KeyInputView()
        view.onText = onText
        view.onDeleteBackward = onDeleteBackward
        view.onSpecialKey = onSpecialKey
        return view
    }

    func updateUIView(_ view: KeyInputView, context: Context) {
        view.onText = onText
        view.onDeleteBackward = onDeleteBackward
        view.onSpecialKey = onSpecialKey
        if isActive, !view.isFirstResponder {
            view.becomeFirstResponder()
        } else if !isActive, view.isFirstResponder {
            view.resignFirstResponder()
        }
    }

    final class KeyInputView: UIView, UIKeyInput {
        var onText: ((String) -> Void)?
        var onDeleteBackward: (() -> Void)?
        var onSpecialKey: ((TerminalKey) -> Void)?

        override var canBecomeFirstResponder: Bool { true }

        var hasText: Bool { true }

        func insertText(_ text: String) {
            // Le clavier iOS envoie « \n » pour la touche retour ; un tty attend
            // un retour chariot.
            onText?(text == "\n" ? "\r" : text)
        }

        func deleteBackward() {
            onDeleteBackward?()
        }

        var keyboardType: UIKeyboardType {
            get { .asciiCapable }
            set { _ = newValue }
        }

        var autocorrectionType: UITextAutocorrectionType {
            get { .no }
            set { _ = newValue }
        }

        var autocapitalizationType: UITextAutocapitalizationType {
            get { .none }
            set { _ = newValue }
        }

        var spellCheckingType: UITextSpellCheckingType {
            get { .no }
            set { _ = newValue }
        }

        var smartQuotesType: UITextSmartQuotesType {
            get { .no }
            set { _ = newValue }
        }

        var smartDashesType: UITextSmartDashesType {
            get { .no }
            set { _ = newValue }
        }

        var smartInsertDeleteType: UITextSmartInsertDeleteType {
            get { .no }
            set { _ = newValue }
        }

        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            var handled = false
            for press in presses {
                guard let key = press.key else { continue }
                if key.modifierFlags.contains(.control),
                   let character = key.charactersIgnoringModifiers.first,
                   character.isLetter {
                    onSpecialKey?(.control(character))
                    handled = true
                    continue
                }
                switch key.keyCode {
                case .keyboardUpArrow: onSpecialKey?(.up); handled = true
                case .keyboardDownArrow: onSpecialKey?(.down); handled = true
                case .keyboardLeftArrow: onSpecialKey?(.left); handled = true
                case .keyboardRightArrow: onSpecialKey?(.right); handled = true
                case .keyboardEscape: onSpecialKey?(.escape); handled = true
                case .keyboardTab: onSpecialKey?(.tab); handled = true
                case .keyboardHome: onSpecialKey?(.home); handled = true
                case .keyboardEnd: onSpecialKey?(.end); handled = true
                case .keyboardPageUp: onSpecialKey?(.pageUp); handled = true
                case .keyboardPageDown: onSpecialKey?(.pageDown); handled = true
                default: break
                }
            }
            if !handled {
                super.pressesBegan(presses, with: event)
            }
        }
    }
}
