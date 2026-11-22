import Foundation

/// Public URLs can present existing UI, never authorize access, change settings or start tasks.
enum PresentationRequest: Equatable {
    case panel
    case apps

    init?(url: URL) {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
            ["agneta", "agneta-dev"].contains(parts.scheme?.lowercased() ?? ""),
            parts.host == "open", parts.user == nil, parts.password == nil, parts.port == nil,
            parts.path.isEmpty || parts.path == "/", parts.fragment == nil
        else { return nil }
        let items = parts.queryItems ?? []
        guard items.allSatisfy({ $0.name == "view" }), items.count <= 1 else { return nil }
        switch items.first?.value {
        case nil: self = .panel
        case "apps": self = .apps
        default: return nil
        }
    }
}

/// URL events can arrive before the app finishes launching. Present the latest valid request once ready.
struct PresentationInbox {
    private var ready = false
    private var pending: PresentationRequest?

    mutating func receive(_ urls: [URL]) -> PresentationRequest? {
        guard let destination = urls.compactMap({ PresentationRequest(url: $0) }).first else { return nil }
        if ready { return destination }
        pending = destination
        return nil
    }

    mutating func start() -> PresentationRequest? {
        ready = true
        defer { pending = nil }
        return pending
    }
}
