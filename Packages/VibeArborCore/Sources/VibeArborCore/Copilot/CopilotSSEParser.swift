import Foundation

/// Parses Copilot completion responses supporting both SSE streams (`text/event-stream`)
/// and standard JSON payloads.
public enum CopilotSSEParser: Sendable {
    private struct CompletionPayload: Decodable {
        struct Choice: Decodable {
            let text: String?
            let index: Int?
        }

        let choices: [Choice]?
    }

    /// Extracts concatenated completion text for choice index `0` from `data`.
    /// Malformed SSE lines are gracefully skipped without failing the entire stream.
    public static func parseCompletionText(from data: Data, contentType: String?) -> String {
        guard !data.isEmpty, let rawString = String(data: data, encoding: .utf8) else {
            return ""
        }

        let normalized = rawString
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let trimmed = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ""
        }

        let isSSEContentType = contentType?.lowercased().contains("text/event-stream") ?? false
        let looksLikeSSE = trimmed.hasPrefix("data:")
            || trimmed.hasPrefix(":")
            || trimmed.hasPrefix("event:")
            || trimmed.hasPrefix("id:")
            || trimmed.hasPrefix("retry:")

        if isSSEContentType || looksLikeSSE {
            return parseSSEText(normalized)
        }

        return extractPrimaryChoiceText(from: data) ?? ""
    }

    private static func parseSSEText(_ normalizedStream: String) -> String {
        let decoder = JSONDecoder()
        var collected = ""

        for rawLine in normalizedStream.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            let trimmedLine = line.trimmingCharacters(in: .whitespaces)
            if trimmedLine.isEmpty || trimmedLine.hasPrefix(":") {
                continue
            }

            guard line.hasPrefix("data:") else {
                continue
            }

            let payloadText = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            if payloadText == "[DONE]" {
                break
            }
            guard !payloadText.isEmpty, let payloadData = payloadText.data(using: .utf8) else {
                continue
            }

            if let chunk = try? decoder.decode(CompletionPayload.self, from: payloadData),
               let text = extractPrimaryChoiceText(from: chunk) {
                collected += text
            }
        }

        return collected
    }

    private static func extractPrimaryChoiceText(from data: Data) -> String? {
        guard let payload = try? JSONDecoder().decode(CompletionPayload.self, from: data) else {
            return nil
        }
        return extractPrimaryChoiceText(from: payload)
    }

    private static func extractPrimaryChoiceText(from payload: CompletionPayload) -> String? {
        guard let choices = payload.choices, !choices.isEmpty else {
            return nil
        }
        return choices.first(where: { ($0.index ?? 0) == 0 })?.text
    }
}
