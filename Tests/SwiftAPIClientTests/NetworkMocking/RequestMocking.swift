//
//  RequestMocking.swift
//  SwiftAPIClient
//
//  Created by Maximilian Litteral on 2/23/26.
//

import Foundation
import os
@testable import SwiftAPIClient

// MARK: - MockSession (Actor-based isolated sessions)

/// An isolated mock session for testing. Each test should create its own instance
/// to avoid interference from other tests running in parallel.
actor MockSession {
    private var mocks: [RequestMocking.MockedResponse] = []
    private let id = UUID()
    private let timeout: TimeInterval

    /// Every request this session received, in arrival order. A body URLSession
    /// delivered as a stream is in `httpBody`.
    private(set) var requests: [URLRequest] = []
    /// URLs of every request this session received, in arrival order.
    var requestedURLs: [URL] { requests.compactMap(\.url) }
    /// URLs of requests cancelled before their mocked response was delivered.
    private(set) var cancelledURLs: [URL] = []

    private struct InFlight {
        var current = 0
        var peak = 0
    }

    /// Behind a lock rather than the actor so a request leaves the count in the same
    /// step as its response is delivered, with no suspension in between.
    private let inFlight = OSAllocatedUnfairLock(initialState: InFlight())

    /// Requests received and not yet answered or cancelled. A request whose response
    /// was delivered is no longer in flight, whatever the client does about that response.
    nonisolated var requestsInFlight: Int { inFlight.withLock(\.current) }
    /// The most requests that were ever in flight at once.
    nonisolated var peakRequestsInFlight: Int { inFlight.withLock(\.peak) }

    /// `timeout` is the URLSession's request and resource timeout.
    init(timeout: TimeInterval = 2) {
        self.timeout = timeout
        SessionRegistry.shared.register(self, id: id)
    }
    
    /// Add a mock response to this session
    func add(mock: RequestMocking.MockedResponse) {
        mocks.append(mock)
    }
    
    /// Remove all mocks from this session
    func removeAllMocks() {
        mocks.removeAll()
    }

    func record(_ request: URLRequest) {
        requests.append(request)
        inFlight.withLock { inFlight in
            inFlight.current += 1
            inFlight.peak = max(inFlight.peak, inFlight.current)
        }
    }

    /// Call just before delivering a recorded request's response or failure.
    nonisolated func willAnswerRequest() {
        inFlight.withLock { $0.current -= 1 }
    }

    func recordCancellation(of url: URL) {
        cancelledURLs.append(url)
        inFlight.withLock { $0.current -= 1 }
    }
    
    /// Find a mock for the given request. When multiple mocks share a URL,
    /// the first one whose `requestMatcher` (if any) returns true wins —
    /// mocks without a matcher act as fallbacks and are tried in insertion
    /// order after matcher-bearing mocks.
    func mock(for request: URLRequest) -> RequestMocking.MockedResponse? {
        guard let url = request.url else { return nil }
        let urlMatches = mocks.filter { $0.url.compareComponents(url) }
        if let matched = urlMatches.first(where: { $0.requestMatcher?(request) == true }) {
            return matched
        }
        return urlMatches.first(where: { $0.requestMatcher == nil })
    }
    
    nonisolated func getID() -> UUID {
        return id
    }
    
    /// Create a URLSession configured to use this mock session
    nonisolated var urlSession: URLSession {
        let configuration = URLSessionConfiguration.default
        configuration.protocolClasses = [SessionBoundMocking.self, RequestBlocking.self]
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        // Store the UUID in httpAdditionalHeaders which gets copied to requests
        configuration.httpAdditionalHeaders = ["X-Mock-ID": id.uuidString]
        return URLSession(configuration: configuration)
    }
    
    deinit {
        SessionRegistry.shared.unregister(id: id)
    }
}

// MARK: - Session Registry

private final class SessionRegistry: @unchecked Sendable {
    static let shared = SessionRegistry()
    private var sessions: [UUID: MockSession] = [:]
    private let lock = NSLock()
    
    func register(_ session: MockSession, id: UUID) {
        lock.withLock {
            sessions[id] = session
        }
    }
    
    func unregister(id: UUID) {
        _ = lock.withLock {
            sessions.removeValue(forKey: id)
        }
    }
    
    func session(for id: UUID) -> MockSession? {
        lock.withLock {
            return sessions[id]
        }
    }
}

// MARK: - SessionBoundMocking

/// URLProtocol that works with actor-based MockSession for isolated test mocking
final class SessionBoundMocking: URLProtocol, @unchecked Sendable {

    private let loading = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
    
    override class func canInit(with request: URLRequest) -> Bool {
        // Check if request has a mock session ID header
        return request.value(forHTTPHeaderField: "X-Mock-ID") != nil
    }
    
    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        return request
    }
    
    override class func requestIsCacheEquivalent(_ a: URLRequest, to b: URLRequest) -> Bool {
        return false
    }
    
    override func startLoading() {
        let received = request.readingBodyStream()
        let task = Task {
            guard let sessionIDString = self.request.value(forHTTPHeaderField: "X-Mock-ID"),
                  let sessionID = UUID(uuidString: sessionIDString),
                  let mockSession = SessionRegistry.shared.session(for: sessionID) else {
                self.client?.urlProtocol(self, didFailWithError: NSError(
                    domain: "MockSession",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "No MockSession found"]
                ))
                return
            }
            
            await mockSession.record(received)

            guard let mock = await mockSession.mock(for: received),
                  let url = self.request.url,
                  let response = mock.customResponse ??
                    HTTPURLResponse(url: url, statusCode: mock.httpCode, httpVersion: "HTTP/1.1", headerFields: mock.headers)
            else {
                mockSession.willAnswerRequest()
                self.client?.urlProtocol(self, didFailWithError: NSError(
                    domain: "MockSession",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "No mock found for URL: \(self.request.url?.absoluteString ?? "nil")"]
                ))
                return
            }

            if let hold = mock.hold {
                do {
                    switch hold {
                    case .untilCancelled: try await MockGate().wait()
                    case .until(let gate): try await gate.wait()
                    }
                } catch {
                    await mockSession.recordCancellation(of: url)
                    return
                }
            }
            
            mockSession.willAnswerRequest()
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            
            switch mock.result {
            case let .success(data):
                self.client?.urlProtocol(self, didLoad: data)
                self.client?.urlProtocolDidFinishLoading(self)
            case let .failure(error):
                self.client?.urlProtocol(self, didFailWithError: error)
            }
        }
        loading.withLock { $0 = task }
    }
    
    /// Called when the request is cancelled as well as after it finishes;
    /// cancelling a finished load does nothing.
    override func stopLoading() {
        loading.withLock { $0?.cancel() }
    }
}

// MARK: - Legacy Global Session (Deprecated)

extension URLSession {
    @available(*, deprecated, message: "Use MockSession instead for isolated test mocking")
    static var mockedResponsesOnly: URLSession {
        let configuration = URLSessionConfiguration.default
        configuration.protocolClasses = [RequestMocking.self, RequestBlocking.self]
        configuration.timeoutIntervalForRequest = 2
        configuration.timeoutIntervalForResource = 2
        return URLSession(configuration: configuration)
    }
}

extension RequestMocking {
    private final class MocksContainer: @unchecked Sendable {
        var mocks: [MockedResponse] = []
    }

    static private let container = MocksContainer()
    static private let lock = NSLock()

    static func add(mock: MockedResponse) {
        lock.withLock {
            container.mocks.append(mock)
        }
    }

    static func replace(mock: MockedResponse) {
        lock.withLock {
            container.mocks.removeAll(where: { $0.url == mock.url })
            container.mocks.append(mock)
        }
    }

    static func removeAllMocks() {
        lock.withLock {
            container.mocks.removeAll()
        }
    }

    static private func mock(for request: URLRequest) -> MockedResponse? {
        return lock.withLock {
            container.mocks.first { mock in
                guard let url = request.url else { return false }
                return mock.url.compareComponents(url)
            }
        }
    }
}

private extension URLRequest {
    /// URLSession hands a URLProtocol the request body as a stream that can be read once.
    /// Returns the request with that stream read into `httpBody`, or unchanged if reading fails.
    func readingBodyStream() -> URLRequest {
        guard httpBody == nil, let stream = httpBodyStream else { return self }
        stream.open()
        defer { stream.close() }
        var body = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 { return self }
            if count == 0 { break }
            body.append(buffer, count: count)
        }
        var request = self
        request.httpBody = body
        return request
    }
}

private extension URL {
    /// Compares components, which doesn't require query parameters to be in any particular order
    func compareComponents(_ url: URL) -> Bool {
        guard let components = URLComponents(url: self, resolvingAgainstBaseURL: false),
              let urlComponents = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }

        return components.scheme == urlComponents.scheme &&
        components.host == urlComponents.host &&
        components.path == urlComponents.path &&
        components.queryItems?.enumerated().compactMap { $0.element.name }.sorted() == urlComponents.queryItems?.enumerated().compactMap { $0.element.name }.sorted() &&
        components.queryItems?.enumerated().compactMap { $0.element.value }.sorted() == urlComponents.queryItems?.enumerated().compactMap { $0.element.value }.sorted()
    }
}

// MARK: - RequestMocking (Legacy Global)

final class RequestMocking: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool {
        return mock(for: request) != nil
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        return request
    }

    override class func requestIsCacheEquivalent(_ a: URLRequest, to b: URLRequest) -> Bool {
        return false
    }

    override func startLoading() {
        guard
            let mock = RequestMocking.mock(for: request),
            let url = request.url,
            let response = mock.customResponse ??
                HTTPURLResponse(url: url, statusCode: mock.httpCode, httpVersion: "HTTP/1.1", headerFields: mock.headers)
        else { return }

        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)

        switch mock.result {
        case let .success(data):
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        case let .failure(error):
            client?.urlProtocol(self, didFailWithError: error)
        }
    }


    override func stopLoading() { }
}

// MARK: - RequestBlocking

/// Block all outgoing requests not caught by `RequestMocking` protocol
private class RequestBlocking: URLProtocol, @unchecked Sendable {

    static let logger = Logger(subsystem: "TraktKit", category: "RequestBlocking")

    enum Error: Swift.Error {
        case requestBlocked
    }

    override class func canInit(with request: URLRequest) -> Bool {
        return true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        return request
    }

    override func startLoading() {
        Self.logger.warning("Blocking request to \(self.request.url?.absoluteString ?? "Unknown URL.")")
        self.client?.urlProtocol(self, didFailWithError: Error.requestBlocked)
    }

    override func stopLoading() { }
}
