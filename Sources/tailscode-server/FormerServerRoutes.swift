import Foundation
import HTTPTypes
import Hummingbird

struct FormerPairingRequest: Codable, Sendable {
    var agent: String
    var password: String
}

struct FormerPairingKey: Codable, Sendable {
    var key: String
}

/// The routes about the servers this bridge took over from (``FormerServer``): what their
/// services are doing, turning one off once its agent's chats are here
/// (``FormerServerRetirement``), and the one route that is asked before a device holds this
/// bridge's password (``FormerPairing``).
func registerFormerServerRoutes(
    _ router: Router<BridgeRequestContext>, retirement: FormerServerRetirement, pairing: FormerPairing
) {
    router.get("former-servers") { _, _ in
        jsonResponse(await retirement.report())
    }

    router.post("former-servers/:id/retire") { _, context in
        let id = context.parameters.get("id") ?? ""
        guard let server = FormerServer.of(id) else {
            return jsonResponse(["error": "no former server of that agent"], status: .notFound)
        }
        guard let report = await retirement.retire(server) else {
            return jsonResponse(
                ["error": "this bridge does not host \(id) yet, so its own server stays"], status: .conflict)
        }
        return jsonResponse(report)
    }

    router.post("pairing/former") { request, _ in
        guard let body = try? await decodeBody(FormerPairingRequest.self, request, limit: 4096) else {
            return jsonResponse(["error": "agent and password required"], status: .badRequest)
        }
        switch await pairing.key(agent: body.agent, proving: body.password) {
        case .key(let key): return jsonResponse(FormerPairingKey(key: key))
        case .refused: return jsonResponse(["error": "refused"], status: .forbidden)
        case .tooMany: return jsonResponse(["error": "too many tries"], status: .tooManyRequests)
        case .nothing: return jsonResponse(["error": "this bridge has no password"], status: .notFound)
        }
    }
}
