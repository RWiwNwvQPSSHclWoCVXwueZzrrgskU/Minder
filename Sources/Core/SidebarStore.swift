import Foundation

/// The sidebar favourites and the lock.
/// Every change passes through here, and every change is refused while locked,
/// so a slip in the interface still cannot alter the sidebar.
final class SidebarStore {
    static let didChange = Notification.Name("MfinderSidebarDidChange")
    private let defaults: UserDefaults
    private(set) var favourites: [String]
    /// Hidden locations, with the name each had, so one can be shown again while its drive is away.
    private(set) var hidden: [String: String]

    var isLocked: Bool {
        didSet {
            defaults.set(isLocked, forKey: "sidebarLocked")
            NotificationCenter.default.post(name: Self.didChange, object: self)
        }
    }

    init(defaults: UserDefaults, initial: [String]) {
        self.defaults = defaults
        favourites = defaults.stringArray(forKey: "sidebarFavourites") ?? initial
        hidden = defaults.dictionary(forKey: "sidebarHidden") as? [String: String] ?? [:]
        isLocked = defaults.object(forKey: "sidebarLocked") == nil ? true : defaults.bool(forKey: "sidebarLocked")
    }

    @discardableResult func add(_ paths: [String], at index: Int) -> Bool {
        guard !isLocked else { return false }
        var fresh: [String] = []
        for p in paths where !favourites.contains(p) && !fresh.contains(p) { fresh.append(p) }
        guard !fresh.isEmpty else { return false }
        favourites.insert(contentsOf: fresh, at: min(max(index, 0), favourites.count))
        save(); return true
    }

    @discardableResult func remove(_ path: String) -> Bool {
        guard !isLocked, let i = favourites.firstIndex(of: path) else { return false }
        favourites.remove(at: i)
        save(); return true
    }

    /// `index` is the gap the item was dropped in, counted before it is lifted out.
    @discardableResult func move(_ path: String, to index: Int) -> Bool {
        guard !isLocked, let from = favourites.firstIndex(of: path) else { return false }
        favourites.remove(at: from)
        let to = index > from ? index - 1 : index
        favourites.insert(path, at: min(max(to, 0), favourites.count))
        save(); return true
    }

    @discardableResult func setHidden(_ key: String, name: String, _ hide: Bool) -> Bool {
        guard !isLocked, (hidden[key] != nil) != hide else { return false }
        hidden[key] = hide ? name : nil
        save(); return true
    }

    private func save() {
        defaults.set(hidden, forKey: "sidebarHidden")
        defaults.set(favourites, forKey: "sidebarFavourites")
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }
}
