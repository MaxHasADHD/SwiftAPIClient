//
//  RequestFailure.swift
//  SwiftAPIClient
//

import Foundation

/// A request that failed, handed to an error handler to decide what happens next.
public struct RequestFailure: Sendable {
    /// The request as it was sent, including any refreshed Authorization header.
    public let request: URLRequest
    /// The server's response, or `nil` when the request failed before one arrived
    /// (no connection, DNS, TLS, timeout).
    public let response: HTTPURLResponse?
    /// The response body, or `nil` when there was no response.
    public let data: Data?
    /// What the client's `ResponseHandler` made of the response, such as
    /// `APIError.retry(after:)` for a 429, or the `URLSession` error when there was no response.
    public let error: any Error
    /// 1 for the first failure, then one more each time a handler's `.retry` sends the request again.
    public let attempt: Int
    /// The `retryLimit` the request was performed with.
    public let retryLimit: Int

    public init(
        request: URLRequest,
        response: HTTPURLResponse?,
        data: Data?,
        error: any Error,
        attempt: Int,
        retryLimit: Int
    ) {
        self.request = request
        self.response = response
        self.data = data
        self.error = error
        self.attempt = attempt
        self.retryLimit = retryLimit
    }
}

/// What to do about a `RequestFailure`.
public enum FailureResponse: Sendable, Equatable {
    /// Send the request again after waiting this many seconds.
    case retry(after: TimeInterval)
    /// Give up on this request and throw its error. A paged fetch carries on with its other pages.
    case fail
    /// Give up on this request and throw its error. A paged fetch also stops: it sends no more
    /// pages, cancels the ones in flight, and ends with this error.
    case stop
}

/// Carries a `.stop` from `fetchData` up to the pagers. Every public entry point
/// that is not a pager rethrows `error` itself.
struct RequestStopped: Error {
    let error: any Error

    static func unwrapping<Value>(_ operation: () async throws -> Value) async throws -> Value {
        do {
            return try await operation()
        } catch let stopped as RequestStopped {
            throw stopped.error
        }
    }
}
