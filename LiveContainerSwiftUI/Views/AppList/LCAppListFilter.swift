import Foundation

enum LCAppStorageFilter: String, CaseIterable {
    case all, shared, privateApps
    var titleKey: String { "lc.appList.filter.\(rawValue)" }
}

struct LCAppListFilter {
    var storage: LCAppStorageFilter = .all
    var needsJIT = false
    var query = ""
    var hasFilters: Bool { storage != .all || needsJIT }
    var isActive: Bool { hasFilters || !query.isEmpty }

    func matches(name: String, bundleIdentifier: String?, isShared: Bool, needsJIT: Bool, is32Bit: Bool = false) -> Bool {
        guard storage == .all || (storage == .shared ? isShared : !isShared),
              !self.needsJIT || needsJIT || is32Bit else { return false }
        return query.isEmpty || name.localizedCaseInsensitiveContains(query) ||
            (bundleIdentifier?.localizedCaseInsensitiveContains(query) ?? false)
    }
}
