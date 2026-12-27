import Foundation

/// How the app reaches the server: directly on the home network or through the relay.
public enum ServerRoute: Sendable {
    case home, remote
}

/// Remembers which route answered, so not every request has to try both.
actor RouteSelector {
    private var known: (route: ServerRoute, since: ContinuousClock.Instant)?
    private let remoteLifetime: Duration

    /// The remote route expires, so the app returns to the home address after coming home.
    init(remoteLifetime: Duration = .seconds(60)) { self.remoteLifetime = remoteLifetime }

    var current: ServerRoute? { known?.route }

    func forget() { known = nil }

    /// Tries both routes at once and returns the first that answers, or nil if neither does.
    func select(_ answers: @escaping @Sendable (ServerRoute) async -> Bool) async -> ServerRoute? {
        if let known, known.route == .home || known.since.duration(to: .now) < remoteLifetime {
            return known.route
        }
        let route = await withTaskGroup(of: ServerRoute?.self) { group in
            for route in [ServerRoute.home, .remote] {
                group.addTask { await answers(route) ? route : nil }
            }
            for await case let route? in group {
                group.cancelAll()
                return Optional(route)
            }
            return nil
        }
        known = route.map { ($0, .now) }
        return route
    }
}
