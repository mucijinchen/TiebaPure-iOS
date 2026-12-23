import XCTest
@testable import TiebaPure

@MainActor
final class SavedThreadTests: XCTestCase {
    func testOfflineMainPostBlockIsReversibleWithoutChangingSnapshot() async throws {
        var snapshot = try await capturedSnapshot()
        let original = TiebaContentFilter.blocklist
        defer { TiebaContentFilter.updateBlocklist(original) }
        snapshot.posts[0].post.author.id = 999001
        let saved = snapshot
        TiebaContentFilter.updateBlocklist(BlocklistSnapshot(userIDs: [999001]))
        XCTAssertTrue(snapshot.isMainPostBlocked)
        let text = try XCTUnwrap(snapshot.mainPost?.post.contentPreview)
        XCTAssertFalse(text.isEmpty)
        TiebaContentFilter.updateBlocklist(BlocklistSnapshot(keywords: [text.lowercased()]))
        XCTAssertTrue(snapshot.isMainPostBlocked)
        TiebaContentFilter.updateBlocklist(BlocklistSnapshot())
        XCTAssertFalse(snapshot.isMainPostBlocked)
        XCTAssertEqual(snapshot, saved)
    }

    func testSavedRepliesRespectCurrentRulesAndKeepFirstFloor() async throws {
        let snapshot = try await capturedSnapshot()
        let original = TiebaContentFilter.blocklist
        defer { TiebaContentFilter.updateBlocklist(original) }
        var reply = try XCTUnwrap(snapshot.posts.last)
        reply.subposts[0].author.id = 999001
        TiebaContentFilter.updateBlocklist(BlocklistSnapshot(userIDs: [999001]))
        let visible = try XCTUnwrap(reply.visible())
        XCTAssertEqual(visible.subposts.map(\.id), [3002])
        XCTAssertEqual(visible.post.previewSubposts.map(\.id), [3002])
        XCTAssertEqual(visible.post.subpostCount, 1)
        reply.post.author.id = 999001
        XCTAssertNil(reply.visible())
        reply.post.floor = 1
        XCTAssertNotNil(reply.visible())
    }

    func testCancelledViewStillCommitsCompletedChecks() async throws {
        let store = SavedThreadStore(baseDirectoryURL: try makeTemporaryDirectory())
        let item = try await capturedSnapshot()
        try store.save(item)
        let operation = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            try await store.commitCompletedChecks([item.id: 120], versions: [item.id: item.savedAt])
        }
        try await operation.value
        XCTAssertNotNil(store.snapshot(threadID: item.id)?.latestCheckedAt)
        XCTAssertTrue(store.updateCandidates(automatic: true).isEmpty)
    }

    func testCaptureRejectsRepeatedRepliesAndWrongForumButAllowsFilteredPages() async throws {
        let snapshot = try await capturedSnapshot()
        var page = ThreadPage(thread: snapshot.thread, forum: snapshot.forum,
                              mainPost: snapshot.mainPost?.post, posts: [],
                              currentPage: 2, totalPage: 2, hasMore: false)
        let forumID = snapshot.forum.id
        for wrongForum in [false, true] {
            page.rawReplyIDs = wrongForum ? [9] : [7, 8]
            page.forum.id = wrongForum ? forumID + 1 : forumID
            var calls = 0
            do {
                _ = try await SavedThreadCaptureService.checkedPage(
                    number: 2, threadID: snapshot.id, total: 2, forumID: forumID, seenReplies: [7, 8]
                ) { calls += 1; return page }
                XCTFail("异常页不能替换快照")
            } catch let error as SavedThreadError {
                XCTAssertEqual(error, .inconsistentPagination)
                XCTAssertEqual(calls, 2)
            }
        }
        page.forum.id = forumID
        for ids: [UInt64] in [[], [8, 9]] {
            page.rawReplyIDs = ids
            let accepted = try await SavedThreadCaptureService.checkedPage(
                number: 2, threadID: snapshot.id, total: 2, forumID: forumID, seenReplies: [7, 8]
            ) { page }
            XCTAssertEqual(accepted, page)
        }
    }

    func testCaptureRetriesWrongPageAndRejectsConflictingEndMarker() async throws {
        let snapshot = try await capturedSnapshot()
        let good = ThreadPage(thread: snapshot.thread, forum: snapshot.forum,
                              mainPost: snapshot.mainPost?.post, posts: snapshot.posts.map(\.post),
                              currentPage: 1, totalPage: 1, hasMore: false)
        var wrong = good
        wrong.currentPage = 2
        wrong.totalPage = 2
        var calls = 0
        let recovered = try await SavedThreadCaptureService.checkedPage(number: 1, threadID: snapshot.id) {
            calls += 1
            return calls == 1 ? wrong : good
        }
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(recovered, good)
        var conflict = good
        conflict.hasMore = true
        for invalid in [wrong, conflict] {
            calls = 0
            do {
                _ = try await SavedThreadCaptureService.checkedPage(number: 1, threadID: snapshot.id) {
                    calls += 1
                    return invalid
                }
                XCTFail("不一致的分页不能生成快照")
            } catch let error as SavedThreadError {
                XCTAssertEqual(error, .inconsistentPagination)
                XCTAssertEqual(calls, 2)
            }
        }
    }

    func testOfflineResolutionDetectsMissingAndSameLengthCorruptMedia() async throws {
        let directory = try makeTemporaryDirectory()
        let store = SavedThreadStore(baseDirectoryURL: directory)
        let bytes = Data("sample".utf8)
        let asset = mediaAsset(data: bytes, source: "voice:" + String(repeating: "a", count: 32))
        let snapshot = snapshotWithAsset(try await capturedSnapshot(), asset: asset)
        let media = store.mediaStore
        XCTAssertEqual(media.resolvedSnapshot(snapshot).unavailableCount, 1)
        let prepared = try media.prepareImport(snapshot: snapshot, files: [asset.fileName: bytes])
        try store.save(snapshot, preparedMedia: prepared)
        XCTAssertEqual(media.resolvedSnapshot(snapshot).unavailableCount, 0)
        let url = savedThreadMediaRoot(in: directory).appendingPathComponent(String(snapshot.id))
            .appendingPathComponent(asset.fileName)
        try Data("short".utf8).write(to: url)
        XCTAssertEqual(media.resolvedSnapshot(snapshot).unavailableCount, 1)
        try Data("broken".utf8).write(to: url)
        let resolution = media.resolvedSnapshot(snapshot)
        XCTAssertEqual(resolution.unavailableCount, 1)
        XCTAssertEqual(resolution.snapshot.posts.count, snapshot.posts.count)
    }

    func testCaptureIncludesMainPostRepliesAndAllSubposts() async throws {
        let snapshot = try await SavedThreadCaptureService(api: FixtureTiebaAPI()).capture(
            account: nil,
            threadID: FixtureTiebaAPI.threads[0].id,
            forumID: FixtureTiebaAPI.forum.id,
            savedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )

        XCTAssertEqual(snapshot.mainPost?.post.id, 2_001)
        XCTAssertEqual(snapshot.posts.map(\.post.id), [2_001, 2_002])
        XCTAssertEqual(snapshot.replyCount, 1)
        XCTAssertEqual(snapshot.posts.first { $0.id == 2_002 }?.subposts.map(\.id), [3_001, 3_002])
        XCTAssertEqual(snapshot.subpostCount, 2)
    }

    func testStoreRoundTripsAndUpdatesExistingThreadAtomically() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }

        let original = try await SavedThreadCaptureService(api: FixtureTiebaAPI()).capture(
            account: nil,
            threadID: FixtureTiebaAPI.threads[0].id,
            forumID: FixtureTiebaAPI.forum.id,
            savedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        let store = SavedThreadStore(baseDirectoryURL: directory)
        try store.save(original)

        let reopened = SavedThreadStore(baseDirectoryURL: directory)
        XCTAssertEqual(reopened.entries, [original])

        var updated = original
        updated.savedAt = Date(timeIntervalSince1970: 1_800_000_100)
        updated.thread.title = "更新后的本地标题"
        try reopened.save(updated)

        let updatedStore = SavedThreadStore(baseDirectoryURL: directory)
        XCTAssertEqual(updatedStore.entries.count, 1)
        XCTAssertEqual(updatedStore.entries.first?.thread.title, "更新后的本地标题")
        XCTAssertEqual(updatedStore.entries.first?.savedAt, updated.savedAt)
    }

    func testIncompleteMainPostDoesNotProduceSnapshot() async {
        do {
            _ = try await SavedThreadCaptureService(api: FixtureTiebaAPI(scenario: .missingMain)).capture(
                account: nil,
                threadID: FixtureTiebaAPI.threads[0].id,
                forumID: FixtureTiebaAPI.forum.id
            )
            XCTFail("Expected incomplete thread failure")
        } catch let error as SavedThreadError {
            XCTAssertEqual(error, .incompleteThread)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testLegacyVersionOneSnapshotMigratesToTextOnly() async throws {
        var snapshot = try await SavedThreadCaptureService(api: FixtureTiebaAPI()).capture(
            account: nil,
            threadID: FixtureTiebaAPI.threads[0].id,
            forumID: FixtureTiebaAPI.forum.id
        )
        snapshot.formatVersion = 1
        snapshot.mediaMode = nil
        snapshot.mediaAssets = nil

        let decoded = try JSONDecoder().decode(
            SavedThreadSnapshot.self,
            from: JSONEncoder().encode(snapshot)
        )
        let migrated = try decoded.validated()

        XCTAssertEqual(migrated.formatVersion, SavedThreadSnapshot.currentFormatVersion)
        XCTAssertEqual(migrated.effectiveMediaMode, .textOnly)
        XCTAssertTrue(migrated.effectiveMediaAssets.isEmpty)
    }

    func testMediaImportCommitBackupAndRollbackAreIntegrityChecked() async throws {
        let directory = try makeTemporaryDirectory()
        let store = SavedThreadStore(baseDirectoryURL: directory)
        let originalData = Data("original offline payload".utf8)
        var original = try await capturedSnapshot()
        let originalAsset = mediaAsset(data: originalData, source: "voice:" + String(repeating: "a", count: 32))
        original.mediaMode = .complete
        original.mediaAssets = [originalAsset]
        let originalPrepared = try store.mediaStore.prepareImport(
            snapshot: original,
            files: [originalAsset.fileName: originalData]
        )
        try store.save(original, preparedMedia: originalPrepared)

        XCTAssertEqual(
            try store.mediaStore.backupFiles(for: original)[originalAsset.fileName],
            originalData
        )

        let replacementData = Data("replacement offline payload".utf8)
        var replacement = original
        let replacementAsset = mediaAsset(
            data: replacementData,
            source: "voice:" + String(repeating: "b", count: 32)
        )
        replacement.mediaAssets = [replacementAsset]
        let replacementPrepared = try store.mediaStore.prepareImport(
            snapshot: replacement,
            files: [replacementAsset.fileName: replacementData]
        )
        try replacementPrepared.commit()
        replacementPrepared.rollback()

        XCTAssertEqual(
            try store.mediaStore.backupFiles(for: original)[originalAsset.fileName],
            originalData,
            "回滚必须恢复此前已提交的离线媒体"
        )
    }

    func testStoreRepairsInterruptedMediaReplacementFromPersistedSnapshot() async throws {
        let directory = try makeTemporaryDirectory()
        let store = SavedThreadStore(baseDirectoryURL: directory)
        let originalData = Data("persisted offline payload".utf8)
        var original = try await capturedSnapshot()
        let asset = mediaAsset(
            data: originalData,
            source: "voice:" + String(repeating: "1", count: 32)
        )
        original.mediaMode = .complete
        original.mediaAssets = [asset]
        let prepared = try store.mediaStore.prepareImport(
            snapshot: original,
            files: [asset.fileName: originalData]
        )
        try store.save(original, preparedMedia: prepared)

        let mediaRoot = savedThreadMediaRoot(in: directory)
        let final = mediaRoot.appendingPathComponent(String(original.id), isDirectory: true)
        let rollback = mediaRoot.appendingPathComponent(
            ".rollback-\(original.id)-interrupted",
            isDirectory: true
        )
        let abandonedStaging = mediaRoot.appendingPathComponent(
            ".staging-\(original.id)-interrupted",
            isDirectory: true
        )
        try FileManager.default.moveItem(at: final, to: rollback)
        try FileManager.default.createDirectory(at: final, withIntermediateDirectories: false)
        try Data("uncommitted replacement".utf8).write(
            to: final.appendingPathComponent(asset.fileName)
        )
        try FileManager.default.createDirectory(
            at: abandonedStaging,
            withIntermediateDirectories: false
        )

        let reopened = SavedThreadStore(baseDirectoryURL: directory)

        XCTAssertEqual(
            try reopened.mediaStore.backupFiles(for: XCTUnwrap(reopened.entries.first))[asset.fileName],
            originalData
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: rollback.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: abandonedStaging.path))
    }

    func testStoreRepairsInterruptedFirstMediaCommitForTextOnlySnapshot() async throws {
        let directory = try makeTemporaryDirectory()
        let store = SavedThreadStore(baseDirectoryURL: directory)
        let snapshot = try await capturedSnapshot()
        try store.save(snapshot)

        let mediaRoot = savedThreadMediaRoot(in: directory)
        let final = mediaRoot.appendingPathComponent(String(snapshot.id), isDirectory: true)
        let rollback = mediaRoot.appendingPathComponent(
            ".rollback-\(snapshot.id)-interrupted",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: rollback, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: final, withIntermediateDirectories: false)
        try Data("uncommitted media".utf8).write(
            to: final.appendingPathComponent("uncommitted.audio")
        )

        _ = SavedThreadStore(baseDirectoryURL: directory)

        XCTAssertFalse(FileManager.default.fileExists(atPath: final.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: rollback.path))
    }

    func testValidationRejectsDuplicateFloorsAndCrossPostSubposts() async throws {
        let snapshot = try await capturedSnapshot()

        var duplicateFloor = snapshot
        var extraPost = try XCTUnwrap(duplicateFloor.posts.last)
        extraPost.post.id += 1_000
        duplicateFloor.posts.append(extraPost)
        XCTAssertThrowsError(try duplicateFloor.validated()) { error in
            XCTAssertEqual(error as? SavedThreadError, .inconsistentPagination)
        }

        var duplicateSubpost = snapshot
        let nested = try XCTUnwrap(duplicateSubpost.posts.last?.subposts.first)
        duplicateSubpost.posts[0].subposts.append(nested)
        XCTAssertThrowsError(try duplicateSubpost.validated()) { error in
            XCTAssertEqual(error as? SavedThreadError, .inconsistentPagination)
        }
    }

    func testMediaManifestRejectsPartiallyInvalidSourceIdentities() async throws {
        var snapshot = try await capturedSnapshot()
        let data = Data("payload".utf8)
        var asset = mediaAsset(data: data, source: "https://example.invalid/valid")
        asset.sourceIdentities.append("")
        snapshot.mediaMode = .complete
        snapshot.mediaAssets = [asset]

        XCTAssertThrowsError(try snapshot.validated()) { error in
            XCTAssertEqual(error as? SavedThreadError, .invalidMediaManifest)
        }
    }

    func testImportingTextOnlySnapshotRemovesPreviousMediaDirectory() async throws {
        let directory = try makeTemporaryDirectory()
        let store = SavedThreadStore(baseDirectoryURL: directory)
        let data = Data("offline payload".utf8)
        var snapshot = try await capturedSnapshot()
        let asset = mediaAsset(
            data: data,
            source: "voice:" + String(repeating: "2", count: 32)
        )
        snapshot.mediaMode = .complete
        snapshot.mediaAssets = [asset]
        let prepared = try store.mediaStore.prepareImport(
            snapshot: snapshot,
            files: [asset.fileName: data]
        )
        try store.save(snapshot, preparedMedia: prepared)

        var textOnly = snapshot
        textOnly.savedAt = snapshot.savedAt.addingTimeInterval(1)
        textOnly.mediaMode = .textOnly
        textOnly.mediaAssets = []
        try await store.importBackupWithoutBlocking(
            snapshots: [textOnly],
            mediaFiles: [textOnly.id: [:]],
            replacingExisting: true
        )

        let final = savedThreadMediaRoot(in: directory)
            .appendingPathComponent(String(snapshot.id), isDirectory: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: final.path))
    }

    func testRejectedAsyncSaveDiscardsPreparedStagingDirectory() async throws {
        let directory = try makeTemporaryDirectory()
        let store = SavedThreadStore(baseDirectoryURL: directory)
        var snapshot = try await capturedSnapshot()
        let prepared = try store.mediaStore.prepareImport(snapshot: snapshot, files: [:])
        snapshot.thread.id = 0

        do {
            try await store.saveWithoutBlocking(snapshot, preparedMedia: prepared)
            XCTFail("无效快照不应提交")
        } catch {
            XCTAssertEqual(error as? SavedThreadError, .incompleteThread)
        }

        let mediaRoot = savedThreadMediaRoot(in: directory)
        let children = try FileManager.default.contentsOfDirectory(
            at: mediaRoot,
            includingPropertiesForKeys: nil
        )
        XCTAssertFalse(children.contains { $0.lastPathComponent.hasPrefix(".staging-") })
    }

    func testBackupImportAndUpdateCountRoundTrip() async throws {
        let sourceDirectory = try makeTemporaryDirectory()
        let destinationDirectory = try makeTemporaryDirectory()
        let sourceStore = SavedThreadStore(baseDirectoryURL: sourceDirectory)
        let destinationStore = SavedThreadStore(baseDirectoryURL: destinationDirectory)
        let data = Data("portable payload".utf8)
        var snapshot = try await capturedSnapshot()
        let asset = mediaAsset(data: data, source: "voice:" + String(repeating: "c", count: 32))
        snapshot.mediaMode = .complete
        snapshot.mediaAssets = [asset]
        let prepared = try sourceStore.mediaStore.prepareImport(
            snapshot: snapshot,
            files: [asset.fileName: data]
        )
        try sourceStore.save(snapshot, preparedMedia: prepared)

        try await destinationStore.importBackupWithoutBlocking(
            snapshots: sourceStore.entries,
            mediaFiles: [snapshot.id: try sourceStore.mediaStore.backupFiles(for: snapshot)],
            replacingExisting: true
        )
        try destinationStore.recordUpdateCheck(
            threadID: snapshot.id,
            latestReplyCount: snapshot.thread.replyCount + 7,
            checkedAt: Date(timeIntervalSince1970: 1_900_000_000)
        )

        XCTAssertEqual(destinationStore.entries.first?.newReplyCount, 7)
        XCTAssertEqual(
            try destinationStore.mediaStore.backupFiles(for: destinationStore.entries[0])[asset.fileName],
            data
        )
    }

    func testMergingOlderBackupKeepsNewerSnapshotAndItsMedia() async throws {
        let directory = try makeTemporaryDirectory()
        let store = SavedThreadStore(baseDirectoryURL: directory)
        let currentData = Data("current offline payload".utf8)
        var current = try await capturedSnapshot()
        current.savedAt = Date(timeIntervalSince1970: 1_800_000_100)
        current.thread.title = "本机较新版本"
        let currentAsset = mediaAsset(
            data: currentData,
            source: "voice:" + String(repeating: "f", count: 32)
        )
        current.mediaMode = .complete
        current.mediaAssets = [currentAsset]
        let currentPrepared = try store.mediaStore.prepareImport(
            snapshot: current,
            files: [currentAsset.fileName: currentData]
        )
        try store.save(current, preparedMedia: currentPrepared)

        let olderData = Data("older backup payload".utf8)
        var older = current
        older.savedAt = Date(timeIntervalSince1970: 1_800_000_000)
        older.thread.title = "备份中的旧版本"
        let olderAsset = mediaAsset(
            data: olderData,
            source: "voice:" + String(repeating: "0", count: 32)
        )
        older.mediaAssets = [olderAsset]

        let importedCount = try await store.importBackupWithoutBlocking(
            snapshots: [older],
            mediaFiles: [older.id: [olderAsset.fileName: olderData]],
            replacingExisting: false
        )

        XCTAssertEqual(importedCount, 0)
        XCTAssertEqual(store.entries.first?.thread.title, "本机较新版本")
        XCTAssertEqual(store.entries.first?.effectiveMediaAssets, [currentAsset])
        XCTAssertEqual(
            try store.mediaStore.backupFiles(for: store.entries[0])[currentAsset.fileName],
            currentData
        )
    }

    func testBackupMergeOnlyValidatesPayloadsForImportedThreads() async throws {
        let store = SavedThreadStore(baseDirectoryURL: try makeTemporaryDirectory())
        var current = try await capturedSnapshot()
        current.savedAt = Date(timeIntervalSince1970: 1_800_000_100)
        try store.save(current)
        var older = current
        older.savedAt.addTimeInterval(-10)
        let asset = mediaAsset(data: Data("good".utf8), source: "voice:" + String(repeating: "a", count: 32))
        older.mediaMode = .complete
        older.mediaAssets = [asset]
        let files = [older.id: [asset.fileName: Data("oops".utf8)]]
        try store.importBackup(snapshots: [older], mediaFiles: files, replacingExisting: false)
        var fresh = current
        fresh.thread.id += 1
        for index in fresh.posts.indices { fresh.posts[index].post.threadID = fresh.thread.id }
        let count = try await store.importBackupWithoutBlocking(
            snapshots: [older, fresh], mediaFiles: files, replacingExisting: false
        )
        XCTAssertEqual(count, 1)
        XCTAssertEqual(Set(store.entries.map(\.id)), [current.id, fresh.id])
        XCTAssertThrowsError(try store.importBackup(snapshots: [older], mediaFiles: files, replacingExisting: true))
        older.savedAt.addTimeInterval(20)
        do {
            _ = try await store.importBackupWithoutBlocking(
                snapshots: [older], mediaFiles: files, replacingExisting: false
            )
            XCTFail("A newer snapshot must pass media verification")
        } catch {
            XCTAssertEqual(error as? SavedThreadError, .invalidBackup)
        }
        XCTAssertEqual(store.entries.first { $0.id == current.id }?.savedAt, current.savedAt)
        XCTAssertEqual(store.entries.count, 2)
    }

    func testMediaManifestRejectsTraversalAndDigestConflicts() async throws {
        var snapshot = try await capturedSnapshot()
        let data = Data("payload".utf8)
        var invalid = mediaAsset(data: data, source: "https://example.invalid/a")
        invalid.fileName = "../outside.bin"
        snapshot.mediaMode = .complete
        snapshot.mediaAssets = [invalid]
        XCTAssertThrowsError(try snapshot.validated()) { error in
            XCTAssertEqual(error as? SavedThreadError, .invalidMediaManifest)
        }
    }

    func testBackupRejectsOversizedMediaBeforeReadingFiles() async throws {
        let directory = try makeTemporaryDirectory()
        let store = SavedThreadStore(baseDirectoryURL: directory)
        var snapshot = try await capturedSnapshot()
        snapshot.mediaMode = .complete
        snapshot.mediaAssets = [SavedThreadMediaAsset(
            sourceIdentities: ["voice:" + String(repeating: "d", count: 32)],
            kind: .audio,
            fileName: String(repeating: "a", count: 64) + ".audio",
            byteCount: 129 * 1_024 * 1_024,
            sha256: String(repeating: "a", count: 64)
        )]

        XCTAssertThrowsError(
            try store.mediaStore.backupFiles(for: snapshot, maximumTotalByteCount: 128 * 1_024 * 1_024)
        ) { error in
            XCTAssertEqual(error as? SavedThreadError, .backupStorageLimitExceeded)
        }
    }

    func testFullThreadFitsBackupBudget() {
        XCTAssertGreaterThanOrEqual(SavedThreadPolicy.maximumBackupBytes,
                                    SavedThreadPolicy.maximumMediaBytesPerThread + SavedThreadPolicy.maximumStorageByteCount)
    }

    func testSaveAtCapacityPreservesAllThreadsAndAllowsUpdates() async throws {
        let directory = try makeTemporaryDirectory()
        let store = SavedThreadStore(baseDirectoryURL: directory)
        let extra = try await capturedSnapshot()
        let full = (1...SavedThreadPolicy.maximumSavedThreads).map { index in
            var copy = extra
            copy.thread.id += Int64(index)
            for i in copy.posts.indices { copy.posts[i].post.threadID = copy.thread.id }
            return copy
        }
        try store.importBackup(snapshots: full, mediaFiles: [:], replacingExisting: true)
        XCTAssertThrowsError(try store.save(extra)) { error in
            XCTAssertEqual(error as? SavedThreadError, .saveCapacityExceeded)
        }
        do {
            try await store.saveWithoutBlocking(extra, preparedMedia: nil)
            XCTFail("Expected capacity error")
        } catch {
            XCTAssertEqual(error as? SavedThreadError, .saveCapacityExceeded)
        }
        var update = full[0]
        update.thread.title = "更新已有帖子"
        try await store.saveWithoutBlocking(update, preparedMedia: nil)
        let persisted = SavedThreadStore(baseDirectoryURL: directory).entries
        XCTAssertEqual(Set(persisted.map(\.id)), Set(full.map(\.id)))
        XCTAssertEqual(persisted.first { $0.id == update.id }?.thread.title, update.thread.title)
    }

    func testReplacementPreviewMatchesCommittedChangesAndCountsOverlapOnce() async throws {
        let directory = try makeTemporaryDirectory()
        let store = SavedThreadStore(baseDirectoryURL: directory)
        let base = try await capturedSnapshot()
        func copy(_ offset: Int64) -> SavedThreadSnapshot {
            var snapshot = base
            snapshot.thread.id += offset
            for i in snapshot.posts.indices { snapshot.posts[i].post.threadID = snapshot.thread.id }
            return snapshot
        }
        var older = base
        older.thread.title = "备份版本"
        older.savedAt = base.savedAt.addingTimeInterval(-60)
        let imported = [older, copy(3)]
        let empty = SavedThreadReplacementPreview(existing: [], imported: imported)
        XCTAssertEqual([empty.deleted, empty.overwritten, empty.added], [0, 0, 2])
        try store.importBackup(snapshots: [base, copy(1), copy(2)], mediaFiles: [:], replacingExisting: true)
        let preview = SavedThreadReplacementPreview(existing: store.entries, imported: imported)
        XCTAssertEqual([preview.deleted, preview.overwritten, preview.added], [2, 1, 1])
        XCTAssertTrue(preview.message.contains("删除 2 个帖子，覆盖 1 个帖子，新增 1 个帖子"))
        XCTAssertEqual(store.entries.count, 3)
        try await store.recordUpdateChecksWithoutBlocking([base.id: base.thread.replyCount + 1])
        let count = try await store.importBackupWithoutBlocking(
            snapshots: imported, mediaFiles: [:], replacingExisting: true, expectedReplacement: preview
        )
        XCTAssertEqual(count, preview.overwritten + preview.added)
        let saved = SavedThreadStore(baseDirectoryURL: directory)
        XCTAssertEqual(Set(saved.entries.map(\.id)), Set(imported.map(\.id)))
        XCTAssertEqual(saved.snapshot(threadID: base.id)?.thread.title, older.thread.title)
    }

    func testReplacementRejectsChangedContentWithIdenticalSaveTime() async throws {
        let directory = try makeTemporaryDirectory()
        let store = SavedThreadStore(baseDirectoryURL: directory)
        let original = try await capturedSnapshot()
        try store.save(original)
        let preview = SavedThreadReplacementPreview(existing: store.entries, imported: [original])
        var changed = original
        changed.thread.title = "同一时间保存的新内容"
        XCTAssertNotEqual(preview, SavedThreadReplacementPreview(existing: store.entries, imported: [changed]))
        try store.save(changed)
        do {
            try await store.importBackupWithoutBlocking(
                snapshots: [original], mediaFiles: [:], replacingExisting: true, expectedReplacement: preview
            )
            XCTFail("保存时间相同也不能覆盖预览后改变的内容")
        } catch {
            XCTAssertEqual(error as? SavedThreadError, .replacementPreviewChanged)
        }
        let reopened = SavedThreadStore(baseDirectoryURL: directory)
        XCTAssertEqual(reopened.snapshot(threadID: original.id)?.thread.title, changed.thread.title)
    }

    func testReplacementRejectsStalePreviewEvenWhenCountsMatch() async throws {
        let directory = try makeTemporaryDirectory()
        let store = SavedThreadStore(baseDirectoryURL: directory)
        let original = try await capturedSnapshot()
        try store.save(original)
        let preview = SavedThreadReplacementPreview(existing: store.entries, imported: [original])
        var newer = original
        newer.savedAt = original.savedAt.addingTimeInterval(60)
        newer.thread.title = "预览后保存"
        try store.save(newer)
        do {
            try await store.importBackupWithoutBlocking(
                snapshots: [original], mediaFiles: [:], replacingExisting: true, expectedReplacement: preview
            )
            XCTFail("Stale preview must not overwrite a newer local save")
        } catch {
            XCTAssertEqual(error as? SavedThreadError, .replacementPreviewChanged)
        }
        let saved = SavedThreadStore(baseDirectoryURL: directory)
        XCTAssertEqual(saved.snapshot(threadID: original.id)?.thread.title, newer.thread.title)
    }

    func testEmptyReplacementCannotEraseLocalThreads() async throws {
        let directory = try makeTemporaryDirectory()
        let store = SavedThreadStore(baseDirectoryURL: directory)
        let original = try await capturedSnapshot()
        try store.save(original)
        XCTAssertThrowsError(try store.importBackup(snapshots: [], mediaFiles: [:], replacingExisting: true))
        do {
            try await store.importBackupWithoutBlocking(snapshots: [], mediaFiles: [:], replacingExisting: true)
            XCTFail("Empty replacement should fail")
        } catch {
            XCTAssertEqual(error as? SavedThreadError, .invalidBackup)
        }
        XCTAssertEqual(SavedThreadStore(baseDirectoryURL: directory).entries.map(\.id), [original.id])
    }

    func testOverflowMergePreservesExistingThread() async throws {
        let directory = try makeTemporaryDirectory()
        let store = SavedThreadStore(baseDirectoryURL: directory)
        let original = try await capturedSnapshot()
        try store.importBackup(snapshots: [original], mediaFiles: [:], replacingExisting: true)
        let incoming = (1...SavedThreadPolicy.maximumSavedThreads).map { offset in
            var copy = original
            copy.thread.id += Int64(offset)
            for index in copy.posts.indices { copy.posts[index].post.threadID = copy.thread.id }
            return copy
        }
        do {
            try await store.importBackupWithoutBlocking(snapshots: incoming, mediaFiles: [:], replacingExisting: false)
            XCTFail("Overflow merge should be rejected")
        } catch {
            XCTAssertEqual(error as? SavedThreadError, .mergeCapacityExceeded)
        }
        XCTAssertEqual(SavedThreadStore(baseDirectoryURL: directory).entries.map(\.id), [original.id])
    }

    func testMappedPackageLoadsSingleThreadAndMedia() async throws {
        var snapshot = try await capturedSnapshot()
        let payload = Data("round trip".utf8)
        let asset = mediaAsset(data: payload, source: "voice:" + String(repeating: "c", count: 32))
        snapshot.mediaMode = .complete
        snapshot.mediaAssets = [asset]
        let package = try makeTemporaryDirectory()
        let media = package.appendingPathComponent("Media/\(snapshot.id)", isDirectory: true)
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        try payload.write(to: media.appendingPathComponent(asset.fileName))
        let manifest = TestBackupManifest(formatVersion: 1, exportedAt: Date(), snapshots: [snapshot])
        try JSONEncoder().encode(manifest).write(to: package.appendingPathComponent("manifest.json"))
        let document = try SavedThreadBackupDocument.load(from: package)
        XCTAssertEqual(document.snapshots.map(\.id), [snapshot.id])
        XCTAssertEqual(document.mediaFiles[snapshot.id]?[asset.fileName], payload)
    }

    func testBackupPreflightCountsHiddenFiles() throws {
        let directory = try makeTemporaryDirectory()
        let package = directory.appendingPathComponent("oversized.tiebapurebackup", isDirectory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: false)
        let hiddenFile = package.appendingPathComponent(".oversized")
        XCTAssertTrue(FileManager.default.createFile(atPath: hiddenFile.path, contents: nil))
        let handle = try FileHandle(forWritingTo: hiddenFile)
        try handle.truncate(atOffset: UInt64(SavedThreadPolicy.maximumBackupBytes + 1))
        try handle.close()

        XCTAssertThrowsError(try SavedThreadBackupDocument.load(from: package)) { error in
            XCTAssertEqual(error as? SavedThreadError, .backupStorageLimitExceeded)
        }
    }

    func testBackupRejectsUnexpectedPackageEntriesAndDuplicateSnapshots() async throws {
        let snapshot = try await capturedSnapshot()
        let manifest = TestBackupManifest(
            formatVersion: 1,
            exportedAt: Date(timeIntervalSince1970: 1_900_000_000),
            snapshots: [snapshot]
        )
        let manifestData = try JSONEncoder().encode(manifest)
        let validMedia = FileWrapper(directoryWithFileWrappers: [
            String(snapshot.id): FileWrapper(directoryWithFileWrappers: [:])
        ])
        let unexpectedRoot = FileWrapper(directoryWithFileWrappers: [
            "manifest.json": FileWrapper(regularFileWithContents: manifestData),
            "Media": validMedia,
            ".unexpected": FileWrapper(regularFileWithContents: Data())
        ])
        XCTAssertThrowsError(try SavedThreadBackupDocument(fileWrapper: unexpectedRoot)) { error in
            XCTAssertEqual(error as? SavedThreadError, .invalidBackup)
        }

        let duplicateManifest = TestBackupManifest(
            formatVersion: 1,
            exportedAt: Date(timeIntervalSince1970: 1_900_000_000),
            snapshots: [snapshot, snapshot]
        )
        let duplicateRoot = FileWrapper(directoryWithFileWrappers: [
            "manifest.json": FileWrapper(
                regularFileWithContents: try JSONEncoder().encode(duplicateManifest)
            ),
            "Media": validMedia
        ])
        XCTAssertThrowsError(try SavedThreadBackupDocument(fileWrapper: duplicateRoot)) { error in
            XCTAssertEqual(error as? SavedThreadError, .invalidBackup)
        }
    }

    func testSavingTextOnlyRemovesPreviouslyCommittedMedia() async throws {
        let directory = try makeTemporaryDirectory()
        let store = SavedThreadStore(baseDirectoryURL: directory)
        let data = Data("offline payload to remove".utf8)
        var snapshot = try await capturedSnapshot()
        let asset = mediaAsset(
            data: data,
            source: "voice:" + String(repeating: "e", count: 32)
        )
        snapshot.mediaMode = .complete
        snapshot.mediaAssets = [asset]
        let prepared = try store.mediaStore.prepareImport(
            snapshot: snapshot,
            files: [asset.fileName: data]
        )
        try store.save(snapshot, preparedMedia: prepared)

        snapshot.mediaMode = .textOnly
        snapshot.mediaAssets = []
        try store.save(snapshot)

        XCTAssertThrowsError(try store.mediaStore.backupFiles(for: snapshotWithAsset(
            snapshot,
            asset: asset
        )))
    }

    func testSavedReadFailureIsDistinctFromEmptyAndRetryPreservesFiles() throws {
        let directory = try makeTemporaryDirectory()
        let location = try SecurePersistenceLocation.applicationSupport(baseDirectoryURL: directory)
        let file = location.directoryURL.appendingPathComponent("saved-threads.json")
        let damaged = Data("broken".utf8)
        try damaged.write(to: file)
        let store = SavedThreadStore(baseDirectoryURL: directory)
        XCTAssertTrue(store.isReadUnavailable)
        store.retryInitialRead()
        XCTAssertTrue(store.isReadUnavailable)
        XCTAssertThrowsError(try store.clear())
        XCTAssertEqual(try Data(contentsOf: file), damaged)
        let empty = SavedThreadStore(baseDirectoryURL: try makeTemporaryDirectory())
        XCTAssertFalse(empty.isReadUnavailable)
        XCTAssertTrue(empty.entries.isEmpty)
    }

    func testSavedReadRetriesTransientLocationFailure() throws {
        let directory = try makeTemporaryDirectory()
        let blocked = directory.appendingPathComponent("TiebaPure")
        try Data().write(to: blocked)
        let store = SavedThreadStore(baseDirectoryURL: directory)
        XCTAssertTrue(store.isReadUnavailable)
        try FileManager.default.moveItem(at: blocked, to: directory.appendingPathComponent("old"))
        store.retryInitialRead()
        XCTAssertFalse(store.isReadUnavailable)
        XCTAssertNil(store.persistenceError)
    }

    func testAutomaticChecksSkipFreshAndRecentlyFailedSnapshotsAndIgnoreReplacedResults() async throws {
        let store = SavedThreadStore(baseDirectoryURL: try makeTemporaryDirectory())
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        let base = try await capturedSnapshot()
        let snapshots = (0..<100).map { index in
            var copy = base
            copy.thread.id += Int64(index)
            for i in copy.posts.indices { copy.posts[i].post.threadID = copy.id }
            copy.latestCheckedAt = index == 0 ? nil : now
            return copy
        }
        try store.importBackup(snapshots: snapshots, mediaFiles: [:], replacingExisting: true)
        XCTAssertEqual(store.updateCandidates(automatic: true, now: now).map(\.id), [base.id])
        store.deferAutomaticCheck(for: base, now: now)
        XCTAssertTrue(store.updateCandidates(automatic: true, now: now).isEmpty)
        XCTAssertEqual(store.updateCandidates(automatic: false, now: now).count, 100)
        XCTAssertEqual(store.updateCandidates(automatic: true, now: now.addingTimeInterval(901)).count, 1)
        var replacement = base
        replacement.savedAt = now
        try store.save(replacement)
        try await store.recordUpdateChecksWithoutBlocking([base.id: 120], savedVersions: [base.id: base.savedAt])
        XCTAssertNil(store.snapshot(threadID: base.id)?.latestCheckedAt)
        XCTAssertEqual(store.updateCandidates(automatic: true, now: now).map(\.id), [base.id])
    }

    private func capturedSnapshot() async throws -> SavedThreadSnapshot {
        try await SavedThreadCaptureService(api: FixtureTiebaAPI()).capture(
            account: nil,
            threadID: FixtureTiebaAPI.threads[0].id,
            forumID: FixtureTiebaAPI.forum.id,
            savedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
    }

    private func mediaAsset(data: Data, source: String) -> SavedThreadMediaAsset {
        let digest = SecurePersistenceDigest.sha256(data)
        return SavedThreadMediaAsset(
            sourceIdentities: [source],
            kind: .audio,
            fileName: digest + ".audio",
            byteCount: data.count,
            sha256: digest
        )
    }

    private func snapshotWithAsset(
        _ snapshot: SavedThreadSnapshot,
        asset: SavedThreadMediaAsset
    ) -> SavedThreadSnapshot {
        var result = snapshot
        result.mediaMode = .complete
        result.mediaAssets = [asset]
        return result
    }

    private func savedThreadMediaRoot(in baseDirectory: URL) -> URL {
        baseDirectory
            .appendingPathComponent("TiebaPure", isDirectory: true)
            .appendingPathComponent("Persistence", isDirectory: true)
            .appendingPathComponent(SecurePersistenceLocation.currentDirectoryName, isDirectory: true)
            .appendingPathComponent("saved-thread-media", isDirectory: true)
    }

    private func makeTemporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private struct TestBackupManifest: Encodable {
        var formatVersion: Int
        var exportedAt: Date
        var snapshots: [SavedThreadSnapshot]
    }
}
