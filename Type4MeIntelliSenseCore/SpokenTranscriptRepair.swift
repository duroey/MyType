import Foundation

/// Removes unambiguous restarts from short dictation or a residual repetition in model output.
public enum SpokenTranscriptRepair {
    private struct Match {
        let discard: NSRange
        let evidence: String
    }

    // Require a quantity predicate, the same number and unit twice, then an approximation.
    // Capture only the words to remove, so the later estimate keeps the speaker's precision.
    private static let pair = try! NSRegularExpression(pattern:
        #"(?:剩下?|剩余|大概有|大约有|估计有|差不多有|一共有|总共有)[ \t]*"# +
        #"(?<discard>(?<amount>[0-9０-９]+(?:[.．][0-9０-９]+)?|[零〇一二两三四五六七八九十百千万亿]+)[ \t]*(?<unit>[\p{L}℃℉%％°]{1,8}?)[ \t、，,…—]*)"# +
        #"(?<estimate>\k<amount>[ \t]*(?:(?:多|来|余)[ \t]*\k<unit>|\k<unit>[ \t]*(?:左右|上下|出头)))"# +
        #"(?=(?:呢|吧|了|啊)?[ \t]*(?:$|[。！!；;\n])|(?:呢|吧|了|啊)[ \t]*[，,])"#
    )
    private static let sentenceEnd = CharacterSet(charactersIn: "。！!？?；;\n")
    private static let quoted = CharacterSet(charactersIn: "\"'“”‘’「」『』\u{0060}")
    // A time or subject repeated while starting a clause, followed by the rest of the thought.
    private static let opening = try! NSRegularExpression(pattern:
        #"(?:^|[。！？!?；;\n])[ \t]*(?<discard>(?<word>今天|昨天|明天|前天|后天|今早|今晚|刚才|现在|当时|这次|那天|我们|我觉得|我记得|我打算|我想)[ \t，,…]*(?:\k<word>[ \t，,…]*)*)"# +
        #"\k<word>(?![ \t]*(?:\k<word>|一定|必须|务必|千万|才是|就是|非得|这两个字))[ \t]*(?=[\p{L}\p{N}])"#
    )
    private static let alternatives = try! NSRegularExpression(pattern:
        #"[？?]|分别|各自|依次|各有|各剩|不同|或者|还是|要么|二选一|两者|都可以|均可|[两二2][种档项组次个杯瓶箱台桶]|[和与跟]"#
    )
    private static let explicitReplacementCue =
        #"[，,、…]+[ \t]*(?:哦不|噢不|啊不|不对|说错了)[ \t，,、…]*(?:应该是|改成|改到)?[ \t]*"#
    private static let explicitReplacementEnd = #"(?=[ \t]*[吧了呢]?(?:[。！？!?；;，,\n]|$))"#
    private static let weekday = #"(?:周|星期|礼拜)[一二三四五六日天]"#
    private static let amount = #"[0-9０-９]+(?:[.．][0-9０-９]+)?"#
    private static let explicitReplacements = [
        try! NSRegularExpression(pattern:
            "(?<discard>(?<old>" + weekday + ")" + explicitReplacementCue + ")"
            + "(?<new>" + weekday + ")" + explicitReplacementEnd
        ),
        try! NSRegularExpression(pattern:
            #"(?<![\p{N}./])(?<discard>(?<old>"# + amount
            + #"[ \t]*(?<unit>元|块|人|件|台|张|分钟|小时|天|毫秒|秒|%|％))"#
            + explicitReplacementCue + ")(?<new>" + amount + #"[ \t]*\k<unit>)"# + explicitReplacementEnd
        ),
    ]

    /// A replacement must be independently supported by the original transcript and the model output.
    public static func clean(_ output: String, supportedBy input: String) -> String {
        let residuals = matches(in: output)
        guard !residuals.isEmpty else { return output }
        let supported = Set(matches(in: input).map(\.evidence))
        let result = NSMutableString(string: output)
        for match in residuals.sorted(by: { $0.discard.location > $1.discard.location }) where supported.contains(match.evidence) {
            result.deleteCharacters(in: match.discard)
        }
        return result as String
    }

    private static func matches(in text: String) -> [Match] {
        guard text.rangeOfCharacter(from: quoted) == nil,
              text.range(of: #"原话|原样|这两个字|这个词|说了两遍|重复说"#, options: .regularExpression) == nil else { return [] }
        let string = text as NSString
        let full = NSRange(location: 0, length: string.length)
        let replacements = explicitReplacements.flatMap { regex in
            regex.matches(in: text, range: full).compactMap { hit -> Match? in
                func value(_ name: String) -> String {
                    string.substring(with: hit.range(withName: name)).filter { !$0.isWhitespace }
                }
                let old = value("old")
                let new = value("new")
                guard old != new else { return nil }
                return Match(discard: hit.range(withName: "discard"), evidence: "replacement \(old) → \(new)")
            }
        }
        let restarts = opening.matches(in: text, range: full).map { hit in
            Match(discard: hit.range(withName: "discard"), evidence: "opening " + string.substring(with: hit.range(withName: "word")))
        }
        let estimates: [Match] = pair.matches(in: text, range: full).compactMap { hit in
            let before = NSRange(location: 0, length: hit.range.location)
            let previous = string.rangeOfCharacter(from: sentenceEnd, options: .backwards, range: before)
            let after = NSRange(location: NSMaxRange(hit.range), length: string.length - NSMaxRange(hit.range))
            let next = string.rangeOfCharacter(from: sentenceEnd, options: [], range: after)
            let lower = previous.location == NSNotFound ? 0 : NSMaxRange(previous)
            let upper = next.location == NSNotFound ? string.length : NSMaxRange(next)
            let sentence = NSRange(location: lower, length: upper - lower)
            guard alternatives.firstMatch(in: text, range: sentence) == nil else { return nil }
            let estimate = string.substring(with: hit.range(withName: "estimate"))
                .components(separatedBy: .whitespaces).joined()
            return Match(discard: hit.range(withName: "discard"), evidence: "estimate " + estimate)
        }
        return restarts + estimates + replacements
    }
}
