import Foundation

struct SavedThreadPost: Identifiable, Equatable, Codable, Sendable {
    var post: Post
    var subposts: [Subpost]

    var id: UInt64 { post.id }

    func visible() -> SavedThreadPost? {
        guard TiebaContentFilter.shouldKeep(post: post, asOpenedThreadMainPost: post.floor == 1) else {
            return nil
        }
        var copy = self
        copy.subposts = subposts.filter(TiebaContentFilter.shouldKeep(subpost:))
        copy.post = copy.displayPost
        return copy
    }

    var displayPost: Post {
        var value = post
        value.subpostCount = subposts.count
        value.previewSubposts = Array(subposts.prefix(3))
        return value
    }
}

struct SavedThreadSnapshot: Identifiable, Equatable, Codable, Sendable {
    static let currentFormatVersion = 2

    var formatVersion: Int = currentFormatVersion
    var thread: ThreadSummary
    var forum: Forum
    var posts: [SavedThreadPost]
    var savedAt: Date
    var mediaMode: SavedThreadMediaMode?
    var mediaAssets: [SavedThreadMediaAsset]?
    var latestCheckedAt: Date?
    var latestReplyCount: Int?

    var id: Int64 { thread.id }
    var mainPost: SavedThreadPost? { posts.first { $0.post.floor == 1 } }
    var isMainPostBlocked: Bool {
        guard let mainPost else { return false }
        return !TiebaContentFilter.shouldKeep(post: mainPost.post)
    }

    var replyCount: Int { posts.reduce(0) { $0 + ($1.post.floor == 1 ? 0 : 1) } }
    var subpostCount: Int { posts.reduce(0) { $0 + $1.subposts.count } }
    var effectiveMediaMode: SavedThreadMediaMode { mediaMode ?? .textOnly }
    var effectiveMediaAssets: [SavedThreadMediaAsset] { mediaAssets ?? [] }
    var newReplyCount: Int {
        max((latestReplyCount ?? thread.replyCount) - thread.replyCount, 0)
    }

    func validated() throws -> SavedThreadSnapshot {
        guard (1...Self.currentFormatVersion).contains(formatVersion) else {
            throw SavedThreadError.unsupportedFormat
        }
        let mainPosts = posts.filter { $0.post.floor == 1 }
        guard thread.id > 0,
              forum.id > 0,
              mainPosts.count == 1,
              let mainPost = mainPosts.first,
              mainPost.post.id > 0,
              mainPost.post.threadID == thread.id,
              posts.allSatisfy({ savedPost in
                  savedPost.post.id > 0
                      && savedPost.post.threadID == thread.id
                      && savedPost.post.floor > 0
                      && savedPost.subposts.allSatisfy { $0.id > 0 && $0.floor > 0 }
                      && Set(savedPost.subposts.map(\.id)).count == savedPost.subposts.count
              }),
              (latestReplyCount ?? thread.replyCount) >= 0 else {
            throw SavedThreadError.incompleteThread
        }
        let postIDs = posts.map(\.post.id)
        let postFloors = posts.map(\.post.floor)
        let subpostIDs = posts.flatMap { $0.subposts.map(\.id) }
        guard Set(postIDs).count == postIDs.count,
              Set(postFloors).count == postFloors.count,
              Set(subpostIDs).count == subpostIDs.count else {
            throw SavedThreadError.inconsistentPagination
        }
        guard effectiveMediaAssets.allSatisfy(\.isValid) else {
            throw SavedThreadError.invalidMediaManifest
        }
        let groupedFiles = Dictionary(grouping: effectiveMediaAssets, by: \.fileName)
        guard groupedFiles.values.allSatisfy({ assets in
            guard let first = assets.first else { return false }
            return assets.allSatisfy {
                $0.byteCount == first.byteCount && $0.sha256 == first.sha256
            }
        }) else {
            throw SavedThreadError.invalidMediaManifest
        }
        let groupedSources = Dictionary(
            grouping: effectiveMediaAssets.flatMap { asset in
                asset.sourceIdentities.map { ($0, asset) }
            },
            by: { $0.0 }
        )
        guard groupedSources.values.allSatisfy({ values in
            guard let first = values.first?.1 else { return false }
            return values.allSatisfy {
                $0.1.byteCount == first.byteCount && $0.1.sha256 == first.sha256
            }
        }) else {
            throw SavedThreadError.invalidMediaManifest
        }
        var uniqueMediaBytes = 0
        for asset in groupedFiles.values.compactMap(\.first) {
            let (next, overflow) = uniqueMediaBytes.addingReportingOverflow(asset.byteCount)
            guard overflow == false else {
                throw SavedThreadError.invalidMediaManifest
            }
            uniqueMediaBytes = next
        }
        guard uniqueMediaBytes <= SavedThreadPolicy.maximumMediaBytesPerThread,
              effectiveMediaMode != .textOnly || effectiveMediaAssets.isEmpty else {
            throw SavedThreadError.invalidMediaManifest
        }
        var result = self
        result.formatVersion = Self.currentFormatVersion
        result.mediaMode = effectiveMediaMode
        result.mediaAssets = effectiveMediaAssets
        return result
    }
}

enum SavedThreadError: LocalizedError, Equatable {
    case persistenceUnavailable
    case incompleteThread
    case inconsistentPagination
    case tooManyPages
    case unsupportedFormat
    case invalidMediaManifest
    case mediaDownloadFailed
    case mediaStorageLimitExceeded
    case backupStorageLimitExceeded
    case saveCapacityExceeded
    case mergeCapacityExceeded
    case invalidBackup
    case replacementPreviewChanged

    var errorDescription: String? {
        switch self {
        case .persistenceUnavailable:
            return "本机保存空间暂不可用。"
        case .incompleteThread:
            return "没有拿到完整主楼，未写入本地保存。"
        case .inconsistentPagination:
            return "帖子分页在保存期间发生变化，请稍后重试。"
        case .tooManyPages:
            return "帖子页数超出本机保存上限。"
        case .unsupportedFormat:
            return "本地保存的数据版本无法读取。"
        case .invalidMediaManifest:
            return "离线媒体清单已损坏。"
        case .mediaDownloadFailed:
            return "部分媒体无法安全下载，原有保存未被覆盖。"
        case .mediaStorageLimitExceeded:
            return "这个帖子的离线媒体超过 512 MB 保存上限。"
        case .backupStorageLimitExceeded:
            return "备份超过容量上限。请长按帖子，逐个导出含媒体的备份。"
        case .saveCapacityExceeded:
            return "已保存 100 个帖子。请在设置中的“本地保存的帖子”里手动腾出空间，已有内容将保留。"
        case .mergeCapacityExceeded:
            return "合并后将超过 100 个帖子，未更改本地保存。请先备份并整理已有帖子。"
        case .invalidBackup:
            return "备份文件无效或已损坏。"
        case .replacementPreviewChanged:
            return "本地保存的帖子已变化，本次未替换。请重新选择备份并核对数量。"
        }
    }
}

enum SavedThreadPolicy {
    static let maximumSavedThreads = 100
    static let maximumThreadPages = 10_000
    static let maximumSubpostPages = 10_000
    static let subpostPageSize = 10
    static let maximumStorageByteCount = 128 * 1_024 * 1_024
    static let maximumMediaBytesPerThread = 512 * 1_024 * 1_024
    // Allow a full thread plus its manifest. Keep the aggregate bounded.
    static let maximumBackupBytes = maximumMediaBytesPerThread + maximumStorageByteCount
    static let maximumBackupEntries = 5_000
}

struct SavedThreadReplacementPreview: Equatable, Sendable {
    // Keep value snapshots (including media manifests, never file bytes).
    // Swift shares their arrays until mutation. Polling metadata is not a content change.
    private let localVersions: [Int64: SavedThreadSnapshot]
    private let incomingVersions: [Int64: SavedThreadSnapshot]
    let overwritten: Int

    private static func versions(_ snapshots: [SavedThreadSnapshot]) -> [Int64: SavedThreadSnapshot] {
        var result: [Int64: SavedThreadSnapshot] = [:]
        for var snapshot in snapshots {
            snapshot.latestCheckedAt = nil
            snapshot.latestReplyCount = nil
            result[snapshot.id] = snapshot
        }
        return result
    }

    init(existing: [SavedThreadSnapshot], imported: [SavedThreadSnapshot]) {
        localVersions = Self.versions(existing)
        incomingVersions = Self.versions(imported)
        overwritten = Set(incomingVersions.keys).intersection(localVersions.keys).count
    }

    var deleted: Int { localVersions.count - overwritten }
    var added: Int { incomingVersions.count - overwritten }

    var message: String {
        "替换预计删除 \(deleted) 个帖子，覆盖 \(overwritten) 个帖子，新增 \(added) 个帖子。删除或覆盖时，原有的离线媒体也会被移除。"
    }
}

@MainActor
final class SavedThreadStore: ObservableObject {
    static let shared = SavedThreadStore()

    private struct MutationResult: Sendable {
        var entries: [SavedThreadSnapshot]
        var revision: Int
    }

    private final class MutationCoordinator: @unchecked Sendable {
        private let lock = NSLock()
        private var revision = 0

        func perform(
            _ body: () throws -> [SavedThreadSnapshot]
        ) rethrows -> MutationResult {
            lock.lock()
            defer { lock.unlock() }
            let entries = try body()
            revision &+= 1
            return MutationResult(entries: entries, revision: revision)
        }
    }

    private actor MutationActor {
        private let file: SecureCodableFile<[SavedThreadSnapshot]>
        private let mediaStore: SavedThreadMediaStore
        private let coordinator: MutationCoordinator

        init(
            file: SecureCodableFile<[SavedThreadSnapshot]>,
            mediaStore: SavedThreadMediaStore,
            coordinator: MutationCoordinator
        ) {
            self.file = file
            self.mediaStore = mediaStore
            self.coordinator = coordinator
        }

        func save(
            _ snapshot: SavedThreadSnapshot,
            preparedMedia: PreparedSavedThreadMedia?
        ) throws -> MutationResult {
            try coordinator.perform {
                do {
                    try Task.checkCancellation()
                    let validated = try snapshot.validated()
                    try preparedMedia?.commit()
                    let updated = try file.update(default: []) { values in
                        values.removeAll { $0.id == validated.id }
                        values.insert(validated, at: 0)
                        values = try SavedThreadStore.checkedSave(values)
                    }
                    preparedMedia?.finish()
                    if validated.effectiveMediaMode == .textOnly {
                        try? mediaStore.remove(threadID: validated.id)
                    }
                    mediaStore.removeOrphans(keeping: Set(updated.map(\.id)))
                    return updated
                } catch {
                    preparedMedia?.rollback()
                    throw error
                }
            }
        }

        func recordUpdateChecks(
            _ latestReplyCounts: [Int64: Int],
            savedVersions: [Int64: Date],
            checkedAt: Date
        ) throws -> MutationResult {
            try coordinator.perform {
                try Task.checkCancellation()
                return try file.update(default: []) { values in
                    for index in values.indices {
                        guard let latest = latestReplyCounts[values[index].id],
                              savedVersions[values[index].id] == values[index].savedAt else { continue }
                        values[index].latestCheckedAt = checkedAt
                        values[index].latestReplyCount = max(latest, values[index].thread.replyCount)
                    }
                    values = try SavedThreadStore.normalized(values)
                }
            }
        }

        func remove(threadID: Int64) throws -> MutationResult {
            try coordinator.perform {
                try Task.checkCancellation()
                let updated = try file.update(default: []) { values in
                    values.removeAll { $0.id == threadID }
                    values = try SavedThreadStore.normalized(values)
                }
                try? mediaStore.remove(threadID: threadID)
                mediaStore.removeOrphans(keeping: Set(updated.map(\.id)))
                return updated
            }
        }

        func clear() throws -> MutationResult {
            try coordinator.perform {
                try Task.checkCancellation()
                try file.replace([])
                try? mediaStore.clear()
                return []
            }
        }

        func importBackup(
            imported: [SavedThreadSnapshot],
            prepared: [PreparedSavedThreadMedia],
            replacingExisting: Bool,
            expectedReplacement: SavedThreadReplacementPreview?
        ) throws -> (MutationResult, Int) {
            var importedCount = 0
            let result = try coordinator.perform {
                try Task.checkCancellation()
                guard imported.count == prepared.count else { throw SavedThreadError.invalidBackup }
                let existing = try SavedThreadStore.normalized(file.load() ?? [])
                if replacingExisting, let expectedReplacement,
                   expectedReplacement != SavedThreadReplacementPreview(existing: existing, imported: imported) {
                    throw SavedThreadError.replacementPreviewChanged
                }
                let plan = try SavedThreadStore.backupImportPlan(
                    imported: imported,
                    existing: existing,
                    replacingExisting: replacingExisting
                )
                importedCount = plan.importedThreadIDs.count
                let preparedBySnapshot = Array(zip(imported, prepared))
                let selected = preparedBySnapshot.compactMap { snapshot, media in
                    plan.importedThreadIDs.contains(snapshot.id) ? media : nil
                }
                preparedBySnapshot
                    .filter { plan.importedThreadIDs.contains($0.0.id) == false }
                    .forEach { $0.1.rollback() }

                do {
                    try selected.forEach { try $0.commit() }
                    try file.replace(plan.entries)
                    selected.forEach { $0.finish() }
                    plan.entries
                        .filter { $0.effectiveMediaMode == .textOnly }
                        .forEach { try? mediaStore.remove(threadID: $0.id) }
                    mediaStore.removeOrphans(keeping: Set(plan.entries.map(\.id)))
                    return plan.entries
                } catch {
                    selected.reversed().forEach { $0.rollback() }
                    throw error
                }
            }
            return (result, importedCount)
        }
    }

    @Published private(set) var entries: [SavedThreadSnapshot] = []
    @Published private(set) var persistenceError: String?

    private var file: SecureCodableFile<[SavedThreadSnapshot]>?
    private var mutationCoordinator: MutationCoordinator?
    private var mutationActor: MutationActor?
    private var appliedMutationRevision = 0
    private(set) var mediaStore: SavedThreadMediaStore = .unavailable
    private let baseDirectoryURL: URL?
    private let fileManager: FileManager
    private var checkFailures: [Int64: (version: Date, retryAfter: Date)] = [:]

    var isReadUnavailable: Bool { file == nil }

    func updateCandidates(automatic: Bool, now: Date = Date()) -> [SavedThreadSnapshot] {
        guard automatic else { return entries }
        let cutoff = now.addingTimeInterval(-6 * 60 * 60)
        return entries.filter { snapshot in
            guard (snapshot.latestCheckedAt ?? .distantPast) <= cutoff else { return false }
            guard let failed = checkFailures[snapshot.id], failed.version == snapshot.savedAt else { return true }
            return now >= failed.retryAfter
        }
    }

    func deferAutomaticCheck(for snapshot: SavedThreadSnapshot, now: Date = Date()) {
        checkFailures[snapshot.id] = (snapshot.savedAt, now.addingTimeInterval(15 * 60))
    }

    private struct BackupImportPlan {
        var entries: [SavedThreadSnapshot]
        var importedThreadIDs: Set<Int64>
    }

    init(
        baseDirectoryURL: URL? = nil,
        fileManager: FileManager = .default
    ) {
        self.baseDirectoryURL = baseDirectoryURL
        self.fileManager = fileManager
        retryInitialRead()
    }

    func retryInitialRead() {
        // Never reopen a live writer or clear an unreadable generation.
        guard isReadUnavailable else { return }
        mediaStore = (try? SavedThreadMediaStore(
            baseDirectoryURL: baseDirectoryURL,
            fileManager: fileManager
        )) ?? .unavailable
        do {
            let location = try SecurePersistenceLocation.applicationSupport(
                fileManager: fileManager,
                baseDirectoryURL: baseDirectoryURL
            )
            let file = try SecureCodableFile<[SavedThreadSnapshot]>(
                directoryURL: location.directoryURL,
                fileName: "saved-threads.json",
                fileManager: fileManager,
                maximumByteCount: SavedThreadPolicy.maximumStorageByteCount
            )
            self.file = file
            let coordinator = MutationCoordinator()
            mutationCoordinator = coordinator
            mutationActor = MutationActor(
                file: file,
                mediaStore: mediaStore,
                coordinator: coordinator
            )
            entries = try Self.normalized(file.load() ?? [])
            persistenceError = nil
            do {
                try mediaStore.repairStorage(snapshots: entries)
            } catch {
                persistenceError = error.localizedDescription
            }
        } catch {
            file = nil
            mutationCoordinator = nil
            mutationActor = nil
            persistenceError = error.localizedDescription
        }
    }

    func contains(threadID: Int64) -> Bool {
        entries.contains { $0.id == threadID }
    }

    func snapshot(threadID: Int64) -> SavedThreadSnapshot? {
        entries.first { $0.id == threadID }
    }

    func save(_ snapshot: SavedThreadSnapshot) throws {
        try save(snapshot, preparedMedia: nil)
    }

    func save(
        _ snapshot: SavedThreadSnapshot,
        preparedMedia: PreparedSavedThreadMedia?
    ) throws {
        guard let file, let mutationCoordinator else {
            preparedMedia?.rollback()
            throw SavedThreadError.persistenceUnavailable
        }
        let result = try mutationCoordinator.perform {
            do {
                let validated = try snapshot.validated()
                try preparedMedia?.commit()
                let updated = try file.update(default: []) { values in
                    values.removeAll { $0.id == validated.id }
                    values.insert(validated, at: 0)
                    values = try Self.checkedSave(values)
                }
                preparedMedia?.finish()
                if validated.effectiveMediaMode == .textOnly {
                    try? mediaStore.remove(threadID: validated.id)
                }
                mediaStore.removeOrphans(keeping: Set(updated.map(\.id)))
                return updated
            } catch {
                preparedMedia?.rollback()
                throw error
            }
        }
        apply(result)
    }

    func saveWithoutBlocking(
        _ snapshot: SavedThreadSnapshot,
        preparedMedia: PreparedSavedThreadMedia?
    ) async throws {
        guard let mutationActor else {
            preparedMedia?.rollback()
            throw SavedThreadError.persistenceUnavailable
        }
        do {
            apply(try await mutationActor.save(snapshot, preparedMedia: preparedMedia))
        } catch {
            persistenceError = error.localizedDescription
            throw error
        }
    }

    func recordUpdateCheck(
        threadID: Int64,
        latestReplyCount: Int,
        checkedAt: Date = Date()
    ) throws {
        guard let file, let mutationCoordinator else {
            throw SavedThreadError.persistenceUnavailable
        }
        let result = try mutationCoordinator.perform {
            try file.update(default: []) { values in
                guard let index = values.firstIndex(where: { $0.id == threadID }) else { return }
                values[index].latestCheckedAt = checkedAt
                values[index].latestReplyCount = max(latestReplyCount, values[index].thread.replyCount)
                values = try Self.normalized(values)
            }
        }
        apply(result)
    }

    // Finish one atomic write of completed checks even when the view task exits.
    func commitCompletedChecks(_ counts: [Int64: Int], versions: [Int64: Date]) async throws {
        guard !counts.isEmpty else { return }
        try await Task { @MainActor in
            try await self.recordUpdateChecksWithoutBlocking(counts, savedVersions: versions)
        }.value
    }

    func recordUpdateChecksWithoutBlocking(
        _ latestReplyCounts: [Int64: Int],
        savedVersions: [Int64: Date]? = nil,
        checkedAt: Date = Date()
    ) async throws {
        guard latestReplyCounts.isEmpty == false else { return }
        guard let mutationActor else { throw SavedThreadError.persistenceUnavailable }
        do {
            apply(try await mutationActor.recordUpdateChecks(
                latestReplyCounts,
                savedVersions: savedVersions ?? Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0.savedAt) }),
                checkedAt: checkedAt
            ))
            for id in latestReplyCounts.keys { checkFailures[id] = nil }
        } catch {
            persistenceError = error.localizedDescription
            throw error
        }
    }

    func importBackup(
        snapshots: [SavedThreadSnapshot],
        mediaFiles: [Int64: [String: Data]],
        replacingExisting: Bool
    ) throws {
        let imported = try Self.normalized(snapshots)
        guard !imported.isEmpty, imported.count <= SavedThreadPolicy.maximumSavedThreads else {
            throw SavedThreadError.invalidBackup
        }
        var prepared: [PreparedSavedThreadMedia] = []
        do {
            for snapshot in imported {
                prepared.append(try mediaStore.prepareImport(
                    snapshot: snapshot,
                    files: mediaFiles[snapshot.id] ?? [:]
                ))
            }
            try commitBackupImport(
                imported: imported,
                prepared: prepared,
                replacingExisting: replacingExisting
            )
        } catch {
            prepared.reversed().forEach { $0.rollback() }
            throw error
        }
    }

    @discardableResult
    func importBackupWithoutBlocking(
        snapshots: [SavedThreadSnapshot],
        mediaFiles: [Int64: [String: Data]],
        replacingExisting: Bool,
        expectedReplacement: SavedThreadReplacementPreview? = nil
    ) async throws -> Int {
        let imported = try Self.normalized(snapshots)
        guard !imported.isEmpty, imported.count <= SavedThreadPolicy.maximumSavedThreads else {
            throw SavedThreadError.invalidBackup
        }
        let mediaStore = mediaStore
        let prepared = try await Task.detached(priority: .userInitiated) {
            var values: [PreparedSavedThreadMedia] = []
            do {
                for snapshot in imported {
                    try Task.checkCancellation()
                    values.append(try mediaStore.prepareImport(
                        snapshot: snapshot,
                        files: mediaFiles[snapshot.id] ?? [:]
                    ))
                }
                return values
            } catch {
                values.reversed().forEach { $0.rollback() }
                throw error
            }
        }.value
        guard let mutationActor else {
            prepared.reversed().forEach { $0.rollback() }
            throw SavedThreadError.persistenceUnavailable
        }
        do {
            let (result, count) = try await mutationActor.importBackup(
                imported: imported,
                prepared: prepared,
                replacingExisting: replacingExisting,
                expectedReplacement: expectedReplacement
            )
            apply(result)
            return count
        } catch {
            prepared.reversed().forEach { $0.rollback() }
            persistenceError = error.localizedDescription
            throw error
        }
    }

    func remove(threadID: Int64) throws {
        guard let file, let mutationCoordinator else {
            throw SavedThreadError.persistenceUnavailable
        }
        let result = try mutationCoordinator.perform {
            let updated = try file.update(default: []) { values in
                values.removeAll { $0.id == threadID }
                values = try Self.normalized(values)
            }
            try mediaStore.remove(threadID: threadID)
            return updated
        }
        apply(result)
    }

    func removeWithoutBlocking(threadID: Int64) async throws {
        guard let mutationActor else { throw SavedThreadError.persistenceUnavailable }
        do {
            apply(try await mutationActor.remove(threadID: threadID))
        } catch {
            persistenceError = error.localizedDescription
            throw error
        }
    }

    func clear() throws {
        guard let file, let mutationCoordinator else {
            throw SavedThreadError.persistenceUnavailable
        }
        let result = try mutationCoordinator.perform {
            try file.replace([])
            try? mediaStore.clear()
            return []
        }
        apply(result)
    }

    func clearWithoutBlocking() async throws {
        guard let mutationActor else { throw SavedThreadError.persistenceUnavailable }
        do {
            apply(try await mutationActor.clear())
        } catch {
            persistenceError = error.localizedDescription
            throw error
        }
    }

    private func apply(_ result: MutationResult) {
        guard result.revision >= appliedMutationRevision else { return }
        appliedMutationRevision = result.revision
        entries = result.entries
        if !checkFailures.isEmpty {
            let ids = Set(entries.map(\.id))
            checkFailures = checkFailures.filter { ids.contains($0.key) }
        }
        persistenceError = nil
    }

    private func commitBackupImport(
        imported: [SavedThreadSnapshot],
        prepared: [PreparedSavedThreadMedia],
        replacingExisting: Bool
    ) throws {
        guard let file, let mutationCoordinator else {
            throw SavedThreadError.persistenceUnavailable
        }
        guard imported.count == prepared.count else { throw SavedThreadError.invalidBackup }
        let result = try mutationCoordinator.perform {
            // Preparation can run off the main actor. Recompute the winner
            // against the latest committed store state.
            let plan = try Self.backupImportPlan(
                imported: imported,
                existing: try Self.normalized(file.load() ?? []),
                replacingExisting: replacingExisting
            )
            let preparedBySnapshot = Array(zip(imported, prepared))
            let selected = preparedBySnapshot.compactMap { snapshot, media in
                plan.importedThreadIDs.contains(snapshot.id) ? media : nil
            }
            preparedBySnapshot
                .filter { plan.importedThreadIDs.contains($0.0.id) == false }
                .forEach { $0.1.rollback() }

            do {
                try selected.forEach { try $0.commit() }
                try file.replace(plan.entries)
                selected.forEach { $0.finish() }
                plan.entries
                    .filter { $0.effectiveMediaMode == .textOnly }
                    .forEach { try? mediaStore.remove(threadID: $0.id) }
                mediaStore.removeOrphans(keeping: Set(plan.entries.map(\.id)))
                return plan.entries
            } catch {
                selected.reversed().forEach { $0.rollback() }
                throw error
            }
        }
        apply(result)
    }

    nonisolated private static func backupImportPlan(
        imported: [SavedThreadSnapshot],
        existing: [SavedThreadSnapshot],
        replacingExisting: Bool
    ) throws -> BackupImportPlan {
        if replacingExisting {
            let limited = Array(imported.prefix(SavedThreadPolicy.maximumSavedThreads))
            return BackupImportPlan(
                entries: limited,
                importedThreadIDs: Set(limited.map(\.id))
            )
        }

        var valuesByID = Dictionary(uniqueKeysWithValues: existing.map { ($0.id, $0) })
        var importedThreadIDs = Set<Int64>()
        for snapshot in imported {
            if let current = valuesByID[snapshot.id], current.savedAt >= snapshot.savedAt {
                continue
            }
            valuesByID[snapshot.id] = snapshot
            importedThreadIDs.insert(snapshot.id)
        }

        guard valuesByID.count <= SavedThreadPolicy.maximumSavedThreads else {
            throw SavedThreadError.mergeCapacityExceeded
        }
        return BackupImportPlan(
            entries: try normalized(Array(valuesByID.values)),
            importedThreadIDs: importedThreadIDs
        )
    }

    nonisolated private static func checkedSave(_ values: [SavedThreadSnapshot]) throws -> [SavedThreadSnapshot] {
        let result = try normalized(values)
        guard result.count <= SavedThreadPolicy.maximumSavedThreads else {
            throw SavedThreadError.saveCapacityExceeded
        }
        return result
    }

    nonisolated private static func normalized(
        _ values: [SavedThreadSnapshot]
    ) throws -> [SavedThreadSnapshot] {
        var knownIDs = Set<Int64>()
        return try values
            .map { try $0.validated() }
            .sorted {
                if $0.savedAt == $1.savedAt { return $0.id > $1.id }
                return $0.savedAt > $1.savedAt
            }
            .filter { knownIDs.insert($0.id).inserted }
    }
}

struct SavedThreadCaptureService {
    let api: any TiebaAPIService

    func capture(
        account: Account?,
        threadID: Int64,
        forumID: Int64? = nil,
        savedAt: Date = Date()
    ) async throws -> SavedThreadSnapshot {
        try Task.checkCancellation()
        let firstPage = try await Self.checkedPage(number: 1, threadID: threadID) {
            try await loadThreadPage(account: account, threadID: threadID, page: 1, forumID: forumID)
        }
        guard let mainPost = ThreadPageMainPostPolicy.mainPost(in: firstPage) else {
            throw SavedThreadError.incompleteThread
        }

        var orderedPosts = [mainPost]
        var knownPostIDs = Set([mainPost.id])
        appendUnique(firstPage.posts, to: &orderedPosts, knownIDs: &knownPostIDs)

        var seenReplies = Set(Self.replyIDs(firstPage))
        if firstPage.totalPage > 1 {
            for pageNumber in 2...firstPage.totalPage {
                try Task.checkCancellation()
                let page = try await Self.checkedPage(
                    number: pageNumber, threadID: threadID, total: firstPage.totalPage,
                    forumID: firstPage.forum.id, seenReplies: seenReplies
                ) {
                    try await loadThreadPage(
                        account: account, threadID: threadID, page: pageNumber, forumID: firstPage.forum.id
                    )
                }
                seenReplies.formUnion(Self.replyIDs(page))
                appendUnique(page.posts, to: &orderedPosts, knownIDs: &knownPostIDs)
            }
        }

        orderedPosts.sort {
            if $0.floor == $1.floor { return $0.id < $1.id }
            return $0.floor < $1.floor
        }
        guard orderedPosts.first?.id == mainPost.id else {
            throw SavedThreadError.incompleteThread
        }

        var savedPosts: [SavedThreadPost] = []
        savedPosts.reserveCapacity(orderedPosts.count)
        for post in orderedPosts {
            try Task.checkCancellation()
            let subposts = try await loadAllSubposts(
                account: account,
                threadID: threadID,
                forumID: firstPage.forum.id,
                post: post
            )
            if let visible = SavedThreadPost(post: post, subposts: subposts).visible() {
                savedPosts.append(visible)
            }
        }

        return try SavedThreadSnapshot(
            thread: firstPage.thread,
            forum: firstPage.forum,
            posts: savedPosts,
            savedAt: savedAt
        ).validated()
    }

    private static func replyIDs(_ page: ThreadPage) -> [UInt64] {
        page.rawReplyIDs ?? page.posts.compactMap { $0.floor > 1 && $0.id > 0 ? $0.id : nil }
    }

    // A missing floor can be legitimate. Use server pagination, not floor continuity.
    static func checkedPage(
        number: Int, threadID: Int64, total: Int? = nil,
        forumID: Int64? = nil, seenReplies: Set<UInt64> = [],
        fetch: () async throws -> ThreadPage
    ) async throws -> ThreadPage {
        for attempt in 0...1 {
            try Task.checkCancellation()
            let page = try await fetch()
            try Task.checkCancellation()
            guard page.thread.id == threadID else { throw SavedThreadError.inconsistentPagination }
            if number == 1 {
                guard let main = ThreadPageMainPostPolicy.mainPost(in: page),
                      main.id > 0, page.forum.id > 0 else {
                    if attempt == 0 { continue }
                    throw SavedThreadError.incompleteThread
                }
            }
            if let forumID, page.forum.id > 0, page.forum.id != forumID { continue }
            let replies = replyIDs(page)
            if !replies.isEmpty && replies.allSatisfy(seenReplies.contains) { continue }
            if page.currentPage == number,
               number > 0, page.totalPage >= number, page.totalPage <= SavedThreadPolicy.maximumThreadPages,
               total == nil || total == page.totalPage,
               page.hasMore == (number < page.totalPage) {
                return page
            }
        }
        throw SavedThreadError.inconsistentPagination
    }

    private func loadThreadPage(
        account: Account?,
        threadID: Int64,
        page: Int,
        forumID: Int64?
    ) async throws -> ThreadPage {
        try await api.threadPage(
            account: account,
            threadID: threadID,
            page: page,
            forumID: forumID,
            postID: nil,
            seeLz: false,
            sortType: .ascending
        )
    }

    private func loadAllSubposts(
        account: Account?,
        threadID: Int64,
        forumID: Int64,
        post: Post
    ) async throws -> [Subpost] {
        guard post.subpostCount > 0 || post.previewSubposts.isEmpty == false else { return [] }
        var result: [Subpost] = []
        var knownIDs = Set<UInt64>()

        for page in 1...SavedThreadPolicy.maximumSubpostPages {
            try Task.checkCancellation()
            let loaded = try await api.subposts(
                account: account,
                threadID: threadID,
                postID: post.id,
                forumID: forumID,
                page: page,
                subpostID: 0
            )
            let previousCount = result.count
            appendUnique(loaded, to: &result, knownIDs: &knownIDs)
            if loaded.count < SavedThreadPolicy.subpostPageSize {
                guard result.count >= max(post.subpostCount, post.previewSubposts.count) else {
                    throw SavedThreadError.incompleteThread
                }
                return result.sorted {
                    if $0.floor == $1.floor { return $0.id < $1.id }
                    return $0.floor < $1.floor
                }
            }
            guard result.count > previousCount else {
                throw SavedThreadError.inconsistentPagination
            }
        }
        throw SavedThreadError.tooManyPages
    }

    private func appendUnique<Element: Identifiable>(
        _ values: [Element],
        to result: inout [Element],
        knownIDs: inout Set<Element.ID>
    ) where Element.ID: Hashable {
        for value in values where knownIDs.insert(value.id).inserted {
            result.append(value)
        }
    }
}
