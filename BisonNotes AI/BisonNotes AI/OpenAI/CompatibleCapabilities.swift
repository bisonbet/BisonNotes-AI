import Foundation
import CoreFoundation

struct CompatibleCapabilityProfile: Sendable, Equatable {
    let reasoning: Bool
    let effort: String?
    let contextLimit: Int?
    let outputLimit: Int?
    let source: String
    let useCatalogOptions: Bool
    let supportedEfforts: [String]?
}

enum CompatibleCapabilities {
    private struct Entry: Codable {
        var base: String
        var aliases: [String]
        var reasoning: Bool?
        var effortSupported: Bool?
        var efforts: [String]?
        var context: Int?
        var output: Int?
        var rejectedEffort = false
        var observedReasoning = false
        var observedEffort: String?
        var negative = false
        var checkedAt = Date()
    }
    private static let key = "compatibleCapabilities.cache.v1"
    private static let lock = NSLock()
    private static let ttl: TimeInterval = 7 * 24 * 60 * 60
    private static let limit = 256

    static func ingest(_ data: Data, baseURL: String, preferredModel: String? = nil) {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = root["data"] as? [[String: Any]] else { return }
        lock.lock()
        defer { lock.unlock() }
        var entries = load()
        let normalizedBase = normalize(baseURL)
        for model in models {
            guard let id = (model["id"] as? String) ?? (model["model_group"] as? String), !id.isEmpty else { continue }
            let params = stringSet(model["supported_parameters"] ?? model["supported_openai_params"])
            let top = model["top_provider"] as? [String: Any] ?? [:]
            let info = model["model_info"] as? [String: Any] ?? [:]
            var aliases = [id]
            if let name = info["model_name"] as? String { aliases.append(name) }
            if let name = model["model_name"] as? String { aliases.append(name) }
            let genericReasoning = params.contains("reasoning")
            let normalizedAliases = aliases.map(normalizeModel)
            let oldIndex = entries.firstIndex {
                $0.base == normalizedBase && $0.aliases.contains(where: normalizedAliases.contains)
            }
            var entry = oldIndex.map { entries.remove(at: $0) }
                ?? Entry(base: normalizedBase, aliases: [])
            entry.aliases = Array(Set(entry.aliases + normalizedAliases))
            let efforts = strings(model["supported_reasoning_efforts"]) ?? strings(info["supported_reasoning_efforts"])
                ?? strings(model["reasoning_effort_levels"]) ?? strings(info["reasoning_effort_levels"])
            entry.reasoning = (model["supports_reasoning"] as? Bool)
                ?? (info["supports_reasoning"] as? Bool) ?? entry.reasoning
            if genericReasoning && entry.reasoning == nil { entry.reasoning = true }
            if !params.isEmpty { entry.effortSupported = params.contains("reasoning_effort") }
            if let efforts, !efforts.isEmpty { entry.effortSupported = true }
            entry.efforts = efforts ?? entry.efforts
            entry.context = integer(model["context_length"]) ?? integer(info["max_input_tokens"])
                ?? integer(model["max_input_tokens"]) ?? integer(top["context_length"]) ?? entry.context
            entry.output = integer(model["max_output_tokens"]) ?? integer(info["max_output_tokens"])
                ?? integer(top["max_output_tokens"]) ?? entry.output
            entry.negative = false
            entry.checkedAt = Date()
            entries.append(entry)
        }
        let preferredAlias = preferredModel.map(normalizeModel)
        if let preferredAlias,
           let preferredIndex = entries.lastIndex(where: {
               $0.base == normalizedBase && $0.aliases.contains(preferredAlias)
           }) {
            let preferredEntry = entries.remove(at: preferredIndex)
            entries = Array(entries.suffix(limit - 1))
            entries.append(preferredEntry)
        } else {
            entries = Array(entries.suffix(limit))
        }
        save(entries)
    }

    static func observe(model: String, baseURL: String, reasoningTokens: Int?, effort: String?) {
        mutate(model: model, baseURL: baseURL) { entry in
            if (reasoningTokens ?? 0) > 0 {
                entry.observedReasoning = true
            }
            if let effort, !effort.isEmpty {
                entry.observedEffort = effort
            }
        }
    }
    static func rejectEffort(model: String, baseURL: String) {
        mutate(model: model, baseURL: baseURL) { $0.rejectedEffort = true }
    }
    static func markChecked(model: String, baseURL: String) {
        mutate(model: model, baseURL: baseURL) { entry in
            guard entry.reasoning == nil && entry.effortSupported == nil else { return }
            entry.negative = true
            entry.checkedAt = Date()
        }
    }
    static func needsRefresh(model: String, baseURL: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = find(model, baseURL, load()) else { return true }
        return Date().timeIntervalSince(entry.checkedAt) > ttl
    }

    static func resolve(model: String, baseURL: String) -> CompatibleCapabilityProfile {
        lock.lock()
        let entry = find(model, baseURL, load())
        lock.unlock()
        let override = SummaryThinkingModelCatalog.compatibleEffortOverride(modelName: model, baseURL: baseURL)
        let catalog = SummaryThinkingModelCatalog.profile(modelName: model, engine: .openAICompatible, baseURL: baseURL)
        let catalogReasoning = SummaryThinkingModelCatalog.emitsReasoningTokens(
            modelName: model, engine: .openAICompatible, baseURL: baseURL
        )
        let manualEffort = override.flatMap { value in
            value == "auto" || value == "provider-default" ? nil : value
        }
        let hasExplicitNoReasoning = entry?.reasoning == false
        let hasLearnedReasoning = entry?.observedReasoning == true || entry?.observedEffort != nil
        let providerReasons = entry?.reasoning ?? (entry?.effortSupported == true ? true : nil)
        let reasoning = manualEffort != nil || (providerReasons ?? (hasLearnedReasoning || catalogReasoning))
        let useCatalog = manualEffort == nil
            && !hasExplicitNoReasoning
            && entry?.effortSupported != true
            && entry?.rejectedEffort != true
            && entry?.observedEffort == nil
        let effort = resolveEffort(
            entry: entry, model: model, baseURL: baseURL, manualEffort: manualEffort, override: override
        )
        let source = capabilitySource(
            entry: entry, override: override, catalogAvailable: catalogReasoning || catalog.support != .unsupported
        )
        return CompatibleCapabilityProfile(reasoning: reasoning, effort: effort,
            contextLimit: entry?.context, outputLimit: entry?.output,
            source: source, useCatalogOptions: useCatalog,
            supportedEfforts: entry?.efforts)
    }

    private static func resolveEffort(
        entry: Entry?, model: String, baseURL: String, manualEffort: String?, override: String?
    ) -> String? {
        if let manualEffort {
            return manualEffort
        } else if entry?.reasoning == false || override == "provider-default"
                    || entry?.rejectedEffort == true || entry?.effortSupported == false {
            return nil
        } else if entry?.effortSupported == true {
            let options = entry?.efforts ?? []
            if options.contains("low") {
                return "low"
            } else if options.contains("minimal") {
                return "minimal"
            } else {
                return options.first ?? "low"
            }
        } else if let observedEffort = entry?.observedEffort {
            return observedEffort
        } else if entry?.effortSupported == nil {
            return SummaryThinkingModelCatalog.requestOptions(
                modelName: model, engine: .openAICompatible, baseURL: baseURL
            ).reasoningEffort
        } else {
            return nil
        }
    }

    private static func capabilitySource(entry: Entry?, override: String?, catalogAvailable: Bool) -> String {
        if let override, override != "auto" {
            return "User override"
        } else if entry?.reasoning != nil || entry?.effortSupported != nil
                    || entry?.context != nil || entry?.output != nil {
            return "Provider"
        } else if entry?.observedReasoning == true || entry?.observedEffort != nil || entry?.rejectedEffort == true {
            return "Learned"
        } else if catalogAvailable {
            return "Catalog"
        } else {
            return "Unknown"
        }
    }

    private static func mutate(model: String, baseURL: String, _ body: (inout Entry) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        var entries = load()
        let normalizedBase = normalize(baseURL)
        let normalizedModel = normalizeModel(model)
        if let index = entries.firstIndex(where: {
            $0.base == normalizedBase && $0.aliases.contains(normalizedModel)
        }) {
            body(&entries[index])
        } else {
            var entry = Entry(base: normalizedBase, aliases: [normalizedModel])
            body(&entry)
            entries.append(entry)
        }
        save(Array(entries.suffix(limit)))
    }
    private static func find(_ model: String, _ base: String, _ entries: [Entry]) -> Entry? {
        let normalizedBase = normalize(base)
        let normalizedModel = normalizeModel(model)
        return entries.last { entry in
            entry.base == normalizedBase
                && entry.aliases.contains(normalizedModel)
                && Date().timeIntervalSince(entry.checkedAt) <= (entry.negative ? 15 * 60 : ttl)
        }
    }
    private static func load() -> [Entry] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let entries = try? JSONDecoder().decode([Entry].self, from: data) else {
            return []
        }
        return entries.filter { Date().timeIntervalSince($0.checkedAt) <= ($0.negative ? 15 * 60 : ttl) }
    }
    private static func save(_ entries: [Entry]) {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }
    private static func normalize(_ value: String) -> String {
        guard var components = URLComponents(string: value.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return value
        }
        components.user = nil
        components.password = nil
        components.query = nil
        components.fragment = nil
        components.host = components.host?.lowercased()
        return (components.string ?? value).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }
    private static func normalizeModel(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite,
              number.doubleValue.rounded(.towardZero) == number.doubleValue,
              number.intValue > 0,
              number.intValue <= 100_000_000 else { return nil }
        return number.intValue
    }
    private static func stringSet(_ value: Any?) -> Set<String> {
        Set((value as? [String] ?? []).map { $0.lowercased() })
    }
    private static func strings(_ value: Any?) -> [String]? {
        (value as? [String]).flatMap { $0.isEmpty ? nil : $0 }
    }
}
