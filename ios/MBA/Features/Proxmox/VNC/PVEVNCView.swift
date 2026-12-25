import SwiftUI
import UIKit

/// Écran graphique d'un invité Proxmox, dessiné dans l'app.
///
/// Le flux RFB est relayé par l'API (voir `RFBConnection`) : l'iPhone n'a ni le
/// jeton d'API Proxmox ni un certificat PVE accepté, et une iframe vers
/// l'interface Proxmox demanderait en plus une session ouverte sur
/// l'hyperviseur. Ici le framebuffer est rendu par SwiftUI, avec le ticket VNC
/// comme mot de passe RFB.
struct PVEVNCView: View {
    let hostID: Int
    let kind: GuestKind
    let vmid: Int
    var isRunning: Bool = true

    @Environment(SessionStore.self) private var session

    @State private var connection = RFBConnection()
    @State private var isFit = true
    @State private var isFocused = false
    @State private var rightClickArmed = false
    @State private var attempt = 0

    var body: some View {
        VStack(spacing: 8) {
            toolbar
            screen
            footer
        }
        .task(id: attempt) { connect() }
        .onDisappear { connection.disconnect() }
    }

    // MARK: - Barre d'outils

    private var toolbar: some View {
        HStack(spacing: 6) {
            StatusBadge(text: statusLabel, color: statusColor, symbol: statusSymbol)

            Spacer(minLength: 4)

            PVEVNCAction(label: isFit ? "Ajusté" : "1:1", symbol: "arrow.up.left.and.arrow.down.right") {
                isFit.toggle()
            }
            PVEVNCAction(label: "Ctrl+Alt+Suppr", symbol: "command") {
                connection.sendCtrlAltDel()
            }
            .disabled(connection.phase != .open)
            PVEVNCAction(label: "Clic droit", symbol: "cursorarrow.click.2", isArmed: rightClickArmed) {
                rightClickArmed.toggle()
            }
            PVEVNCAction(label: "Focus", symbol: "keyboard", isArmed: isFocused) {
                isFocused.toggle()
            }
            .disabled(connection.phase != .open)
            PVEVNCAction(label: "Reconnecter", symbol: "arrow.clockwise") {
                attempt += 1
            }
        }
    }

    private var statusLabel: String {
        if !isRunning { return "Invité éteint" }
        switch connection.phase {
        case .open: return "Écran connecté"
        case .connecting: return "Connexion…"
        case .idle, .closed: return "Déconnecté"
        }
    }

    private var statusColor: Color {
        if !isRunning { return Palette.idle }
        switch connection.phase {
        case .open: return Palette.ok
        case .connecting: return Palette.warn
        case .idle, .closed: return Palette.danger
        }
    }

    private var statusSymbol: String {
        if !isRunning { return "power.circle" }
        switch connection.phase {
        case .open: return "checkmark.circle.fill"
        case .connecting: return "clock.arrow.circlepath"
        case .idle, .closed: return "xmark.octagon.fill"
        }
    }

    // MARK: - Écran

    private var screen: some View {
        ZStack {
            Color.black
            if isRunning, let image = connection.image {
                framebuffer(image)
            }
            overlay
        }
        .frame(maxWidth: .infinity)
        .frame(height: 380)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .background(
            // Le clavier n'existe pas dans l'image : une vue invisible capture
            // les frappes tant que l'utilisateur ne lui a pas donné le focus.
            VNCKeyboardCapture(isActive: $isFocused,
                              onCharacter: { connection.sendCharacter($0) },
                              onControl: { connection.sendControl($0) },
                              onKeysym: { connection.tapKey($0) })
        )
    }

    @ViewBuilder
    private func framebuffer(_ image: CGImage) -> some View {
        let natural = CGSize(width: CGFloat(image.width), height: CGFloat(image.height))
        if isFit {
            GeometryReader { geometry in
                let scale = min(geometry.size.width / max(1, natural.width),
                                geometry.size.height / max(1, natural.height))
                canvas(image, size: CGSize(width: natural.width * scale,
                                           height: natural.height * scale),
                       scale: scale)
                    .frame(width: geometry.size.width, height: geometry.size.height)
            }
        } else {
            // 1:1 : un écran 1024 × 768 ne tient pas sur un iPhone, d'où le
            // défilement plutôt qu'un écrasement des pixels.
            ScrollView([.horizontal, .vertical]) {
                canvas(image, size: natural, scale: 1)
            }
        }
    }

    private func canvas(_ image: CGImage, size: CGSize, scale: CGFloat) -> some View {
        Image(decorative: image, scale: 1)
            .resizable()
            .interpolation(.none)
            .frame(width: size.width, height: size.height)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        isFocused = true
                        // `mask` 1 = bouton gauche maintenu pendant le geste,
                        // ce qui donne le glisser-déposer sans code en plus.
                        sendPointer(value.location, scale: scale, mask: rightClickArmed ? 4 : 1)
                    }
                    .onEnded { value in
                        sendPointer(value.location, scale: scale, mask: 0)
                    }
            )
    }

    @ViewBuilder
    private var overlay: some View {
        if !isRunning {
            stateOverlay(
                title: "Invité éteint",
                message: "Une machine arrêtée n'a pas d'écran. Démarre-la pour ouvrir sa console graphique.",
                symbol: "power.circle",
                showsRetry: false)
        } else {
            switch connection.phase {
            case .connecting, .idle:
                VStack(spacing: 10) {
                    ProgressView().controlSize(.large)
                    Text("Ouverture de l'écran graphique…")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.7))
                }
                .padding(16)
                .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 12))
            case .closed(let reason):
                stateOverlay(
                    title: "Écran indisponible",
                    message: reason ?? "L'hyperviseur a fermé le canal VNC.",
                    symbol: "display.trianglebadge.exclamationmark",
                    showsRetry: true)
            case .open:
                EmptyView()
            }
        }
    }

    private func stateOverlay(title: String, message: String, symbol: String,
                              showsRetry: Bool) -> some View {
        VStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.title)
                .foregroundStyle(.white.opacity(0.8))
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
            Text(message)
                .font(.caption)
                .multilineTextAlignment(.center)
                .foregroundStyle(.white.opacity(0.7))
            if showsRetry {
                Button("Réessayer", systemImage: "arrow.clockwise") { attempt += 1 }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
        }
        .padding(18)
        .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 14))
        .padding(16)
    }

    // MARK: - Pied

    private var footer: some View {
        HStack(spacing: 6) {
            Text("Le presse-papiers n'est pas partagé : la saisie passe par le clavier.")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Button("Coller le texte", systemImage: "doc.on.clipboard") {
                if let text = UIPasteboard.general.string { connection.sendCutText(text) }
            }
            .font(.caption2)
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .disabled(connection.phase != .open)
        }
    }

    // MARK: - Réseau

    private func connect() {
        guard isRunning, let api = session.client, let profile = session.activeProfile else {
            return
        }
        connection.connect(api: api, profile: profile, hostID: hostID, kind: kind, vmid: vmid)
    }

    /// Les coordonnées du geste sont dans la vue, le protocole attend des pixels
    /// du framebuffer.
    private func sendPointer(_ location: CGPoint, scale: CGFloat, mask: Int) {
        let safeScale = scale > 0 ? scale : 1
        let width = max(1, connection.framebuffer.width)
        let height = max(1, connection.framebuffer.height)
        let x = min(max(Int((location.x / safeScale).rounded()), 0), width - 1)
        let y = min(max(Int((location.y / safeScale).rounded()), 0), height - 1)
        connection.sendPointer(x: x, y: y, mask: mask)
    }
}

// MARK: - Boutons

private struct PVEVNCAction: View {
    let label: String
    let symbol: String
    var isArmed: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: symbol).imageScale(.small)
                Text(label)
                    .font(.system(size: 9, weight: .medium))
                    .lineLimit(1)
            }
            .frame(minWidth: 44, minHeight: 34)
            .padding(.horizontal, 4)
            .foregroundStyle(isArmed ? Color.white : Color.secondary)
            .background(isArmed ? Color.accentColor : Color(.secondarySystemBackground),
                        in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Capture clavier

/// Capte les frappes pour l'écran distant.
///
/// Un écran graphique n'a pas de champ de saisie : sans cette vue invisible,
/// aucune touche n'atteindrait la VM. `UIKeyInput` donne le texte et
/// l'effacement, `pressesBegan` les flèches et les combinaisons d'un clavier
/// matériel — de quoi composer Ctrl+Alt+Suppr autrement qu'avec le bouton.
private struct VNCKeyboardCapture: UIViewRepresentable {
    @Binding var isActive: Bool
    let onCharacter: (Character) -> Void
    let onControl: (Character) -> Void
    let onKeysym: (UInt32) -> Void

    func makeUIView(context: Context) -> KeyInputView {
        let view = KeyInputView()
        view.onCharacter = onCharacter
        view.onControl = onControl
        view.onKeysym = onKeysym
        return view
    }

    func updateUIView(_ view: KeyInputView, context: Context) {
        view.onCharacter = onCharacter
        view.onControl = onControl
        view.onKeysym = onKeysym
        if isActive, !view.isFirstResponder {
            view.becomeFirstResponder()
        } else if !isActive, view.isFirstResponder {
            view.resignFirstResponder()
        }
    }

    final class KeyInputView: UIView, UIKeyInput {
        var onCharacter: ((Character) -> Void)?
        var onControl: ((Character) -> Void)?
        var onKeysym: ((UInt32) -> Void)?

        override var canBecomeFirstResponder: Bool { true }

        var hasText: Bool { true }

        func insertText(_ text: String) {
            for character in text {
                switch character {
                case "\n", "\r": onKeysym?(RFBKeysym.enter)
                case "\t": onKeysym?(RFBKeysym.tab)
                default: onCharacter?(character)
                }
            }
        }

        func deleteBackward() {
            onKeysym?(RFBKeysym.backspace)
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
                    onControl?(character)
                    handled = true
                    continue
                }
                switch key.keyCode {
                case .keyboardUpArrow: onKeysym?(RFBKeysym.up); handled = true
                case .keyboardDownArrow: onKeysym?(RFBKeysym.down); handled = true
                case .keyboardLeftArrow: onKeysym?(RFBKeysym.left); handled = true
                case .keyboardRightArrow: onKeysym?(RFBKeysym.right); handled = true
                case .keyboardEscape: onKeysym?(RFBKeysym.escape); handled = true
                case .keyboardTab: onKeysym?(RFBKeysym.tab); handled = true
                case .keyboardHome: onKeysym?(RFBKeysym.home); handled = true
                case .keyboardEnd: onKeysym?(RFBKeysym.end); handled = true
                case .keyboardPageUp: onKeysym?(RFBKeysym.pageUp); handled = true
                case .keyboardPageDown: onKeysym?(RFBKeysym.pageDown); handled = true
                case .keyboardDeleteForward: onKeysym?(RFBKeysym.delete); handled = true
                default: break
                }
            }
            if !handled {
                super.pressesBegan(presses, with: event)
            }
        }
    }
}
