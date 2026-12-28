import Foundation

@main
enum AppGridOrderTests {
    static func main() {
        let suite = "lc-tests.app-grid.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let first = LCAppGridOrder.identifier(bundleID: "org.example.game", relativePath: "First.app")
        let second = LCAppGridOrder.identifier(bundleID: "org.example.game", relativePath: "Second.app")
        let hidden = ["org.example.a:A.app", "org.example.b:B.app"]
        let apps = [first, second, "org.example.new:New.app"]
        defaults.set("custom", forKey: "LCAppSortType")
        defaults.set([hidden[1], second, first, hidden[0]], forKey: "LCCustomSortOrder")

        let visibleGrid = LCAppGridOrder(hidden: false, defaults: defaults, canWrite: true)
        let hiddenGrid = LCAppGridOrder(hidden: true, defaults: defaults, canWrite: true)
        let sharedGrid = LCAppGridOrder(hidden: false, defaults: defaults, canWrite: false)
        precondition(sharedGrid.restore([second], id: { $0 }) == [second])
        precondition(defaults.object(forKey: "LCAppGridOrder") == nil)
        precondition(visibleGrid.restore(apps, id: { $0 }) == [second, first, apps[2]])
        precondition(hiddenGrid.restore(hidden, id: { $0 }) == [hidden[1], hidden[0]])

        // Reopening a subset in another LC instance must preserve a later manual rearrangement.
        visibleGrid.save(apps)
        sharedGrid.save([second])
        precondition(sharedGrid.restore([second, first], id: { $0 }) == [first, second])
        precondition(visibleGrid.restore(apps, id: { $0 }) == apps)
        hiddenGrid.save([])
        precondition(hiddenGrid.restore(hidden, id: { $0 }) == hidden)

        var filter = LCAppListFilter(storage: .shared, needsJIT: true, query: "GAME")
        precondition(filter.matches(name: "Example", bundleIdentifier: "org.example.game", isShared: true, needsJIT: true))
        precondition(filter.matches(name: "Game", bundleIdentifier: nil, isShared: true, needsJIT: false, is32Bit: true))
        precondition(!filter.matches(name: "Game", bundleIdentifier: nil, isShared: true, needsJIT: false))
        precondition(!filter.matches(name: "Game", bundleIdentifier: nil, isShared: false, needsJIT: true))
        filter.storage = .privateApps
        filter.needsJIT = false
        precondition(filter.matches(name: "Game", bundleIdentifier: nil, isShared: false, needsJIT: false))
        precondition(!filter.matches(name: "Music", bundleIdentifier: nil, isShared: false, needsJIT: false))
        filter.storage = .all
        precondition(!filter.hasFilters && filter.isActive)
        filter.query = ""
        precondition(!filter.isActive)
        print("App grid order migration, shared subsets and filters passed")
    }
}
