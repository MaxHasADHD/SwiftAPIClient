//
//  RequestRoute.swift
//  SwiftAPIClient
//

import Foundation

/// A request that can replace the client's error handler with its own.
public protocol RequestRoute {
    /// Decides what happens to this request's failures in place of the client's `errorHandler`.
    /// `nil` uses the client's.
    var errorHandler: (@Sendable (RequestFailure) -> FailureResponse)? { get set }
}

extension RequestRoute {
    /// Replaces the client's `errorHandler` for this request, and for every page of a paged fetch.
    /// Pass `APIClient.defaultErrorHandler(retryLimit:)` to change only the retry limit. To adjust
    /// the client's decision rather than replace it, call `APIClient.errorResponse(to:)` from the handler.
    public func errorHandler(_ handler: @escaping @Sendable (RequestFailure) -> FailureResponse) -> Self {
        var copy = self
        copy.errorHandler = handler
        return copy
    }
}
