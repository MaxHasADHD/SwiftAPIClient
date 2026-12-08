//
//  MockedResponse.swift
//  SwiftAPIClient
//
//  Created by Maximilian Litteral on 2/23/26.
//

import Foundation
import os
@testable import SwiftAPIClient

extension RequestMocking {
    struct MockedResponse {
        let url: URL
        let result: Result<Data, Swift.Error>
        let httpCode: Int
        let headers: [String: String]
        /// Holds the response back instead of delivering it at once.
        let hold: Hold?
        let customResponse: URLResponse?
        /// Optional extra predicate evaluated against the incoming request.
        /// When set, the mock only matches if both the URL matches AND the
        /// predicate returns true. Useful for returning different responses
        /// for the same URL based on request headers.
        let requestMatcher: (@Sendable (URLRequest) -> Bool)?
    }
}

extension RequestMocking {
    enum Hold: Sendable {
        /// Never delivers the response: the request ends only when the client cancels it.
        case untilCancelled
        /// Delivers the response once the gate opens.
        case until(MockGate)
    }
}

extension RequestMocking.MockedResponse {
    enum Error: Swift.Error {
        case failedMockCreation
    }

    init(
        urlString: String,
        result: Result<Data, Swift.Error>,
        httpCode: Int = 200,
        headers: [HTTPHeader] = [.contentType, .apiKey("")],
        hold: RequestMocking.Hold? = nil,
        requestMatcher: (@Sendable (URLRequest) -> Bool)? = nil
    ) throws {
        guard let url = URL(string: urlString) else { throw Error.failedMockCreation }
        self.url = url
        self.result = result
        self.httpCode = httpCode
        self.headers = Dictionary(headers.map { ($0.key, $0.value) }) { _, last in last }
        self.hold = hold
        self.customResponse = nil
        self.requestMatcher = requestMatcher
    }
}

extension RequestMocking.MockedResponse {
    /// A 429 answer for `urlString` with a `Retry-After` of `retryAfter` seconds.
    ///
    /// With `firstRequestOnly`, only the first request for the URL is answered 429;
    /// later requests fall through to the session's other mock for that URL. This counts
    /// matcher calls, so it relies on the session evaluating a matcher once per request.
    static func rateLimited(
        urlString: String,
        retryAfter: TimeInterval,
        hold: RequestMocking.Hold? = nil,
        firstRequestOnly: Bool = false
    ) throws -> Self {
        var firstRequest: (@Sendable (URLRequest) -> Bool)?
        if firstRequestOnly {
            let answered = OSAllocatedUnfairLock(initialState: false)
            firstRequest = { _ in
                answered.withLock { answered in
                    defer { answered = true }
                    return !answered
                }
            }
        }
        return try Self(
            urlString: urlString,
            result: .success(Data()),
            httpCode: 429,
            headers: [.retry(retryAfter)],
            hold: hold,
            requestMatcher: firstRequest
        )
    }
}
