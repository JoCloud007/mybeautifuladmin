import Foundation

/// DES réduit à ce que l'authentification VNC réclame : le chiffrement ECB d'un
/// bloc de 64 bits.
///
/// Pourquoi réécrire DES en 2026 : le type de sécurité « VNC Auth » du protocole
/// RFB exige de chiffrer le défi de 16 octets du serveur avec le mot de passe
/// pour clé, et CommonCrypto n'expose plus DES de façon utilisable. Ce chiffrement
/// ne protège rien — le ticket Proxmox ne vit qu'une minute et le canal est déjà
/// sous TLS — il ne sert qu'à prouver au serveur qu'on connaît le mot de passe.
/// Il n'est donc implémenté que dans le sens du chiffrement, sans mode ni padding.
enum VNCDES {
    /// Réponse au défi envoyé par le serveur : un bloc chiffré par tranche de
    /// 8 octets du défi, avec le mot de passe comme clé.
    ///
    /// Particularité historique de VNC : les bits de chaque octet de la clé sont
    /// inversés avant d'entrer dans DES. Sans cette inversion le serveur refuse
    /// la réponse, alors que la clé est « la même ».
    static func response(challenge: [UInt8], password: String) -> [UInt8] {
        let key = desKey(from: password)
        let subkeys = makeSubkeys(key)

        var answer: [UInt8] = []
        answer.reserveCapacity(challenge.count)
        var index = 0
        while index < challenge.count {
            var block = [UInt8](repeating: 0, count: 8)
            for offset in 0..<8 where index + offset < challenge.count {
                block[offset] = challenge[index + offset]
            }
            let encrypted = encrypt(block: block, subkeys: subkeys)
            answer.append(contentsOf: encrypted)
            index += 8
        }
        return answer
    }

    static func encrypt(block: [UInt8], password: String) -> [UInt8] {
        encrypt(block: block, subkeys: makeSubkeys(desKey(from: password)))
    }

    // MARK: - Clé

    /// Huit octets au plus, complétés par des zéros, chaque octet inversé bit à
    /// bit — la convention de l'implémentation d'origine (d3des).
    private static func desKey(from password: String) -> UInt64 {
        var bytes = [UInt8](repeating: 0, count: 8)
        for (index, byte) in password.utf8.prefix(8).enumerated() {
            bytes[index] = reverse(bits: byte)
        }
        return value(of: bytes)
    }

    private static func reverse(bits byte: UInt8) -> UInt8 {
        var source = byte
        var reversed: UInt8 = 0
        for _ in 0..<8 {
            reversed = (reversed << 1) | (source & 1)
            source >>= 1
        }
        return reversed
    }

    private static func value(of bytes: [UInt8]) -> UInt64 {
        var result: UInt64 = 0
        for byte in bytes { result = (result << 8) | UInt64(byte) }
        return result
    }

    private static func bytes(of value: UInt64) -> [UInt8] {
        (0..<8).map { UInt8(truncatingIfNeeded: value >> UInt64(56 - $0 * 8)) }
    }

    // MARK: - Tours

    private static func encrypt(block: [UInt8], subkeys: [UInt64]) -> [UInt8] {
        let permuted = permute(value(of: block), table: initialPermutation, inputBits: 64)
        var left = UInt32(truncatingIfNeeded: permuted >> 32)
        var right = UInt32(truncatingIfNeeded: permuted)

        for subkey in subkeys {
            let next = left ^ round(right, subkey: subkey)
            left = right
            right = next
        }

        // Les deux moitiés sont remises dans l'autre sens avant la permutation
        // finale : c'est la dernière étape du réseau de Feistel.
        let joined = (UInt64(right) << 32) | UInt64(left)
        return bytes(of: permute(joined, table: finalPermutation, inputBits: 64))
    }

    private static func round(_ half: UInt32, subkey: UInt64) -> UInt32 {
        let expanded = permute(UInt64(half), table: expansion, inputBits: 32) ^ subkey

        // Huit boîtes de substitution de 6 bits vers 4 bits : les deux bits
        // extrêmes donnent la ligne, les quatre du milieu la colonne.
        var substituted: UInt64 = 0
        for box in 0..<8 {
            let chunk = Int((expanded >> UInt64(42 - box * 6)) & 0x3F)
            let row = ((chunk & 0x20) >> 4) | (chunk & 0x01)
            let column = (chunk >> 1) & 0x0F
            substituted = (substituted << 4) | UInt64(substitutionBoxes[box][row * 16 + column])
        }
        return UInt32(truncatingIfNeeded: permute(substituted, table: permutation, inputBits: 32))
    }

    /// Seize sous-clés de 48 bits, dérivées de la clé de 64 bits par
    /// permutations et rotations successives.
    private static func makeSubkeys(_ key: UInt64) -> [UInt64] {
        let permuted = permute(key, table: keyPermutation, inputBits: 64)
        var left = UInt32(truncatingIfNeeded: permuted >> 28) & 0x0FFF_FFFF
        var right = UInt32(truncatingIfNeeded: permuted) & 0x0FFF_FFFF

        var subkeys: [UInt64] = []
        subkeys.reserveCapacity(16)
        for shift in shifts {
            left = rotate(left, by: shift)
            right = rotate(right, by: shift)
            let joined = (UInt64(left) << 28) | UInt64(right)
            subkeys.append(permute(joined, table: compressionPermutation, inputBits: 56))
        }
        return subkeys
    }

    private static func rotate(_ value: UInt32, by count: Int) -> UInt32 {
        ((value << UInt32(count)) | (value >> UInt32(28 - count))) & 0x0FFF_FFFF
    }

    /// `table[i]` donne la position — numérotée depuis le bit de poids fort — du
    /// bit source qui devient le bit `i` du résultat.
    private static func permute(_ value: UInt64, table: [UInt8], inputBits: Int) -> UInt64 {
        var result: UInt64 = 0
        for position in table {
            result <<= 1
            result |= (value >> UInt64(inputBits - Int(position))) & 1
        }
        return result
    }

    // MARK: - Tables FIPS 46-3

    private static let shifts: [Int] = [1, 1, 2, 2, 2, 2, 2, 2, 1, 2, 2, 2, 2, 2, 2, 1]

    private static let initialPermutation: [UInt8] = [
        58, 50, 42, 34, 26, 18, 10, 2,
        60, 52, 44, 36, 28, 20, 12, 4,
        62, 54, 46, 38, 30, 22, 14, 6,
        64, 56, 48, 40, 32, 24, 16, 8,
        57, 49, 41, 33, 25, 17, 9, 1,
        59, 51, 43, 35, 27, 19, 11, 3,
        61, 53, 45, 37, 29, 21, 13, 5,
        63, 55, 47, 39, 31, 23, 15, 7,
    ]

    private static let finalPermutation: [UInt8] = [
        40, 8, 48, 16, 56, 24, 64, 32,
        39, 7, 47, 15, 55, 23, 63, 31,
        38, 6, 46, 14, 54, 22, 62, 30,
        37, 5, 45, 13, 53, 21, 61, 29,
        36, 4, 44, 12, 52, 20, 60, 28,
        35, 3, 43, 11, 51, 19, 59, 27,
        34, 2, 42, 10, 50, 18, 58, 26,
        33, 1, 41, 9, 49, 17, 57, 25,
    ]

    private static let expansion: [UInt8] = [
        32, 1, 2, 3, 4, 5,
        4, 5, 6, 7, 8, 9,
        8, 9, 10, 11, 12, 13,
        12, 13, 14, 15, 16, 17,
        16, 17, 18, 19, 20, 21,
        20, 21, 22, 23, 24, 25,
        24, 25, 26, 27, 28, 29,
        28, 29, 30, 31, 32, 1,
    ]

    private static let permutation: [UInt8] = [
        16, 7, 20, 21,
        29, 12, 28, 17,
        1, 15, 23, 26,
        5, 18, 31, 10,
        2, 8, 24, 14,
        32, 27, 3, 9,
        19, 13, 30, 6,
        22, 11, 4, 25,
    ]

    private static let keyPermutation: [UInt8] = [
        57, 49, 41, 33, 25, 17, 9,
        1, 58, 50, 42, 34, 26, 18,
        10, 2, 59, 51, 43, 35, 27,
        19, 11, 3, 60, 52, 44, 36,
        63, 55, 47, 39, 31, 23, 15,
        7, 62, 54, 46, 38, 30, 22,
        14, 6, 61, 53, 45, 37, 29,
        21, 13, 5, 28, 20, 12, 4,
    ]

    private static let compressionPermutation: [UInt8] = [
        14, 17, 11, 24, 1, 5,
        3, 28, 15, 6, 21, 10,
        23, 19, 12, 4, 26, 8,
        16, 7, 27, 20, 13, 2,
        41, 52, 31, 37, 47, 55,
        30, 40, 51, 45, 33, 48,
        44, 49, 39, 56, 34, 53,
        46, 42, 50, 36, 29, 32,
    ]

    private static let substitutionBoxes: [[UInt8]] = [
        [14, 4, 13, 1, 2, 15, 11, 8, 3, 10, 6, 12, 5, 9, 0, 7,
         0, 15, 7, 4, 14, 2, 13, 1, 10, 6, 12, 11, 9, 5, 3, 8,
         4, 1, 14, 8, 13, 6, 2, 11, 15, 12, 9, 7, 3, 10, 5, 0,
         15, 12, 8, 2, 4, 9, 1, 7, 5, 11, 3, 14, 10, 0, 6, 13],
        [15, 1, 8, 14, 6, 11, 3, 4, 9, 7, 2, 13, 12, 0, 5, 10,
         3, 13, 4, 7, 15, 2, 8, 14, 12, 0, 1, 10, 6, 9, 11, 5,
         0, 14, 7, 11, 10, 4, 13, 1, 5, 8, 12, 6, 9, 3, 2, 15,
         13, 8, 10, 1, 3, 15, 4, 2, 11, 6, 7, 12, 0, 5, 14, 9],
        [10, 0, 9, 14, 6, 3, 15, 5, 1, 13, 12, 7, 11, 4, 2, 8,
         13, 7, 0, 9, 3, 4, 6, 10, 2, 8, 5, 14, 12, 11, 15, 1,
         13, 6, 4, 9, 8, 15, 3, 0, 11, 1, 2, 12, 5, 10, 14, 7,
         1, 10, 13, 0, 6, 9, 8, 7, 4, 15, 14, 3, 11, 5, 2, 12],
        [7, 13, 14, 3, 0, 6, 9, 10, 1, 2, 8, 5, 11, 12, 4, 15,
         13, 8, 11, 5, 6, 15, 0, 3, 4, 7, 2, 12, 1, 10, 14, 9,
         10, 6, 9, 0, 12, 11, 7, 13, 15, 1, 3, 14, 5, 2, 8, 4,
         3, 15, 0, 6, 10, 1, 13, 8, 9, 4, 5, 11, 12, 7, 2, 14],
        [2, 12, 4, 1, 7, 10, 11, 6, 8, 5, 3, 15, 13, 0, 14, 9,
         14, 11, 2, 12, 4, 7, 13, 1, 5, 0, 15, 10, 3, 9, 8, 6,
         4, 2, 1, 11, 10, 13, 7, 8, 15, 9, 12, 5, 6, 3, 0, 14,
         11, 8, 12, 7, 1, 14, 2, 13, 6, 15, 0, 9, 10, 4, 5, 3],
        [12, 1, 10, 15, 9, 2, 6, 8, 0, 13, 3, 4, 14, 7, 5, 11,
         10, 15, 4, 2, 7, 12, 9, 5, 6, 1, 13, 14, 0, 11, 3, 8,
         9, 14, 15, 5, 2, 8, 12, 3, 7, 0, 4, 10, 1, 13, 11, 6,
         4, 3, 2, 12, 9, 5, 15, 10, 11, 14, 1, 7, 6, 0, 8, 13],
        [4, 11, 2, 14, 15, 0, 8, 13, 3, 12, 9, 7, 5, 10, 6, 1,
         13, 0, 11, 7, 4, 9, 1, 10, 14, 3, 5, 12, 2, 15, 8, 6,
         1, 4, 11, 13, 12, 3, 7, 14, 10, 15, 6, 8, 0, 5, 9, 2,
         6, 11, 13, 8, 1, 4, 10, 7, 9, 5, 0, 15, 14, 2, 3, 12],
        [13, 2, 8, 4, 6, 15, 11, 1, 10, 9, 3, 14, 5, 0, 12, 7,
         1, 15, 13, 8, 10, 3, 7, 4, 12, 5, 6, 11, 0, 14, 9, 2,
         7, 11, 4, 1, 9, 12, 14, 2, 0, 6, 10, 13, 15, 3, 5, 8,
         2, 1, 14, 7, 4, 10, 8, 13, 15, 12, 9, 0, 3, 5, 6, 11],
    ]
}
