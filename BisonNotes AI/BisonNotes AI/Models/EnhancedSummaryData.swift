import Foundation

// MARK: - Content Type

enum ContentType: String, CaseIterable, Codable, Sendable {
    case meeting = "Meeting"
    case personalJournal = "Personal Journal"
    case technical = "Technical"
    case general = "General"

    var description: String {
        switch self {
        case .meeting:
            return "Meeting or conversation with multiple participants"
        case .personalJournal:
            return "Personal thoughts, experiences, and reflections"
        case .technical:
            return "Technical discussions, documentation, or instructions"
        case .general:
            return "General content that doesn't fit other categories"
        }
    }
}

// MARK: - Task Item

struct TaskItem: Codable, Identifiable, Equatable, Hashable, Sendable {
    let id: UUID
    let text: String
    let priority: Priority
    let timeReference: String?
    let category: TaskCategory
    let confidence: Double

    init(text: String, priority: Priority = .medium, timeReference: String? = nil, category: TaskCategory = .general, confidence: Double = 0.5) {
        self.id = UUID()
        self.text = text
        self.priority = priority
        self.timeReference = timeReference
        self.category = category
        self.confidence = confidence
    }

    enum Priority: String, CaseIterable, Codable, Sendable {
        case high = "High"
        case medium = "Medium"
        case low = "Low"

        var color: String {
            switch self {
            case .high: return "red"
            case .medium: return "orange"
            case .low: return "green"
            }
        }

        var sortOrder: Int {
            switch self {
            case .high: return 0
            case .medium: return 1
            case .low: return 2
            }
        }
    }

    enum TaskCategory: String, CaseIterable, Codable, Sendable {
        case call = "Call"
        case meeting = "Meeting"
        case purchase = "Purchase"
        case research = "Research"
        case email = "Email"
        case travel = "Travel"
        case health = "Health"
        case general = "General"

        var icon: String {
            switch self {
            case .call: return "phone"
            case .meeting: return "calendar"
            case .purchase: return "cart"
            case .research: return "magnifyingglass"
            case .email: return "envelope"
            case .travel: return "airplane"
            case .health: return "heart"
            case .general: return "checkmark.circle"
            }
        }
    }

    var displayText: String {
        if let timeRef = timeReference {
            return "\(text) (\(timeRef))"
        }
        return text
    }
}

// MARK: - Reminder Item

struct ReminderItem: Codable, Identifiable, Equatable, Hashable, Sendable {
    let id: UUID
    let text: String
    let timeReference: TimeReference
    let urgency: Urgency
    let confidence: Double

    init(text: String, timeReference: TimeReference, urgency: Urgency = .later, confidence: Double = 0.5) {
        self.id = UUID()
        self.text = text
        self.timeReference = timeReference
        self.urgency = urgency
        self.confidence = confidence
    }

    struct TimeReference: Codable, Equatable, Hashable, Sendable {
        let originalText: String
        let parsedDate: Date?
        let relativeTime: String?
        let isSpecific: Bool

        init(originalText: String, parsedDate: Date? = nil, relativeTime: String? = nil) {
            self.originalText = originalText
            self.parsedDate = parsedDate
            self.relativeTime = relativeTime
            self.isSpecific = parsedDate != nil
        }

        /// Smart initializer that extracts time references from reminder text
        /// If no time reference is found, defaults to "Later" instead of showing full text
        static func fromReminderText(_ text: String) -> TimeReference {
            let lowercased = text.lowercased()

            // Check for common time patterns
            let timePatterns: [(pattern: String, display: String)] = [
                ("today", "Today"),
                ("tomorrow", "Tomorrow"),
                ("tonight", "Tonight"),
                ("this morning", "This morning"),
                ("this afternoon", "This afternoon"),
                ("this evening", "This evening"),
                ("tomorrow morning", "Tomorrow morning"),
                ("tomorrow afternoon", "Tomorrow afternoon"),
                ("tomorrow evening", "Tomorrow evening"),
                ("next week", "Next week"),
                ("this week", "This week"),
                ("next month", "Next month"),
                ("this month", "This month"),
                ("monday", "Monday"),
                ("tuesday", "Tuesday"),
                ("wednesday", "Wednesday"),
                ("thursday", "Thursday"),
                ("friday", "Friday"),
                ("saturday", "Saturday"),
                ("sunday", "Sunday"),
                ("later", "Later"),
                ("soon", "Soon"),
                ("asap", "ASAP"),
                ("immediately", "Immediately"),
                ("urgently", "Urgently")
            ]

            // Find the first matching time pattern
            for (pattern, display) in timePatterns {
                if lowercased.contains(pattern) {
                    return TimeReference(
                        originalText: pattern,
                        parsedDate: nil,
                        relativeTime: display
                    )
                }
            }

            // Check for time patterns like "3pm", "5:30", "at 2:00"
            let timeRegex = try? NSRegularExpression(
                pattern: "\\b(at |by )?\\d{1,2}(:\\d{2})?(am|pm|AM|PM)?\\b",
                options: .caseInsensitive
            )
            if let match = timeRegex?.firstMatch(in: text, range: NSRange(location: 0, length: text.count)) {
                let timeString = String(text[Range(match.range, in: text)!])
                return TimeReference(
                    originalText: timeString.trimmingCharacters(in: .whitespaces),
                    parsedDate: nil,
                    relativeTime: timeString.trimmingCharacters(in: .whitespaces)
                )
            }

            // Default to "Later" if no time reference found
            return TimeReference(
                originalText: "later",
                parsedDate: nil,
                relativeTime: "Later"
            )
        }

        var displayText: String {
            if let relative = relativeTime {
                return relative
            }
            if let date = parsedDate {
                let formatter = DateFormatter()
                formatter.dateStyle = .medium
                formatter.timeStyle = .short
                return formatter.string(from: date)
            }
            return originalText
        }
    }

    enum Urgency: String, CaseIterable, Codable, Sendable {
        case immediate = "Immediate"
        case today = "Today"
        case thisWeek = "This Week"
        case later = "Later"

        var color: String {
            switch self {
            case .immediate: return "red"
            case .today: return "orange"
            case .thisWeek: return "yellow"
            case .later: return "blue"
            }
        }

        var sortOrder: Int {
            switch self {
            case .immediate: return 0
            case .today: return 1
            case .thisWeek: return 2
            case .later: return 3
            }
        }

        var icon: String {
            switch self {
            case .immediate: return "exclamationmark.triangle.fill"
            case .today: return "clock.fill"
            case .thisWeek: return "calendar"
            case .later: return "clock"
            }
        }
    }

    var displayText: String {
        return "\(text) - \(timeReference.displayText)"
    }
}

// MARK: - Title Item

struct TitleItem: Codable, Identifiable, Equatable, Hashable, Sendable {
    let id: UUID
    let text: String
    let confidence: Double
    let category: TitleCategory

    init(text: String, confidence: Double = 0.5, category: TitleCategory = .general) {
        self.id = UUID()
        self.text = text
        self.confidence = confidence
        self.category = category
    }

    enum TitleCategory: String, CaseIterable, Codable, Sendable {
        case meeting = "Meeting"
        case personal = "Personal"
        case technical = "Technical"
        case general = "General"

        var icon: String {
            switch self {
            case .meeting: return "person.2"
            case .personal: return "person"
            case .technical: return "gearshape"
            case .general: return "text.quote"
            }
        }
    }

    var displayText: String {
        return text
    }
}

// MARK: - Summary Attachments

struct SummaryAttachment: Codable, Identifiable, Equatable, Hashable, Sendable {
    let id: UUID
    let fileName: String
    let storedFileName: String
    let contentType: String?
    let fileSize: Int64
    let createdAt: Date

    init(
        id: UUID = UUID(),
        fileName: String,
        storedFileName: String,
        contentType: String? = nil,
        fileSize: Int64,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.fileName = fileName
        self.storedFileName = storedFileName
        self.contentType = contentType
        self.fileSize = fileSize
        self.createdAt = createdAt
    }
}

// MARK: - Enhanced Summary Data

public struct EnhancedSummaryData: Codable, Identifiable, Sendable {
    public let id: UUID
    let recordingId: UUID? // For unified architecture
    let transcriptId: UUID? // Optional link to transcript used for generation
    let recordingURL: URL
    let recordingName: String
    let recordingDate: Date

    // Core content
    let summary: String
    let tasks: [TaskItem]
    let reminders: [ReminderItem]
    let titles: [TitleItem]
    let attachments: [SummaryAttachment]
    let userNotes: String?

    // Metadata
    let contentType: ContentType
    let aiEngine: String
    let aiModel: String
    /// The Summary Prompt template this summary was generated with; nil means
    /// Default (including every summary made before templates existed).
    let promptTemplate: SummaryPromptTemplate?
    let generatedAt: Date
    let version: Int
    let wordCount: Int
    let originalLength: Int
    let compressionRatio: Double

    // Quality metrics
    let confidence: Double
    let processingTime: TimeInterval

    var qualityDescription: String {
        if confidence >= 0.85 {
            return "High"
        } else if confidence >= 0.7 {
            return "Good"
        } else if confidence >= 0.5 {
            return "Fair"
        } else {
            return "Needs Review"
        }
    }

    // Legacy initializer for backward compatibility
    init(recordingURL: URL, recordingName: String, recordingDate: Date, summary: String, tasks: [TaskItem] = [], reminders: [ReminderItem] = [], titles: [TitleItem] = [], attachments: [SummaryAttachment] = [], userNotes: String? = nil, contentType: ContentType = .general, aiEngine: String = "Unknown", aiModel: String, promptTemplate: SummaryPromptTemplate?, originalLength: Int, processingTime: TimeInterval = 0) {
        self.id = UUID()
        self.recordingId = nil
        self.transcriptId = nil
        self.recordingURL = recordingURL
        self.recordingName = recordingName
        self.recordingDate = recordingDate
        self.summary = summary
        self.tasks = tasks.filter { MLXActionFilter.valid($0.text, engine: aiEngine) }
            .sorted { $0.priority.sortOrder < $1.priority.sortOrder }
        self.reminders = reminders.filter { MLXActionFilter.valid($0.text, engine: aiEngine) }
            .sorted { $0.urgency.sortOrder < $1.urgency.sortOrder }
        self.titles = titles.sorted { $0.confidence > $1.confidence }
        self.attachments = attachments
        self.userNotes = userNotes
        self.contentType = contentType
        self.aiEngine = aiEngine
        self.aiModel = aiModel
        self.promptTemplate = promptTemplate?.recordedValue
        self.generatedAt = Date()
        self.version = 1
        self.wordCount = summary.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.count
        self.originalLength = originalLength
        self.compressionRatio = originalLength > 0 ? Double(self.wordCount) / Double(originalLength) : 0.0
        self.processingTime = processingTime

        // Calculate confidence after all properties are initialized
        let taskConfidence = tasks.isEmpty ? 0.5 : tasks.map { $0.confidence }.reduce(0, +) / Double(tasks.count)
        let reminderConfidence = reminders.isEmpty ? 0.5 : reminders.map { $0.confidence }.reduce(0, +) / Double(reminders.count)
        let titleConfidence = titles.isEmpty ? 0.5 : titles.map { $0.confidence }.reduce(0, +) / Double(titles.count)
        self.confidence = (taskConfidence + reminderConfidence + titleConfidence) / 3.0
    }

    // New initializer for unified architecture
    init(recordingId: UUID, transcriptId: UUID? = nil, recordingURL: URL, recordingName: String, recordingDate: Date, summary: String, tasks: [TaskItem] = [], reminders: [ReminderItem] = [], titles: [TitleItem] = [], attachments: [SummaryAttachment] = [], userNotes: String? = nil, contentType: ContentType = .general, aiEngine: String = "Unknown", aiModel: String, promptTemplate: SummaryPromptTemplate?, originalLength: Int, processingTime: TimeInterval = 0) {
        self.id = UUID()
        self.recordingId = recordingId
        self.transcriptId = transcriptId
        self.recordingURL = recordingURL
        self.recordingName = recordingName
        self.recordingDate = recordingDate
        self.summary = summary
        self.tasks = tasks.filter { MLXActionFilter.valid($0.text, engine: aiEngine) }
            .sorted { $0.priority.sortOrder < $1.priority.sortOrder }
        self.reminders = reminders.filter { MLXActionFilter.valid($0.text, engine: aiEngine) }
            .sorted { $0.urgency.sortOrder < $1.urgency.sortOrder }
        self.titles = titles.sorted { $0.confidence > $1.confidence }
        self.attachments = attachments
        self.userNotes = userNotes
        self.contentType = contentType
        self.aiEngine = aiEngine
        self.aiModel = aiModel
        self.promptTemplate = promptTemplate?.recordedValue
        self.generatedAt = Date()
        self.version = 1
        self.wordCount = summary.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.count
        self.originalLength = originalLength
        self.compressionRatio = originalLength > 0 ? Double(self.wordCount) / Double(originalLength) : 0.0
        self.processingTime = processingTime

        // Calculate confidence after all properties are initialized
        let taskConfidence = tasks.isEmpty ? 0.5 : tasks.map { $0.confidence }.reduce(0, +) / Double(tasks.count)
        let reminderConfidence = reminders.isEmpty ? 0.5 : reminders.map { $0.confidence }.reduce(0, +) / Double(reminders.count)
        let titleConfidence = titles.isEmpty ? 0.5 : titles.map { $0.confidence }.reduce(0, +) / Double(titles.count)
        self.confidence = (taskConfidence + reminderConfidence + titleConfidence) / 3.0
    }

    // Initializer for Core Data conversion that preserves the original ID
    init(id: UUID, recordingId: UUID?, transcriptId: UUID? = nil, recordingURL: URL, recordingName: String, recordingDate: Date, summary: String, tasks: [TaskItem] = [], reminders: [ReminderItem] = [], titles: [TitleItem] = [], attachments: [SummaryAttachment] = [], userNotes: String? = nil, contentType: ContentType = .general, aiEngine: String = "Unknown", aiModel: String, promptTemplate: SummaryPromptTemplate?, originalLength: Int, processingTime: TimeInterval = 0, generatedAt: Date? = nil, version: Int = 1, wordCount: Int? = nil, compressionRatio: Double? = nil, confidence: Double? = nil) {
        self.id = id
        self.recordingId = recordingId
        self.transcriptId = transcriptId
        self.recordingURL = recordingURL
        self.recordingName = recordingName
        self.recordingDate = recordingDate
        self.summary = summary
        self.tasks = tasks.filter { MLXActionFilter.valid($0.text, engine: aiEngine) }
            .sorted { $0.priority.sortOrder < $1.priority.sortOrder }
        self.reminders = reminders.filter { MLXActionFilter.valid($0.text, engine: aiEngine) }
            .sorted { $0.urgency.sortOrder < $1.urgency.sortOrder }
        self.titles = titles.sorted { $0.confidence > $1.confidence }
        self.attachments = attachments
        self.userNotes = userNotes
        self.contentType = contentType
        self.aiEngine = aiEngine
        self.aiModel = aiModel
        self.promptTemplate = promptTemplate?.recordedValue
        self.generatedAt = generatedAt ?? Date()
        self.version = version
        self.wordCount = wordCount ?? summary.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.count
        self.originalLength = originalLength
        self.compressionRatio = compressionRatio ?? (originalLength > 0 ? Double(self.wordCount) / Double(originalLength) : 0.0)
        self.processingTime = processingTime
        self.confidence = confidence ?? {
            let taskConfidence = tasks.isEmpty ? 0.5 : tasks.map { $0.confidence }.reduce(0, +) / Double(tasks.count)
            let reminderConfidence = reminders.isEmpty ? 0.5 : reminders.map { $0.confidence }.reduce(0, +) / Double(reminders.count)
            let titleConfidence = titles.isEmpty ? 0.5 : titles.map { $0.confidence }.reduce(0, +) / Double(titles.count)
            return (taskConfidence + reminderConfidence + titleConfidence) / 3.0
        }()
    }

    /// True when the content type was set by the summary's template (Personal
    /// Notes, Business Meeting) rather than detected from the transcript.
    var isContentTypeChosen: Bool {
        guard let declared = promptTemplate?.declaredContentType else { return false }
        return declared == contentType
    }

    /// The model name of a summary that shows a short transcript as-is: no
    /// model ran and no content type was detected.
    static let shortTranscriptModelName = "Short Transcript (Displayed As-Is)"

    /// Content type for display and export: with the Summary Prompt beta on,
    /// it also says where it came from; with it off it reads as before.
    var contentTypeLabel: String {
        contentTypeLabel(betaEnabled: BetaFeatures.isEnabled(.customSummaryPrompt))
    }

    func contentTypeLabel(betaEnabled: Bool) -> String {
        guard betaEnabled else { return contentType.rawValue }
        if isContentTypeChosen {
            return "\(contentType.rawValue) (Set by Summary Prompt)"
        }
        // A short transcript is shown as-is; nothing classified it.
        guard aiModel != Self.shortTranscriptModelName else { return contentType.rawValue }
        return "\(contentType.rawValue) (Detected)"
    }

    /// Presents the summary's size relative to its source transcript in user-facing language.
    var formattedSummaryLength: String {
        return String(format: "%.1f%% of transcript", compressionRatio * 100)
    }

    var formattedProcessingTime: String {
        return String(format: "%.1fs", processingTime)
    }

    // Custom decoder so that legacy serialized summaries (which lack the
    // `attachments` / `userNotes` keys) still decode successfully instead of
    // throwing a keyNotFound error.
    private enum CodingKeys: String, CodingKey {
        case id, recordingId, transcriptId, recordingURL, recordingName, recordingDate
        case summary, tasks, reminders, titles, attachments, userNotes
        case contentType, aiEngine, aiModel, promptTemplate, generatedAt, version
        case wordCount, originalLength, compressionRatio, confidence, processingTime
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        recordingId = try c.decodeIfPresent(UUID.self, forKey: .recordingId)
        transcriptId = try c.decodeIfPresent(UUID.self, forKey: .transcriptId)
        recordingURL = try c.decode(URL.self, forKey: .recordingURL)
        recordingName = try c.decode(String.self, forKey: .recordingName)
        recordingDate = try c.decode(Date.self, forKey: .recordingDate)
        summary = try c.decode(String.self, forKey: .summary)
        let engine = try c.decode(String.self, forKey: .aiEngine)
        aiEngine = engine
        tasks = try c.decode([TaskItem].self, forKey: .tasks)
            .filter { MLXActionFilter.valid($0.text, engine: engine) }
        reminders = try c.decode([ReminderItem].self, forKey: .reminders)
            .filter { MLXActionFilter.valid($0.text, engine: engine) }
        titles = try c.decode([TitleItem].self, forKey: .titles)
        // New fields — fall back gracefully so legacy stored summaries still load.
        attachments = try c.decodeIfPresent([SummaryAttachment].self, forKey: .attachments) ?? []
        userNotes = try c.decodeIfPresent(String.self, forKey: .userNotes)
        contentType = try c.decode(ContentType.self, forKey: .contentType)
        aiModel = try c.decode(String.self, forKey: .aiModel)
        promptTemplate = try c.decodeIfPresent(SummaryPromptTemplate.self, forKey: .promptTemplate)?.recordedValue
        generatedAt = try c.decode(Date.self, forKey: .generatedAt)
        version = try c.decode(Int.self, forKey: .version)
        wordCount = try c.decode(Int.self, forKey: .wordCount)
        originalLength = try c.decode(Int.self, forKey: .originalLength)
        compressionRatio = try c.decode(Double.self, forKey: .compressionRatio)
        confidence = try c.decode(Double.self, forKey: .confidence)
        processingTime = try c.decode(TimeInterval.self, forKey: .processingTime)
    }
}

// MARK: - Summary Statistics

struct SummaryStatistics {
    let totalSummaries: Int
    let averageConfidence: Double
    let averageCompressionRatio: Double
    let totalTasks: Int
    let totalReminders: Int
    let engineUsage: [String: Int]

    var formattedAverageConfidence: String {
        return String(format: "%.1f%%", averageConfidence * 100)
    }

    var formattedAverageCompressionRatio: String {
        return String(format: "%.1f%%", averageCompressionRatio * 100)
    }
}
