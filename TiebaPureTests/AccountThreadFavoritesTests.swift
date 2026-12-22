import XCTest
@testable import TiebaPure

final class AccountThreadFavoritesTests: XCTestCase {
    private var account: Account {
        FixtureTiebaAPI.account
    }

    @MainActor
    func testReloadAfterSkippingBadPagesReplacesCacheButPaginationAppends() async throws {
        struct Pages: AccountThreadFavoritesProviding {
            let firstID: Int64
            let skip: Bool
            var emptyEnd = false
            func accountThreadFavorites(account: Account, page: Int) async throws -> AccountThreadFavoritesPage {
                if emptyEnd && page >= 4 {
                    let json = #"{"error_code":0,"data":{"thread_list":[],"has_more":0}}"#
                    return try JSONDecoder().decode(ThreadStoreListResponseDTO.self, from: Data(json.utf8)).page(number: page)
                }
                let rows = skip && page < 4 ? "[null]" : "[{\"tid\":\(firstID + Int64(page))}]"
                let json = #"{"error_code":0,"data":{"thread_list":\#(rows),"has_more":1}}"#
                return try JSONDecoder().decode(ThreadStoreListResponseDTO.self, from: Data(json.utf8)).page(number: page)
            }
        }
        let loader = AccountThreadFavoritesLoader()
        await loader.reload(account: account, api: Pages(firstID: 99, skip: false))
        let pages = Pages(firstID: 785, skip: true)
        await loader.reload(account: account, api: pages)
        XCTAssertEqual(loader.favorites.map(\.threadID), [100])
        XCTAssertEqual(loader.continuationPage, 4)
        var empty = pages
        empty.emptyEnd = true
        await loader.continueAfterUnreadablePages(account: account, api: empty)
        XCTAssertEqual(loader.favorites.map(\.threadID), [100])
        XCTAssertNotNil(loader.errorMessage)
        await loader.reload(account: account, api: pages)
        await loader.continueAfterUnreadablePages(account: account, api: pages)
        XCTAssertEqual(loader.favorites.map(\.threadID), [789])
        XCTAssertNil(loader.errorMessage)
        await loader.loadMore(account: account, api: pages)
        XCTAssertEqual(loader.favorites.map(\.threadID), [789, 790])
    }

    @MainActor
    func testMalformedStatusPreservesFavoritesAndRepeatedPagesPause() async throws {
        struct Pages: AccountThreadFavoritesProviding {
            var status = "0"
            var more = "1"
            func accountThreadFavorites(account: Account, page: Int) async throws -> AccountThreadFavoritesPage {
                let rows = page == 1 ? #"[{"tid":20}]"# : #"[{"tid":20,"title":"完整","author":{"id":42}}]"#
                let json = #"{"error_code":\#(status),"data":{"thread_list":\#(rows),"has_more":\#(more)}}"#
                return try JSONDecoder().decode(ThreadStoreListResponseDTO.self, from: Data(json.utf8)).page(number: page)
            }
        }
        let loader = AccountThreadFavoritesLoader()
        await loader.reload(account: account, api: Pages())
        for api in [Pages(status: #""bad""#), Pages(more: "null"), Pages(more: #""oops""#)] {
            await loader.reload(account: account, api: api)
            XCTAssertNotNil(loader.errorMessage)
            XCTAssertEqual(loader.favorites.map(\.threadID), [20])
        }
        await loader.reload(account: account, api: Pages())
        for _ in 0..<3 { await loader.loadMore(account: account, api: Pages()) }
        XCTAssertEqual(loader.favorites.count, 1)
        XCTAssertEqual(loader.favorites.first?.authorID, 42)
        XCTAssertEqual(loader.favorites.first?.title, "完整")
        XCTAssertEqual(loader.continuationPage, 5)
        XCTAssertNotNil(loader.errorMessage)
        await loader.loadMore(account: account, api: Pages())
        XCTAssertEqual(loader.continuationPage, 5)
        await loader.loadMore(account: account, api: Pages(more: "0"), retrying: true)
        XCTAssertNil(loader.errorMessage)
        XCTAssertFalse(loader.canLoadMore)
    }

    func testMalformedFavoritesKeepGoodRowsAndBoundEmptyPageRetries() async throws {
        func decode(_ rows: String, more: Int, page: Int) throws -> AccountThreadFavoritesPage {
            let json = #"{"error_code":0,"data":{"thread_list":\#(rows),"has_more":\#(more)}}"#
            return try JSONDecoder().decode(ThreadStoreListResponseDTO.self, from: Data(json.utf8)).page(number: page)
        }
        let mixed = try decode(#"[{"tid":123},null,7,{"tid":456}]"#, more: 1, page: 2)
        XCTAssertEqual(mixed.favorites.map(\.threadID), [123, 456])
        let fallback = try decode(#"[{"tid":-1,"id":123}]"#, more: 0, page: 4)
        XCTAssertEqual(fallback.favorites.map(\.threadID), [123])
        XCTAssertThrowsError(try decode("[null]", more: 0, page: 1))
        XCTAssertTrue(try decode("[]", more: 0, page: 1).favorites.isEmpty)
        let result = try await AccountThreadFavoritesLoader.usablePage(startingAt: 1) { number in
            if number == 2 { return mixed }
            return try decode("[null]", more: 1, page: number)
        }
        XCTAssertEqual(result.currentPage, 2)
        var attempts = 0
        do {
            _ = try await AccountThreadFavoritesLoader.usablePage(startingAt: 1) { number in
                attempts += 1
                return try decode("[null]", more: 1, page: number)
            }
            XCTFail("连续坏页不能清空列表")
        } catch let limit as AccountThreadFavoritesLoader.PageLimit {
            XCTAssertEqual(attempts, 3)
            XCTAssertEqual(limit.resumeAt, 4)
            let recovered = try await AccountThreadFavoritesLoader.usablePage(startingAt: limit.resumeAt) { page in
                XCTAssertEqual(page, 4)
                return fallback
            }
            XCTAssertEqual(recovered, fallback)
        }
        do {
            _ = try await AccountThreadFavoritesLoader.usablePage(startingAt: 4) { _ in
                throw URLError(.timedOut)
            }
            XCTFail("网络错误不能自动跳页")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut)
        }
    }

    func testFavoritePageDeduplicatesWithinAndAcrossPages() {
        let first = AccountThreadFavorite(threadID: 1, forumID: 2, forumName: "吧", title: "A", authorDisplayName: "作者", replyCount: 0)
        var second = first
        second.threadID = 2
        var placeholder = first
        placeholder.title = "帖子 1"
        placeholder.authorDisplayName = "未知用户"
        let page = [placeholder, first, second, second]
        XCTAssertEqual(AccountThreadFavoritesLoader.uniquePage(page, after: []), [first, second])
        XCTAssertEqual(AccountThreadFavoritesLoader.uniquePage(page, after: [first]), [second])
    }

    func testRequestFieldsCarryCredentialsAndPaging() throws {
        let fields = try AccountThreadFavoritesPolicy.fields(account: account, page: 3)

        XCTAssertEqual(fields["BDUSS"], account.bduss)
        XCTAssertEqual(fields["stoken"], account.stoken)
        XCTAssertEqual(fields["pn"], "3")
        XCTAssertEqual(fields["rn"], "\(AccountThreadFavoritesPolicy.pageSize)")
    }

    func testRequestFieldsRejectInvalidPage() {
        XCTAssertThrowsError(try AccountThreadFavoritesPolicy.fields(account: account, page: 0))
    }

    /// Mirrors the live payload: `tid`/`id` both present, `has_more` as a
    /// number, and the collected floor as a string.
    func testAccountFavoriteUsesAuthorIDBeforeNickname() throws {
        let rules = BlocklistSnapshot(entries: [BlocklistEntry(kind: .user, value: "小林", userID: 101)])
        for (id, visible) in [("101", false), (#""202""#, true), ("null", false)] {
            let json = #"{"tid":42,"fname":"测试","fid":100,"author":{"id":\#(id),"name_show":"小林"}}"#
            let row = try JSONDecoder().decode(ThreadStoreListResponseDTO.ThreadDTO.self, from: Data(json.utf8))
            let favorite = try XCTUnwrap(row.favorite)
            XCTAssertEqual(ThreadFavoritesListPolicy.shouldKeep(favorite, blocklist: rules), visible)
        }
    }

    func testResponseDecodesLiveShape() throws {
        let json = Data("""
        {
          "ctime": "0",
          "error_code": 0,
          "data": {
            "has_more": 1,
            "thread_list": [
              {
                "id": 9430000001,
                "tid": 9430000001,
                "title": "超级选卡多少也有点运气在的",
                "fid": 22295035,
                "fname": "皇室战争",
                "reply_num": 19,
                "view_num": 3200,
                "last_time_int": 1748670872,
                "create_time": 1748405966,
                "collect_status": 1,
                "collect_mark_pid": "152158975438",
                "author": { "id": 123, "name": "raw_name", "name_show": "那改个名吧" },
                "forum_info": { "id": 22295035, "name": "皇室战争" }
              }
            ]
          }
        }
        """.utf8)

        let response = try JSONDecoder().decode(ThreadStoreListResponseDTO.self, from: json)

        XCTAssertEqual(response.errorCode, 0)
        XCTAssertTrue(response.hasMore)
        let favorite = try XCTUnwrap(response.threads.first?.favorite)
        XCTAssertEqual(favorite.threadID, 9_430_000_001)
        XCTAssertEqual(favorite.forumID, 22_295_035)
        XCTAssertEqual(favorite.forumName, "皇室战争")
        XCTAssertEqual(favorite.title, "超级选卡多少也有点运气在的")
        XCTAssertEqual(favorite.authorID, 123)
        XCTAssertEqual(favorite.authorDisplayName, "那改个名吧", "优先展示昵称而不是原始用户名")
        XCTAssertEqual(favorite.replyCount, 19)
        XCTAssertEqual(favorite.lastReplyAt, Date(timeIntervalSince1970: 1_748_670_872))
        XCTAssertEqual(
            favorite.markedPostID,
            152_158_975_438,
            "贴吧把收藏时的楼层一起存了，打开时应该直接落到那一层"
        )
    }

    func testResponseTreatsMissingHasMoreAsEndOfList() throws {
        let json = Data("""
        { "error_code": 0, "data": { "thread_list": [] } }
        """.utf8)

        let response = try JSONDecoder().decode(ThreadStoreListResponseDTO.self, from: json)

        XCTAssertFalse(response.hasMore)
        XCTAssertTrue(response.threads.isEmpty)
    }

    func testResponseKeepsBusinessErrorForValidation() throws {
        let json = Data("""
        { "error_code": 110001, "error_msg": "未知错误", "data": {} }
        """.utf8)

        let response = try JSONDecoder().decode(ThreadStoreListResponseDTO.self, from: json)

        XCTAssertEqual(response.errorCode, 110001)
        XCTAssertEqual(response.errorMessage, "未知错误")
        XCTAssertThrowsError(
            try TiebaResponseValidator.validate(
                code: response.errorCode,
                message: response.errorMessage
            )
        )
    }

    func testEntryWithoutThreadIDIsDropped() throws {
        let json = Data("""
        {
          "error_code": 0,
          "data": { "has_more": 0, "thread_list": [ { "title": "没有 ID 的条目" } ] }
        }
        """.utf8)

        let response = try JSONDecoder().decode(ThreadStoreListResponseDTO.self, from: json)

        XCTAssertEqual(response.threads.count, 1)
        XCTAssertNil(response.threads.first?.favorite, "缺少帖子 ID 的条目无法打开，应该丢弃")
    }

    func testMissingTitleAndAuthorFallBackToPlaceholders() throws {
        let json = Data("""
        {
          "error_code": 0,
          "data": { "has_more": 0, "thread_list": [ { "tid": 42, "fid": 7, "fname": "测试" } ] }
        }
        """.utf8)

        let response = try JSONDecoder().decode(ThreadStoreListResponseDTO.self, from: json)
        let favorite = try XCTUnwrap(response.threads.first?.favorite)

        XCTAssertEqual(favorite.title, "帖子 42")
        XCTAssertEqual(favorite.authorDisplayName, "未知用户")
        XCTAssertNil(favorite.markedPostID)
        XCTAssertNil(favorite.lastReplyAt)
    }

    func testAddPayloadMarksTheCollectedFloor() throws {
        let payload = try AccountThreadFavoriteMutationPolicy.addPayload(
            threadID: 9_430_000_001,
            postID: 152_158_975_438
        )

        XCTAssertEqual(
            payload,
            "[{\"tid\":\"9430000001\",\"pid\":\"152158975438\",\"status\":1}]"
        )
    }

    func testAddFieldsCarryPayloadAndTBS() throws {
        let fields = try AccountThreadFavoriteMutationPolicy.addFields(
            account: account,
            threadID: 42,
            postID: 7,
            tbs: " tbs-value "
        )

        XCTAssertEqual(fields["BDUSS"], account.bduss)
        XCTAssertEqual(fields["tbs"], "tbs-value")
        XCTAssertEqual(fields["data"], "[{\"tid\":\"42\",\"pid\":\"7\",\"status\":1}]")
    }

    func testRemoveFieldsCarryThreadAndTBS() throws {
        let fields = try AccountThreadFavoriteMutationPolicy.removeFields(
            account: account,
            threadID: 42,
            tbs: "tbs-value"
        )

        XCTAssertEqual(fields["BDUSS"], account.bduss)
        XCTAssertEqual(fields["tid"], "42")
        XCTAssertEqual(fields["tbs"], "tbs-value")
        XCTAssertNil(fields["data"], "取消收藏只需要帖子 ID")
    }

    func testMutationsRejectMissingThreadOrTBS() {
        XCTAssertThrowsError(
            try AccountThreadFavoriteMutationPolicy.addPayload(threadID: 0, postID: 1)
        ) { error in
            XCTAssertEqual(error as? AccountThreadFavoriteMutationError, .invalidThreadID)
        }
        XCTAssertThrowsError(
            try AccountThreadFavoriteMutationPolicy.removeFields(
                account: account,
                threadID: 0,
                tbs: "tbs"
            )
        ) { error in
            XCTAssertEqual(error as? AccountThreadFavoriteMutationError, .invalidThreadID)
        }
        XCTAssertThrowsError(
            try AccountThreadFavoriteMutationPolicy.addFields(
                account: account,
                threadID: 1,
                postID: 1,
                tbs: "   "
            )
        ) { error in
            XCTAssertEqual(error as? TiebaMutationError, .missingTBS)
        }
    }

    func testRemovalOperationsFinishIndependentlyAndInvalidateAsOneGeneration() {
        var state = ThreadFavoritesRemovalOperationState()
        let first = state.begin(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let second = state.begin(id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!)

        state.finish(first)

        XCTAssertFalse(state.isCurrent(first))
        XCTAssertTrue(
            state.isCurrent(second),
            "第一批取消收藏完成时不能清掉后一批任务的引用"
        )

        state.invalidate()

        XCTAssertFalse(
            state.isCurrent(second),
            "账号切换后旧批次不能再提交错误或触发旧账号重载"
        )
        XCTAssertTrue(state.activeOperationIDs.isEmpty)
    }
}
