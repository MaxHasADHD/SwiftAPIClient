//
//  FailureHandlingTests.swift
//  SwiftAPIClient
//

import Foundation
import os
import Testing
@testable import SwiftAPIClient

@Suite("Failure Handling Tests")
struct FailureHandlingTests {

    let baseURL = URL(string: "https://api.example.com")!
    let userURL = "https://api.example.com/users/123"

    // MARK: - Default handler

    @Test("The default handler waits out a Retry-After, plus up to 30 seconds of jitter, while attempts remain")
    func defaultRetriesWhileAttemptsRemain() {
        let handler = APIClient.defaultErrorHandler(retryLimit: 3)
        for attempt in 1...2 {
            let response = handler(failure(APIError.retry(after: 10), attempt: attempt))
            guard case .retry(let delay) = response else {
                Issue.record("Expected .retry on attempt \(attempt), got \(response)")
                continue
            }
            #expect((10...40).contains(delay))
        }
    }

    @Test("The default handler fails once the retry limit is reached", arguments: [(3, 3), (1, 1), (1, 0)])
    func defaultFailsAtRetryLimit(attempt: Int, retryLimit: Int) {
        let response = APIClient.defaultErrorHandler(retryLimit: retryLimit)(failure(APIError.retry(after: 10), attempt: attempt))
        #expect(response == .fail)
    }

    @Test("The default handler's retry limit is 3 unless given another")
    func defaultRetryLimitIsThree() {
        let handler = APIClient.defaultErrorHandler()

        guard case .retry = handler(failure(APIError.retry(after: 10), attempt: 2)) else {
            Issue.record("Expected .retry on attempt 2")
            return
        }
        #expect(handler(failure(APIError.retry(after: 10), attempt: 3)) == .fail)
    }

    @Test("The default handler fails every error other than a Retry-After")
    func defaultFailsOtherErrors() {
        let handler = APIClient.defaultErrorHandler()
        let errors: [any Error] = [APIError.serverError, APIError.notFound, URLError(.notConnectedToInternet), TestError(message: "custom")]
        for error in errors {
            #expect(handler(failure(error)) == .fail)
        }
    }

    @Test("errorResponse(to:) falls back to the default handler, with a retry limit of 3")
    func errorResponseFallsBackToDefault() {
        let client = APIClient(configuration: APIClient.Configuration(baseURL: baseURL))

        #expect(client.errorResponse(to: failure(APIError.serverError)) == .fail)
        guard case .retry = client.errorResponse(to: failure(APIError.retry(after: 10), attempt: 2)) else {
            Issue.record("Expected the default .retry for a Retry-After")
            return
        }
        #expect(client.errorResponse(to: failure(APIError.retry(after: 10), attempt: 3)) == .fail)
    }

    @Test("errorResponse(to:) runs the client's handler")
    func errorResponseRunsClientHandler() {
        let client = APIClient(configuration: APIClient.Configuration(baseURL: baseURL, errorHandler: { _ in .stop }))

        #expect(client.errorResponse(to: failure(APIError.serverError)) == .stop)
    }

    // MARK: - Client handler

    @Test("The client's handler decides when a request is retried")
    func clientHandlerRetries() async throws {
        let session = MockSession()
        try await session.add(mock: RequestMocking.MockedResponse(urlString: userURL, result: .success(Data()), httpCode: 500))
        let attempts = Recorder<Int>()
        let client = makeClient(session) { failure in
            attempts.append(failure.attempt)
            return failure.attempt < 3 ? .retry(after: 0) : .fail
        }

        await #expect(throws: APIError.serverError) {
            let _: TestUser = try await client.perform(request: userRequest(client))
        }
        #expect(attempts.values == [1, 2, 3])
        #expect(await session.requestedURLs.count == 3)
    }

    @Test("The client's handler can fail a Retry-After the default would wait out", .timeLimit(.minutes(1)))
    func clientHandlerFailsRetryAfter() async throws {
        let session = MockSession()
        try await session.add(mock: rateLimited(retryAfter: 300))
        let client = makeClient(session) { _ in .fail }

        await #expect(throws: APIError.retry(after: 300)) {
            let _: TestUser = try await client.perform(request: userRequest(client))
        }
        #expect(await session.requestedURLs.count == 1)
    }

    @Test("The handler sees the response's status, headers and body", .timeLimit(.minutes(1)))
    func handlerSeesResponse() async throws {
        let session = MockSession()
        let body = Data(#"{"error":"slow down"}"#.utf8)
        try await session.add(mock: RequestMocking.MockedResponse(
            urlString: userURL,
            result: .success(body),
            httpCode: 429,
            headers: [.contentType, .retry(300)]
        ))
        let failures = Recorder<RequestFailure>()
        let client = makeClient(session) { failure in
            failures.append(failure)
            return .fail
        }

        await #expect(throws: APIError.retry(after: 300)) {
            let _: TestUser = try await client.perform(request: userRequest(client))
        }
        let failure = try #require(failures.values.first)
        #expect(failures.values.count == 1)
        #expect(failure.request.url?.absoluteString == userURL)
        #expect(failure.response?.statusCode == 429)
        #expect(failure.response?.value(forHTTPHeaderField: "Retry-After") == "300.0")
        #expect(failure.data == body)
        #expect(failure.error as? APIError == .retry(after: 300))
        #expect(failure.attempt == 1)
    }

    @Test("A transport failure reaches the handler without a response")
    func transportFailureReachesHandler() async throws {
        let session = MockSession()
        try await session.add(mock: RequestMocking.MockedResponse(urlString: userURL, result: .failure(URLError(.notConnectedToInternet))))
        let failures = Recorder<RequestFailure>()
        let client = makeClient(session) { failure in
            failures.append(failure)
            return .fail
        }

        await #expect {
            let _: TestUser = try await client.perform(request: userRequest(client))
        } throws: { error in
            (error as? URLError)?.code == .notConnectedToInternet
        }
        let failure = try #require(failures.values.first)
        #expect(failure.response == nil)
        #expect(failure.data == nil)
        #expect((failure.error as? URLError)?.code == .notConnectedToInternet)
    }

    // MARK: - Per-request handler

    @Test("A route's handler replaces the client's")
    func routeHandlerOverridesClient() async throws {
        let session = MockSession()
        try await session.add(mock: RequestMocking.MockedResponse(urlString: userURL, result: .success(Data()), httpCode: 500))
        let client = makeClient(session) { _ in .fail }
        let route = Route<TestUser>(path: "users/123", method: .GET, apiClient: client)
            .errorHandler { failure in failure.attempt < 2 ? .retry(after: 0) : .fail }

        await #expect(throws: APIError.serverError) {
            try await route.perform()
        }
        #expect(await session.requestedURLs.count == 2)
    }

    @Test("A route's handler can build on the client's, and a .stop throws the response's own error", .timeLimit(.minutes(1)))
    func routeHandlerBuildsOnClient() async throws {
        let session = MockSession()
        try await session.add(mock: rateLimited(retryAfter: 300))
        let client = makeClient(session)
        let route = Route<TestUser>(path: "users/123", method: .GET, apiClient: client)
            .errorHandler { failure in
                switch client.errorResponse(to: failure) {
                case .retry(let delay) where delay > 60: .stop
                case let response: response
                }
            }

        await #expect(throws: APIError.retry(after: 300)) {
            try await route.perform()
        }
        #expect(await session.requestedURLs.count == 1)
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

    private func userRequest(_ client: APIClient) async throws -> URLRequest {
        try await client.mutableRequest(forPath: "users/123", isAuthorized: false, withHTTPMethod: .GET)
    }

    private func rateLimited(retryAfter: TimeInterval) throws -> RequestMocking.MockedResponse {
        try RequestMocking.MockedResponse(urlString: userURL, result: .success(Data()), httpCode: 429, headers: [.retry(retryAfter)])
    }

    private func failure(_ error: any Error, attempt: Int = 1) -> RequestFailure {
        RequestFailure(
            request: URLRequest(url: URL(string: userURL)!),
            response: nil,
            data: nil,
            error: error,
            attempt: attempt
        )
    }
}

/// Collects values from `@Sendable` handlers.
final class Recorder<Value: Sendable>: Sendable {
    private let storage = OSAllocatedUnfairLock<[Value]>(initialState: [])

    var values: [Value] { storage.withLock { $0 } }

    func append(_ value: Value) {
        storage.withLock { $0.append(value) }
    }
}
