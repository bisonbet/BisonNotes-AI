import Foundation

enum MLXActionFilter {
    static func valid(_ text: String, engine: String = "MLX Swift") -> Bool {
        guard engine == "MLX Swift" else { return true }
        let key = text.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
        guard !key.isEmpty else { return false }
        let absent = #"^(?:n a|none|nil|empty(?: section)?|"#
            + #"no(?: actionable)? (?:tasks?|reminders?|action items?|deadlines?))"#
            + #"(?: (?:were )?(?:explicitly )?(?:mentioned|identified|found|provided|listed|specified|stated))?"#
            + #"(?: in (?:the )?(?:transcript|recording|section))?$"#
        return key.range(of: absent, options: .regularExpression) == nil
    }
}
