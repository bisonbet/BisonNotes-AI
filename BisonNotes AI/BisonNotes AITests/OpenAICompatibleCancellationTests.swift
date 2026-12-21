import Foundation
import XCTest
@testable import BisonNotes_AI

final class OpenAICompatibleCancellationTests: XCTestCase {
    func testCancellingCompatibleRequestCancelsTransport() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CancellationURLProtocol.self]
        let service = makeService(configuration: configuration)
        CancellationURLProtocol.state.configure(status: 200, body: Data())

        let request = Task {
            try await service.generateSummary(from: "A short test transcript.", contentType: .general)
        }
        try await waitUntilRequestStarts()
        request.cancel()

        do {
            _ = try await request.value
            XCTFail("Cancelled request should throw")
        } catch is CancellationError {
            // Expected: URLSession cancellation must remain a cancellation.
        }
        XCTAssertEqual(CancellationURLProtocol.state.requestCount, 1)
        XCTAssertEqual(CancellationURLProtocol.state.stopCount, 1)
    }

    func testFinishReasonLengthThrowsWithoutRetry() async throws {
        let service = makeTestService(body: Data(#"{"id":"id","object":"chat.completion","created":1,"model":"test-model","choices":[{"index":0,"message":{"role":"assistant","content":"partial"},"finish_reason":"length"}]}"#.utf8))
        do {
            _ = try await service.generateSummary(from: "Transcript", contentType: .general)
            XCTFail("Truncated output must throw")
        } catch let error as SummarizationError {
            guard case .responseTruncated = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertEqual(CancellationURLProtocol.state.requestCount, 1)
    }

    func testHTTPMaxTokensErrorThrowsWithoutRetry() async throws {
        let service = makeTestService(
            status: 400,
            body: Data(#"{"error":{"message":"maximum output tokens exceeded"}}"#.utf8)
        )
        do {
            _ = try await service.generateSummary(from: "Transcript", contentType: .general)
            XCTFail("Output-limit error must throw")
        } catch let error as SummarizationError {
            guard case .responseTruncated = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertEqual(CancellationURLProtocol.state.requestCount, 1)
    }

    private func waitUntilRequestStarts() async throws {
        for _ in 0..<500 {
            if CancellationURLProtocol.state.requestCount > 0 { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("The request should reach the URLProtocol")
    }

    private func makeTestService(status: Int = 200, body: Data) -> OpenAICompatibleService {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CancellationURLProtocol.self]
        CancellationURLProtocol.state.configure(status: status, body: body)
        return makeService(configuration: configuration)
    }

    private func makeService(configuration: URLSessionConfiguration) -> OpenAICompatibleService {
        OpenAICompatibleService(
            config: OpenAICompatibleConfig(
                apiKey: "test-key", modelID: "test-model", baseURL: "https://example.test/v1",
                temperature: 0.1, maxTokens: 128, timeout: 30, dynamicModelId: nil
            ),
            sessionConfiguration: configuration,
            discoveryEnabled: false
        )
    }
}

private final class ProtocolState: @unchecked Sendable {
    private let lock = NSLock()
    private var requests = 0
    private var stops = 0
    private var responseStatus = 200
    private var responseBody = Data()

    var requestCount: Int { lock.withLock { requests } }
    var stopCount: Int { lock.withLock { stops } }
    var response: (Int, Data) { lock.withLock { (responseStatus, responseBody) } }

    func configure(status: Int, body: Data) {
        lock.withLock {
            requests = 0
            stops = 0
            responseStatus = status
            responseBody = body
        }
    }

    func didStart() { lock.withLock { requests += 1 } }

    func didStop() { lock.withLock { stops += 1 } }
}

private final class CancellationURLProtocol: URLProtocol {
    static let state = ProtocolState()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.state.didStart()
        let (status, body) = Self.state.response
        guard !body.isEmpty else { return }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() { Self.state.didStop() }
}
