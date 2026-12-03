//
//  EmptyRoute.swift
//  SwiftAPIClient
//

import Foundation

// MARK: - No data response

public struct EmptyRoute: RequestRoute, Sendable {
    private let apiClient: APIClient

    public var path: String
    public let method: Method
    public let requiresAuthentication: Bool
    public var queryItems: [String: String]

    public var body: (any Encodable & Hashable & Sendable)?

    /// Replaces the client's base URL for this route. See `APIClient.mutableRequest`.
    public var baseURL: URL?

    public var errorHandler: (@Sendable (RequestFailure) -> FailureResponse)?

    // MARK: - Lifecycle

    public init(
        path: String,
        queryItems: [String: String] = [:],
        body: (any Encodable & Hashable & Sendable)? = nil,
        method: Method,
        requiresAuthentication: Bool = false,
        baseURL: URL? = nil,
        apiClient: APIClient
    ) {
        self.path = path
        self.queryItems = queryItems
        self.body = body
        self.method = method
        self.requiresAuthentication = requiresAuthentication
        self.baseURL = baseURL
        self.apiClient = apiClient
    }

    public init(
        paths: [CustomStringConvertible?],
        queryItems: [String: String] = [:],
        body: (any Encodable & Hashable & Sendable)? = nil,
        method: Method,
        requiresAuthentication: Bool = false,
        baseURL: URL? = nil,
        apiClient: APIClient
    ) {
        self.path = paths.compactMap { $0?.description }.joined(separator: "/")
        self.queryItems = queryItems
        self.body = body
        self.method = method
        self.requiresAuthentication = requiresAuthentication
        self.baseURL = baseURL
        self.apiClient = apiClient
    }

    // MARK: - Perform

    public func perform() async throws {
        try await send(errorHandler: errorHandler)
    }

    /// Sends the request with `APIClient.defaultErrorHandler(retryLimit:)` in place of the
    /// route's or client's error handler.
    @available(*, deprecated, message: "Use errorHandler(APIClient.defaultErrorHandler(retryLimit:)) on the route, or set the retry limit for every request with Configuration(errorHandler:).")
    public func perform(retryLimit: Int) async throws {
        try await send(errorHandler: APIClient.defaultErrorHandler(retryLimit: retryLimit))
    }

    private func send(errorHandler: (@Sendable (RequestFailure) -> FailureResponse)?) async throws {
        let request = try await apiClient.mutableRequest(
            forPath: path,
            baseURL: baseURL,
            withQuery: queryItems,
            isAuthorized: requiresAuthentication,
            withHTTPMethod: method,
            body: body
        )
        let _ = try await RequestStopped.unwrapping {
            try await apiClient.fetchData(request: request, errorHandler: errorHandler)
        }
    }
}
