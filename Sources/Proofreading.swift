import Foundation

struct VietnameseProofreader: Sendable {
    private let known: Set<String>
    private let byTone: [String: [String]]
    private let byAccent: [String: [String]]

    init(dictionary: URL) throws {
        let contents = try String(contentsOf: dictionary, encoding: .utf8)
        let syllables = Set(contents.split(whereSeparator: \.isNewline).dropFirst().map { row in
            String(row.split(separator: "/", maxSplits: 1).first ?? row)
                .lowercased().precomposedStringWithCanonicalMapping
        })
        guard syllables.count > 1_000 else {
            throw CutError.message("Từ điển rà dấu tiếng Việt bị thiếu dữ liệu.")
        }
        known = syllables
        byTone = Dictionary(grouping: syllables, by: Self.withoutTone)
        byAccent = Dictionary(grouping: syllables, by: Self.withoutAccents)
    }

    func review(_ caption: Caption, considerConfidence: Bool = true) -> Caption {
        var checked = caption
        checked.text = caption.text.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCanonicalMapping
        checked.suggestions = []
        checked.needsReview = considerConfidence && caption.confidence < 0.58

        let letters = CharacterSet.letters
        let pieces = checked.text.split(whereSeparator: \.isWhitespace)
        for piece in pieces {
            let stem = String(piece).trimmingCharacters(in: letters.inverted)
            guard !stem.isEmpty, stem.unicodeScalars.allSatisfy(letters.contains) else { continue }
            let lower = stem.lowercased()
            guard !known.contains(lower) else {
                if checked.needsReview && pieces.count == 1 {
                    checked.suggestions = choices(for: lower).filter { $0 != lower }.prefix(5).map {
                        replacing(stem, with: $0, in: checked.text)
                    }
                }
                continue
            }

            // A unique spelling with the same vowel letters and an existing tone can safely
            // fix a misplaced mark. Unknown names and ambiguous missing marks stay editable.
            let vowels = Self.withoutTone(lower)
            let equivalents = (byTone[vowels] ?? []).filter {
                Self.tone(of: $0) == Self.tone(of: lower)
            }
            if !Self.tone(of: lower).isEmpty, equivalents.count == 1, let corrected = equivalents.first {
                // Accept both tone placements in open oa, oe and uy syllables.
                if vowels.hasSuffix("quy") || !["oa", "oe", "uy"].contains(where: vowels.hasSuffix) {
                    checked.text = replacing(stem, with: corrected, in: checked.text)
                }
                continue
            }
            checked.needsReview = true
            if pieces.count == 1 {
                checked.suggestions = choices(for: lower).prefix(5).map {
                    replacing(stem, with: $0, in: checked.text)
                }
            }
        }
        return checked
    }

    func reviewPhrases(_ captions: [Caption]) -> [Caption] {
        let words = captions.map { $0.text.lowercased() }
        var reviewed = captions
        guard words.count > 1 else { return reviewed }

        func nearby(_ first: Int, _ second: Int) -> Bool {
            first >= 0 && second < words.count && captions[second].span.start - captions[first].span.end < 1.0
        }

        func phrase(_ first: Int, _ second: Int) -> String {
            nearby(first, second) ? words[first...second].joined(separator: " ") : ""
        }

        func change(_ index: Int, to text: String) {
            let original = reviewed[index].text
            var caption = reviewed[index]
            caption.text = replacing(original, with: text, in: original)
            reviewed[index] = review(caption)
        }

        for index in 0..<(words.count - 1) {
            guard captions[index + 1].text.first?.isUppercase != true else { continue }
            switch phrase(index, index + 1) {
            case "chân trừ":
                change(index, to: "chần")
                change(index + 1, to: "chừ")
            case "hoạt thành":
                change(index, to: "hoàn")
            case "cột móc":
                let context = words[max(0, index - 12)..<min(words.count, index + 13)].joined(separator: " ")
                if ["mục tiêu", "nhiệm vụ", "dự án", "kế hoạch", "thời hạn"].contains(where: context.contains) {
                    change(index + 1, to: "mốc")
                }
            case "khoa học":
                let enrollment = ["tham dự", "ghi danh", "đăng ký"]
                let teaching = ["sẽ", "đã", "cũng", "từng"].contains(index >= 3 ? words[index - 3] : "")
                    && phrase(index - 2, index - 1) == "tổ chức" && nearby(index - 1, index)
                if nearby(index - 1, index) && (enrollment.contains(phrase(index - 2, index - 1)) || teaching) {
                    change(index, to: "khóa")
                }
            default: break
            }
        }
        return reviewed
    }

    private func choices(for stem: String) -> [String] {
        let matchingTone = (byTone[Self.withoutTone(stem)] ?? []).sorted()
        let matchingVowels = (byAccent[Self.withoutAccents(stem)] ?? []).sorted()
        return matchingTone + matchingVowels.filter { !matchingTone.contains($0) }
    }

    private func replacing(_ stem: String, with word: String, in text: String) -> String {
        let suited = stem == stem.uppercased() ? word.uppercased()
            : stem.first?.isUppercase == true ? word.prefix(1).uppercased() + word.dropFirst() : word
        guard let range = text.range(of: stem) else { return text }
        return text.replacingCharacters(in: range, with: suited)
    }

    private static let toneMarks: Set<Unicode.Scalar> = ["\u{0300}", "\u{0301}", "\u{0303}", "\u{0309}", "\u{0323}"]

    private static func tone(of word: String) -> [Unicode.Scalar] {
        word.decomposedStringWithCanonicalMapping.unicodeScalars.filter(toneMarks.contains)
    }

    private static func withoutTone(_ word: String) -> String {
        String(String.UnicodeScalarView(
            word.decomposedStringWithCanonicalMapping.unicodeScalars.filter { !toneMarks.contains($0) }
        )).precomposedStringWithCanonicalMapping
    }

    static func withoutAccents(_ word: String) -> String {
        word.folding(options: .diacriticInsensitive, locale: Locale(identifier: "vi"))
            .replacingOccurrences(of: "đ", with: "d")
    }
}

/// A word in a text that would be read wrong: words that are stuck together, or a typing mistake.
struct TextProblem: Identifiable, Equatable, Sendable {
    let word: String
    /// A few words on both sides.
    let before: String
    let after: String
    /// The best one is first.
    let choices: [String]
    /// The first choice is the only sensible one.
    let sure: Bool
    var id: String { word }
}

extension VietnameseProofreader {
    private static let loneLetters: Set<String> = ["ở", "ý", "à", "ạ", "ừ", "ồ", "ô", "á"]

    /// Finds stuck and misspelled words. Correctly spelled words that do not fit the sentence are not found.
    /// `isForeign` tells if a word without Vietnamese marks is a word of another language.
    func problems(in raw: String, isForeign: (String) -> Bool) -> [TextProblem] {
        let text = raw.precomposedStringWithCanonicalMapping
        var seen = Set<String>(), found: [TextProblem] = []
        let words = text.matches(of: /[\p{L}\p{M}]+/)
        let used = Dictionary(words.map { ($0.output.lowercased(), 1) }, uniquingKeysWith: +)

        func add(_ range: Range<String.Index>, _ choices: [String], sure: Bool) {
            let word = String(text[range])
            guard !choices.isEmpty, seen.insert(word).inserted else { return }
            let line = text.lineRange(for: range)
            let before = text[line.lowerBound..<range.lowerBound].suffix(28), after = text[range.upperBound..<line.upperBound].prefix(28)
            func whole(_ part: Substring, cut: Bool, fromStart: Bool) -> String {
                guard cut else { return part.trimmingCharacters(in: .newlines) }
                let pieces = part.split(separator: " ", omittingEmptySubsequences: false)
                return (fromStart ? Array(pieces.dropFirst()) : Array(pieces.dropLast())).joined(separator: " ")
            }
            found.append(TextProblem(word: word, before: whole(before, cut: before.startIndex != line.lowerBound, fromStart: true),
                                     after: whole(after, cut: after.endIndex != line.upperBound, fromStart: false),
                                     choices: choices, sure: sure))
        }

        for match in words {
            let word = String(match.output), lower = word.lowercased()
            guard !known.contains(lower), !Self.isAddress(match.range, in: text), word.count == 1 || word != word.uppercased() else { continue }
            let plain = lower.allSatisfy(\.isASCII)
            // Names and words of other languages are read as they are.
            if plain, word.first!.isUppercase || isForeign(lower) { continue }
            let vowels = Self.withoutTone(lower)
            let moved = (byTone[vowels] ?? []).filter { !Self.tone(of: lower).isEmpty && Self.tone(of: $0) == Self.tone(of: lower) }
            if moved.count == 1 {
                // Both places of the mark are right in open oa, oe and uy syllables.
                if vowels.hasSuffix("quy") || !["oa", "oe", "uy"].contains(where: vowels.hasSuffix) {
                    add(match.range, [replacing(word, with: moved[0], in: word)], sure: true)
                }
                continue
            }
            let splits = splits(of: word, used: used)
            if !splits.isEmpty {
                add(match.range, splits, sure: !plain && splits.count == 1)
                continue
            }
            var near = choices(for: lower)
            if !plain { near += known.filter { Self.isOneSlip(Array(lower), Array($0)) }.sorted().filter { !near.contains($0) } }
            let ranked = near.enumerated().sorted { (used[$0.element] ?? 0, -$0.offset) > (used[$1.element] ?? 0, -$1.offset) }.map(\.element)
            add(match.range, ranked.prefix(5).map { replacing(word, with: $0, in: word) },
                sure: !plain && ranked.count == 1 && !word.first!.isUppercase)
        }

        // A missing space after a comma or a full stop.
        for match in text.matches(of: /([\p{L}\p{M}]+)([.,;:!?…])([\p{L}\p{M}]+)/) {
            let left = String(match.1), right = String(match.3)
            guard known.contains(left.lowercased()), known.contains(right.lowercased()), !(left + right).allSatisfy(\.isASCII),
                  !Self.isAddress(match.range, in: text) else { continue }
            add(match.range, [left + match.2 + " " + right], sure: true)
        }
        return found
    }

    /// Puts the chosen words into the text, wherever the wrong ones stand alone.
    static func fix(_ raw: String, with changes: [String: String]) -> String {
        var text = raw.precomposedStringWithCanonicalMapping
        for (word, better) in changes.sorted(by: { $0.key < $1.key }) where word != better {
            let pattern = "(?<![\\p{L}\\p{M}])" + NSRegularExpression.escapedPattern(for: word) + "(?![\\p{L}\\p{M}])"
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
            let updated = NSMutableString(string: text)
            for match in matches.reversed() {
                if let range = Range(match.range, in: text), !isAddress(range, in: text) {
                    updated.replaceCharacters(in: match.range, with: better)
                }
            }
            text = updated as String
        }
        return text
    }

    /// Two or three known words without a space. Words that the text also has elsewhere come first.
    private func splits(of word: String, used: [String: Int]) -> [String] {
        let letters = Array(word)
        guard letters.count >= 4, letters.count <= 24 else { return [] }
        func isWord(_ part: ArraySlice<Character>) -> Bool {
            let lower = String(part).lowercased()
            return part.count > 1 ? known.contains(lower) : Self.loneLetters.contains(lower)
        }
        func text(_ parts: [ArraySlice<Character>]) -> String { parts.map { String($0) }.joined(separator: " ") }
        var pairs: [[ArraySlice<Character>]] = []
        for end in 1..<letters.count where isWord(letters[..<end]) && isWord(letters[end...]) {
            pairs.append([letters[..<end], letters[end...]])
        }
        if pairs.isEmpty, letters.count >= 6 {
            for first in 1..<letters.count - 1 where isWord(letters[..<first]) {
                for second in first + 1..<letters.count where isWord(letters[first..<second]) && isWord(letters[second...]) {
                    pairs.append([letters[..<first], letters[first..<second], letters[second...]])
                }
            }
        }
        func score(_ parts: [ArraySlice<Character>]) -> Int { parts.filter { used[String($0).lowercased()] != nil }.count }
        let ranked = pairs.enumerated().sorted { (score($0.element), -$0.offset) > (score($1.element), -$1.offset) }
        return ranked.prefix(4).map { text($0.element) }
    }

    /// One letter that is wrong, missing, extra, or swapped with the next one.
    private static func isOneSlip(_ first: [Character], _ second: [Character]) -> Bool {
        guard abs(first.count - second.count) <= 1, first != second else { return false }
        var start = 0
        while start < min(first.count, second.count), first[start] == second[start] { start += 1 }
        let one = first[start...], two = second[start...]
        if one.dropFirst() == two || one == two.dropFirst() || one.dropFirst() == two.dropFirst() { return true }
        return one.count >= 2 && two.count >= 2 && one[start] == two[start + 1] && one[start + 1] == two[start]
            && one.dropFirst(2).elementsEqual(two.dropFirst(2))
    }

    /// Part of a link, an email address or a tag.
    private static func isAddress(_ range: Range<String.Index>, in text: String) -> Bool {
        let start = text[..<range.lowerBound].lastIndex(where: \.isWhitespace).map(text.index(after:)) ?? text.startIndex
        let end = text[range.upperBound...].firstIndex(where: \.isWhitespace) ?? text.endIndex
        let piece = text[start..<end]
        return piece.contains("://") || piece.contains("@") || piece.contains("#") || piece.hasPrefix("www.")
    }
}
