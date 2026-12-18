import Foundation
import PiSwiftAI
import XCTest
@testable import Poki

@MainActor
final class LocalModelErrorDiagnosticTests: XCTestCase {
    private struct StubHTTPClient: ProviderHTTPClient {
        let handler: @Sendable (URLRequest, ProviderHTTPTimeoutPolicy) async throws -> ProviderHTTPResponse

        func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
            try await send(request, timeoutPolicy: .request)
        }

        func send(
            _ request: URLRequest,
            timeoutPolicy: ProviderHTTPTimeoutPolicy
        ) async throws -> ProviderHTTPResponse {
            try await handler(request, timeoutPolicy)
        }
    }

    private func readEntries(in storage: PokiStorage) throws -> [LocalModelErrorDiagnosticLog.Entry] {
        let url = LocalModelErrorDiagnosticLog.fileURL(in: storage)
        let data = try Data(contentsOf: url)
        let text = String(decoding: data, as: UTF8.self)
        let decoder = JSONDecoder()
        return try text
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { try decoder.decode(LocalModelErrorDiagnosticLog.Entry.self, from: Data($0.utf8)) }
    }

    func testNon2xxHTTPResponseLogsStatusAndScrubbedErrorWithoutRequestBodyOrAppLogLeak() async throws {
        let isolated = try IsolatedTestStorage(prefix: "poki-model-err-diag")
        defer { try? isolated.tearDown() }
        let storage = isolated.storage
        let syntheticKey = ["sk", "or", "v1", "synthetic9988"].joined(separator: "-")
        let syntheticQueryKey = ["AIza", "SySynthetic", "9988776655"].joined()
        let syntheticPrompt = "SYNTHETIC_PRIVATE_USER_BODY_NEVER_LOG"
        let upstreamBody = #"{"error":{"message":"gateway timeout for Bearer \#(syntheticKey) url=https://openrouter.ai/api/v1/chat/completions?api_key=\#(syntheticQueryKey)&token=secret-tok"}}"#

        let stub = StubHTTPClient { _, _ in
            ProviderHTTPResponse(
                statusCode: 502,
                headers: ["content-type": "application/json"],
                body: Data(upstreamBody.utf8)
            )
        }
        let client = LocalModelDiagnosticHTTPClient(
            flow: "chat",
            provider: "openrouter",
            model: "deepseek/deepseek-v4.1-flash",
            apiKey: syntheticKey,
            storage: storage,
            underlying: stub
        )

        var request = URLRequest(url: URL(string: "https://openrouter.ai/api/v1/chat/completions?api_key=\(syntheticQueryKey)")!)
        request.httpMethod = "POST"
        request.setValue("Bearer \(syntheticKey)", forHTTPHeaderField: "Authorization")
        request.httpBody = Data(#"{"messages":[{"role":"user","content":"\#(syntheticPrompt)"}]}"#.utf8)

        let beforeCount = AppLog.shared.lines.count
        let response = try await client.send(request)
        XCTAssertEqual(response.statusCode, 502)

        var collected = Data()
        for try await chunk in response.body {
            collected.append(chunk)
        }
        XCTAssertEqual(String(decoding: collected, as: UTF8.self), upstreamBody)

        let fileURL = LocalModelErrorDiagnosticLog.fileURL(in: storage)
        let values = try fileURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)

        let entries = try readEntries(in: storage)
        XCTAssertEqual(entries.count, 1)
        let entry = try XCTUnwrap(entries.first)
        XCTAssertEqual(entry.flow, "chat")
        XCTAssertEqual(entry.provider, "openrouter")
        XCTAssertEqual(entry.model, "deepseek/deepseek-v4.1-flash")
        XCTAssertEqual(entry.phase, "response_status")
        XCTAssertEqual(entry.httpStatus, 502)
        XCTAssertTrue(entry.errorText.contains("gateway timeout"))
        XCTAssertFalse(entry.errorText.contains(syntheticKey))
        XCTAssertFalse(entry.errorText.contains(syntheticQueryKey))
        XCTAssertFalse(entry.errorText.contains("secret-tok"))

        let rawFile = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertFalse(rawFile.contains(syntheticPrompt))
        XCTAssertFalse(rawFile.contains(syntheticKey))
        XCTAssertFalse(rawFile.contains(syntheticQueryKey))

        let addedAppLog = AppLog.shared.lines.dropFirst(beforeCount).joined(separator: "\n")
        XCTAssertFalse(addedAppLog.contains("gateway timeout"))
        XCTAssertFalse(addedAppLog.contains(syntheticKey))
        XCTAssertFalse(addedAppLog.contains(syntheticPrompt))
    }

    func testTransportTimeoutLogsDomainCodeAndConnectOrHeadersPhase() async throws {
        let isolated = try IsolatedTestStorage(prefix: "poki-model-err-diag")
        defer { try? isolated.tearDown() }
        let storage = isolated.storage
        let stub = StubHTTPClient { _, _ in
            throw URLError(.timedOut)
        }
        let client = LocalModelDiagnosticHTTPClient(
            flow: "chat",
            provider: "openrouter",
            model: "deepseek/deepseek-v4.1-flash",
            apiKey: ["sk", "or", "v1", "synthetic1122"].joined(separator: "-"),
            storage: storage,
            underlying: stub
        )
        let request = URLRequest(url: URL(string: "https://openrouter.ai/api/v1/chat/completions")!)

        do {
            _ = try await client.send(request, timeoutPolicy: .request)
            XCTFail("Expected URLError.timedOut to be rethrown")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut)
        }

        let entries = try readEntries(in: storage)
        XCTAssertEqual(entries.count, 1)
        let entry = try XCTUnwrap(entries.first)
        XCTAssertEqual(entry.phase, "connect_or_headers")
        XCTAssertNil(entry.httpStatus)
        XCTAssertEqual(entry.errorDomain, NSURLErrorDomain)
        XCTAssertEqual(entry.errorCode, URLError.timedOut.rawValue)
        XCTAssertFalse(entry.errorText.isEmpty)
    }

    func testMidStreamFailureLogsStatusAndStreamBodyPhaseWithoutLoggingStreamContent() async throws {
        let isolated = try IsolatedTestStorage(prefix: "poki-model-err-diag")
        defer { try? isolated.tearDown() }
        let storage = isolated.storage
        let privateChunk = "PRIVATE_MODEL_REPLY_CHUNK_NEVER_LOG"
        let stub = StubHTTPClient { _, _ in
            ProviderHTTPResponse(
                statusCode: 200,
                headers: ["content-type": "text/event-stream"],
                body: AsyncThrowingStream { continuation in
                    continuation.yield(Data(privateChunk.utf8))
                    continuation.finish(throwing: URLError(.networkConnectionLost))
                }
            )
        }
        let client = LocalModelDiagnosticHTTPClient(
            flow: "fast_voice",
            provider: "openrouter",
            model: "deepseek/deepseek-v4.1-flash",
            apiKey: nil,
            storage: storage,
            underlying: stub
        )
        let request = URLRequest(url: URL(string: "https://openrouter.ai/api/v1/chat/completions")!)

        let response = try await client.send(request)
        var seenChunks: [String] = []
        do {
            for try await chunk in response.body {
                seenChunks.append(String(decoding: chunk, as: UTF8.self))
            }
            XCTFail("Expected mid-stream URLError.networkConnectionLost")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .networkConnectionLost)
        }
        XCTAssertEqual(seenChunks, [privateChunk])

        let fileURL = LocalModelErrorDiagnosticLog.fileURL(in: storage)
        let rawFile = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertFalse(rawFile.contains(privateChunk))

        let entries = try readEntries(in: storage)
        XCTAssertEqual(entries.count, 1)
        let entry = try XCTUnwrap(entries.first)
        XCTAssertEqual(entry.flow, "fast_voice")
        XCTAssertEqual(entry.phase, "stream_body")
        XCTAssertEqual(entry.httpStatus, 200)
        XCTAssertEqual(entry.errorDomain, NSURLErrorDomain)
        XCTAssertEqual(entry.errorCode, URLError.networkConnectionLost.rawValue)
    }

    func testSuccessful2xxStreamWritesNoDiagnosticFile() async throws {
        let isolated = try IsolatedTestStorage(prefix: "poki-model-err-diag")
        defer { try? isolated.tearDown() }
        let storage = isolated.storage
        let stub = StubHTTPClient { _, _ in
            ProviderHTTPResponse(
                statusCode: 200,
                headers: ["content-type": "text/event-stream"],
                body: Data("data: {\"ok\":true}\n\n".utf8)
            )
        }
        let client = LocalModelDiagnosticHTTPClient(
            flow: "chat",
            provider: "openrouter",
            model: "deepseek/deepseek-v4.1-flash",
            apiKey: nil,
            storage: storage,
            underlying: stub
        )
        let request = URLRequest(url: URL(string: "https://openrouter.ai/api/v1/chat/completions")!)
        let response = try await client.send(request)
        for try await _ in response.body {}

        let fileURL = LocalModelErrorDiagnosticLog.fileURL(in: storage)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

    func testFallbackModelErrorLogsOnceAndSkipsDuplicateAfterTransportFailure() async throws {
        let isolated = try IsolatedTestStorage(prefix: "poki-model-err-diag")
        defer { try? isolated.tearDown() }
        let storage = isolated.storage
        let stub = StubHTTPClient { _, _ in
            ProviderHTTPResponse(
                statusCode: 200,
                headers: ["content-type": "text/event-stream"],
                body: Data("data: {\"error\":\"upstream overloaded\"}\n\n".utf8)
            )
        }
        let fallbackSecret = ["sk", "or", "v1", "secretfallback"].joined(separator: "-")
        let client = LocalModelDiagnosticHTTPClient(
            flow: "chat",
            provider: "openrouter",
            model: "deepseek/deepseek-v4.1-flash",
            apiKey: fallbackSecret,
            storage: storage,
            underlying: stub
        )
        let request = URLRequest(url: URL(string: "https://openrouter.ai/api/v1/chat/completions")!)
        let response = try await client.send(request)
        for try await _ in response.body {}

        client.recordFallbackModelError("Stream error with Bearer \(fallbackSecret)")
        client.recordFallbackModelError("Duplicate should be ignored")

        let entries = try readEntries(in: storage)
        XCTAssertEqual(entries.count, 1)
        let entry = try XCTUnwrap(entries.first)
        XCTAssertEqual(entry.phase, "model_error")
        XCTAssertEqual(entry.httpStatus, 200)
        XCTAssertFalse(entry.errorText.contains(fallbackSecret))
    }
}
