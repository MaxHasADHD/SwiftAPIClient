//
//  RetryLimitTests.swift
//  SwiftAPIClient
//

import Foundation
import Testing
@testable import SwiftAPIClient

/// Where the retry limit comes from for each way of sending a request: the client's error
/// handler, a route's, or a deprecated `retryLimit:` argument.
///
/// Each request is rate limited with a five-minute Retry-After. A request that waits it out
/// trips the time limit, so a test that passes proves the request gave up at once.
@Suite("Retry Limit Tests")
struct RetryLimitTests {

    let baseURL = URL(string: "https://api.example.com")!

    /// The ways a request can be sent. The paged ones fetch page 1, then fail on page 2.
    enum EntryPoint: CaseIterable, CustomTestStringConvertible {
        case fetchData
        case perform
        case routePerform
        case emptyRoutePerform
        case fetchAllPages
        case pagedResults

        var testDescription: String { "\(self)" }

        var failingURL: String {
            switch self {
            case .fetchAllPages, .pagedResults: "https://api.example.com/items?page=2"
            default: "https://api.example.com/users/123"
            }
        }
    }

    @Test("The client's retry limit applies to every request", .timeLimit(.minutes(1)), arguments: EntryPoint.allCases)
    func clientRetryLimitAppliesToEveryRequest(_ entryPoint: EntryPoint) async throws {
        let session = try await rateLimitedSession()
        let client = makeClient(session, errorHandler: APIClient.defaultErrorHandler(retryLimit: 1))

        let error = await send(through: entryPoint, client: client)

        #expect(error as? APIError == .retry(after: 300))
        #expect(await requests(to: entryPoint.failingURL, in: session) == 1)
    }

    @Test("A route's default handler with its own retry limit overrides the client's", .timeLimit(.minutes(1)), arguments: [EntryPoint.routePerform, .emptyRoutePerform, .fetchAllPages, .pagedResults])
    func routeRetryLimitOverridesClient(_ entryPoint: EntryPoint) async throws {
        let session = try await rateLimitedSession()
        let client = makeClient(session)

        let error = await send(through: entryPoint, client: client, routeErrorHandler: APIClient.defaultErrorHandler(retryLimit: 0))

        #expect(error as? APIError == .retry(after: 300))
        #expect(await requests(to: entryPoint.failingURL, in: session) == 1)
    }

    @Test("A custom client handler decides for every request", .timeLimit(.minutes(1)), arguments: EntryPoint.allCases)
    func customClientHandlerIsUsed(_ entryPoint: EntryPoint) async throws {
        let session = try await rateLimitedSession()
        let failures = Recorder<RequestFailure>()
        let client = makeClient(session) { failure in
            failures.append(failure)
            return .fail
        }

        let error = await send(through: entryPoint, client: client)

        #expect(error as? APIError == .retry(after: 300))
        #expect(failures.values.map(\.request.url?.absoluteString) == [entryPoint.failingURL])
    }

    @available(*, deprecated)
    @Test("A deprecated retryLimit: argument limits that call with the default handler, in place of the client's", .timeLimit(.minutes(1)), arguments: EntryPoint.allCases)
    func deprecatedRetryLimitStillLimits(_ entryPoint: EntryPoint) async throws {
        let session = try await rateLimitedSession()
        let failures = Recorder<RequestFailure>()
        let client = makeClient(session) { failure in
            failures.append(failure)
            return failure.attempt < 5 ? .retry(after: 0) : .fail
        }

        let error = await send(through: entryPoint, client: client, retryLimit: 0)

        #expect(error as? APIError == .retry(after: 300))
        #expect(await requests(to: entryPoint.failingURL, in: session) == 1)
        #expect(failures.values.isEmpty)
    }

    // MARK: - Helpers

    private func makeClient(
        _ session: MockSession,
        errorHandler: (@Sendable (RequestFailure) -> FailureResponse)? = nil
    ) -> APIClient {
        let configuration = if let errorHandler {
            APIClient.Configuration(baseURL: baseURL, errorHandler: errorHandler)
        } else {
            APIClient.Configuration(baseURL: baseURL)
        }
        return APIClient(configuration: configuration, session: session.urlSession)
    }

    /// Rate limits `users/123` and page 2 of `items`; page 1 of `items` succeeds.
    private func rateLimitedSession() async throws -> MockSession {
        let session = MockSession()
        for url in Set(EntryPoint.allCases.map(\.failingURL)) {
            await session.add(mock: try RequestMocking.MockedResponse(
                urlString: url,
                result: .success(Data()),
                httpCode: 429,
                headers: [.retry(300)]
            ))
        }
        await session.add(mock: try RequestMocking.MockedResponse(
            urlString: "https://api.example.com/items?page=1",
            result: .success(JSONEncoder().encode([1, 2])),
            headers: [.contentType, .page(1), .pageCount(2)]
        ))
        return session
    }

    private func requests(to url: String, in session: MockSession) async -> Int {
        await session.requestedURLs.count { $0.absoluteString == url }
    }

    /// Sends a request through `entryPoint` and returns the error it failed with: the thrown
    /// error, or for `fetchAllPages` the failed page's. `routeErrorHandler` is set on the route,
    /// for the entry points that have one.
    private func send(
        through entryPoint: EntryPoint,
        client: APIClient,
        routeErrorHandler: (@Sendable (RequestFailure) -> FailureResponse)? = nil
    ) async -> (any Error)? {
        func configured<SomeRoute: RequestRoute>(_ route: SomeRoute) -> SomeRoute {
            guard let routeErrorHandler else { return route }
            return route.errorHandler(routeErrorHandler)
        }
        let pagedRoute = configured(Route<PagedObject<[Int]>>(path: "items", method: .GET, apiClient: client))
        do {
            switch entryPoint {
            case .fetchData:
                _ = try await client.fetchData(request: userRequest(client))
            case .perform:
                let _: TestUser = try await client.perform(request: userRequest(client))
            case .routePerform:
                _ = try await configured(Route<TestUser>(path: "users/123", method: .GET, apiClient: client)).perform()
            case .emptyRoutePerform:
                try await configured(EmptyRoute(path: "users/123", method: .GET, apiClient: client)).perform()
            case .fetchAllPages:
                let result: PagedFetchResult<Int> = try await pagedRoute.fetchAllPages()
                return result.failedPages.first?.error
            case .pagedResults:
                for try await _ in pagedRoute.pagedResults() as AsyncThrowingStream<[Int], Error> {}
            }
        } catch {
            return error
        }
        return nil
    }

    @available(*, deprecated)
    private func send(through entryPoint: EntryPoint, client: APIClient, retryLimit: Int) async -> (any Error)? {
        let pagedRoute = Route<PagedObject<[Int]>>(path: "items", method: .GET, apiClient: client)
        do {
            switch entryPoint {
            case .fetchData:
                _ = try await client.fetchData(request: userRequest(client), retryLimit: retryLimit)
            case .perform:
                let _: TestUser = try await client.perform(request: userRequest(client), retryLimit: retryLimit)
            case .routePerform:
                _ = try await Route<TestUser>(path: "users/123", method: .GET, apiClient: client).perform(retryLimit: retryLimit)
            case .emptyRoutePerform:
                try await EmptyRoute(path: "users/123", method: .GET, apiClient: client).perform(retryLimit: retryLimit)
            case .fetchAllPages:
                let result: PagedFetchResult<Int> = try await pagedRoute.fetchAllPages(retryLimit: retryLimit)
                return result.failedPages.first?.error
            case .pagedResults:
                for try await _ in pagedRoute.pagedResults(retryLimit: retryLimit) as AsyncThrowingStream<[Int], Error> {}
            }
        } catch {
            return error
        }
        return nil
    }

    private func userRequest(_ client: APIClient) async throws -> URLRequest {
        try await client.mutableRequest(forPath: "users/123", isAuthorized: false, withHTTPMethod: .GET)
    }
}
