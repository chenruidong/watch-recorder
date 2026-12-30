import Foundation

/// Organizes synced Watch audio segments into cohesive Conversations purely locally:
/// - Merges temporally adjacent segments separated by <= `mergeGapSeconds`.
/// - Generates concise, readable titles from local transcripts without calling any cloud API.
/// - Filters and searches conversations locally.
public enum ConversationOrganizer {
    /// Inserts or updates a segment inside `conversations`, merging into an existing conversation
    /// when within `mergeGapSeconds` of that conversation's time span.
    /// Returns the ID of the target conversation and whether the segment was newly added.
    @discardableResult
    public static func ingestSegment(
        _ segment: AudioSegmentMetadata,
        into conversations: inout [ConversationRecord],
        mergeGapSeconds: TimeInterval = 300,
        defaultLanguage: String = "en_US"
    ) -> (conversationID: UUID, isNewSegment: Bool) {
        // Deduplicate by segment ID if Watch retried after an interrupted receipt.
        if let existingIdx = conversations.firstIndex(where: { conv in
            conv.segments.contains(where: { $0.id == segment.id })
        }) {
            return (conversations[existingIdx].id, false)
        }

        // Find all conversations whose time range is within `mergeGapSeconds` of this segment.
        let matchingIndices = conversations.indices.filter { idx in
            let conv = conversations[idx]
            let gapBefore = conv.startedAt.timeIntervalSince(segment.endedAt)
            let gapAfter = segment.startedAt.timeIntervalSince(conv.endedAt)
            return gapBefore <= mergeGapSeconds && gapAfter <= mergeGapSeconds
        }

        if let primaryIndex = matchingIndices.first {
            var target = conversations[primaryIndex]
            target.segments.append(segment)

            // If this segment bridges two previously separate conversations, merge them cleanly.
            let extraIndices = matchingIndices.dropFirst().sorted(by: >)
            for idx in extraIndices {
                let other = conversations.remove(at: idx)
                target.segments.append(contentsOf: other.segments)
                target.utterances.append(contentsOf: other.utterances)
                target.transcribedSegmentIDs.formUnion(other.transcribedSegmentIDs)
                if !other.notes.isEmpty {
                    target.notes = target.notes.isEmpty ? other.notes : "\(target.notes)\n\(other.notes)"
                }
                if target.reviewStatus == .kept && other.reviewStatus == .unreviewed {
                    target.reviewStatus = .unreviewed
                }
            }

            target.segments.sort { $0.startedAt < $1.startedAt }
            target.utterances.sort { $0.absoluteStart < $1.absoluteStart }
            target.startedAt = target.segments.map(\.startedAt).min() ?? segment.startedAt
            target.endedAt = target.segments.map(\.endedAt).max() ?? segment.endedAt
            target.updatedAt = Date()
            if target.reviewStatus == .kept {
                // New unreviewed audio arrived for this conversation — surface it for review.
                target.reviewStatus = .unreviewed
            }
            target.transcriptionState = .pending
            if !target.isCustomTitle {
                target.title = generateTitle(startedAt: target.startedAt, utterances: target.utterances)
            }

            // Recompute index in case earlier items were removed (extraIndices were strictly > primaryIndex)
            conversations[primaryIndex] = target
            conversations.sort { $0.startedAt > $1.startedAt }
            return (target.id, true)
        }

        let newConversation = ConversationRecord(
            title: generateTitle(startedAt: segment.startedAt, utterances: []),
            isCustomTitle: false,
            startedAt: segment.startedAt,
            endedAt: segment.endedAt,
            reviewStatus: .unreviewed,
            transcriptionState: .pending,
            languageIdentifier: defaultLanguage,
            segments: [segment],
            utterances: []
        )
        conversations.append(newConversation)
        conversations.sort { $0.startedAt > $1.startedAt }
        return (newConversation.id, true)
    }

    /// Generates a clean local title from wall-clock time-of-day + first meaningful clause of transcript.
    public static func generateTitle(startedAt: Date, utterances: [TranscriptUtterance]) -> String {
        let period = timeOfDayLabel(for: startedAt)
        let fullText = utterances
            .sorted { $0.absoluteStart < $1.absoluteStart }
            .map(\.text)
            .joined(separator: " ")
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !fullText.isEmpty else {
            let fmt = DateFormatter()
            fmt.timeStyle = .short
            fmt.dateStyle = .none
            return "\(period) conversation (\(fmt.string(from: startedAt)))"
        }

        // Take the first sentence or clause up to ~54 characters cleanly at a word boundary.
        let sentenceSeparators = CharacterSet(charactersIn: ".!?。！？\n")
        let firstSentence = fullText
            .components(separatedBy: sentenceSeparators)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { $0.count >= 6 }) ?? fullText

        let snippet = truncateAtWordBoundary(firstSentence, maxLength: 52)
        return "\(period) · \(snippet)"
    }

    public static func matchesSearch(_ conversation: ConversationRecord, query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return true }
        let terms = q.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        let haystack = [
            conversation.title,
            conversation.notes,
            conversation.fullTranscriptText,
            conversation.allMarks.map(\.mark.label).joined(separator: " ")
        ].joined(separator: "\n").lowercased()
        return terms.allSatisfy { haystack.contains($0) }
    }

    private static func timeOfDayLabel(for date: Date) -> String {
        let hour = Calendar.current.component(.hour, from: date)
        switch hour {
        case 5..<12: return "Morning"
        case 12..<17: return "Afternoon"
        case 17..<21: return "Evening"
        default: return "Night"
        }
    }

    private static func truncateAtWordBoundary(_ text: String, maxLength: Int) -> String {
        guard text.count > maxLength else { return text }
        let prefix = String(text.prefix(maxLength))
        if let lastSpace = prefix.lastIndex(of: " "), prefix.distance(from: prefix.startIndex, to: lastSpace) > maxLength / 2 {
            return String(prefix[..<lastSpace]) + "…"
        }
        return prefix + "…"
    }
}
