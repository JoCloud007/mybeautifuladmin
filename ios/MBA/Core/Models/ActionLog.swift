import Foundation

/// Une ligne du journal d'actions du serveur.
///
/// `GET /hosts/{id}/actions?status=running` dit ce qui tourne en ce moment,
/// `GET /actions?limit=5` rend la sortie complète des dernières actions.
struct ActionLogEntry: Decodable, Identifiable, Hashable, Sendable {
    let id: Int
    var hostID: Int?
    var hostName: String?
    var target: String?
    var action: String
    var status: String
    var output: String?
    var username: String?
    var startedAt: Date?
    var endedAt: Date?

    enum CodingKeys: String, CodingKey {
        case id, target, action, status, output, username
        case hostID = "host_id"
        case hostName = "host_name"
        case startedAt = "started_at"
        case endedAt = "ended_at"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(Int.self, forKey: .id)) ?? 0
        hostID = try c.decodeIfPresent(Int.self, forKey: .hostID)
        hostName = try c.decodeIfPresent(String.self, forKey: .hostName)
        target = try c.decodeIfPresent(String.self, forKey: .target)
        action = (try? c.decode(String.self, forKey: .action)) ?? "action"
        status = (try? c.decode(String.self, forKey: .status)) ?? "pending"
        output = try c.decodeIfPresent(String.self, forKey: .output)
        username = try c.decodeIfPresent(String.self, forKey: .username)
        startedAt = try c.decodeIfPresent(Date.self, forKey: .startedAt)
        endedAt = try c.decodeIfPresent(Date.self, forKey: .endedAt)
    }

    var isRunning: Bool { status == "running" || status == "pending" }
    var succeeded: Bool { status == "success" }

    var statusLabel: String {
        switch status {
        case "running": "En cours"
        case "pending": "En attente"
        case "success": "Réussie"
        case "failed": "En échec"
        default: status
        }
    }

    var symbol: String {
        switch status {
        case "running", "pending": "arrow.triangle.2.circlepath"
        case "success": "checkmark.circle"
        default: "xmark.octagon"
        }
    }

    /// Intitulé lisible : l'action, puis sa cible quand elle en a une.
    var label: String {
        guard let target, !target.isEmpty else { return action }
        return "\(action) · \(target)"
    }

    /// Sortie complète du serveur — un `apt upgrade` tient sur plusieurs milliers
    /// de lignes, on ne la tronque pas : c'est justement le détail qu'on vient lire.
    var fullOutput: String? {
        guard let output, !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return output
    }

    /// Durée d'exécution, quand l'action est terminée.
    var duration: Double? {
        guard let startedAt, let endedAt else { return nil }
        return max(0, endedAt.timeIntervalSince(startedAt))
    }

    var author: String? {
        guard let username, !username.isEmpty else { return nil }
        return username
    }
}
