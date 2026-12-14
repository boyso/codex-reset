import Foundation

struct ConversationTitle {
    let command: String

    // A desktop name can itself be "Continue", a single character or an emoji.
    func name(_ value: String?) -> String? {
        guard let value, let text = trimmed(value), !isHeader(text) else { return nil }
        return value
    }

    func preview(_ value: String?) -> String? {
        guard let text = trimmed(value), !isMetadata(text),
              !["Continue", "继续", trimmed(command)].contains(where: {
                  $0?.caseInsensitiveCompare(text) == .orderedSame
              }) else { return nil }
        return text
    }

    func message(_ json: String) -> String? {
        guard let item = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              let content = item["content"] as? [[String: Any]] else { return nil }
        for part in content where part["type"] as? String == "text" {
            if let text = preview(part["text"] as? String) {
                return String(text.prefix(40))
            }
        }
        return nil
    }

    private func trimmed(_ value: String?) -> String? {
        guard let text = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        return text
    }

    private func isHeader(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.hasPrefix("# ") && (lower.contains(" by the user") ||
            lower.hasPrefix("# attachments:") || lower.hasPrefix("# pasted text:"))
    }

    private func isMetadata(_ text: String) -> Bool {
        let lower = text.lowercased()
        let prefixes = ["# files ", "# images ", "# attachments", "# pasted ",
                        "# skills ", "# agents.md instructions", "# context from my ide",
                        "<", "{", "[{", "[\"", "[pasted ", "[attachment", "[image", "![", "file:", "data:"]
        if isHeader(text) || prefixes.contains(where: lower.hasPrefix) { return true }
        if text.hasPrefix("["), (try? JSONSerialization.jsonObject(with: Data(text.utf8))) != nil {
            return true
        }
        return lower.contains("](") || lower.contains("</")
            || lower.range(of: #"(^|\s)([.~]?/|\.\./|\$)[^\s]+"#, options: .regularExpression) != nil
    }
}
