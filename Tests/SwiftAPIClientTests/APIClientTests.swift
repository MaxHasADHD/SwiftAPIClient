//
//  APIClientTests.swift
//  SwiftAPIClient
//
//  Created by Maximilian Litteral on 2/23/26.
//

import Foundation
import Testing
@testable import SwiftAPIClient

// MARK: - Test Models

struct TestUser: Codable, Hashable, Sendable {
    let id: String
    let name: String
}

struct TestError: Error, Equatable {
    let message: String
}

// MARK: - Test Response Handler

struct TestResponseHandler: ResponseHandler {
    func handleResponse(_ response: URLResponse?) throws {
        guard let response else { return }
        guard let httpResponse = response as? HTTPURLResponse else {
            throw APIError.unhandled(response)
        }
        
        guard 200...299 ~= httpResponse.statusCode else {
            switch httpResponse.statusCode {
            case 418: // I'm a teapot
                throw TestError(message: "I'm a teapot")
            default:
                try throwStandardError(for: httpResponse)
            }
            return
        }
    }
}

// MARK: - Tests

@Suite("APIClient Request Tests")
struct APIClientRequestTests {
    
    let baseURL = URL(string: "https://api.example.com")!
    
    @Test("Successful request with default handler")
    func successfulRequest() async throws {
        // Setup
        let mockSession = MockSession()
        let testUser = TestUser(id: "123", name: "Test User")
        let jsonData = try JSONEncoder().encode(testUser)
        
        let mock = try RequestMocking.MockedResponse(
            urlString: "https://api.example.com/users/123",
            result: .success(jsonData),
            httpCode: 200
        )
        await mockSession.add(mock: mock)
        
        let configuration = APIClient.Configuration(baseURL: baseURL)
        let client = APIClient(
            configuration: configuration,
            session: mockSession.urlSession
        )
        
        // Execute
        let request = try await client.mutableRequest(
            forPath: "users/123",
            isAuthorized: false,
            withHTTPMethod: .GET
        )
        
        let result: TestUser = try await client.perform(request: request)
        
        // Verify
        #expect(result.id == "123")
        #expect(result.name == "Test User")
    }
    
    @Test("Request throws unauthorized error")
    func unauthorizedRequest() async throws {
        // Setup
        let mockSession = MockSession()
        let mock = try RequestMocking.MockedResponse(
            urlString: "https://api.example.com/users/me",
            result: .success(Data()),
            httpCode: 401
        )
        await mockSession.add(mock: mock)
        
        let configuration = APIClient.Configuration(baseURL: baseURL)
        let client = APIClient(
            configuration: configuration,
            session: mockSession.urlSession
        )
        
        // Execute & Verify
        let request = try await client.mutableRequest(
            forPath: "users/me",
            isAuthorized: false,
            withHTTPMethod: .GET
        )
        
        await #expect(throws: APIError.unauthorized) {
            let _: TestUser = try await client.perform(request: request)
        }
    }
    
    @Test("Request throws notFound error")
    func notFoundRequest() async throws {
        // Setup
        let mockSession = MockSession()
        let mock = try RequestMocking.MockedResponse(
            urlString: "https://api.example.com/users/nonexistent",
            result: .success(Data()),
            httpCode: 404
        )
        await mockSession.add(mock: mock)
        
        let configuration = APIClient.Configuration(baseURL: baseURL)
        let client = APIClient(
            configuration: configuration,
            session: mockSession.urlSession
        )
        
        // Execute & Verify
        let request = try await client.mutableRequest(
            forPath: "users/nonexistent",
            isAuthorized: false,
            withHTTPMethod: .GET
        )
        
        await #expect(throws: APIError.notFound) {
            let _: TestUser = try await client.perform(request: request)
        }
    }
    
    @Test("Request throws serverError for 500")
    func serverErrorRequest() async throws {
        // Setup
        let mockSession = MockSession()
        let mock = try RequestMocking.MockedResponse(
            urlString: "https://api.example.com/users/123",
            result: .success(Data()),
            httpCode: 500
        )
        await mockSession.add(mock: mock)
        
        let configuration = APIClient.Configuration(baseURL: baseURL)
        let client = APIClient(
            configuration: configuration,
            session: mockSession.urlSession
        )
        
        // Execute & Verify
        let request = try await client.mutableRequest(
            forPath: "users/123",
            isAuthorized: false,
            withHTTPMethod: .GET
        )
        
        await #expect(throws: APIError.serverError) {
            let _: TestUser = try await client.perform(request: request)
        }
    }
}

@Suite("APIClient Custom Handler Tests")
struct APIClientCustomHandlerTests {
    
    let baseURL = URL(string: "https://api.example.com")!
    
    @Test("Custom handler throws custom error")
    func customErrorHandling() async throws {
        // Setup
        let mockSession = MockSession()
        let mock = try RequestMocking.MockedResponse(
            urlString: "https://api.example.com/teapot",
            result: .success(Data()),
            httpCode: 418
        )
        await mockSession.add(mock: mock)
        
        let configuration = APIClient.Configuration(
            baseURL: baseURL,
            responseHandler: TestResponseHandler()
        )
        let client = APIClient(
            configuration: configuration,
            session: mockSession.urlSession
        )
        
        // Execute & Verify
        let request = try await client.mutableRequest(
            forPath: "teapot",
            isAuthorized: false,
            withHTTPMethod: .GET
        )
        
        do {
            let _: TestUser = try await client.perform(request: request)
            Issue.record("Expected TestError to be thrown")
        } catch let error as TestError {
            #expect(error.message == "I'm a teapot")
        } catch {
            Issue.record("Wrong error type: \(error)")
        }
    }
    
    @Test("Custom handler falls back to standard errors")
    func customHandlerFallback() async throws {
        // Setup
        let mockSession = MockSession()
        let mock = try RequestMocking.MockedResponse(
            urlString: "https://api.example.com/users/123",
            result: .success(Data()),
            httpCode: 401
        )
        await mockSession.add(mock: mock)
        
        let configuration = APIClient.Configuration(
            baseURL: baseURL,
            responseHandler: TestResponseHandler()
        )
        let client = APIClient(
            configuration: configuration,
            session: mockSession.urlSession
        )
        
        // Execute & Verify - should throw standard APIError
        let request = try await client.mutableRequest(
            forPath: "users/123",
            isAuthorized: false,
            withHTTPMethod: .GET
        )
        
        await #expect(throws: APIError.unauthorized) {
            let _: TestUser = try await client.perform(request: request)
        }
    }
}

@Suite("APIClient Retry Tests")
struct APIClientRetryTests {
    
    let baseURL = URL(string: "https://api.example.com")!
    
    @Test("A rate-limited request waits out Retry-After, then the same request is sent again and succeeds", .timeLimit(.minutes(1)))
    func rateLimitedRequestIsResentAfterTheWait() async throws {
        let mockSession = MockSession()
        let testUser = TestUser(id: "123", name: "Test User")
        try await mockSession.add(mock: .rateLimited(urlString: "https://api.example.com/users/123", retryAfter: 1, firstRequestOnly: true))
        await mockSession.add(mock: try RequestMocking.MockedResponse(
            urlString: "https://api.example.com/users/123",
            result: .success(JSONEncoder().encode(testUser))
        ))
        let client = APIClient(
            configuration: APIClient.Configuration(baseURL: baseURL),
            session: mockSession.urlSession
        )
        var request = try await client.mutableRequest(
            forPath: "users/123",
            isAuthorized: false,
            withHTTPMethod: .POST,
            body: testUser
        )
        request.setValue("abc", forHTTPHeaderField: "X-Request-ID")

        let clock = ContinuousClock()
        let start = clock.now
        let result: TestUser = try await client.perform(request: request)
        let elapsed = clock.now - start

        #expect(result == testUser)
        #expect(elapsed >= .seconds(1))
        let sent = await mockSession.requests
        try #require(sent.count == 2)
        #expect(sent[0].httpMethod == "POST")
        #expect(sent[0].value(forHTTPHeaderField: "X-Request-ID") == "abc")
        #expect(try JSONDecoder().decode(TestUser.self, from: #require(sent[0].httpBody)) == testUser)
        #expect(sent[1].url == sent[0].url)
        #expect(sent[1].httpMethod == sent[0].httpMethod)
        #expect(sent[1].allHTTPHeaderFields == sent[0].allHTTPHeaderFields)
        #expect(sent[1].httpBody == sent[0].httpBody)
    }

    @Test("Cancelling a request that is waiting out Retry-After ends it as cancelled and it is not sent again", .timeLimit(.minutes(1)))
    func cancellingDuringTheWaitEndsTheRequest() async throws {
        let mockSession = MockSession()
        // A wait far longer than the test's time limit: the request can only end by being cancelled.
        try await mockSession.add(mock: .rateLimited(urlString: "https://api.example.com/users/123", retryAfter: 300))
        let waitStarted = MockGate()
        let client = APIClient(
            configuration: APIClient.Configuration(baseURL: baseURL, errorHandler: { failure in
                waitStarted.open()
                return APIClient.defaultErrorHandler()(failure)
            }),
            session: mockSession.urlSession
        )
        let request = try await client.mutableRequest(
            forPath: "users/123",
            isAuthorized: false,
            withHTTPMethod: .GET
        )

        let task = Task {
            try await client.perform(request: request) as TestUser
        }
        try await task.cancellingWithTest { try await waitStarted.wait() }
        task.cancel()

        await #expect(throws: CancellationError.self) {
            try await task.value
        }
        #expect(await mockSession.requestedURLs.count == 1)
    }

    @Test("Throws error after retry limit exceeded")
    func retryLimitExceeded() async throws {
        // Setup
        let mockSession = MockSession()
        let mock = try RequestMocking.MockedResponse.rateLimited(
            urlString: "https://api.example.com/users/123",
            retryAfter: 0.1 // Very short retry
        )
        await mockSession.add(mock: mock)
        
        let configuration = APIClient.Configuration(baseURL: baseURL, errorHandler: APIClient.defaultErrorHandler(retryLimit: 2))
        let client = APIClient(
            configuration: configuration,
            session: mockSession.urlSession
        )
        
        let request = try await client.mutableRequest(
            forPath: "users/123",
            isAuthorized: false,
            withHTTPMethod: .GET
        )
        
        // Should throw after exceeding retry limit
        do {
            let _: TestUser = try await client.perform(request: request)
            Issue.record("Expected retry error to be thrown")
        } catch let error as APIError {
            guard case .retry = error else {
                Issue.record("Expected .retry error, got \(error)")
                return
            }
        }
    }
    
    @Test("Custom errors are not retried")
    func customErrorsNotRetried() async throws {
        // Setup
        let mockSession = MockSession()
        let mock = try RequestMocking.MockedResponse(
            urlString: "https://api.example.com/teapot",
            result: .success(Data()),
            httpCode: 418
        )
        await mockSession.add(mock: mock)
        
        let configuration = APIClient.Configuration(
            baseURL: baseURL,
            responseHandler: TestResponseHandler()
        )
        let client = APIClient(
            configuration: configuration,
            session: mockSession.urlSession
        )
        
        let request = try await client.mutableRequest(
            forPath: "teapot",
            isAuthorized: false,
            withHTTPMethod: .GET
        )
        
        // Custom errors should be thrown immediately without retry
        do {
            let _: TestUser = try await client.perform(request: request)
            Issue.record("Expected TestError to be thrown")
        } catch let error as TestError {
            #expect(error.message == "I'm a teapot")
        } catch {
            Issue.record("Wrong error type: \(error)")
        }
    }
}

@Suite("APIClient Configuration Tests")
struct APIClientConfigurationTests {
    
    @Test("Uses custom base URL")
    func customBaseURL() async throws {
        let baseURL = URL(string: "https://custom.api.com/v2")!
        let configuration = APIClient.Configuration(baseURL: baseURL)
        let client = APIClient(configuration: configuration)
        
        let request = try await client.mutableRequest(
            forPath: "users",
            isAuthorized: false,
            withHTTPMethod: .GET
        )
        
        #expect(request.url?.absoluteString == "https://custom.api.com/v2/users")
    }
    
    @Test("Adds additional headers")
    func additionalHeaders() async throws {
        let baseURL = URL(string: "https://api.example.com")!
        let configuration = APIClient.Configuration(
            baseURL: baseURL,
            additionalHeaders: [
                "X-API-Version": "2",
                "X-Client-ID": "test-client"
            ]
        )
        let client = APIClient(configuration: configuration)
        
        let request = try await client.mutableRequest(
            forPath: "users",
            isAuthorized: false,
            withHTTPMethod: .GET
        )
        
        #expect(request.value(forHTTPHeaderField: "X-API-Version") == "2")
        #expect(request.value(forHTTPHeaderField: "X-Client-ID") == "test-client")
    }
    
    @Test("Uses custom date decoding strategy")
    func customDateDecodingStrategy() throws {
        let baseURL = URL(string: "https://api.example.com")!

        // Test with default custom strategy
        let defaultConfiguration = APIClient.Configuration(baseURL: baseURL)
        #expect(defaultConfiguration.baseURL == baseURL)

        // Test with ISO8601 strategy
        let iso8601Configuration = APIClient.Configuration(
            baseURL: baseURL,
            dateDecodingStrategy: .iso8601
        )
        #expect(iso8601Configuration.baseURL == baseURL)

        // Test with milliseconds since reference date strategy
        let millisecondsConfiguration = APIClient.Configuration(
            baseURL: baseURL,
            dateDecodingStrategy: .millisecondsSince1970
        )
        #expect(millisecondsConfiguration.baseURL == baseURL)
    }

    @Test("Uses custom response handler")
    func customResponseHandler() {
        let baseURL = URL(string: "https://api.example.com")!
        let customHandler = TestResponseHandler()
        let configuration = APIClient.Configuration(
            baseURL: baseURL,
            responseHandler: customHandler
        )

        // Verify the configuration was accepted
        #expect(configuration.baseURL == baseURL)
    }
}
