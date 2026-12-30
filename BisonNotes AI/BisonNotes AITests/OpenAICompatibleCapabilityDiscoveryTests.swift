import Foundation
import XCTest
@testable import BisonNotes_AI

final class OpenAICompatibleCapabilityDiscoveryTests: XCTestCase {
    func testAdvertisedCapabilitiesSetEffortAndCapOutputTokens() async throws {
        let state = CapabilityProtocolState(
            modelBody: #"{"data":[{"id":"discovery-capability-test","supported_parameters":["reasoning_effort"],"context_length":32768,"max_output_tokens":1536}]}"#,
            completionBody: #"{"id":"chatcmpl-test","object":"chat.completion","created":1,"model":"discovery-capability-test","choices":[{"index":0,"message":{"role":"assistant","content":"Summary"},"finish_reason":"stop"}]}"#
        )
        let baseURL = uniqueBaseURL("capability")
        let service = makeService(state: state, model: "discovery-capability-test", baseURL: baseURL)

        _ = try await service.generateSummary(from: "Transcript", contentType: .general)

        let request = try XCTUnwrap(state.completionRequest)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(json["reasoning_effort"] as? String, "low")
        XCTAssertEqual(json["max_completion_tokens"] as? Int, 1536)
        XCTAssertEqual(state.modelRequestCount, 1)
        XCTAssertEqual(state.completionRequestCount, 1)
        let profile = CompatibleCapabilities.resolve(model: "discovery-capability-test", baseURL: baseURL)
        XCTAssertEqual(profile.contextLimit, 32768)
        XCTAssertEqual(profile.outputLimit, 1536)
    }

    func testIdOnlyModelMetadataFallsBackToCatalogOptions() async throws {
        let state = CapabilityProtocolState(
            modelBody: #"{"data":[{"id":"mistral-5-nano"}]}"#,
            completionBody: #"{"id":"chatcmpl-test","object":"chat.completion","created":1,"model":"mistral-5-nano","choices":[{"index":0,"message":{"role":"assistant","content":"Summary"},"finish_reason":"stop"}]}"#
        )
        let service = makeService(state: state, model: "mistral-5-nano", baseURL: uniqueBaseURL("id-only"))

        _ = try await service.generateSummary(from: "Transcript", contentType: .general)

        XCTAssertEqual(state.modelRequestCount, 1)
        XCTAssertEqual(state.completionRequestCount, 1)
        let request = try XCTUnwrap(state.completionRequest)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(json["reasoning_effort"] as? String, "low")
    }

    func testTruncatedCompletionIsNotReplayed() async throws {
        let state = CapabilityProtocolState(
            modelBody: #"{"data":[{"id":"truncated-capability-test"}]}"#,
            completionBody: #"{"id":"chatcmpl-test","object":"chat.completion","created":1,"model":"truncated-capability-test","choices":[{"index":0,"message":{"role":"assistant","content":"Partial"},"finish_reason":"length"}]}"#
        )
        let service = makeService(state: state, model: "truncated-capability-test", baseURL: uniqueBaseURL("truncated"))

        do {
            _ = try await service.generateSummary(from: "Transcript", contentType: .general)
            XCTFail("Truncated output should throw")
        } catch let error as SummarizationError {
            guard case .responseTruncated = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertEqual(state.modelRequestCount, 1)
        XCTAssertEqual(state.completionRequestCount, 1)
    }

    func testLiteLLMGroupInfoAdvertisesMinimalEffort() async throws {
        let state = CapabilityProtocolState(
            modelBody: #"{"data":[{"id":"friendly-model","owned_by":"litellm"}]}"#,
            completionBody: #"{"id":"chatcmpl-test","object":"chat.completion","created":1,"model":"friendly-model","choices":[{"index":0,"message":{"role":"assistant","content":"Summary"},"finish_reason":"stop"}]}"#,
            groupInfoBody: #"{"data":[{"model_group":"friendly-model","supported_reasoning_efforts":["minimal"]}]}"#
        )
        let service = makeService(state: state, model: "friendly-model", baseURL: uniqueBaseURL("litellm"))
        _ = try await service.generateSummary(from: "Transcript", contentType: .general)
        let request = try XCTUnwrap(state.completionRequest)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(json["reasoning_effort"] as? String, "minimal")
        XCTAssertEqual(state.modelRequestCount, 1)
        XCTAssertEqual(state.groupInfoRequestCount, 1)
        XCTAssertEqual(state.completionRequestCount, 1)
    }

    func testObservedReasoningAddsHeadroomWithoutEffortOrRediscovery() async throws {
        let response = #"{"id":"chatcmpl-test","object":"chat.completion","created":1,"model":"unknown-observed-model","choices":[{"index":0,"message":{"role":"assistant","content":"Summary"},"finish_reason":"stop"}],"usage":{"prompt_tokens":12,"completion_tokens":20,"total_tokens":32,"completion_tokens_details":{"reasoning_tokens":123}}}"#
        let state = CapabilityProtocolState(
            modelBody: #"{"data":[{"id":"unknown-observed-model"}]}"#,
            completionBody: response
        )
        let baseURL = uniqueBaseURL("observed")
        let service = makeService(state: state, model: "unknown-observed-model", baseURL: baseURL)

        _ = try await service.generateSummary(from: "Transcript", contentType: .general)
        _ = try await service.generateSummary(from: "Transcript", contentType: .general)

        let requests = state.completionRequests
        XCTAssertEqual(requests.count, 2)
        let first = try XCTUnwrap(requestBody(requests[0]))
        let second = try XCTUnwrap(requestBody(requests[1]))
        XCTAssertNil(first["reasoning_effort"])
        XCTAssertNil(second["reasoning_effort"])
        XCTAssertEqual(second["max_completion_tokens"] as? Int, 6144)
        XCTAssertEqual(state.modelRequestCount, 1)
    }

    func testRejectedDiscoveredEffortIsNotRetriedAndManualCallOmitsIt() async throws {
        let failure = #"{"error":{"message":"unsupported reasoning_effort"}}"#
        let success = #"{"id":"chatcmpl-test","object":"chat.completion","created":1,"model":"unsupported-effort-model","choices":[{"index":0,"message":{"role":"assistant","content":"Summary"},"finish_reason":"stop"}]}"#
        let state = CapabilityProtocolState(
            modelBody: #"{"data":[{"id":"unsupported-effort-model","supported_parameters":["reasoning_effort"]}]}"#,
            completionBody: success,
            completionResponses: [(400, Data(failure.utf8)), (200, Data(success.utf8))]
        )
        let service = makeService(state: state, model: "unsupported-effort-model", baseURL: uniqueBaseURL("rejected-effort"))

        do {
            _ = try await service.generateSummary(from: "Transcript", contentType: .general)
            XCTFail("Explicit effort rejection should throw without retry")
        } catch let error as SummarizationError {
            guard case .unusableModelResponse = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertEqual(state.completionRequestCount, 1)
        XCTAssertEqual(try XCTUnwrap(requestBody(state.completionRequests[0]))["reasoning_effort"] as? String, "low")

        _ = try await service.generateSummary(from: "Transcript", contentType: .general)
        XCTAssertEqual(state.completionRequestCount, 2)
        XCTAssertNil(try XCTUnwrap(requestBody(state.completionRequests[1]))["reasoning_effort"])
        XCTAssertEqual(state.modelRequestCount, 1)
    }

    func testMalformedDiscoveryFallsBackToSummaryWithoutRetry() async throws {
        let state = CapabilityProtocolState(
            modelBody: "not-json",
            completionBody: #"{"id":"chatcmpl-test","object":"chat.completion","created":1,"model":"fallback-model","choices":[{"index":0,"message":{"role":"assistant","content":"Summary"},"finish_reason":"stop"}]}"#
        )
        let service = makeService(state: state, model: "fallback-model", baseURL: uniqueBaseURL("malformed-discovery"))

        let summary = try await service.generateSummary(from: "Transcript", contentType: .general)

        XCTAssertEqual(summary, "Summary")
        XCTAssertEqual(state.modelRequestCount, 1)
        XCTAssertEqual(state.completionRequestCount, 1)
    }

    private func uniqueBaseURL(_ label: String) -> String {
        "https://\(label)-\(UUID().uuidString.lowercased()).example/prefix/v1"
    }

    private func requestBody(_ request: URLRequest) throws -> [String: Any]? {
        guard let body = request.httpBody else { return nil }
        return try JSONSerialization.jsonObject(with: body) as? [String: Any]
    }

    private func makeService(state: CapabilityProtocolState, model: String, baseURL: String) -> OpenAICompatibleService {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CapabilityURLProtocol.self]
        let host = URL(string: baseURL)!.host!
        CapabilityURLProtocol.register(state, for: host)
        addTeardownBlock { CapabilityURLProtocol.remove(host: host) }
        return OpenAICompatibleService(
            config: OpenAICompatibleConfig(apiKey: "test", modelID: model, baseURL: baseURL,
                temperature: 0.1, maxTokens: 2048, timeout: 30, dynamicModelId: nil),
            sessionConfiguration: configuration
        )
    }

}

private final class CapabilityProtocolState: @unchecked Sendable {
    private let lock = NSLock()
    private let modelBody: Data
    private let completionBody: Data
    private let completionResponses: [(Int, Data)]?
    private let groupInfoBody: Data?
    private var modelCount = 0
    private var completionCount = 0
    private var groupInfoCount = 0
    private var capturedCompletions: [URLRequest] = []

    init(modelBody: String, completionBody: String, groupInfoBody: String? = nil,
         completionResponses: [(Int, Data)]? = nil) {
        self.modelBody = Data(modelBody.utf8)
        self.completionBody = Data(completionBody.utf8)
        self.groupInfoBody = groupInfoBody.map { Data($0.utf8) }
        self.completionResponses = completionResponses
    }

    var modelRequestCount: Int { lock.withLock { modelCount } }
    var completionRequestCount: Int { lock.withLock { completionCount } }
    var groupInfoRequestCount: Int { lock.withLock { groupInfoCount } }
    var completionRequest: URLRequest? { lock.withLock { capturedCompletions.last } }
    var completionRequests: [URLRequest] { lock.withLock { capturedCompletions } }

    func response(for request: URLRequest) -> (Int, Data) {
        lock.withLock {
            if request.url?.path.hasSuffix("/models") == true {
                modelCount += 1
                return (200, modelBody)
            }
            if request.url?.path.hasSuffix("/model_group/info") == true {
                groupInfoCount += 1
                return (200, groupInfoBody ?? Data(#"{"data":[]}"#.utf8))
            }
            completionCount += 1
            var captured = request
            if captured.httpBody == nil, let stream = captured.httpBodyStream {
                captured.httpBody = readStream(stream)
            }
            capturedCompletions.append(captured)
            if let completionResponses {
                return completionResponses[min(completionCount - 1, completionResponses.count - 1)]
            }
            return (200, completionBody)
        }
    }

    private func readStream(_ stream: InputStream) -> Data? {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        return data
    }
}

private final class CapabilityURLProtocol: URLProtocol {
    private final class Registry: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String: CapabilityProtocolState] = [:]

        func set(_ state: CapabilityProtocolState, host: String) {
            lock.withLock { values[host] = state }
        }

        func remove(host: String) {
            lock.withLock { values.removeValue(forKey: host) }
        }

        func get(host: String) -> CapabilityProtocolState? {
            lock.withLock { values[host] }
        }
    }

    private static let registry = Registry()

    static func register(_ state: CapabilityProtocolState, for host: String) {
        registry.set(state, host: host)
    }

    static func remove(host: String) {
        registry.remove(host: host)
    }

    private static func state(for host: String) -> CapabilityProtocolState? {
        registry.get(host: host)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let host = request.url?.host, let state = Self.state(for: host) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let (status, data) = state.response(for: request)
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() { }
}
