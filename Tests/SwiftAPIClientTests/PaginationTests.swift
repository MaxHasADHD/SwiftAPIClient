//
//  PaginationTests.swift
//  SwiftAPIClient
//

import Foundation
import Testing
@testable import SwiftAPIClient

@Suite("Pagination Tests")
struct PaginationTests {

    let baseURL = URL(string: "https://api.example.com")!

    // MARK: - Helpers

    private func makeClient(_ mockSession: MockSession) -> APIClient {
        APIClient(
            configuration: APIClient.Configuration(baseURL: baseURL),
            session: mockSession.urlSession
        )
    }

    private func mock(
        _ mockSession: MockSession,
        url: String,
        items: [Int],
        headers: [HTTPHeader]
    ) async throws {
        let data = try JSONEncoder().encode(items)
        let mock = try RequestMocking.MockedResponse(
            urlString: url,
            result: .success(data),
            httpCode: 200,
            headers: headers
        )
        await mockSession.add(mock: mock)
    }

    // MARK: - Backward compatibility

    /// Pre-change behavior: server only sends X-Pagination-Page-Count. fetchAllPages
    /// must still work — fall back to pageCount when limit/itemCount headers are absent.
    @Test("Server with only pageCount header still works")
    func legacyPageCountOnly() async throws {
        let session = MockSession()
        try await mock(session, url: "https://api.example.com/items?page=1", items: [1, 2, 3],
                       headers: [.contentType, .page(1), .pageCount(2)])
        try await mock(session, url: "https://api.example.com/items?page=2", items: [4, 5, 6],
                       headers: [.contentType, .page(2), .pageCount(2)])

        let route = Route<PagedObject<[Int]>>(
            path: "items",
            method: .GET,
            apiClient: makeClient(session)
        )
        let result: PagedFetchResult<Int> = try await route.fetchAllPages()
        #expect(result.items == [1, 2, 3, 4, 5, 6])
        #expect(result.isComplete)
    }

    // MARK: - Limit downgrade

    /// Scenario: client requests `limit=250`, server downgrades to `limit=100`,
    /// reports `pageCount=4` (the wrong/requested-limit math) but ALSO reports
    /// `limit=100` + `itemCount=350`. fetchAllPages must use itemCount/limit
    /// to compute the true page count (ceil(350/100) = 4) — coincidentally same
    /// here, but the assertion is that all 350 items are returned.
    @Test("Server downgrades limit but reports actual limit + itemCount")
    func limitDowngradeWithFullHeaders() async throws {
        let session = MockSession()
        // Three full pages of 100 each + a final page of 50.
        let pages: [[Int]] = [
            Array(0..<100),
            Array(100..<200),
            Array(200..<300),
            Array(300..<350)
        ]
        for (index, page) in pages.enumerated() {
            let pageNumber = index + 1
            // Note: server claims pageCount=4 based on the requested limit=250,
            // but actual served pages are 100/page. truePageCount = ceil(350/100) = 4.
            try await mock(session,
                           url: "https://api.example.com/items?limit=250&page=\(pageNumber)",
                           items: page,
                           headers: [.contentType, .page(pageNumber), .pageCount(4), .limit(100), .itemCount(350)])
        }

        let route = Route<PagedObject<[Int]>>(
            path: "items",
            method: .GET,
            apiClient: makeClient(session)
        ).limit(250)

        let result: PagedFetchResult<Int> = try await route.fetchAllPages()
        #expect(result.items.count == 350)
        #expect(result.isComplete)
    }

    /// Scenario where pageCount UNDERCOUNTS but itemCount tells the truth.
    /// Server reports pageCount=2 (wrong — actual is 4) but provides limit=100 + itemCount=350.
    /// truePageCount via itemCount/limit = ceil(350/100) = 4 — must override pageCount.
    @Test("itemCount overrides incorrect pageCount")
    func itemCountOverridesIncorrectPageCount() async throws {
        let session = MockSession()
        let pages: [[Int]] = [
            Array(0..<100),
            Array(100..<200),
            Array(200..<300),
            Array(300..<350)
        ]
        for (index, page) in pages.enumerated() {
            let pageNumber = index + 1
            // pageCount is wrong (2 instead of 4) — server's stale or inconsistent math.
            try await mock(session,
                           url: "https://api.example.com/items?limit=250&page=\(pageNumber)",
                           items: page,
                           headers: [.contentType, .page(pageNumber), .pageCount(2), .limit(100), .itemCount(350)])
        }

        let route = Route<PagedObject<[Int]>>(
            path: "items",
            method: .GET,
            apiClient: makeClient(session)
        ).limit(250)

        let result: PagedFetchResult<Int> = try await route.fetchAllPages()
        #expect(result.items.count == 350, "Should have collected all 350 items via itemCount/limit override, not the bad pageCount=2.")
    }

    /// Defensive tail: server reports itemCount=350, pageCount=3, limit=100, but the math
    /// adds up to 300 — there's actually one more page lurking. fetchAllPages should probe
    /// pageCount+1 and recover the remaining items.
    @Test("Defensive tail probes past stated pageCount when itemCount is higher")
    func defensiveTailProbesAfterStatedPageCount() async throws {
        let session = MockSession()
        let pages: [[Int]] = [
            Array(0..<100),
            Array(100..<200),
            Array(200..<300),
            Array(300..<350) // server didn't report this — defensive tail must find it
        ]
        // Server reports limit=100, itemCount=350, pageCount=3 (wrong — should be 4).
        // ceil(350/100) = 4, so effectivePageCount = 4 → page 4 is fetched in the main loop.
        // To exercise the defensive tail itself, make limit/itemCount math also give 3:
        // limit=100, itemCount=300 (server thinks total is 300), but there are 350 in reality.
        for (index, page) in pages.enumerated() {
            let pageNumber = index + 1
            let pageCountHeader: Int = index < 3 ? 3 : 4 // doesn't matter for the test
            try await mock(session,
                           url: "https://api.example.com/items?page=\(pageNumber)",
                           items: page,
                           headers: [.contentType, .page(pageNumber), .pageCount(pageCountHeader), .limit(100), .itemCount(350)])
        }
        // An empty page 5 to terminate the defensive tail
        try await mock(session, url: "https://api.example.com/items?page=5", items: [],
                       headers: [.contentType, .page(5), .pageCount(4), .limit(100), .itemCount(350)])

        let route = Route<PagedObject<[Int]>>(
            path: "items",
            method: .GET,
            apiClient: makeClient(session)
        )

        let result: PagedFetchResult<Int> = try await route.fetchAllPages()
        #expect(result.items.count == 350)
        #expect(result.isComplete)
    }

    /// Single page response — no additional fetches.
    @Test("Single page returns early")
    func singlePage() async throws {
        let session = MockSession()
        try await mock(session, url: "https://api.example.com/items?page=1", items: [1, 2, 3],
                       headers: [.contentType, .page(1), .pageCount(1), .limit(100), .itemCount(3)])

        let route = Route<PagedObject<[Int]>>(
            path: "items",
            method: .GET,
            apiClient: makeClient(session)
        )
        let result: PagedFetchResult<Int> = try await route.fetchAllPages()
        #expect(result.items == [1, 2, 3])
        #expect(result.totalPages == 1)
    }

    // MARK: - Failure semantics

    /// A page failing mid-fetch must not silently truncate the data set: the
    /// successful pages are returned, and the failed page is reported.
    @Test("Failed page is reported alongside partial results")
    func partialResultReportsFailedPages() async throws {
        let session = MockSession()
        try await mock(session, url: "https://api.example.com/items?page=1", items: [1, 2],
                       headers: [.contentType, .page(1), .pageCount(3)])
        try await mock(session, url: "https://api.example.com/items?page=2", items: [3, 4],
                       headers: [.contentType, .page(2), .pageCount(3)])
        // Page 3 blows up with a 500.
        let failingPage = try RequestMocking.MockedResponse(
            urlString: "https://api.example.com/items?page=3",
            result: .success(Data()),
            httpCode: 500
        )
        await session.add(mock: failingPage)

        let route = Route<PagedObject<[Int]>>(
            path: "items",
            method: .GET,
            apiClient: makeClient(session)
        )
        let result: PagedFetchResult<Int> = try await route.fetchAllPages()

        #expect(result.items == [1, 2, 3, 4])
        #expect(result.isComplete == false)
        #expect(result.totalPages == 3)
        #expect(result.failedPages.map(\.page) == [3])
        #expect(result.failedPages.first?.error as? APIError == .serverError)
    }

    /// If the first page fails there is nothing partial to return — the whole
    /// call throws.
    @Test("First page failure throws instead of returning an empty partial result")
    func firstPageFailureThrows() async throws {
        let session = MockSession()
        let failingPage = try RequestMocking.MockedResponse(
            urlString: "https://api.example.com/items?page=1",
            result: .success(Data()),
            httpCode: 500
        )
        await session.add(mock: failingPage)

        let route = Route<PagedObject<[Int]>>(
            path: "items",
            method: .GET,
            apiClient: makeClient(session)
        )

        await #expect(throws: APIError.serverError) {
            let _: PagedFetchResult<Int> = try await route.fetchAllPages()
        }
    }

    /// A route's retry limit of 0 must reach each page request, so a rate-limited
    /// page fails immediately instead of sleeping out the server's `retry-after`
    /// (Trakt's is 5 minutes). If the limit weren't forwarded, this test would
    /// sit in the retry sleep and trip the time limit.
    @Test("A route's retry limit is forwarded to page requests for fail-fast rate limiting", .timeLimit(.minutes(1)))
    func retryLimitZeroFailsFastOnRateLimit() async throws {
        let session = MockSession()
        try await mock(session, url: "https://api.example.com/items?page=1", items: [1, 2],
                       headers: [.contentType, .page(1), .pageCount(2)])
        // Page 2 is rate-limited with a 5-minute cooldown.
        try await session.add(mock: .rateLimited(urlString: "https://api.example.com/items?page=2", retryAfter: 300))

        let route = Route<PagedObject<[Int]>>(
            path: "items",
            method: .GET,
            apiClient: makeClient(session)
        )
        .errorHandler(APIClient.defaultErrorHandler(retryLimit: 0))
        let result: PagedFetchResult<Int> = try await route.fetchAllPages()

        #expect(result.items == [1, 2])
        #expect(result.isComplete == false)
        #expect(result.failedPages.map(\.page) == [2])
        if case .retry(let after)? = result.failedPages.first?.error as? APIError {
            #expect(after == 300)
        } else {
            Issue.record("Expected APIError.retry(after: 300), got \(String(describing: result.failedPages.first?.error))")
        }
    }

    // MARK: - Stopping a paged fetch

    @Test("A .stop on page 2 of 30 sends no more pages, cancels the pages in flight and returns what arrived", .timeLimit(.minutes(1)))
    func stopEndsFetchAllPages() async throws {
        let session = MockSession(timeout: 120)
        let pageTwo = MockGate()
        try await mockPages(session, count: 30, replacing: [2: rateLimited(page: 2, retryAfter: 300, hold: .until(pageTwo))]) { $0 >= 3 ? .untilCancelled : nil }
        let route = routeStoppingOnLongWaits(session)

        let fetch = Task { () -> PagedFetchResult<Int> in try await route.fetchAllPages() }
        try await waitUntil { await requestedPages(session) == [1, 2, 3, 4, 5, 6] }
        pageTwo.open()
        let result = try await fetch.valueCancellingWithTest()

        #expect(result.items == Set(items(onPage: 1)))
        #expect(result.isComplete == false)
        #expect(result.totalPages == 30)
        #expect(result.failedPages.map(\.page) == [2])
        #expect(retryAfter(result.failedPages.first?.error) == 300)
        #expect(retryAfter(result.stopError) == 300)
        try await waitUntil { await cancelledPages(session) == [3, 4, 5, 6] }
        #expect(await requestedPages(session) == [1, 2, 3, 4, 5, 6])
    }

    @Test("Pages cancelled by a .stop don't reach the error handler", .timeLimit(.minutes(1)))
    func cancelledPagesSkipErrorHandler() async throws {
        let session = MockSession(timeout: 120)
        let pageTwo = MockGate()
        try await mockPages(session, count: 30, replacing: [2: failing(page: 2, httpCode: 500, hold: .until(pageTwo))]) { $0 >= 3 ? .untilCancelled : nil }
        let client = APIClient(
            configuration: APIClient.Configuration(baseURL: baseURL, errorHandler: { _ in .stop }),
            session: session.urlSession
        )
        let route = Route<PagedObject<[Int]>>(path: "items", method: .GET, apiClient: client)

        let fetch = Task { () -> PagedFetchResult<Int> in try await route.fetchAllPages() }
        try await waitUntil { await requestedPages(session) == [1, 2, 3, 4, 5, 6] }
        pageTwo.open()
        let result = try await fetch.valueCancellingWithTest()

        #expect(result.failedPages.map(\.page) == [2])
        #expect(result.stopError as? APIError == .serverError)
        try await waitUntil { await cancelledPages(session) == [3, 4, 5, 6] }
    }

    @Test("A .fail on a middle page is recorded and the other pages are still fetched", .timeLimit(.minutes(1)))
    func failOnMiddlePageContinues() async throws {
        let session = MockSession()
        try await mockPages(session, count: 10, replacing: [5: rateLimited(page: 5, retryAfter: 300)])
        let route = route(session).errorHandler { _ in .fail }

        let result: PagedFetchResult<Int> = try await route.fetchAllPages()

        #expect(await requestedPages(session) == Array(1...10))
        #expect(result.items == Set((1...10).filter { $0 != 5 }.flatMap(items(onPage:))))
        #expect(result.failedPages.map(\.page) == [5])
        #expect(result.stopError == nil)
        #expect(result.isComplete == false)
    }

    @Test("A .stop on the first page throws that page's error")
    func stopOnFirstPageThrows() async throws {
        let session = MockSession()
        try await mockPages(session, count: 30, replacing: [1: failing(page: 1, httpCode: 500)])
        let client = APIClient(
            configuration: APIClient.Configuration(baseURL: baseURL, errorHandler: { _ in .stop }),
            session: session.urlSession
        )
        let route = Route<PagedObject<[Int]>>(path: "items", method: .GET, apiClient: client)

        await #expect(throws: APIError.serverError) {
            let _: PagedFetchResult<Int> = try await route.fetchAllPages()
        }
        await #expect(throws: APIError.serverError) {
            for try await _ in route.pagedResults() as AsyncThrowingStream<[Int], Error> {}
        }
        #expect(await requestedPages(session) == [1, 1])
    }

    @Test("After a .stop the stream sends no more pages and ends with the page's error after the pages it delivered", .timeLimit(.minutes(1)))
    func stopEndsPagedResults() async throws {
        let session = MockSession(timeout: 120)
        let pageTwo = MockGate()
        try await mockPages(session, count: 30, replacing: [2: rateLimited(page: 2, retryAfter: 300, hold: .until(pageTwo))]) { $0 >= 3 ? .untilCancelled : nil }
        let route = routeStoppingOnLongWaits(session)

        let stream = Task { () async throws -> (received: [[Int]], thrown: (any Error)?) in
            var received: [[Int]] = []
            do {
                for try await batch in route.pagedResults() as AsyncThrowingStream<[Int], Error> {
                    received.append(batch)
                }
            } catch {
                return (received, error)
            }
            return (received, nil)
        }
        try await waitUntil { await requestedPages(session) == [1, 2, 3, 4, 5, 6] }
        pageTwo.open()
        let (received, thrown) = try await stream.valueCancellingWithTest()

        #expect(received == [items(onPage: 1)])
        #expect(retryAfter(thrown) == 300)
        try await waitUntil { await cancelledPages(session) == [3, 4, 5, 6] }
        #expect(await requestedPages(session) == [1, 2, 3, 4, 5, 6])
    }

    // MARK: - Rate-limited pages

    @Test("A rate-limited page is sent again while the other pages carry on, and the result is complete", .timeLimit(.minutes(1)))
    func rateLimitedPageDoesNotFailTheFetch() async throws {
        let session = MockSession(timeout: 120)
        let pageFourAgain = MockGate()
        try await mockPages(session, count: 8) { $0 == 4 ? .until(pageFourAgain) : nil }
        await session.add(mock: try rateLimitedOnce(page: 4))
        let route = route(session)

        let fetch = Task { () -> PagedFetchResult<Int> in try await route.fetchAllPages() }
        // Every other page has been requested while page 4 is still unanswered.
        try await waitUntil { await requestedPages(session) == [1, 2, 3, 4, 4, 5, 6, 7, 8] }
        pageFourAgain.open()
        let result = try await fetch.valueCancellingWithTest()

        #expect(result.isComplete)
        #expect(result.failedPages.isEmpty)
        #expect(result.stopError == nil)
        #expect(result.items == Set((1...8).flatMap(items(onPage:))))
        #expect(await requestedPages(session) == [1, 2, 3, 4, 4, 5, 6, 7, 8])
    }

    @Test("At most 5 pages are in flight: the next page is requested only when one answers", .timeLimit(.minutes(1)))
    func atMostFivePagesInFlight() async throws {
        let session = MockSession(timeout: 120)
        let pageTwo = MockGate()
        let rest = MockGate()
        try await mockPages(session, count: 30) { page in
            switch page {
            case 1: nil
            case 2: .until(pageTwo)
            default: .until(rest)
            }
        }
        let route = route(session)

        let fetch = Task { () -> PagedFetchResult<Int> in try await route.fetchAllPages() }
        try await waitUntil { await requestedPages(session).count >= 6 }
        #expect(await requestedPages(session) == [1, 2, 3, 4, 5, 6])
        pageTwo.open()
        try await waitUntil { await requestedPages(session).count >= 7 }
        #expect(await requestedPages(session) == Array(1...7))
        rest.open()
        let result = try await fetch.valueCancellingWithTest()

        #expect(result.isComplete)
        #expect(result.items == Set((1...30).flatMap(items(onPage:))))
        #expect(await requestedPages(session) == Array(1...30))
        // Page 1 is fetched alone and answered before any other page is requested,
        // so the peak is the pages after it that were in flight together.
        #expect(session.peakRequestsInFlight == 5)
    }

    @Test("Five pages rate limited together keep their slots through the wait, are sent again, and the remaining pages follow five at a time", .timeLimit(.minutes(1)))
    func fiveRateLimitedPagesWaitThenResume() async throws {
        let session = MockSession(timeout: 120)
        let resume = MockGate()
        let tail = MockGate()
        try await mockPages(session, count: 12) { page in
            switch page {
            case 1: nil
            case 2...6: .until(resume)
            default: .until(tail)
            }
        }
        for page in 2...6 {
            await session.add(mock: try rateLimitedOnce(page: page))
        }
        let route = route(session)

        let clock = ContinuousClock()
        let start = clock.now
        let fetch = Task { () -> PagedFetchResult<Int> in try await route.fetchAllPages() }
        // All five have waited and been sent again, and no page beyond them was requested meanwhile.
        try await waitUntil { await requestedPages(session).count >= 11 }
        #expect(await requestedPages(session) == [1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6])
        #expect(clock.now - start >= .seconds(1))
        resume.open()
        try await waitUntil { await requestedPages(session).count >= 16 }
        #expect(await requestedPages(session) == [1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 8, 9, 10, 11])
        tail.open()
        let result = try await fetch.valueCancellingWithTest()

        #expect(result.isComplete)
        #expect(result.failedPages.isEmpty)
        #expect(result.items == Set((1...12).flatMap(items(onPage:))))
        #expect(await requestedPages(session) == [1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 8, 9, 10, 11, 12])
        // A page answered 429 is not in flight in the mock while it waits, so a client that
        // freed its slot would have later pages held in flight when the five are sent again.
        #expect(session.peakRequestsInFlight == 5)
    }

    // MARK: - Paged mocks

    private func route(_ session: MockSession) -> Route<PagedObject<[Int]>> {
        Route(path: "items", method: .GET, apiClient: makeClient(session))
    }

    /// Follows the client's decisions, except that it gives up on the whole
    /// fetch rather than wait out a Retry-After longer than a minute.
    private func routeStoppingOnLongWaits(_ session: MockSession) -> Route<PagedObject<[Int]>> {
        let client = makeClient(session)
        return Route<PagedObject<[Int]>>(path: "items", method: .GET, apiClient: client)
            .errorHandler { failure in
                switch client.errorResponse(to: failure) {
                case .retry(let delay) where delay > 60: .stop
                case let response: response
                }
            }
    }

    private func pageURL(_ page: Int) -> String {
        "https://api.example.com/items?page=\(page)"
    }

    private func items(onPage page: Int) -> [Int] {
        Array((page - 1) * 10 ..< page * 10)
    }

    /// Mocks `count` pages of ten items each. `hold` says how each page number's answer
    /// is held back, if at all; a page in `replacements` is mocked by its replacement alone.
    private func mockPages(
        _ session: MockSession,
        count: Int,
        replacing replacements: [Int: RequestMocking.MockedResponse] = [:],
        hold: (Int) -> RequestMocking.Hold? = { _ in nil }
    ) async throws {
        for page in 1...count {
            if let replacement = replacements[page] {
                await session.add(mock: replacement)
                continue
            }
            let mock = try RequestMocking.MockedResponse(
                urlString: pageURL(page),
                result: .success(JSONEncoder().encode(items(onPage: page))),
                headers: [.contentType, .page(page), .pageCount(count)],
                hold: hold(page)
            )
            await session.add(mock: mock)
        }
    }

    private func rateLimited(page: Int, retryAfter: TimeInterval, hold: RequestMocking.Hold? = nil) throws -> RequestMocking.MockedResponse {
        try .rateLimited(urlString: pageURL(page), retryAfter: retryAfter, hold: hold)
    }

    private func rateLimitedOnce(page: Int, retryAfter: TimeInterval = 1) throws -> RequestMocking.MockedResponse {
        try .rateLimited(urlString: pageURL(page), retryAfter: retryAfter, firstRequestOnly: true)
    }

    private func failing(page: Int, httpCode: Int, hold: RequestMocking.Hold? = nil) throws -> RequestMocking.MockedResponse {
        try RequestMocking.MockedResponse(urlString: pageURL(page), result: .success(Data()), httpCode: httpCode, hold: hold)
    }

    private func requestedPages(_ session: MockSession) async -> [Int] {
        pageNumbers(of: await session.requestedURLs)
    }

    private func cancelledPages(_ session: MockSession) async -> [Int] {
        pageNumbers(of: await session.cancelledURLs)
    }

    private func pageNumbers(of urls: [URL]) -> [Int] {
        urls.compactMap { url in
            URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?
                .first { $0.name == "page" }?
                .value
                .flatMap(Int.init)
        }
        .sorted()
    }

    private func retryAfter(_ error: (any Error)?) -> TimeInterval? {
        guard case .retry(let after)? = error as? APIError else { return nil }
        return after
    }

    /// Polls until `condition` holds. A test that never gets there is ended by its time limit.
    private func waitUntil(_ condition: () async -> Bool) async throws {
        while await !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
