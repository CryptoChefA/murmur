import Foundation

/// Everything that happens to a transcript without a language model.
public enum TextRules {

    public struct Options {
        public var removeFillers: Bool
        public var spokenCommands: Bool
        /// Also drop verbal habits ("well", "you know", "I mean"). The Thorough level.
        public var removeHabits: Bool
        public init(removeFillers: Bool = true, spokenCommands: Bool = true, removeHabits: Bool = false) {
            self.removeFillers = removeFillers; self.spokenCommands = spokenCommands; self.removeHabits = removeHabits
        }
    }

    public static func process(_ raw: String, replacements: [Replacement], snippets: [Snippet],
                               options: Options = Options()) -> String {
        var t = stripNonSpeech(raw)
        if options.removeFillers { t = removeFillers(t); t = collapseStutters(t) }
        if options.removeHabits { t = removeHabits(t) }
        t = applyReplacements(t, replacements)
        if options.spokenCommands { t = applySpokenCommands(t) }
        t = tidy(t)
        t = applySnippets(t, snippets)
        return t
    }

    // MARK: - Pieces

    public static func wordCount(_ s: String) -> Int {
        var count = 0
        for word in s.split(whereSeparator: { $0.isWhitespace }) {
            if word.contains(where: { $0.isLetter || $0.isNumber }) { count += 1 }
        }
        return count
    }

    /// Whisper labels silence and noise with tags like [BLANK_AUDIO] or (music).
    public static func stripNonSpeech(_ s: String) -> String {
        var t = replace(s, #"\[[A-Za-z_ ]+\]"#, "")
        t = replace(t, #"\((?:music|silence|applause|laughs|laughter|sighs|coughs|inaudible|blank audio|wind blowing|keyboard clicking|typing)\)"#, "")
        t = replace(t, #"[♪♫]+"#, "")
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Phrases Whisper invents when handed near-silence.
    public static func isHallucination(_ s: String) -> Bool {
        let n = normalise(s)
        if n.isEmpty { return true }
        let known: Set<String> = [
            "thank you", "thanks for watching", "thank you for watching", "you", "bye",
            "thanks", "thank you very much", "please subscribe", "subtitles by the amara org community",
            "so", "okay", "the end",
        ]
        return known.contains(n) && s.count < 40
    }

    /// Capitalised words in some text that are probably names: not at the start of a sentence,
    /// never written in lower case elsewhere in the same text, and not months, days or family words.
    public static func likelyNames(in text: String, limit: Int = 12) -> [String] {
        let common: Set<String> = ["january", "february", "march", "april", "may", "june", "july", "august", "september",
                                   "october", "november", "december", "monday", "tuesday", "wednesday", "thursday", "friday",
                                   "saturday", "sunday", "mom", "mum", "dad", "mother", "father", "the", "and", "but", "maybe",
                                   "okay", "yes", "christmas", "halloween", "today", "tomorrow", "yesterday"]
        var lower = Set<String>()
        for raw in text.split(whereSeparator: { !$0.isLetter }) {
            if let first = raw.first, first.isLowercase { lower.insert(raw.lowercased()) }
        }
        var found: [String] = []
        var seen = Set<String>()
        var sentenceStart = true
        for raw in text.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" }) {
            let token = String(raw)
            let word = token.trimmingCharacters(in: CharacterSet.letters.inverted)
            let startsSentence = sentenceStart
            sentenceStart = token.hasSuffix(".") || token.hasSuffix("!") || token.hasSuffix("?") || token.hasSuffix(":")
            guard word.count >= 3, word.count <= 24, let first = word.unicodeScalars.first,
                  CharacterSet.uppercaseLetters.contains(first),
                  word.unicodeScalars.allSatisfy({ CharacterSet.letters.contains($0) }),
                  word != word.uppercased() || word.count <= 5, !startsSentence else { continue }
            let key = word.lowercased()
            guard !common.contains(key), !lower.contains(key) else { continue }
            if seen.insert(key).inserted { found.append(word) }
            if found.count >= limit { break }
        }
        return found
    }

    /// Removes a list of hint words that Whisper typed back out instead of what was said.
    /// Whisper is given names and dictionary words as hints; on long or quiet audio it sometimes
    /// starts its answer by repeating them. A run of four or more short comma-separated items at
    /// the start, at least half of them hints, is taken to be that echo.
    public static func stripHintEcho(_ text: String, hints: [String]) -> String {
        let hintSet = Set(hints.map { normalise($0) }.filter { !$0.isEmpty })
        guard !hintSet.isEmpty else { return text }
        var body = text.trimmingCharacters(in: .whitespaces)
        if body.lowercased().hasPrefix("glossary:") { body = String(body.dropFirst(9)).trimmingCharacters(in: .whitespaces) }
        var items: [String] = []
        var rest = Substring(body)
        while true {
            // The next item ends at a comma, or at the end of a sentence for the last one.
            guard let end = rest.firstIndex(where: { $0 == "," || $0 == "." || $0 == "!" || $0 == "?" }) else { break }
            let item = rest[..<end].trimmingCharacters(in: .whitespaces)
            guard !item.isEmpty, item.split(separator: " ").count <= 3 else { break }
            items.append(item)
            let mark = rest[end]
            rest = rest[rest.index(after: end)...]
            if mark != "," { break }
        }
        guard items.count >= 4 else { return text }
        let known = items.filter { hintSet.contains(normalise($0)) }.count
        guard known * 2 >= items.count else { return text }
        let kept = rest.trimmingCharacters(in: .whitespaces)
        return kept
    }

    /// True when the text is the same passage twice over, which is how Whisper fails when its
    /// audio window is cut too close.
    public static func isDoubled(_ s: String) -> Bool {
        let tokens = normalise(s).split(separator: " ")
        guard tokens.count >= 2, tokens.count % 2 == 0 else { return false }
        let half = tokens.count / 2
        return Array(tokens[..<half]) == Array(tokens[half...])
    }

    public static func removeFillers(_ s: String) -> String {
        // The filler, plus the comma or pause that came with it.
        var t = replace(s, #"(?<![\p{L}\p{N}'])(?:u+m+|u+h+m*|e+r+m+|h+m+)(?![\p{L}\p{N}'])[,…]*\s*"#, "")
        t = replace(t, #"^\s*[,.]\s*"#, "")
        return t
    }

    /// "I, I, I think" and "the the slides": a word said again straight away is a stutter.
    /// Any word repeated across commas counts. Without a comma only small joining words do,
    /// because "that that" and "had had" can be meant.
    public static func collapseStutters(_ s: String) -> String {
        var t = replace(s, #"(?i)\b([\p{L}']+)(?:\s*,\s*\1\b)+"#, "$1")
        t = replace(t, #"(?i)\b(I|I'm|I've|the|a|an|and|to|we|it|it's|is|so|but|of|in|my|you|they|he|she)(?:\s+\1\b)+"#, "$1")
        return t
    }

    /// Words that fill a pause without meaning anything: a sentence that opens with "Well," or
    /// "So," or "You know," and the "you know" and "I mean" dropped into the middle of one.
    public static func removeHabits(_ s: String) -> String {
        let opener = #"(?:well|so|okay so|ok so|okay|you know|i mean|like|basically|honestly|anyway)"#
        var t = s
        // At the start of the text or of a sentence: drop it and capitalise what follows.
        for _ in 0..<3 {
            guard let regex = try? NSRegularExpression(pattern: "(^|[.!?]\\s+)" + opener + ",?\\s+(\\p{L})", options: [.caseInsensitive]) else { break }
            let ns = t as NSString
            var out = "", last = 0, changed = false
            for match in regex.matches(in: t, range: NSRange(location: 0, length: ns.length)) {
                out += ns.substring(with: NSRange(location: last, length: match.range.location - last))
                out += ns.substring(with: match.range(at: 1)) + ns.substring(with: match.range(at: 2)).uppercased()
                last = match.range.location + match.range.length
                changed = true
            }
            out += ns.substring(from: last)
            t = out
            if !changed { break }
        }
        // In the middle, set off by commas.
        t = replace(t, #"(?i),\s*(?:you know|i mean|like|basically|sort of|kind of)\s*,"#, ",")
        t = replace(t, #"(?i)\s+(?:you know|i mean)\s+"#, " ")
        return t
    }

    public static func applyReplacements(_ s: String, _ reps: [Replacement]) -> String {
        var pairs: [(String, String)] = []
        for r in reps where !r.heard.trimmed.isEmpty && !r.write.trimmed.isEmpty {
            pairs.append((r.heard.trimmed, r.write.trimmed))
        }
        return replacePhrases(s, pairs)
    }

    public static func applySnippets(_ s: String, _ snippets: [Snippet]) -> String {
        var pairs: [(String, String)] = []
        for sn in snippets where !sn.trigger.trimmed.isEmpty && !sn.expansion.isEmpty {
            // Said on its own: the expansion replaces the whole thing, punctuation included.
            if normalise(s) == normalise(sn.trigger) { return sn.expansion }
            pairs.append((sn.trigger.trimmed, sn.expansion))
        }
        return replacePhrases(s, pairs)
    }

    public static func applySpokenCommands(_ s: String) -> String {
        var t = replace(s, #"[,;]?[ \t]*(?<![\p{L}\p{N}])new paragraph(?![\p{L}\p{N}])[.,!?]?[ \t]*"#, "\n\n")
        t = replace(t, #"[,;]?[ \t]*(?<![\p{L}\p{N}])new ?line(?![\p{L}\p{N}])[.,!?]?[ \t]*"#, "\n")
        return t
    }

    /// Spacing and capitalisation, without touching the words.
    public static func tidy(_ s: String) -> String {
        var t = replace(s, #"[ \t]{2,}"#, " ")
        t = replace(t, #"[ \t]+([,.;:!?])"#, "$1")
        t = replace(t, #"[ \t]+\n"#, "\n")
        t = replace(t, #"\n{3,}"#, "\n\n")
        t = replace(t, #",\s*([.!?])"#, "$1")
        t = t.trimmingCharacters(in: .whitespacesAndNewlines)
        return capitaliseSentenceStarts(t)
    }

    /// The words Murmur should know, as a Whisper prompt. Whisper reads at most ~220 tokens of it.
    public static func vocabularyPrompt(_ reps: [Replacement]) -> String {
        var seen = Set<String>(), words: [String] = [], length = 0
        for r in reps {
            let w = r.write.trimmed
            guard !w.isEmpty, w.count <= 40, seen.insert(w.lowercased()).inserted else { continue }
            if length + w.count + 2 > 600 { break }
            words.append(w); length += w.count + 2
        }
        return words.isEmpty ? "" : "Glossary: " + words.joined(separator: ", ") + "."
    }

    // MARK: - Helpers

    public static func normalise(_ s: String) -> String {
        var flat = ""
        for scalar in s.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                flat.unicodeScalars.append(scalar)
            } else {
                flat.append(" ")
            }
        }
        let parts: [Substring] = flat.split(separator: " ")
        return parts.joined(separator: " ")
    }

    static func capitaliseSentenceStarts(_ s: String) -> String {
        var out = "", capitaliseNext = true
        for ch in s {
            if capitaliseNext, ch.isLetter {
                out += ch.uppercased(); capitaliseNext = false
            } else {
                out.append(ch)
                if ch == "\n" { capitaliseNext = true }
                else if !ch.isWhitespace { capitaliseNext = false }
            }
        }
        return out
    }

    /// Replaces every phrase in one pass, longest phrase first, so one replacement's
    /// output is never rewritten by another ("new york city" beats "new york").
    static func replacePhrases(_ s: String, _ pairs: [(String, String)]) -> String {
        let sorted = pairs.sorted { $0.0.count > $1.0.count }
        guard !sorted.isEmpty else { return s }
        var groups: [String] = []
        for (phrase, _) in sorted {
            var words: [String] = []
            for w in phrase.split(whereSeparator: { $0.isWhitespace }) {
                words.append(NSRegularExpression.escapedPattern(for: String(w)))
            }
            groups.append("(" + words.joined(separator: "\\s+") + ")")
        }
        let pattern = "(?<![\\p{L}\\p{N}])(?:" + groups.joined(separator: "|") + ")(?![\\p{L}\\p{N}])"
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return s }
        let ns = s as NSString
        var out = "", cursor = 0
        for match in re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            var replacement = ns.substring(with: match.range)
            for i in 0..<sorted.count where match.range(at: i + 1).location != NSNotFound {
                replacement = sorted[i].1
                break
            }
            out += replacement
            cursor = match.range.location + match.range.length
        }
        out += ns.substring(from: cursor)
        return out
    }

    static func replace(_ s: String, _ pattern: String, _ template: String) -> String {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return s }
        return re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: template)
    }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
