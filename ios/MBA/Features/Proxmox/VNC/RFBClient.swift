import CoreGraphics
import Foundation

/// Un framebuffer décodé, prêt à dessiner : quatre octets par pixel (R,G,B,X).
struct RFBFramebuffer: Equatable, Sendable {
    var width: Int = 0
    var height: Int = 0
    var pixels: Data = Data()
    /// Incrémenté à chaque mise à jour complète : la vue s'y abonne pour se
    /// redessiner une fois par lot de rectangles, pas une fois par rectangle.
    var revision: Int = 0

    var isEmpty: Bool { width <= 0 || height <= 0 || pixels.isEmpty }

    /// L'image CoreGraphics du tampon courant.
    ///
    /// Reconstruite à chaque révision : une mise à jour peut couvrir toute la
    /// surface, et un cache par rectangle coûterait plus qu'il ne rapporte sur
    /// une seule session affichée à la fois.
    func image() -> CGImage? {
        guard width > 0, height > 0, pixels.count >= width * height * 4 else { return nil }
        guard let provider = CGDataProvider(data: pixels as CFData) else { return nil }
        // `noneSkipLast` : le quatrième octet est ignoré, ce qui correspond
        // exactement aux pixels R,G,B,X que le client demande au serveur.
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: info, provider: provider, decode: nil,
                       shouldInterpolate: false, intent: .defaultIntent)
    }
}

/// Format de pixel RFB : les seize octets de description du protocole.
struct RFBPixelFormat: Equatable, Sendable {
    var bitsPerPixel: Int = 32
    var depth: Int = 24
    var bigEndian: Bool = true
    var trueColour: Bool = true
    var redMaximum: Int = 255
    var greenMaximum: Int = 255
    var blueMaximum: Int = 255
    // En big-endian, des décalages 24/16/8 donnent les octets [R, G, B, X] :
    // c'est l'ordre que `CGImage` attend et que `blit` recopie sans conversion.
    var redShift: Int = 24
    var greenShift: Int = 16
    var blueShift: Int = 8
}

extension RFBPixelFormat {
    /// 32 bits, octets dans l'ordre R,G,B,X : exactement la disposition qu'attend
    /// `CGImage`, donc rien à convertir au moment de dessiner.
    static let rgbx32 = RFBPixelFormat()

    var bytesPerPixel: Int { max(1, bitsPerPixel / 8) }

    var encoded: Data {
        let bytes: [UInt8] = [
            UInt8(clamping: bitsPerPixel),
            UInt8(clamping: depth),
            bigEndian ? 1 : 0,
            trueColour ? 1 : 0,
            UInt8(clamping: redMaximum >> 8), UInt8(truncatingIfNeeded: redMaximum),
            UInt8(clamping: greenMaximum >> 8), UInt8(truncatingIfNeeded: greenMaximum),
            UInt8(clamping: blueMaximum >> 8), UInt8(truncatingIfNeeded: blueMaximum),
            UInt8(clamping: redShift),
            UInt8(clamping: greenShift),
            UInt8(clamping: blueShift),
            0, 0, 0,
        ]
        return Data(bytes)
    }

    /// Lecture des seize octets tels qu'ils arrivent dans `ServerInit`.
    init?(bytes: [UInt8], offset: Int) {
        guard offset + 16 <= bytes.count else { return nil }
        bitsPerPixel = Int(bytes[offset])
        depth = Int(bytes[offset + 1])
        bigEndian = bytes[offset + 2] != 0
        trueColour = bytes[offset + 3] != 0
        redMaximum = Int(bytes[offset + 4]) << 8 | Int(bytes[offset + 5])
        greenMaximum = Int(bytes[offset + 6]) << 8 | Int(bytes[offset + 7])
        blueMaximum = Int(bytes[offset + 8]) << 8 | Int(bytes[offset + 9])
        redShift = Int(bytes[offset + 10])
        greenShift = Int(bytes[offset + 11])
        blueShift = Int(bytes[offset + 12])
    }

    /// Valeur du pixel, remise dans l'ordre des octets annoncé par le serveur.
    func pixel(in bytes: [UInt8], at offset: Int) -> UInt32 {
        switch bytesPerPixel {
        case 4:
            let first = UInt32(bytes[offset]), second = UInt32(bytes[offset + 1])
            let third = UInt32(bytes[offset + 2]), fourth = UInt32(bytes[offset + 3])
            return bigEndian
                ? (first << 24) | (second << 16) | (third << 8) | fourth
                : (fourth << 24) | (third << 16) | (second << 8) | first
        case 2:
            let first = UInt32(bytes[offset]), second = UInt32(bytes[offset + 1])
            return bigEndian ? (first << 8) | second : (second << 8) | first
        case 3:
            let first = UInt32(bytes[offset]), second = UInt32(bytes[offset + 1])
            let third = UInt32(bytes[offset + 2])
            return bigEndian
                ? (first << 16) | (second << 8) | third
                : (third << 16) | (second << 8) | first
        default:
            return UInt32(bytes[offset])
        }
    }

    /// Un canal ramené sur 8 bits, quelle que soit la largeur annoncée (5, 6, 8).
    func component(_ value: UInt32, shift: Int, maximum: Int) -> UInt8 {
        guard maximum > 0, shift >= 0, shift < 32 else { return 0 }
        let raw = (value >> UInt32(shift)) & UInt32(maximum)
        return UInt8(clamping: Int(raw) * 255 / maximum)
    }
}

// MARK: - Client

/// Client RFB 3.8 minimal : poignée de main, sécurité None ou VNC Auth, encodage
/// Raw, clavier, souris et presse-papiers.
///
/// Volontairement limité : ni CopieRect, ni Tight, ni Hextile, ni pseudo-encodage
/// de redimensionnement. MBA affiche l'écran d'une VM sur un réseau local ou un
/// VPN, où le Raw tient la cadence ; une implémentation complète serait un projet
/// à part entière avec ses propres pièges.
///
/// La classe ne fait aucune entrée/sortie : elle consomme des octets et rend les
/// messages à envoyer. Le transport WebSocket vit dans `RFBConnection`, ce qui
/// rend le protocole lisible et testable sans réseau.
final class RFBClient {
    enum Stage: Equatable {
        case version
        case security
        case challenge
        case securityResult
        case serverInit
        case ready
        case failed(String)
    }

    /// Ce que le protocole demande de faire au transport après ingestion.
    enum Effect: Equatable {
        case send(Data)
        case ready
        case updated
        case cutText(String)
        case bell
        case failed(String)
    }

    private(set) var stage: Stage = .version
    private(set) var desktopName = ""
    private(set) var framebuffer = RFBFramebuffer()
    private let password: String

    private var buffer: [UInt8] = []
    /// Format dans lequel le serveur envoie ses pixels : celui de `ServerInit`
    /// jusqu'à ce que notre `SetPixelFormat` soit pris en compte.
    private var sourceFormat = RFBPixelFormat.rgbx32
    private var pendingRectangles = 0

    /// Garde-fou : un framebuffer de 100 000 × 100 000 tiendrait dans un en-tête
    /// de 4 octets et viderait la mémoire de l'appareil.
    private static let maximumPixels = 16_000_000

    init(password: String = "") {
        self.password = password
    }

    // MARK: - Ingestion

    func ingest(_ data: Data) -> [Effect] {
        buffer.append(contentsOf: data)
        var effects: [Effect] = []
        if buffer.count > bufferLimit {
            buffer.removeAll()
            fail("Flux RFB trop volumineux.", &effects)
            return effects
        }
        while process(&effects) {}
        return effects
    }

    /// Plafond du tampon : au plus une trame complète. Pendant la poignée de
    /// main, un mégaoctet suffit ; une fois l'écran connu, il faut pouvoir tenir
    /// un rectangle Raw plein écran (largeur × hauteur × octets par pixel).
    private var bufferLimit: Int {
        switch stage {
        case .ready:
            return max(1 << 20, framebuffer.width * framebuffer.height
                * sourceFormat.bytesPerPixel + (64 << 10))
        case .version, .security, .challenge, .securityResult, .serverInit, .failed:
            return 1 << 20
        }
    }

    /// Un tour de lecture : vrai si des octets ont été consommés.
    private func process(_ effects: inout [Effect]) -> Bool {
        switch stage {
        case .failed:
            return false

        case .version:
            guard buffer.count >= 12 else { return false }
            let header = String(decoding: buffer[0..<12], as: UTF8.self)
            guard header.hasPrefix("RFB ") else {
                fail("Réponse RFB illisible.", &effects)
                return false
            }
            let offered = header.dropFirst(4).prefix(7)
            let minor = Int(offered.split(separator: ".").last ?? "") ?? 0
            guard minor >= 8 else {
                fail("Version RFB non gérée (\(offered)).", &effects)
                return false
            }
            consume(12)
            effects.append(.send(Data("RFB 003.008\n".utf8)))
            stage = .security
            return true

        case .security:
            guard buffer.count >= 1 else { return false }
            let count = byte(0)
            if count == 0 {
                // Liste vide : le serveur explique son refus.
                guard buffer.count >= 5 else { return false }
                let length = bigEndian32(1)
                guard buffer.count >= 5 + length else { return false }
                let reason = String(decoding: buffer[5..<(5 + length)], as: UTF8.self)
                consume(5 + length)
                fail("Proxmox a refusé la connexion : \(reason)", &effects)
                return false
            }
            guard buffer.count >= 1 + count else { return false }
            let offered = (0..<count).map { byte(1 + $0) }
            // Seul le type 2 (VNC Auth) est accepté : c'est celui que Proxmox
            // propose avec le ticket, qui joue le rôle de mot de passe. Le type
            // 1 (« None ») laisserait entrer sans preuve d'identité.
            guard offered.contains(2) else {
                consume(1 + count)
                fail("Authentification VNC (type 2) requise — le serveur propose : "
                     + offered.map { String($0) }.joined(separator: ", ") + ".", &effects)
                return false
            }
            consume(1 + count)
            effects.append(.send(Data([2])))
            stage = .challenge
            return true

        case .challenge:
            guard buffer.count >= 16 else { return false }
            let challenge = Array(buffer[0..<16])
            consume(16)
            effects.append(.send(Data(VNCDES.response(challenge: challenge, password: password))))
            stage = .securityResult
            return true

        case .securityResult:
            guard buffer.count >= 4 else { return false }
            if bigEndian32(0) == 0 {
                consume(4)
                // ClientInit : `shared`, on partage l'écran plutôt que de
                // déconnecter la session noVNC ouverte dans le navigateur.
                effects.append(.send(Data([1])))
                stage = .serverInit
                return true
            }
            guard buffer.count >= 8 else { return false }
            let length = bigEndian32(4)
            guard buffer.count >= 8 + length else { return false }
            let reason = String(decoding: buffer[8..<(8 + length)], as: UTF8.self)
            consume(8 + length)
            fail("Authentification VNC refusée : \(reason)", &effects)
            return false

        case .serverInit:
            guard buffer.count >= 24 else { return false }
            let width = bigEndian16(0)
            let height = bigEndian16(2)
            let nameLength = bigEndian32(20)
            guard width > 0, height > 0, width <= 16_384, height <= 16_384,
                  width * height <= Self.maximumPixels else {
                fail("Taille d'écran invalide (\(width) × \(height)).", &effects)
                return false
            }
            guard buffer.count >= 24 + nameLength else { return false }
            desktopName = String(decoding: buffer[24..<(24 + nameLength)], as: UTF8.self)
            sourceFormat = RFBPixelFormat(bytes: buffer, offset: 4) ?? .rgbx32
            consume(24 + nameLength)

            framebuffer = RFBFramebuffer(width: width, height: height,
                                         pixels: Data(count: width * height * 4), revision: 1)
            pendingRectangles = 0

            // Le serveur n'a encore envoyé aucun pixel : on impose notre format
            // avant la première demande, et le tampon reste dans cette
            // disposition pour toute la session.
            effects.append(.send(setPixelFormat()))
            sourceFormat = .rgbx32
            effects.append(.send(setEncodings()))
            effects.append(.send(updateRequest(incremental: false)))
            stage = .ready
            effects.append(.ready)
            return true

        case .ready:
            if pendingRectangles > 0 { return processRectangle(&effects) }
            guard buffer.count >= 1 else { return false }
            switch byte(0) {
            case 0:
                guard buffer.count >= 4 else { return false }
                pendingRectangles = bigEndian16(2)
                consume(4)
                if pendingRectangles == 0 {
                    effects.append(.send(updateRequest(incremental: true)))
                }
                return true

            case 1:
                // Palette : seuls les serveurs en pseudo-couleurs en envoient.
                guard buffer.count >= 6 else { return false }
                let needed = 6 + bigEndian16(4) * 6
                guard buffer.count >= needed else { return false }
                consume(needed)
                return true

            case 2:
                consume(1)
                effects.append(.bell)
                return true

            case 3:
                guard buffer.count >= 8 else { return false }
                let length = bigEndian32(4)
                guard buffer.count >= 8 + length else { return false }
                let text = String(bytes: buffer[8..<(8 + length)], encoding: .isoLatin1)
                    ?? String(decoding: buffer[8..<(8 + length)], as: UTF8.self)
                consume(8 + length)
                effects.append(.cutText(text))
                return true

            default:
                let kind = byte(0)
                consume(1)
                fail("Message RFB inattendu (\(kind)).", &effects)
                return false
            }
        }
    }

    private func processRectangle(_ effects: inout [Effect]) -> Bool {
        guard buffer.count >= 12 else { return false }
        let x = bigEndian16(0)
        let y = bigEndian16(2)
        let width = bigEndian16(4)
        let height = bigEndian16(6)
        let encoding = Int32(bitPattern: UInt32(truncatingIfNeeded: bigEndian32(8)))

        // Un rectangle de taille nulle ne porte aucune donnée : c'est ainsi que
        // se terminent les pseudo-encodages (curseur, étendue du bureau).
        guard encoding == 0 else {
            consume(12)
            if width == 0 || height == 0 {
                completeRectangle(&effects)
                return true
            }
            fail("Encodage RFB \(encoding) non géré.", &effects)
            return false
        }

        // Un rectangle de taille nulle ne porte aucune donnée.
        if width == 0 || height == 0 {
            consume(12)
            completeRectangle(&effects)
            return true
        }

        // Un rectangle hors écran ou démesuré ne doit jamais faire attendre
        // d'octets au-delà de la trame maximale légitime.
        guard x >= 0, y >= 0,
              x + width <= framebuffer.width, y + height <= framebuffer.height,
              width * height <= Self.maximumPixels else {
            fail("Rectangle RFB hors de l'écran (\(x), \(y) — \(width) × \(height)).", &effects)
            return false
        }

        let needed = 12 + width * sourceFormat.bytesPerPixel * height
        guard buffer.count >= needed else { return false }

        blit(x: x, y: y, width: width, height: height, offset: 12)
        consume(needed)
        completeRectangle(&effects)
        return true
    }

    private func completeRectangle(_ effects: inout [Effect]) {
        pendingRectangles -= 1
        guard pendingRectangles <= 0 else { return }
        pendingRectangles = 0
        framebuffer.revision &+= 1
        effects.append(.updated)
        // Une seule demande en vol à la fois : le serveur répond toujours, et
        // une file de demandes empilerait des mises à jour déjà périmées.
        effects.append(.send(updateRequest(incremental: true)))
    }

    // MARK: - Écriture du tampon

    private func blit(x: Int, y: Int, width: Int, height: Int, offset: Int) {
        let format = sourceFormat
        guard format.trueColour else { return }
        let targetWidth = framebuffer.width
        let targetHeight = framebuffer.height
        guard targetWidth > 0, targetHeight > 0,
              framebuffer.pixels.count >= targetWidth * targetHeight * 4 else { return }

        let bytesPerPixel = format.bytesPerPixel
        let rowStride = width * bytesPerPixel
        let direct = format == .rgbx32 && bytesPerPixel == 4
        let source = buffer

        framebuffer.pixels.withUnsafeMutableBytes { raw in
            let destination = raw.bindMemory(to: UInt8.self)
            for row in 0..<max(0, height) {
                let targetRow = y + row
                guard targetRow >= 0, targetRow < targetHeight else { continue }
                let firstColumn = max(0, -x)
                let lastColumn = min(width, targetWidth - x)
                guard lastColumn > firstColumn else { continue }
                let rowStart = offset + row * rowStride
                let targetRowStart = targetRow * targetWidth * 4
                for column in firstColumn..<lastColumn {
                    let target = targetRowStart + (x + column) * 4
                    if direct {
                        let start = rowStart + column * 4
                        destination[target] = source[start]
                        destination[target + 1] = source[start + 1]
                        destination[target + 2] = source[start + 2]
                    } else {
                        let value = format.pixel(in: source, at: rowStart + column * bytesPerPixel)
                        destination[target] = format.component(value, shift: format.redShift,
                                                               maximum: format.redMaximum)
                        destination[target + 1] = format.component(value, shift: format.greenShift,
                                                                   maximum: format.greenMaximum)
                        destination[target + 2] = format.component(value, shift: format.blueShift,
                                                                   maximum: format.blueMaximum)
                    }
                    destination[target + 3] = 255
                }
            }
        }
    }

    // MARK: - Messages sortants

    /// type 0 — impose le format de pixel de la session.
    private func setPixelFormat() -> Data {
        var data = Data([0, 0, 0, 0])
        data.append(RFBPixelFormat.rgbx32.encoded)
        return data
    }

    /// type 2 — un seul encodage : Raw (0).
    private func setEncodings() -> Data {
        Data([2, 0, 0, 1, 0, 0, 0, 0])
    }

    /// type 3 — demande la totalité de l'écran, ou seulement ce qui a changé.
    private func updateRequest(incremental: Bool) -> Data {
        var data = Data([3, incremental ? UInt8(1) : UInt8(0)])
        data.append(contentsOf: [0, 0, 0, 0])
        data.append(contentsOf: bigEndianBytes(framebuffer.width, width: 2))
        data.append(contentsOf: bigEndianBytes(framebuffer.height, width: 2))
        return data
    }

    /// type 4 — appui ou relâchement d'une touche, par symbole X11.
    func keyEvent(keysym: UInt32, down: Bool) -> Data {
        var data = Data([4, down ? UInt8(1) : UInt8(0), 0, 0])
        data.append(contentsOf: bigEndianBytes(Int(keysym), width: 4))
        return data
    }

    /// type 5 — position du pointeur. `mask` : bit 0 gauche, 1 milieu, 2 droite.
    func pointerEvent(x: Int, y: Int, mask: Int) -> Data {
        var data = Data([5, UInt8(clamping: mask)])
        data.append(contentsOf: bigEndianBytes(max(0, x), width: 2))
        data.append(contentsOf: bigEndianBytes(max(0, y), width: 2))
        return data
    }

    /// type 6 — presse-papiers vers l'invité (ISO 8859-1 côté RFB).
    func cutText(_ text: String) -> Data {
        // RFB 3.8 transporte le presse-papiers en ISO 8859-1 : un caractère
        // hors de cette page (emoji, €…) est remplacé par « ? » plutôt que
        // d'envoyer des octets UTF-8 que l'invité décoderait de travers.
        let bytes: [UInt8] = text.unicodeScalars.map { scalar in
            scalar.value <= 0xFF ? UInt8(scalar.value) : UInt8(ascii: "?")
        }
        var data = Data([6, 0, 0, 0])
        data.append(contentsOf: bigEndianBytes(bytes.count, width: 4))
        data.append(contentsOf: bytes)
        return data
    }

    // MARK: - Lecture

    private func byte(_ offset: Int) -> Int { Int(buffer[offset]) }

    private func bigEndian16(_ offset: Int) -> Int {
        Int(buffer[offset]) << 8 | Int(buffer[offset + 1])
    }

    private func bigEndian32(_ offset: Int) -> Int {
        Int(buffer[offset]) << 24 | Int(buffer[offset + 1]) << 16
            | Int(buffer[offset + 2]) << 8 | Int(buffer[offset + 3])
    }

    private func bigEndianBytes(_ value: Int, width: Int) -> [UInt8] {
        (0..<width).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }
    }

    private func consume(_ count: Int) {
        guard count > 0 else { return }
        buffer.removeFirst(min(count, buffer.count))
    }

    private func fail(_ message: String, _ effects: inout [Effect]) {
        stage = .failed(message)
        effects.append(.failed(message))
    }
}

// MARK: - Symboles de touches

/// Symboles X11 attendus par `KeyEvent`. Le clavier iOS n'a pas de touches
/// « F5 » ou « Page suivante » : la barre de touches de la console les envoie
/// sous cette forme, comme le fait noVNC dans le navigateur.
enum RFBKeysym {
    static let backspace: UInt32 = 0xFF08
    static let tab: UInt32 = 0xFF09
    static let enter: UInt32 = 0xFF0D
    static let escape: UInt32 = 0xFF1B
    static let delete: UInt32 = 0xFFFF
    static let home: UInt32 = 0xFF50
    static let left: UInt32 = 0xFF51
    static let up: UInt32 = 0xFF52
    static let right: UInt32 = 0xFF53
    static let down: UInt32 = 0xFF54
    static let pageUp: UInt32 = 0xFF55
    static let pageDown: UInt32 = 0xFF56
    static let end: UInt32 = 0xFF57
    static let controlLeft: UInt32 = 0xFFE3
    static let shiftLeft: UInt32 = 0xFFE1
    static let altLeft: UInt32 = 0xFFE9

    /// Un caractère saisi : en ASCII imprimable le symbole X11 est le code du
    /// caractère lui-même, le reste passe par la barre de touches.
    static func keysym(for character: Character) -> UInt32? {
        guard let scalar = character.unicodeScalars.first else { return nil }
        switch scalar.value {
        case 0x0A, 0x0D: return enter
        case 0x09: return tab
        case 0x08, 0x7F: return backspace
        case 0x1B: return escape
        default: break
        }
        guard scalar.isASCII, scalar.value >= 0x20, scalar.value < 0x7F else { return nil }
        return scalar.value
    }
}
