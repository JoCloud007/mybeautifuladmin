import SwiftUI
import UIKit

/// Réglages du terminal, avec aperçu en direct.
///
/// Le choix d'une police ou d'une taille ne se juge pas de tête : l'aperçu
/// au-dessus des réglages montre exactement ce que donnera le shell, curseur
/// compris.
struct TerminalPrefsView: View {
    @Environment(\.dismiss) private var dismiss

    private var store: TerminalPrefsStore { TerminalPrefsStore.shared }
    private var prefs: TerminalPrefs { TerminalPrefsStore.shared.prefs }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TerminalPrefsPreview(prefs: prefs)
                        .listRowInsets(EdgeInsets(top: 8, leading: 4, bottom: 8, trailing: 4))
                        .listRowBackground(Color.clear)
                } header: {
                    Text("Aperçu")
                }

                Section {
                    Picker("Police", selection: binding(\.fontFamily)) {
                        ForEach(TerminalFontFamily.allCases) { family in
                            Text(family.label).tag(family)
                        }
                    }
                    Picker("Taille", selection: binding(\.fontSize)) {
                        ForEach(TerminalPrefs.fontSizes, id: \.self) { size in
                            Text("\(Int(size)) pt").tag(size)
                        }
                    }
                    Picker("Interligne", selection: binding(\.lineSpacing)) {
                        ForEach(TerminalPrefs.lineSpacings, id: \.self) { value in
                            Text(String(format: "× %.1f", value)).tag(value)
                        }
                    }
                } header: {
                    Text("Texte")
                } footer: {
                    Text("Cinq polices à pas fixe : au-delà, on ne choisit plus, on cherche. La grille de colonnes du terminal suit la police retenue.")
                }

                Section {
                    Picker("Curseur", selection: binding(\.cursorStyle)) {
                        ForEach(TerminalCursorStyle.allCases) { style in
                            Text(style.label).tag(style)
                        }
                    }
                    Toggle("Curseur clignotant", isOn: binding(\.cursorBlinks))
                } header: {
                    Text("Curseur")
                }

                Section {
                    Picker("Historique", selection: binding(\.scrollbackLines)) {
                        ForEach(TerminalPrefs.scrollbackChoices, id: \.self) { lines in
                            Text("\(lines) lignes").tag(lines)
                        }
                    }
                    Picker("Survie après détachement", selection: binding(\.ttl)) {
                        ForEach(TerminalTTL.allCases) { choice in
                            Text(choice.label).tag(choice)
                        }
                    }
                    Toggle("Rouvrir les sessions au lancement", isOn: binding(\.autoReopen))
                } header: {
                    Text("Session")
                } footer: {
                    Text("La durée de survie part vers le serveur sous la forme `{t:'ttl'}` et s'applique aux sessions déjà ouvertes. Une session détachée n'est pas tuée : elle reste listable dans l'écran Terminal, et l'option ci-dessus la rattache à l'ouverture de l'app.")
                }
            }
            .navigationTitle("Réglages du terminal")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Terminé") { dismiss() }
                }
            }
        }
    }

    /// Liaison vers une préférence : l'écriture passe par le magasin, qui
    /// persiste et notifie l'écran de terminal en même temps.
    private func binding<Value>(_ keyPath: WritableKeyPath<TerminalPrefs, Value>) -> Binding<Value> {
        let current = prefs
        let prefsStore = TerminalPrefsStore.shared
        return Binding(get: { current[keyPath: keyPath] },
                       set: { value in prefsStore.update { $0[keyPath: keyPath] = value } })
    }
}

// MARK: - Aperçu

private struct TerminalPrefsPreview: View {
    let prefs: TerminalPrefs

    var body: some View {
        let font = prefs.font(size: prefs.fontSize)
        let height = Double(font.lineHeight) * prefs.lineSpacing

        return VStack(alignment: .leading, spacing: 0) {
            row("math@ubuntu:~$ uptime", font: font, height: height,
                color: Color.terminalForeground)
            row(" 10:42:07 up 12 days,  3:14,  1 user", font: font, height: height,
                color: Color.terminalForeground.opacity(0.85))
            row("math@ubuntu:~$ ", font: font, height: height,
                color: Color.terminalForeground, showsCursor: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.terminalBackground, in: RoundedRectangle(cornerRadius: 12))
    }

    private func row(_ text: String, font: UIFont, height: Double,
                     color: Color, showsCursor: Bool = false) -> some View {
        HStack(spacing: 0) {
            Text(text)
                .font(Font(font))
                .foregroundStyle(color)
            if showsCursor {
                TerminalCursorView(style: prefs.cursorStyle,
                                   blinks: prefs.cursorBlinks,
                                   charWidth: Self.width(of: font),
                                   lineHeight: height)
            }
            Spacer(minLength: 0)
        }
        .frame(height: height, alignment: .leading)
    }

    /// Avance d'un caractère — « M » sert de référence sur une police à pas fixe.
    static func width(of font: UIFont) -> Double {
        Double(("M" as NSString).size(withAttributes: [.font: font]).width)
    }
}

// MARK: - Curseur

/// Curseur du terminal : bloc, barre ou soulignement, clignotant ou fixe.
///
/// Partagé entre l'aperçu des réglages et l'écran de terminal, pour que le
/// réglage montre exactement ce qui s'affichera.
struct TerminalCursorView: View {
    let style: TerminalCursorStyle
    let blinks: Bool
    let charWidth: Double
    let lineHeight: Double

    @State private var visible = true

    var body: some View {
        shape
            .opacity(visible || !blinks ? 1 : 0)
            .task(id: blinks) {
                guard blinks else {
                    visible = true
                    return
                }
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(530))
                    visible.toggle()
                }
            }
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private var shape: some View {
        switch style {
        case .block:
            Rectangle()
                .fill(Color.terminalForeground)
                .frame(width: max(4, charWidth), height: max(6, lineHeight * 0.9))
        case .bar:
            Rectangle()
                .fill(Color.terminalForeground)
                .frame(width: 2, height: max(6, lineHeight * 0.9))
        case .underline:
            Rectangle()
                .fill(Color.terminalForeground)
                .frame(width: max(4, charWidth), height: 2)
        }
    }
}
