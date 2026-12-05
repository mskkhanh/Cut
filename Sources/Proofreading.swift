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
