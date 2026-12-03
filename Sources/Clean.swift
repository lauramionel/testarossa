import Foundation

/// Turns a raw transcript into what was meant: no fillers, no stuttered
/// repeats, tidy punctuation. Rules only, so it never rewrites or invents.
struct Cleaner {
    var fillers: [String] = [
        "um+", "uh+", "uhm+", "umm+", "erm+", "er", "ah+", "hm+", "hmm+", "mm+", "mhm",
        "euh+", "heu+", "euhm+", "hum+",
    ]

    /// Words that are legitimately said twice in a row.
    var keepDoubled: Set<String> = [
        "nous", "vous", "had", "that", "very", "really", "so", "no", "non", "oui", "yes",
        "très", "là", "bye", "ha", "hé", "hey", "ho", "bla", "blah", "well", "now", "there",
        "knock", "tic", "toc",
    ]

    func clean(_ raw: String) -> String {
        var s = raw
        // Whisper's non-speech tags: [BLANK_AUDIO], [Musique], (silence)…
        s = sub(s, #"\[[\p{L}_ ]+\]"#, "")
        s = sub(s, #"\((?:silence|music|musique|applause|rires|laughs?)\)"#, "")
        s = sub(s, #"\s+"#, " ").trimmingCharacters(in: .whitespaces)

        s = removeFillers(s)
        s = collapseRepeats(s)
        s = tidy(s)
        return s
    }

    // MARK: fillers

    private func removeFillers(_ input: String) -> String {
        let f = "(?:" + fillers.joined(separator: "|") + ")"
        let word = #"(?<![\p{L}\p{N}'’\-])"# + f + #"(?![\p{L}\p{N}'’\-])"#
        var s = input

        // At the start of a sentence: drop it and capitalise what follows.
        s = replace(s, #"(^|[.?!…]\s+)"# + word + #"\s*(?:\.\.\.|…|[,;.])?\s*(\p{L})?"#) { m, ns in
            let head = ns.substring(with: m.range(at: 1))
            let next = m.range(at: 2).location == NSNotFound ? "" : ns.substring(with: m.range(at: 2))
            return head + next.uppercased()
        }
        // Just before the end of a sentence: drop it and the comma before it.
        s = sub(s, #"[,;]?\s*"# + word + #"\s*(?=[?!]|\.(?!\.))"#, "")
        // Anywhere else: drop it with the comma or ellipsis that trails it.
        s = sub(s, word + #"\s*(?:\.\.\.|…|[,;])?\s*"#, "")
        return s
    }

    // MARK: repeats

    private func norm(_ t: String) -> String {
        t.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ",;-–—…."))
    }

    /// A token can be the first half of a stutter unless it ends a sentence.
    private func endsSentence(_ t: String) -> Bool {
        if t.hasSuffix("...") || t.hasSuffix("…") { return false }
        return t.hasSuffix(".") || t.hasSuffix("?") || t.hasSuffix("!") || t.hasSuffix(":")
    }

    private func collapseRepeats(_ input: String) -> String {
        var t = input.split(separator: " ").map(String.init)
        var changed = true
        while changed {
            changed = false
            var n = 5
            while n >= 1 {
                var i = 0
                while i + 2 * n <= t.count {
                    let a = t[i..<i + n], b = t[i + n..<i + 2 * n]
                    let na = a.map(norm), nb = b.map(norm)
                    var same = na == nb && !na.contains("") && !a.contains(where: endsSentence)
                    if same && n == 1 {
                        let w = na[0]
                        if keepDoubled.contains(w) || w.contains(where: \.isNumber) { same = false }
                    }
                    if same {
                        // Keep the second copy (it carries the punctuation that follows),
                        // but keep the capital if the first one opened the sentence.
                        if let c = t[i].first, c.isUppercase, let d = t[i + n].first, d.isLowercase {
                            t[i + n] = t[i + n].prefix(1).uppercased() + t[i + n].dropFirst()
                        }
                        t.removeSubrange(i..<i + n)
                        changed = true
                    } else {
                        i += 1
                    }
                }
                n -= 1
            }
        }
        return t.joined(separator: " ")
    }

    // MARK: tidy

    private func tidy(_ input: String) -> String {
        var s = input
        s = sub(s, #"\s+"#, " ")
        s = sub(s, #"\s+([,.])"#, "$1")          // no space before , or . (French " ?" stays)
        s = sub(s, #",(?:\s*,)+"#, ",")           // ", ," -> ","
        s = sub(s, #"([.?!…])\s*[,;]+"#, "$1")    // "., " -> "."
        s = sub(s, #"^[\s,;.]+"#, "")             // nothing but punctuation up front
        s = sub(s, #",\s*$"#, "")                 // no trailing comma
        s = s.trimmingCharacters(in: .whitespaces)
        if let c = s.first, c.isLowercase {
            s = s.prefix(1).uppercased() + s.dropFirst()
        }
        return s
    }

    // MARK: regex helpers

    private func sub(_ s: String, _ pattern: String, _ template: String) -> String {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return s }
        return re.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: template)
    }

    private func replace(_ s: String, _ pattern: String, _ f: (NSTextCheckingResult, NSString) -> String) -> String {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return s }
        let ns = s as NSString
        var out = s as NSString
        for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)).reversed() {
            out = out.replacingCharacters(in: m.range, with: f(m, ns)) as NSString
        }
        return out as String
    }
}

/// Things Whisper makes up when it is handed near-silence.
let knownHallucinations: [String] = [
    "thank you.", "thanks for watching.", "thanks for watching!", "thank you for watching.",
    "you", "bye.", "merci.", "merci d'avoir regardé cette vidéo.", "merci d'avoir regardé cette vidéo !",
    "sous-titres réalisés par la communauté d'amara.org", "sous-titres réalisés para la communauté d'amara.org",
    "sous-titrage société radio-canada", "sous-titrage st' 501", ".", "...",
]
