import Foundation

enum ForumThreadCategory: String, CaseIterable, Identifiable, Sendable {
    case replyTime
    case publishTime
    case featured

    var id: Self { self }

    static let latestSortOptions: [Self] = [.replyTime, .publishTime]

    var topLevelTitle: String {
        switch self {
        case .replyTime, .publishTime:
            return "最新"
        case .featured:
            return "精华"
        }
    }

    var sortOptionTitle: String {
        switch self {
        case .replyTime:
            return "回复时间排序"
        case .publishTime:
            return "发帖时间排序"
        case .featured:
            return "精华"
        }
    }

    var belongsToLatestTab: Bool {
        self != .featured
    }

    var sortType: Int {
        switch self {
        case .replyTime:
            return 0
        case .publishTime:
            return 1
        case .featured:
            return -1
        }
    }

    var goodClassifyID: Int? {
        self == .featured ? 0 : nil
    }

    var accessibilityIdentifier: String {
        switch self {
        case .replyTime:
            return "forum-sort-reply-time"
        case .publishTime:
            return "forum-sort-publish-time"
        case .featured:
            return "forum-category-featured"
        }
    }

    var accessibilityHint: String {
        switch self {
        case .replyTime:
            return "按最近回复时间排序"
        case .publishTime:
            return "按发帖时间排序"
        case .featured:
            return "仅显示精华帖"
        }
    }

    func metadata(for thread: ThreadSummary) -> ForumThreadMetadataPresentation {
        switch self {
        case .replyTime:
            return ForumThreadMetadataPresentation(
                date: thread.lastReplyAt ?? thread.createdAt,
                actionSuffix: "回复",
                systemImage: "bubble.left.and.text.bubble.right"
            )
        case .publishTime:
            return ForumThreadMetadataPresentation(
                date: thread.createdAt ?? thread.lastReplyAt,
                actionSuffix: "发布",
                systemImage: "clock"
            )
        case .featured:
            return ForumThreadMetadataPresentation(
                date: thread.lastReplyAt ?? thread.createdAt,
                actionSuffix: "回复",
                systemImage: "bubble.left.and.text.bubble.right"
            )
        }
    }
}

struct ForumThreadSortPreferenceStore {
    static let storageKey = "dev.infinityf4p.tiebapure.forum-thread-sort"

    private let defaults: UserDefaults
    private let key: String

    init(
        defaults: UserDefaults = .standard,
        key: String = ForumThreadSortPreferenceStore.storageKey
    ) {
        self.defaults = defaults
        self.key = key
    }

    func selection(for forum: Forum) -> ForumThreadCategory {
        var preferences = loadPreferences()
        let forumKey = Self.preferenceKey(for: forum)
        let name = Self.nameKey(for: forum)
        let owner = name.flatMap { preferences["owner:" + $0] }
        if forum.id > 0, let name, owner != nil {
            let previous = preferences
            Self.removeAliases(of: forumKey, except: name, from: &preferences)
            if preferences != previous { persist(preferences) }
        }
        let fallback = owner == nil || owner == forumKey ? name : nil
        guard let rawValue = preferences[forumKey] ?? fallback.flatMap({ preferences[$0] }) else {
            return .replyTime
        }
        guard let category = ForumThreadCategory(rawValue: rawValue),
              category.belongsToLatestTab else {
            preferences.removeValue(forKey: forumKey)
            if let fallback {
                preferences.removeValue(forKey: fallback)
                preferences.removeValue(forKey: "owner:" + fallback)
            }
            persist(preferences)
            return .replyTime
        }
        // Bind legacy name-only preferences once a stable ID is available.
        if forum.id > 0, let name, owner == nil {
            Self.removeAliases(of: forumKey, from: &preferences)
            preferences[forumKey] = rawValue
            preferences[name] = rawValue
            preferences["owner:" + name] = forumKey
            persist(preferences)
        }
        return category
    }

    func select(_ category: ForumThreadCategory, for forum: Forum) {
        guard category.belongsToLatestTab else { return }

        var preferences = loadPreferences()
        let forumKey = Self.preferenceKey(for: forum)
        let value = category == .replyTime ? nil : category.rawValue
        preferences[forumKey] = value
        if let name = Self.nameKey(for: forum) {
            let alias = "owner:" + name
            if forum.id > 0 {
                Self.removeAliases(of: forumKey, from: &preferences)
                // A stale name for one ID must not take another ID's alias.
                if preferences[alias] == nil {
                    preferences[alias] = value == nil ? nil : forumKey
                    preferences[name] = value
                }
            } else if let owner = preferences[alias], owner.hasPrefix("id:") {
                preferences[owner] = value
                if value == nil { Self.removeAliases(of: owner, from: &preferences) }
            }
        }
        persist(preferences)
    }

    private static func removeAliases(of id: String, except retained: String? = nil, from preferences: inout [String: String]) {
        let aliases = preferences.keys.filter { $0.hasPrefix("owner:name:") && preferences[$0] == id }
        for alias in aliases {
            if let retained, alias == "owner:" + retained { continue }
            preferences.removeValue(forKey: alias)
            preferences.removeValue(forKey: String(alias.dropFirst("owner:".count)))
        }
    }

    func reset() {
        defaults.removeObject(forKey: key)
    }

    static func preferenceKey(for forum: Forum) -> String {
        if forum.id > 0 { return "id:\(forum.id)" }
        return nameKey(for: forum) ?? "id:\(forum.id)"
    }

    private static func nameKey(for forum: Forum) -> String? {
        let name = forum.name.isEmpty
            ? TiebaForumName.normalized(forum.displayName)
            : TiebaForumName.literal(forum.name)
        return name.isEmpty ? nil : "name:\(name)"
    }

    private func loadPreferences() -> [String: String] {
        guard let stored = defaults.dictionary(forKey: key) else {
            if defaults.object(forKey: key) != nil {
                defaults.removeObject(forKey: key)
            }
            return [:]
        }

        var preferences: [String: String] = [:]
        var needsRepair = false
        for (forumKey, value) in stored {
            guard let rawValue = value as? String else {
                needsRepair = true
                continue
            }
            preferences[forumKey] = rawValue
        }
        if needsRepair {
            persist(preferences)
        }
        return preferences
    }

    private func persist(_ preferences: [String: String]) {
        if preferences.isEmpty {
            defaults.removeObject(forKey: key)
        } else {
            defaults.set(preferences, forKey: key)
        }
    }
}

struct ForumThreadMetadataPresentation: Equatable, Sendable {
    let date: Date?
    let actionSuffix: String
    let systemImage: String
}
