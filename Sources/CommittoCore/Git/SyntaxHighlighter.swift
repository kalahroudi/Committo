import Foundation

/// A small lexical highlighter for diff lines: comments, strings, numbers, keywords and type names.
/// It reads one line at a time, carrying only whether a block comment is open, so it is approximate by design.
public enum SyntaxHighlighter {
    public enum Kind: Sendable, Equatable { case keyword, string, comment, number, type }
    /// UTF-16 offsets, for `NSRange`.
    public struct Token: Sendable, Equatable { public let range: Range<Int>; public let kind: Kind }

    public struct Language: Sendable {
        let keywords: Set<String>
        var line: [String] = ["//"]
        var block: (open: String, close: String)? = ("/*", "*/")
        var quotes: Set<Character> = ["\"", "'"]
        var caseInsensitive = false
        var types = true
    }

    /// Lines longer than this (minified files) are left plain.
    static let maxLength = 2_000

    static func words(_ s: String) -> Set<String> { Set(s.split(separator: " ").map(String.init)) }
    static let cLike = "break case catch class const continue default do else enum extends false final finally for goto if import in interface new null package private protected public return static struct super switch this throw throws true try typedef union void volatile while"

    static let languages: [String: Language] = {
        var out: [String: Language] = [:]
        func add(_ extensions: String, _ l: Language) { for e in extensions.split(separator: " ") { out[String(e)] = l } }
        add("swift", Language(keywords: words("actor any as associatedtype async await break case catch class continue default defer deinit do else enum extension fallthrough false fileprivate final for func guard if import in indirect init inout internal is lazy let mutating nil nonisolated open operator override private protocol public repeat rethrows return self some static struct subscript super switch throw throws true try typealias var weak where while"), quotes: ["\""]))
        add("c h m mm cc cpp cxx hpp", Language(keywords: words(cLike + " auto bool char double float int long namespace nullptr register short signed sizeof template unsigned using virtual include define ifdef ifndef endif")))
        add("java kt kts scala groovy gradle", Language(keywords: words(cLike + " abstract as boolean byte char data double float fun implements instanceof int internal is long object open override sealed short suspend val var when yield def")))
        add("cs", Language(keywords: words(cLike + " abstract as async await base bool decimal delegate event explicit get internal is lock namespace object out override params readonly ref sealed set string using var virtual yield")))
        add("js jsx mjs cjs ts tsx", Language(keywords: words(cLike + " abstract any as async await boolean declare delete export from function get implements instanceof keyof let namespace never number of readonly set string symbol type typeof undefined var yield"), quotes: ["\"", "'", "`"]))
        add("go", Language(keywords: words("break case chan const continue default defer else fallthrough false for func go goto if import interface map nil package range return select struct switch true type var"), quotes: ["\"", "'", "`"]))
        add("rs", Language(keywords: words("as async await break const continue crate dyn else enum extern false fn for if impl in let loop match mod move mut pub ref return self Self static struct super trait true type unsafe use where while"), quotes: ["\""]))
        add("py pyi", Language(keywords: words("and as assert async await break class continue def del elif else except False finally for from global if import in is lambda None nonlocal not or pass raise return True try while with yield match case self"), line: ["#"], block: nil))
        add("rb rake gemspec", Language(keywords: words("alias and begin break case class def defined do else elsif end ensure false for if in module next nil not or redo rescue retry return self super then true undef unless until when while yield require"), line: ["#"], block: nil))
        add("sh bash zsh fish", Language(keywords: words("case do done elif else esac export fi for function if in local readonly return select then until while echo set unset source exit"), line: ["#"], block: nil, types: false))
        add("yml yaml toml", Language(keywords: words("true false null yes no on off"), line: ["#"], block: nil, types: false))
        add("json", Language(keywords: words("true false null"), line: [], block: nil, quotes: ["\""], types: false))
        add("php", Language(keywords: words(cLike + " abstract as echo elseif endif fn foreach function global implements include instanceof isset namespace require trait use var yield"), line: ["//", "#"]))
        add("sql", Language(keywords: words("add all alter and as asc between by case check column constraint create cross database default delete desc distinct drop else end exists foreign from full group having in index inner insert into is join key left like limit not null on or order outer primary references right select set table then union unique update values view when where with"), line: ["--"], quotes: ["'"], caseInsensitive: true, types: false))
        add("lua", Language(keywords: words("and break do else elseif end false for function goto if in local nil not or repeat return then true until while"), line: ["--"], block: ("--[[", "]]")))
        add("html htm xml xhtml svg plist vue svelte md markdown", Language(keywords: [], line: [], block: ("<!--", "-->"), quotes: ["\""], types: false))
        add("css scss less", Language(keywords: words("important media import supports keyframes from to"), line: ["//"], types: false))
        add("dart", Language(keywords: words(cLike + " abstract as async await dynamic factory final get is late mixin required set var with yield")))
        add("ex exs erl", Language(keywords: words("after case catch cond def defmodule defp do else end false fn for if import nil receive require rescue true try unless use when with"), line: ["#", "%"], block: nil))
        add("r", Language(keywords: words("if else for while repeat function return next break TRUE FALSE NULL NA Inf in library"), line: ["#"], block: nil, types: false))
        add("tf hcl", Language(keywords: words("data false for if in locals module null output provider resource terraform true variable"), line: ["#", "//"], types: false))
        add("dockerfile", Language(keywords: words("ADD ARG CMD COPY ENTRYPOINT ENV EXPOSE FROM HEALTHCHECK LABEL ONBUILD RUN SHELL STOPSIGNAL USER VOLUME WORKDIR AS"), line: ["#"], block: nil, types: false))
        add("makefile mk", Language(keywords: words("define else endef endif export ifdef ifeq ifndef ifneq include override unexport"), line: ["#"], block: nil, types: false))
        return out
    }()

    /// Nil for a file type that isn't known; its lines stay plain.
    public static func language(for path: String) -> Language? {
        let name = (path as NSString).lastPathComponent.lowercased()
        let ext = (name as NSString).pathExtension
        return languages[ext.isEmpty ? name : ext]
    }

    public static func tokens(_ line: String, in language: Language, inComment: inout Bool) -> [Token] {
        let c = Array(line)
        guard c.count <= maxLength else { return [] }
        var offsets = [0]
        for ch in c { offsets.append(offsets[offsets.count - 1] + ch.utf16.count) }
        var out: [Token] = []
        func add(_ a: Int, _ b: Int, _ k: Kind) { if b > a { out.append(Token(range: offsets[a]..<offsets[b], kind: k)) } }
        func starts(_ s: String, at i: Int) -> Bool {
            var j = i
            for ch in s { guard j < c.count, c[j] == ch else { return false }; j += 1 }
            return true
        }
        /// Index just past the block comment's end, or nil if it stays open.
        func close(from i: Int) -> Int? {
            guard let end = language.block?.close else { return nil }
            var j = i
            while j < c.count { if starts(end, at: j) { return j + end.count }; j += 1 }
            return nil
        }
        var i = 0
        if inComment {
            guard let e = close(from: 0) else { add(0, c.count, .comment); return out }
            add(0, e, .comment); inComment = false; i = e
        }
        while i < c.count {
            let ch = c[i]
            if let b = language.block, starts(b.open, at: i) {
                if let e = close(from: i + b.open.count) { add(i, e, .comment); i = e; continue }
                add(i, c.count, .comment); inComment = true; break
            }
            if language.line.contains(where: { starts($0, at: i) }) { add(i, c.count, .comment); break }
            if language.quotes.contains(ch) {
                var j = i + 1
                while j < c.count && c[j] != ch { j += c[j] == "\\" ? 2 : 1 }
                // An unmatched quote (an apostrophe in prose, a Rust lifetime) is not a string.
                if j < c.count { add(i, j + 1, .string); i = j + 1; continue }
                i += 1; continue
            }
            if ch.isNumber {
                var j = i + 1
                while j < c.count && (c[j].isHexDigit || "._xob".contains(c[j])) { j += 1 }
                add(i, j, .number); i = j; continue
            }
            if ch.isLetter || ch == "_" {
                var j = i + 1
                while j < c.count && (c[j].isLetter || c[j].isNumber || c[j] == "_") { j += 1 }
                let word = String(c[i..<j])
                if language.keywords.contains(language.caseInsensitive ? word.lowercased() : word) { add(i, j, .keyword) }
                else if language.types && ch.isUppercase && word.contains(where: \.isLowercase) { add(i, j, .type) }
                i = j; continue
            }
            i += 1
        }
        return out
    }

    /// Tokens for every line of a diff by line id. The old and new sides each keep their own comment state.
    public static func tokens(for diff: FileDiff) -> [Int: [Token]] {
        guard let language = language(for: diff.path) else { return [:] }
        var out: [Int: [Token]] = [:]
        for h in diff.hunks {
            var old = false, new = false
            for l in h.lines where l.kind != .header {
                if l.kind == .removed { out[l.id] = tokens(l.text, in: language, inComment: &old) }
                else {
                    out[l.id] = tokens(l.text, in: language, inComment: &new)
                    if l.kind == .context { old = new }
                }
            }
        }
        return out
    }
}
