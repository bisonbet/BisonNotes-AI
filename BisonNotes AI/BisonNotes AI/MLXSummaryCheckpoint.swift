import CryptoKit
import Foundation

/// Only completed responses stripped of reasoning are cached. Job IDs isolate different recordings
/// and the digest prevents mixing prompts, model revisions or edited transcripts.
struct MLXSummaryCheckpoint {
    private struct Snapshot: Codable {
        let fingerprint: Data
        var parts: [String]
    }

    private let url: URL
    private var snapshot: Snapshot
    var parts: [String] { snapshot.parts }

    private static var directory: URL {
        URL.applicationSupportDirectory.appendingPathComponent("MLXSummaryParts", isDirectory: true)
    }

    init(
        jobID: UUID, model: String, instructions: String, prompts: [String],
        stage: String = "parts", directory: URL? = nil
    ) throws {
        let folder = directory ?? Self.directory
        url = folder.appendingPathComponent(jobID.uuidString).appendingPathComponent(stage)
        let key = try JSONEncoder().encode([model, instructions] + prompts)
        let digest = Data(SHA256.hash(data: key))
        if let data = try? Data(contentsOf: url),
           let saved = try? JSONDecoder().decode(Snapshot.self, from: data),
           saved.fingerprint == digest, saved.parts.count <= prompts.count {
            snapshot = saved
        } else {
            snapshot = Snapshot(fingerprint: digest, parts: [])
        }
    }

    mutating func append(_ part: String) throws {
        snapshot.parts.append(part)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var folder = url.deletingLastPathComponent()
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        let data = try JSONEncoder().encode(snapshot)
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: .atomic)
        #endif
    }

    static func remove(_ id: UUID) {
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(id.uuidString))
        let legacy = URL.cachesDirectory.appendingPathComponent("MLXSummaryParts").appendingPathComponent(id.uuidString)
        try? FileManager.default.removeItem(at: legacy)
    }
}
