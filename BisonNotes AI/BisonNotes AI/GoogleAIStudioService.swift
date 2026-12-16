//
//  GoogleAIStudioService.swift
//  Audio Journal
//
//  Service for Google AI Studio (Gemini) API integration
//

import Foundation
import os.log

enum GoogleAIStudioModels {
    static let storageKey = "googleAIStudioModel"
    static let defaultID = "gemini-4-hydrogen"
    static let availableIDs = [defaultID, "gemini-3.5-flash-lite"]

    static func resolvedID(_ saved: String?) -> String {
        switch saved {
        case nil, "gemini-3-flash-preview", "gemini-3.7-flash":
            return defaultID
        case "gemini-3.1-flash-lite-preview":
            return "gemini-3.5-flash-lite"
        case let saved?:
            return saved
        }
    }

    static func currentID(in defaults: UserDefaults = .standard) -> String {
        resolvedID(defaults.string(forKey: storageKey))
    }

    static func migrateSavedSelection(in defaults: UserDefaults = .standard) {
        guard let saved = defaults.string(forKey: storageKey) else { return }
        let model = resolvedID(saved)
        if model != saved {
            defaults.set(model, forKey: storageKey)
        }
    }

    static func supportsTemperature(_ model: String) -> Bool {
        resolvedID(model) != defaultID
    }
}

// MARK: - Google AI Studio Service

actor GoogleAIStudioService {
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.bisonnotes.app", category: "GoogleAIStudio")

    private let baseURL = "https://generativelanguage.googleapis.com/v1beta"

    struct Configuration: Sendable {
        let selectedModel: String
        let temperature: Double?
        let maxTokens: Int
        let enabled: Bool
        let apiKey: String

        /// Gemini spends part of `maxOutputTokens` on its thinking pass, so a
        /// budget sized for the answer alone comes back cut off mid-JSON.
        var outputTokenBudget: Int {
            SummaryThinkingModelCatalog.completionTokenBudget(
                configured: maxTokens,
                modelName: selectedModel,
                engine: .googleAIStudio
            )
        }
    }

    private func configuration() -> Configuration {
        let model = GoogleAIStudioModels.currentID()
        let temperature = UserDefaults.standard.object(forKey: "googleAIStudioTemperature") == nil
            ? 0.1
            : UserDefaults.standard.double(forKey: "googleAIStudioTemperature")

        return Configuration(
            selectedModel: model,
            temperature: GoogleAIStudioModels.supportsTemperature(model) ? temperature : nil,
            maxTokens: UserDefaults.standard.integer(forKey: "googleAIStudioMaxTokens") > 0
                ? UserDefaults.standard.integer(forKey: "googleAIStudioMaxTokens")
                : 8192,
            enabled: UserDefaults.standard.bool(forKey: "enableGoogleAIStudio"),
            apiKey: KeychainSecretStore.shared.string(forKey: KeychainSecretStore.googleAIStudioAPIKey) ?? ""
        )
    }

    private func thinkingOptions(for modelName: String) -> SummaryThinkingRequestOptions {
        SummaryThinkingModelCatalog.requestOptions(
            modelName: modelName,
            engine: .googleAIStudio
        )
    }

    private func geminiThinkingConfig(for modelName: String) -> ThinkingConfig? {
        let options = thinkingOptions(for: modelName)
        guard options.thinkingLevel != nil || options.thinkingBudget != nil else {
            return nil
        }
        return ThinkingConfig(
            thinkingLevel: options.thinkingLevel,
            thinkingBudget: options.thinkingBudget
        )
    }

    // MARK: - API Response Models

    struct GeminiRequest: Codable, Sendable {
        let contents: [Content]
        let generationConfig: GenerationConfig
    }

    struct Content: Codable, Sendable {
        let parts: [Part]
    }

    struct Part: Codable, Sendable {
        let text: String
        let thought: Bool?

        init(text: String, thought: Bool? = nil) {
            self.text = text
            self.thought = thought
        }
    }

    struct GenerationConfig: Codable, Sendable {
        let responseMimeType: String
        let responseSchema: Schema?
        let temperature: Double?
        let maxOutputTokens: Int?
        let thinkingConfig: ThinkingConfig?
    }

    struct ThinkingConfig: Codable, Sendable {
        let thinkingLevel: String?
        let thinkingBudget: Int?
    }

    struct Schema: Codable, Sendable {
        let type: String
        let properties: [String: SchemaProperty]
        let required: [String]
        let propertyOrdering: [String]
    }

    struct SchemaProperty: Codable, Sendable {
        let type: String
        let description: String?
        let maxItems: Int?

        init(type: String, description: String? = nil, maxItems: Int? = nil) {
            self.type = type
            self.description = description
            self.maxItems = maxItems
        }
    }

    struct GeminiResponse: Codable, Sendable {
        let candidates: [Candidate]
    }

    struct Candidate: Codable, Sendable {
        let content: Content
        let finishReason: String?

        /// Gemini stopped at `maxOutputTokens` rather than at the end of its
        /// answer, so the JSON payload is cut off part-way through.
        var wasTruncatedByTokenLimit: Bool {
            finishReason == "MAX_TOKENS"
        }
    }

    struct SummaryResponse: Codable, Sendable {
        let summary: String
        let tasks: [String]
        let reminders: [String]
        let titles: [String]
        let contentType: String
    }

    // MARK: - Initialization

    init() {
        // Ensure enableGoogleAIStudio has a default value in UserDefaults
        if UserDefaults.standard.object(forKey: "enableGoogleAIStudio") == nil {
            UserDefaults.standard.set(false, forKey: "enableGoogleAIStudio")
            logger.info("GoogleAIStudioService: Initialized enableGoogleAIStudio to false in UserDefaults")
        }
    }

    // MARK: - Configuration

    func updateConfiguration() {
        let configuration = configuration()
        logger.info("GoogleAIStudioService: Updating configuration")
        logger.info("API Key: \(configuration.apiKey.isEmpty ? "Not set" : "Set")")
        logger.info("Model: \(configuration.selectedModel)")
        if let temperature = configuration.temperature {
            logger.info("Temperature: \(temperature)")
        }
        logger.info("Max Tokens: \(configuration.maxTokens)")
        logger.info("Enabled: \(configuration.enabled)")
    }

    // MARK: - Connection Testing

    func testConnection() async -> Bool {
        guard !configuration().apiKey.isEmpty else {
            logger.error("GoogleAIStudioService: API key not set")
            return false
        }

        do {
            let testPrompt = "Hello, this is a test message. Please respond with 'Test successful'."
            let response = try await generateContent(prompt: testPrompt, useStructuredOutput: false)
            let success = response.contains("Test successful") || response.contains("test successful")
            logger.info("GoogleAIStudioService: Connection test \(success ? "successful" : "failed")")
            return success
        } catch {
            logger.error("GoogleAIStudioService: Connection test failed - \(error)")
            return false
        }
    }

    // MARK: - Content Generation

    func generateContent(prompt: String, useStructuredOutput: Bool = true) async throws -> String {
        let configuration = configuration()
        guard !configuration.apiKey.isEmpty else {
            throw SummarizationError.aiServiceUnavailable(service: "Google AI Studio")
        }

        let url = URL(string: "\(baseURL)/models/\(configuration.selectedModel):generateContent")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(configuration.apiKey, forHTTPHeaderField: "x-goog-api-key")

        // Create a URLSession with timeout configuration
        let config = URLSessionConfiguration.default
        let timeout = SummarizationTimeouts.current()
        config.timeoutIntervalForRequest = timeout
        // Allow extra time for larger responses to fully download when the request succeeds near the timeout threshold.
        config.timeoutIntervalForResource = timeout * 2
        // The API key rides in the `x-goog-api-key` header, so a redirect must
        // be held to the same endpoint policy as every other AI service's.
        let session = URLSession(configuration: config, delegate: EndpointRedirectGuard.shared, delegateQueue: nil)

        var attemptedBudget = configuration.outputTokenBudget
        request.httpBody = try createRequestBody(
            prompt: prompt,
            configuration: configuration,
            useStructuredOutput: useStructuredOutput
        )
        var data = try await performRequest(request, using: session)

        if let grownBudget = retryOutputTokenBudget(
            after: attemptedBudget,
            response: data,
            modelName: configuration.selectedModel
        ) {
            logger.error(
                "Google AI Studio stopped at the \(attemptedBudget)-token output limit; retrying once with \(grownBudget)"
            )
            attemptedBudget = grownBudget
            request.httpBody = try createRequestBody(
                prompt: prompt,
                configuration: configuration,
                useStructuredOutput: useStructuredOutput,
                maxOutputTokens: attemptedBudget
            )
            data = try await performRequest(request, using: session)
        }

        guard !responseWasTruncated(data) else {
            throw SummarizationError.responseTruncated(
                service: "Google AI Studio (\(configuration.selectedModel))",
                tokenLimit: attemptedBudget,
                reasoningTokens: nil
            )
        }

        if useStructuredOutput {
            return try parseStructuredResponse(data: data)
        } else {
            return try parseSimpleResponse(data: data)
        }
    }

    // MARK: - Request Creation

    func createRequestBody(
        prompt: String,
        configuration: Configuration,
        useStructuredOutput: Bool,
        maxOutputTokens: Int? = nil
    ) throws -> Data {
        let maxOutputTokens = maxOutputTokens ?? configuration.outputTokenBudget
        if useStructuredOutput {
            return try createStructuredRequest(
                prompt: prompt,
                configuration: configuration,
                maxOutputTokens: maxOutputTokens
            )
        }
        return try createSimpleRequest(
            prompt: prompt,
            configuration: configuration,
            maxOutputTokens: maxOutputTokens
        )
    }

    private func performRequest(_ request: URLRequest, using session: URLSession) async throws -> Data {
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            if (error as? URLError)?.code == .timedOut {
                throw SummarizationError.processingTimeout
            }
            throw error
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw SummarizationError.networkError(
                underlying: NSError(
                    domain: "GoogleAIStudio",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "Invalid response"]
                )
            )
        }

        if httpResponse.statusCode != 200 {
            let errorMessage = String(data: data, encoding: .utf8) ?? "Unknown error"
            logger.error("GoogleAIStudioService: API error - \(httpResponse.statusCode): \(errorMessage)")
            throw SummarizationError.networkError(
                underlying: NSError(
                    domain: "GoogleAIStudio",
                    code: httpResponse.statusCode,
                    userInfo: [NSLocalizedDescriptionKey: "HTTP \(httpResponse.statusCode): \(errorMessage)"]
                )
            )
        }

        return data
    }

    func retryOutputTokenBudget(after attemptedBudget: Int, response: Data, modelName: String) -> Int? {
        let ceiling = SummaryThinkingModelCatalog.googleAIStudioCompletionTokenCeiling(for: modelName)
        guard attemptedBudget < ceiling, responseWasTruncated(response) else { return nil }
        return min(attemptedBudget * 2, ceiling)
    }

    private func responseWasTruncated(_ data: Data) -> Bool {
        guard let response = try? JSONDecoder().decode(GeminiResponse.self, from: data),
              let candidate = response.candidates.first else {
            return false
        }
        return candidate.wasTruncatedByTokenLimit
    }

    private func createStructuredRequest(
        prompt: String,
        configuration: Configuration,
        maxOutputTokens: Int
    ) throws -> Data {
        // Create schema manually as JSON to avoid recursive struct issues
        let schemaDict: [String: Any] = [
            "type": "object",
            "properties": [
                "summary": [
                    "type": "string",
                    "description": SummaryPromptComposer.current.schemaSummaryDescription
                ],
                "tasks": [
                    "type": "array",
                    "description": "Extracted actionable tasks",
                    "items": [
                        "type": "string"
                    ],
                    "maxItems": 10
                ],
                "reminders": [
                    "type": "array",
                    "description": "Extracted reminders and time-sensitive items",
                    "items": [
                        "type": "string"
                    ],
                    "maxItems": 10
                ],
                "titles": [
                    "type": "array",
                    "description": "Suggested titles for the content",
                    "items": [
                        "type": "string"
                    ],
                    "maxItems": 5
                ],
                "contentType": [
                    "type": "string",
                    "description": "Classification of content type (meeting, interview, lecture, etc.)"
                ]
            ],
            "required": ["summary", "tasks", "reminders", "titles", "contentType"],
            "propertyOrdering": ["summary", "tasks", "reminders", "titles", "contentType"]
        ]

        // Create a custom GenerationConfig that accepts JSON data.
        var generationConfig: [String: Any] = [
            "responseMimeType": "application/json",
            "responseSchema": schemaDict,
            "maxOutputTokens": maxOutputTokens
        ]
        if let temperature = configuration.temperature {
            generationConfig["temperature"] = temperature
        }
        if let thinkingConfig = geminiThinkingConfig(for: configuration.selectedModel) {
            var thinkingConfigDict: [String: Any] = [:]
            if let thinkingLevel = thinkingConfig.thinkingLevel {
                thinkingConfigDict["thinkingLevel"] = thinkingLevel
            }
            if let thinkingBudget = thinkingConfig.thinkingBudget {
                thinkingConfigDict["thinkingBudget"] = thinkingBudget
            }
            generationConfig["thinkingConfig"] = thinkingConfigDict
        }

        let requestDict: [String: Any] = [
            "contents": [
                [
                    "parts": [
                        [
                            "text": createStructuredPrompt(prompt)
                        ]
                    ]
                ]
            ],
            "generationConfig": generationConfig
        ]

        return try JSONSerialization.data(withJSONObject: requestDict)
    }

    private func createSimpleRequest(
        prompt: String,
        configuration: Configuration,
        maxOutputTokens: Int
    ) throws -> Data {
        let request = GeminiRequest(
            contents: [Content(parts: [Part(text: prompt)])],
            generationConfig: GenerationConfig(
                responseMimeType: "text/plain",
                responseSchema: configuration.selectedModel == GoogleAIStudioModels.defaultID
                    ? nil
                    : Schema(type: "STRING", properties: [:], required: [], propertyOrdering: []),
                temperature: configuration.temperature,
                maxOutputTokens: maxOutputTokens,
                thinkingConfig: geminiThinkingConfig(for: configuration.selectedModel)
            )
        )

        return try JSONEncoder().encode(request)
    }

    private func createStructuredPrompt(_ text: String) -> String {
        let summaryPrompt = SummaryPromptComposer.current
        let detailInstructions = summaryPrompt.detailInstructions()
        // A custom prompt owns the summary's structure, so it skips the outline.
        let formatting = summaryPrompt.summaryFormatting(
            """
               - Use **bold** for key points and important information
               - Use *italic* for emphasis
               - Use ## headers for main sections
               - Use ### subheaders for subsections
               - Use • bullet points for lists
               - Use 1. numbered lists for sequential items
               - Use > blockquotes for important quotes or statements
            """,
            customReplacement: "   - \(SummaryPromptComposer.customFormatInstruction)"
        )

        return """
        Analyze the following text and extract key information in a structured format:

        \(text)

        Please provide:
        1. A summary\(summaryPrompt.summaryFormatting(" using proper Markdown formatting")) at the selected detail level:
           \(detailInstructions)
        \(formatting)
           - Include only information supported by the source text

        2. Personal and relevant actionable tasks — extract ONLY if the speaker mentions THEIR OWN action items:
           - "I need to call John" → YES
           - "The government might shut down" → NO (not a personal task)
           - "We should analyze this data" → YES if it's an assignment, NO if general commentary
           - "Remember to buy groceries" → YES
           - Do NOT create meta-tasks like "summarize the content"
           - Avoid tasks related to national news, public figures, celebrities, or world events
           - If NO personal action items are mentioned, return an empty array

        3. Personal and relevant reminders — extract ONLY personal time-sensitive items:
           - "Meeting tomorrow at 3pm" → YES
           - "Election day is coming" → NO (not personal)
           - "Doctor appointment next Tuesday" → YES
           - Avoid reminders about news events, public happenings, or general world events
           - If NO personal time-sensitive items are mentioned, return an empty array

        4. Suggested titles (40-60 characters, 4-6 words each) that capture the main topic or theme:
           - Use Title Case, never end with punctuation
           - Be specific and descriptive — avoid generic titles like "Meeting Recording"

        5. The content type classification (meeting, personal, technical, or general)

        Format your response as a JSON object with the following structure:
        {
          "summary": "\(SummaryPromptComposer.current.schemaSummaryDescription)",
          "tasks": ["personal task1", "personal task2"],
          "reminders": ["personal reminder1", "personal reminder2"],
          "titles": ["title1", "title2", "title3"],
          "contentType": "content type"
        }

        IMPORTANT:
        - Return ONLY personal, relevant content for tasks and reminders
        - If no personal tasks exist, use an empty array: "tasks": []
        - If no personal reminders exist, use an empty array: "reminders": []
        \(SummaryPromptComposer.current.structuredModifier)
        """
    }

    // MARK: - Response Parsing

    private func parseStructuredResponse(data: Data) throws -> String {
        let response = try JSONDecoder().decode(GeminiResponse.self, from: data)

        guard let candidate = response.candidates.first,
              let textPart = candidate.content.parts.last(where: { $0.thought != true }) else {
            throw SummarizationError.processingFailed(reason: "No response content")
        }

        let cleanedText = SummaryThinkingResponseCleaner.stripDelimitedThinking(from: textPart.text)
        logger.info("GoogleAIStudioService: Raw response length: \(cleanedText.count) characters")

        // Try to parse as JSON first
        if let jsonData = cleanedText.data(using: .utf8) {
            do {
                let summaryResponse = try JSONDecoder().decode(SummaryResponse.self, from: jsonData)
                logger.info("GoogleAIStudioService: Successfully parsed JSON response")
                return formatStructuredResponse(summaryResponse)
            } catch {
                logger.warning("GoogleAIStudioService: Failed to parse JSON response: \(error)")
                logger.warning("GoogleAIStudioService: Raw response length: \(cleanedText.count) chars, starts with valid JSON: \(cleanedText.hasPrefix("{"))")

                // Prefer the provider's own signal; fall back to the shape of
                // the payload for responses that omit a finish reason.
                if candidate.wasTruncatedByTokenLimit
                    || (cleanedText.contains("\"summary\"") && !cleanedText.hasSuffix("}")) {
                    logger.error("GoogleAIStudioService: Response appears to be truncated")

                    // Try to extract partial information from truncated JSON
                    if let partialResponse = extractPartialResponse(from: cleanedText) {
                        logger.info("GoogleAIStudioService: Successfully extracted partial response")
                        return formatStructuredResponse(partialResponse)
                    }

                    throw SummarizationError.responseTruncated(
                        service: "Google AI Studio (\(configuration().selectedModel))",
                        tokenLimit: configuration().outputTokenBudget,
                        reasoningTokens: nil
                    )
                }

                return cleanedText
            }
        }

        return cleanedText
    }

    private func parseSimpleResponse(data: Data) throws -> String {
        let response = try JSONDecoder().decode(GeminiResponse.self, from: data)

        guard let candidate = response.candidates.first,
              let textPart = candidate.content.parts.last(where: { $0.thought != true }) else {
            throw SummarizationError.processingFailed(reason: "No response content")
        }

        return SummaryThinkingResponseCleaner.stripDelimitedThinking(from: textPart.text)
    }

    private func formatStructuredResponse(_ response: SummaryResponse) -> String {
        var formatted = "SUMMARY:\n\(response.summary)\n\n"

        if !response.tasks.isEmpty {
            formatted += "TASKS:\n"
            for task in response.tasks {
                formatted += "• \(task)\n"
            }
            formatted += "\n"
        }

        if !response.reminders.isEmpty {
            formatted += "REMINDERS:\n"
            for reminder in response.reminders {
                formatted += "• \(reminder)\n"
            }
            formatted += "\n"
        }

        if !response.titles.isEmpty {
            formatted += "SUGGESTED TITLES:\n"
            for title in response.titles {
                formatted += "• \(title)\n"
            }
            formatted += "\n"
        }

        formatted += "CONTENT TYPE: \(response.contentType)"

        return formatted
    }

    // MARK: - Partial Response Extraction

    private func extractPartialResponse(from truncatedJSON: String) -> SummaryResponse? {
        logger.info("GoogleAIStudioService: Attempting to extract partial response from truncated JSON")

        // Try to find and extract the summary field
        var summary = ""
        var tasks: [String] = []
        var reminders: [String] = []
        var titles: [String] = []
        var contentType = "general"

        // Extract summary using regex
        if let summaryMatch = truncatedJSON.range(of: "\"summary\":\\s*\"([^\"]*)\"", options: .regularExpression) {
            let summaryStart = truncatedJSON.index(summaryMatch.lowerBound, offsetBy: 11) // Skip "summary":"
            let summaryEnd = truncatedJSON.index(summaryStart, offsetBy: 1) // Skip the opening quote
            if let closingQuote = truncatedJSON[summaryEnd...].firstIndex(of: "\"") {
                summary = String(truncatedJSON[summaryEnd..<closingQuote])
            }
        }

        // Extract tasks using regex
        if let tasksMatch = truncatedJSON.range(of: "\"tasks\":\\s*\\[([^\\]]*)\\]", options: .regularExpression) {
            let tasksContent = String(truncatedJSON[tasksMatch])
            tasks = extractArrayItems(from: tasksContent)
        }

        // Extract reminders using regex
        if let remindersMatch = truncatedJSON.range(of: "\"reminders\":\\s*\\[([^\\]]*)\\]", options: .regularExpression) {
            let remindersContent = String(truncatedJSON[remindersMatch])
            reminders = extractArrayItems(from: remindersContent)
        }

        // Extract titles using regex
        if let titlesMatch = truncatedJSON.range(of: "\"titles\":\\s*\\[([^\\]]*)\\]", options: .regularExpression) {
            let titlesContent = String(truncatedJSON[titlesMatch])
            titles = extractArrayItems(from: titlesContent)
        }

        // Extract content type using regex
        if let contentTypeMatch = truncatedJSON.range(of: "\"contentType\":\\s*\"([^\"]*)\"", options: .regularExpression) {
            let contentTypeStart = truncatedJSON.index(contentTypeMatch.lowerBound, offsetBy: 14) // Skip "contentType":"
            let contentTypeEnd = truncatedJSON.index(contentTypeStart, offsetBy: 1) // Skip the opening quote
            if let closingQuote = truncatedJSON[contentTypeEnd...].firstIndex(of: "\"") {
                contentType = String(truncatedJSON[contentTypeEnd..<closingQuote])
            }
        }

        // Only return if we have at least a summary
        if !summary.isEmpty {
            logger.info("GoogleAIStudioService: Extracted partial response - Summary: \(summary.count) chars, Tasks: \(tasks.count), Reminders: \(reminders.count), Titles: \(titles.count)")
            return SummaryResponse(
                summary: summary,
                tasks: tasks,
                reminders: reminders,
                titles: titles,
                contentType: contentType
            )
        }

        return nil
    }

    private func extractArrayItems(from arrayString: String) -> [String] {
        var items: [String] = []

        // Find all quoted strings in the array
        let pattern = "\"([^\"]*)\""
        let regex = try? NSRegularExpression(pattern: pattern)

        if let matches = regex?.matches(in: arrayString, range: NSRange(arrayString.startIndex..., in: arrayString)) {
            for match in matches {
                if let range = Range(match.range(at: 1), in: arrayString) {
                    let item = String(arrayString[range])
                    if !item.isEmpty {
                        items.append(item)
                    }
                }
            }
        }

        return items
    }

    // MARK: - Title Extraction

    func extractTitles(from text: String) async throws -> [TitleItem] {
        AppLog.shared.networking("GoogleAIStudioService: Starting title extraction")

        let prompt = """
        Analyze the following transcript and extract 4 high-quality titles or headlines. Focus on:
        - Main topics or themes discussed
        - Key decisions or outcomes
        - Important events or milestones
        - Central questions or problems addressed

        **Return the results in this exact JSON format (no markdown, just pure JSON):**
        {
          "titles": [
            {
              "text": "title text",
              "category": "Meeting|Personal|Technical|General",
              "confidence": 0.85
            }
          ]
        }

        Requirements:
        - Generate exactly 4 titles with 85% or higher confidence
        - Each title should be 40-60 characters and 4-6 words
        - Focus on the most important and specific topics
        - Avoid generic or vague titles
        - If no suitable titles are found, return empty array

        Transcript:
        \(text)
        """

        do {
            let response = try await generateContent(prompt: prompt, useStructuredOutput: false)
            return try parseTitlesFromJSON(response)
        } catch {
            AppLog.shared.networking("GoogleAIStudioService: Title extraction failed: \(error)", level: .error)
            throw SummarizationError.aiServiceUnavailable(service: "Google AI Studio title extraction failed: \(error.localizedDescription)")
        }
    }

    private func parseTitlesFromJSON(_ jsonString: String) throws -> [TitleItem] {
        let cleanedJSON = extractJSONFromResponse(jsonString)

        guard let data = cleanedJSON.data(using: .utf8) else {
            throw SummarizationError.aiServiceUnavailable(service: "Invalid JSON data")
        }

        struct TitleResponse: Codable {
            let text: String
            let category: String?
            let confidence: Double?
        }

        struct TitlesResponse: Codable {
            let titles: [TitleResponse]
        }

        do {
            let response = try JSONDecoder().decode(TitlesResponse.self, from: data)

            return response.titles.map { titleResponse in
                let category = TitleItem.TitleCategory(rawValue: titleResponse.category?.lowercased() ?? "general") ?? .general
                return TitleItem(
                    text: titleResponse.text,
                    confidence: titleResponse.confidence ?? 0.8,
                    category: category
                )
            }
        } catch {
            // Try parsing as a simple array
            do {
                let titles = try JSONDecoder().decode([TitleResponse].self, from: data)
                return titles.map { titleResponse in
                    let category = TitleItem.TitleCategory(rawValue: titleResponse.category?.lowercased() ?? "general") ?? .general
                    return TitleItem(
                        text: titleResponse.text,
                        confidence: titleResponse.confidence ?? 0.8,
                        category: category
                    )
                }
            } catch {
                throw SummarizationError.aiServiceUnavailable(service: "Failed to parse titles JSON: \(error.localizedDescription)")
            }
        }
    }

    private func extractJSONFromResponse(_ response: String) -> String {
        // Remove markdown code blocks if present
        var cleaned = response

        if cleaned.contains("```json") {
            if let start = cleaned.range(of: "```json") {
                cleaned = String(cleaned[start.upperBound...])
            }
            if let end = cleaned.range(of: "```") {
                cleaned = String(cleaned[..<end.lowerBound])
            }
        } else if cleaned.contains("```") {
            if let start = cleaned.range(of: "```") {
                cleaned = String(cleaned[start.upperBound...])
            }
            if let end = cleaned.range(of: "```") {
                cleaned = String(cleaned[..<end.lowerBound])
            }
        }

        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Model Loading

    func loadAvailableModels() async throws -> [String] {
        GoogleAIStudioModels.availableIDs
    }
}
