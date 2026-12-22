import Foundation

/// Pages through the collection Baidu keeps for the account, so the favorites
/// screen can show it next to the on-device list instead of in a second place.
@MainActor
final class AccountThreadFavoritesLoader: ObservableObject {
    @Published private(set) var favorites: [AccountThreadFavorite] = []
    @Published private(set) var isLoading = false
    @Published private(set) var didLoad = false
    @Published private(set) var errorMessage: String?

    struct PageLimit: Error {
        let resumeAt: Int
    }

    @Published private(set) var continuationPage: Int?
    private var repeatedPages = 0
    private var nextPage = 1
    private var replacingOnSuccess = true
    private var hasMore = true
    private var generation = 0
    private var loadTask: Task<AccountThreadFavoritesPage, Error>?

    var canLoadMore: Bool { hasMore }

    func reload(account: Account?, api: any AccountThreadFavoritesProviding) async {
        cancel()
        repeatedPages = 0
        nextPage = 1
        replacingOnSuccess = true
        hasMore = true
        errorMessage = nil
        if favorites.isEmpty {
            didLoad = false
        }
        await loadMore(account: account, api: api, generation: generation)
    }

    func loadMore(account: Account?, api: any AccountThreadFavoritesProviding, retrying: Bool = false) async {
        guard errorMessage == nil || retrying else { return }
        await loadMore(account: account, api: api, generation: generation)
    }

    func cancel() {
        loadTask?.cancel()
        loadTask = nil
        continuationPage = nil
        generation += 1
        isLoading = false
    }

    /// Drops threads the app just removed from the account, so the list does not
    /// have to round-trip before it matches what the user asked for.
    func remove(threadIDs: Set<Int64>) {
        guard threadIDs.isEmpty == false else { return }
        favorites.removeAll { threadIDs.contains($0.threadID) }
    }

    func reset() {
        cancel()
        favorites = []
        repeatedPages = 0
        nextPage = 1
        replacingOnSuccess = true
        hasMore = true
        didLoad = false
        errorMessage = nil
    }

    nonisolated static func uniquePage(_ incoming: [AccountThreadFavorite], after previous: [AccountThreadFavorite]) -> [AccountThreadFavorite] {
        Array(mergedPage(incoming, after: previous).dropFirst(previous.count))
    }

    nonisolated static func mergedPage(
        _ incoming: [AccountThreadFavorite], after previous: [AccountThreadFavorite]
    ) -> [AccountThreadFavorite] {
        var rows = previous
        var indices = Dictionary(previous.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: min)
        for item in incoming {
            guard let index = indices[item.id] else {
                indices[item.id] = rows.count
                rows.append(item)
                continue
            }
            var row = rows[index]
            if row.title.isEmpty || row.title == "帖子 \(row.id)" { row.title = item.title }
            if row.authorID <= 0 || row.authorID == item.authorID || item.authorID <= 0 {
                if row.authorID <= 0, item.authorID > 0 { row.authorID = item.authorID }
                if row.authorDisplayName.isEmpty || row.authorDisplayName == "未知用户" {
                    row.authorDisplayName = item.authorDisplayName
                }
            }
            if row.forumID <= 0 { row.forumID = item.forumID }
            if row.forumName.isEmpty, item.forumID <= 0 || row.forumID == item.forumID {
                row.forumName = item.forumName
            }
            row.markedPostID = row.markedPostID ?? item.markedPostID
            row.lastReplyAt = row.lastReplyAt ?? item.lastReplyAt
            row.replyCount = max(row.replyCount, item.replyCount)
            rows[index] = row
        }
        return rows
    }

    nonisolated static func usablePage(
        startingAt first: Int,
        fetch: (Int) async throws -> AccountThreadFavoritesPage
    ) async throws -> AccountThreadFavoritesPage {
        // Never turn a chain of unreadable pages into a successful empty refresh.
        for number in first..<(first + 3) {
            try Task.checkCancellation()
            let page = try await fetch(number)
            if !page.favorites.isEmpty || (!page.hasMore && number == first) { return page }
            if !page.hasMore { throw URLError(.cannotParseResponse) }
        }
        throw PageLimit(resumeAt: first + 3)
    }

    func continueAfterUnreadablePages(account: Account?, api: any AccountThreadFavoritesProviding) async {
        guard let account, !isLoading, let continuationPage else { return }
        nextPage = continuationPage
        await loadMore(account: account, api: api, retrying: true)
    }

    private func loadMore(
        account: Account?,
        api: any AccountThreadFavoritesProviding,
        generation requestGeneration: Int
    ) async {
        guard let account, isLoading == false, hasMore else { return }
        let requestedSession = account.sessionIdentity
        let requestedPage = nextPage
        continuationPage = nil
        isLoading = true
        errorMessage = nil

        do {
            let task = Task {
                try await Self.usablePage(startingAt: requestedPage) { number in
                    try await api.accountThreadFavorites(account: account, page: number)
                }
            }
            loadTask = task
            let page = try await task.value
            guard requestGeneration == generation,
                  requestedSession == account.sessionIdentity else { return }
            if replacingOnSuccess {
                // An empty final page after a manual skip cannot confirm an empty collection.
                guard requestedPage == 1 || !page.favorites.isEmpty else {
                    throw URLError(.cannotParseResponse)
                }
                favorites = Self.uniquePage(page.favorites, after: [])
                replacingOnSuccess = false
            } else {
                let merged = Self.mergedPage(page.favorites, after: favorites)
                repeatedPages = merged.count == favorites.count && page.hasMore ? repeatedPages + 1 : 0
                if merged != favorites { favorites = merged }
                if repeatedPages >= 3 {
                    repeatedPages = 0
                    throw PageLimit(resumeAt: page.currentPage + 1)
                }
            }
            hasMore = page.hasMore && page.favorites.isEmpty == false
            nextPage = page.currentPage + 1
        } catch let limit as PageLimit {
            guard requestGeneration == generation else { return }
            continuationPage = limit.resumeAt
            errorMessage = "连续多页收藏重复或无法读取，可重试或跳过这些页。"
        } catch is CancellationError {
            guard requestGeneration == generation else { return }
            loadTask = nil
            isLoading = false
            return
        } catch {
            guard requestGeneration == generation,
                  requestedSession == account.sessionIdentity else { return }
            errorMessage = ReaderErrorMessage.message(for: error)
        }
        guard requestGeneration == generation else { return }
        loadTask = nil
        isLoading = false
        didLoad = true
    }
}
