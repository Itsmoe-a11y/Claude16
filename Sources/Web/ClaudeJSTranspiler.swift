import Foundation

/// Lexical JS transpiler + ESM dependency extractor for running ES2022+ Rolldown modules on iOS 16.0 WebKit.
/// Transforms:
/// 1. RegExp literals containing lookbehind `(?<=` / `(?<!` (or duplicate named groups / `/v` / modifiers fallback) -> `__claudeRX("pattern","flags")`
/// 2. Class `static { ... }` blocks -> `static #_$sbN=(()=>{...})();` (preserving `this`/`super`/non-enumerability)
/// 3. `import.meta.url` / `import.meta.resolve` / dynamic `import(...)` -> runtime bridges
/// 4. Top-level ESM `import` / `export` declarations -> module factory using `__clGet` / `__clDef` / `__clReexport`
enum ClaudeJSTranspiler {
    struct TranspileResult: Sendable {
        let code: String
        let staticDeps: [String]
        let hasTopLevelAwait: Bool
    }

    static func resolveModuleURL(_ specifier: String, baseURL: String, importMap: [String: String]) -> String {
        if let mapped = lookupImportMap(specifier, importMap: importMap) {
            return mapped
        }
        if specifier.hasPrefix("http://") || specifier.hasPrefix("https://") || specifier.hasPrefix("blob:") || specifier.hasPrefix("data:") {
            return lookupImportMap(specifier, importMap: importMap) ?? specifier
        }
        guard let base = URL(string: baseURL),
              let resolved = URL(string: specifier, relativeTo: base)?.absoluteString else {
            return specifier
        }
        return lookupImportMap(resolved, importMap: importMap) ?? resolved
    }

    private static func lookupImportMap(_ key: String, importMap: [String: String]) -> String? {
        if let exact = importMap[key], !exact.isEmpty {
            return exact
        }
        // Longest trailing-slash prefix match per WHATWG Import Maps spec
        var bestPrefix = ""
        var bestTarget = ""
        for (k, v) in importMap where k.hasSuffix("/") && key.hasPrefix(k) && k.count > bestPrefix.count {
            bestPrefix = k
            bestTarget = v
        }
        if !bestPrefix.isEmpty {
            let remainder = String(key.dropFirst(bestPrefix.count))
            return bestTarget + remainder
        }
        return nil
    }

    static func canonicalKey(_ urlString: String) -> String {
        guard var comps = URLComponents(string: urlString) else { return urlString }
        if let items = comps.queryItems, items.contains(where: { $0.name == "again" && $0.value == "1" }) {
            let filtered = items.filter { !($0.name == "again" && $0.value == "1") }
            comps.queryItems = filtered.isEmpty ? nil : filtered
        } else if comps.query == "again=1" {
            comps.query = nil
        }
        return comps.string ?? urlString
    }

    static func transpileModule(
        source: String,
        moduleURL: String,
        importMap: [String: String]
    ) -> TranspileResult {
        var lexer = JSModuleTranspiler(source: source, moduleURL: moduleURL, importMap: importMap)
        return lexer.run()
    }
}

private struct JSModuleTranspiler {
    private let bytes: [UInt8]
    private let n: Int
    private let moduleURL: String
    private let escapedModuleURL: String
    private let importMap: [String: String]

    private var out = ""
    private var leadingDirectives = ""
    private var hoistedExports = ""
    private var footerExports = ""
    private var staticDeps: [String] = []
    private var seenDeps: Set<String> = []
    private var sbCounter = 0
    private var depCounter = 0
    private var hasTopLevelAwait = false

    private static let regexKeywords: Set<String> = [
        "return", "throw", "case", "delete", "void", "typeof",
        "await", "yield", "in", "instanceof", "new", "else",
        "do", "export", "default"
    ]

    private static let exprBracePrevWords: Set<String> = [
        "return", "throw", "case", "yield", "await", "typeof",
        "void", "delete", "new", "in", "instanceof", "default", "of"
    ]

    private static let controlConditionKeywords: Set<String> = [
        "if", "while", "with"
    ]

    private static let asiLineKeywords: Set<String> = [
        "break", "continue", "debugger", "return", "throw"
    ]

    private enum BraceKind {
        case block
        case expr
        case templateExpr
    }

    private enum ParenKind {
        case normal
        case controlCondition
        case forHeader
    }

    init(source: String, moduleURL: String, importMap: [String: String]) {
        self.bytes = Array(source.utf8)
        self.n = self.bytes.count
        self.moduleURL = moduleURL
        self.escapedModuleURL = Self.jsStringEscape(moduleURL)
        self.importMap = importMap
        self.out.reserveCapacity(self.n + 2048)
    }

    private init(
        bytes: [UInt8],
        moduleURL: String,
        escapedModuleURL: String,
        importMap: [String: String],
        sbCounter: Int,
        depCounter: Int,
        seenDeps: Set<String>,
        staticDeps: [String]
    ) {
        self.bytes = bytes
        self.n = bytes.count
        self.moduleURL = moduleURL
        self.escapedModuleURL = escapedModuleURL
        self.importMap = importMap
        self.sbCounter = sbCounter
        self.depCounter = depCounter
        self.seenDeps = seenDeps
        self.staticDeps = staticDeps
        self.out.reserveCapacity(self.n + 256)
    }

    mutating func run() -> ClaudeJSTranspiler.TranspileResult {
        var i = 0
        // Skip leading UTF-8 BOM if present
        if n >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF {
            i = 3
        }
        // Strip ES2023 hashbang `#!...` at start since modules execute inside a wrapper function
        if i + 1 < n && bytes[i] == 0x23 && bytes[i + 1] == 0x21 {
            i = scanLineCommentEnd(from: i + 2)
        }
        // Preserve leading directive prologue (e.g., "use strict";) before hoisted exports
        i = consumeLeadingDirectives(from: i)
        transpileLoop(startAt: i, allowTopLevelESM: true)

        var combined = leadingDirectives + hoistedExports
        if !hoistedExports.isEmpty {
            combined += "\n"
        }
        combined += out
        if !footerExports.isEmpty {
            combined += "\n;\(footerExports)"
        }
        return ClaudeJSTranspiler.TranspileResult(
            code: combined,
            staticDeps: staticDeps,
            hasTopLevelAwait: hasTopLevelAwait
        )
    }

    private mutating func consumeLeadingDirectives(from start: Int) -> Int {
        var cur = start
        while cur < n {
            let wsSkipped = skipWSComments(from: cur)
            guard wsSkipped < n, (bytes[wsSkipped] == 0x22 || bytes[wsSkipped] == 0x27) else {
                break
            }
            let strEnd = scanStringLiteral(from: wsSkipped, quote: bytes[wsSkipped])
            var afterStr = skipSameLineWSComments(from: strEnd)
            let isDirectiveEnd = (afterStr >= n)
                || (bytes[afterStr] == 0x3B)
                || isLineTerminator(at: afterStr)
            guard isDirectiveEnd else { break }
            if afterStr < n && bytes[afterStr] == 0x3B {
                afterStr += 1
            }
            leadingDirectives += String(decoding: bytes[cur..<afterStr], as: UTF8.self) + "\n"
            cur = afterStr
        }
        return cur
    }

    private mutating func transpileLoop(startAt start: Int, allowTopLevelESM: Bool) {
        var i = start
        var regexExpected = true
        var braceStack: [BraceKind] = []
        var parenStack: [ParenKind] = []
        var prevWord = ""
        var prevWasDot = false
        var lastSigByte: UInt8 = 0
        var sawNewlineSinceToken = false
        var pendingForHeader = false

        while i < n {
            let wsLen = wsByteLength(at: i)
            if wsLen > 0 {
                if isLineTerminator(at: i) {
                    sawNewlineSinceToken = true
                    if !prevWasDot && Self.asiLineKeywords.contains(prevWord) {
                        regexExpected = true
                    }
                }
                appendRange(i..<(i + wsLen))
                i += wsLen
                continue
            }

            let c = bytes[i]

            // Private identifier `#name` — tokenize atomically so `#import()` isn't misread as `import()`
            if c == 0x23 /* # */ {
                if i + 1 < n && isIdentStart(at: i + 1) {
                    let end = scanIdent(from: i + 1)
                    appendRange(i..<end)
                    i = end
                    regexExpected = false
                    prevWord = ""
                    prevWasDot = false
                    lastSigByte = bytes[end - 1]
                    sawNewlineSinceToken = false
                    continue
                }
                appendByte(c)
                i += 1
                continue
            }

            if c == 0x2F /* / */ {
                if i + 1 < n {
                    let nc = bytes[i + 1]
                    if nc == 0x2F /* // */ {
                        let end = scanLineCommentEnd(from: i + 2)
                        appendRange(i..<end)
                        i = end
                        continue
                    }
                    if nc == 0x2A /* star */ {
                        let end = scanBlockCommentEnd(from: i + 2)
                        appendRange(i..<end)
                        i = end
                        continue
                    }
                }
                if regexExpected {
                    let (pat, flags, end) = scanRegexLiteral(from: i)
                    if needsLookbehindRuntime(pat: pat, flags: flags) {
                        ensureSeparatorIfNeeded()
                        out += "__claudeRX(\"\(Self.jsRegexPatternEscape(pat))\",\"\(flags)\")"
                    } else {
                        appendRange(i..<end)
                    }
                    i = end
                    regexExpected = false
                    prevWord = ""
                    prevWasDot = false
                    lastSigByte = 0x2F
                    sawNewlineSinceToken = false
                    continue
                } else {
                    // Division `/` always expects an expression (potentially a regex literal) next!
                    appendByte(0x2F)
                    i += 1
                    regexExpected = true
                    prevWord = ""
                    prevWasDot = false
                    lastSigByte = 0x2F
                    sawNewlineSinceToken = false
                    pendingForHeader = false
                    continue
                }
            }

            if c == 0x22 /* " */ || c == 0x27 /* ' */ {
                let end = scanStringLiteral(from: i, quote: c)
                appendRange(i..<end)
                i = end
                regexExpected = false
                prevWord = ""
                prevWasDot = false
                lastSigByte = c
                sawNewlineSinceToken = false
                pendingForHeader = false
                continue
            }

            if c == 0x60 /* ` */ {
                let (end, enteredExpr) = scanTemplateSegment(from: i + 1)
                appendRange(i..<end)
                i = end
                if enteredExpr {
                    braceStack.append(.templateExpr)
                    regexExpected = true
                    lastSigByte = 0x7B
                } else {
                    regexExpected = false
                    lastSigByte = 0x60
                }
                prevWord = ""
                prevWasDot = false
                sawNewlineSinceToken = false
                pendingForHeader = false
                continue
            }

            if c == 0x7D /* } */ {
                if let top = braceStack.last, top == .templateExpr {
                    braceStack.removeLast()
                    appendByte(0x7D)
                    let (end, enteredExpr) = scanTemplateSegment(from: i + 1)
                    appendRange((i + 1)..<end)
                    i = end
                    if enteredExpr {
                        braceStack.append(.templateExpr)
                        regexExpected = true
                        lastSigByte = 0x7B
                    } else {
                        regexExpected = false
                        lastSigByte = 0x60
                    }
                    prevWord = ""
                    prevWasDot = false
                    sawNewlineSinceToken = false
                    continue
                }
                let closed = braceStack.popLast() ?? .block
                appendByte(0x7D)
                i += 1
                regexExpected = (closed == .block)
                prevWord = ""
                prevWasDot = false
                lastSigByte = 0x7D
                sawNewlineSinceToken = false
                pendingForHeader = false
                continue
            }

            if c == 0x7B /* { */ {
                let isExprBrace = regexExpected
                    && (Self.isExprBracePunct(lastSigByte) || Self.exprBracePrevWords.contains(prevWord))
                braceStack.append(isExprBrace ? .expr : .block)
                appendByte(0x7B)
                i += 1
                regexExpected = true
                prevWord = ""
                prevWasDot = false
                lastSigByte = 0x7B
                sawNewlineSinceToken = false
                pendingForHeader = false
                continue
            }

            if c == 0x28 /* ( */ {
                let kind: ParenKind
                if pendingForHeader {
                    kind = .forHeader
                } else if !prevWasDot && Self.controlConditionKeywords.contains(prevWord) {
                    kind = .controlCondition
                } else {
                    kind = .normal
                }
                pendingForHeader = false
                parenStack.append(kind)
                appendByte(0x28)
                i += 1
                regexExpected = true
                prevWord = ""
                prevWasDot = false
                lastSigByte = 0x28
                sawNewlineSinceToken = false
                continue
            }

            if c == 0x29 /* ) */ {
                let kind = parenStack.popLast() ?? .normal
                appendByte(0x29)
                i += 1
                regexExpected = (kind == .controlCondition || kind == .forHeader)
                prevWord = ""
                prevWasDot = false
                lastSigByte = 0x29
                sawNewlineSinceToken = false
                pendingForHeader = false
                continue
            }

            if c == 0x5D /* ] */ {
                appendByte(c)
                i += 1
                regexExpected = false
                prevWord = ""
                prevWasDot = false
                lastSigByte = c
                sawNewlineSinceToken = false
                pendingForHeader = false
                continue
            }

            if c == 0x2E /* . */ {
                if i + 2 < n && bytes[i + 1] == 0x2E && bytes[i + 2] == 0x2E {
                    // Spread `...` expects an expression (`...import.meta.url`), NOT property access!
                    appendRange(i..<(i + 3))
                    i += 3
                    regexExpected = true
                    prevWord = ""
                    prevWasDot = false
                    lastSigByte = 0x2C
                    sawNewlineSinceToken = false
                    pendingForHeader = false
                    continue
                }
                appendByte(c)
                i += 1
                regexExpected = false
                prevWord = ""
                prevWasDot = true
                lastSigByte = c
                sawNewlineSinceToken = false
                continue
            }

            if isPunctRegexExpected(c) {
                if (c == 0x2B || c == 0x2D), i + 1 < n, bytes[i + 1] == c {
                    appendRange(i..<(i + 2))
                    i += 2
                    regexExpected = false
                    lastSigByte = c
                } else {
                    appendByte(c)
                    i += 1
                    regexExpected = true
                    lastSigByte = c
                }
                prevWord = ""
                prevWasDot = false
                sawNewlineSinceToken = false
                pendingForHeader = false
                continue
            }

            if isDigit(c) {
                let end = scanNumber(from: i)
                appendRange(i..<end)
                i = end
                regexExpected = false
                prevWord = ""
                prevWasDot = false
                lastSigByte = 0x30
                sawNewlineSinceToken = false
                pendingForHeader = false
                continue
            }

            if isIdentStart(at: i) {
                let end = scanIdent(from: i)
                let word = String(decoding: bytes[i..<end], as: UTF8.self)
                let normalDepth = braceStack.reduce(0) { $0 + ($1 == .templateExpr ? 0 : 1) }

                // 1. Class `static { ... }` block -> private static field arrow initializer (preserves `this`, `super`, and non-enumerability)
                if !prevWasDot && word == "static" {
                    let p = skipWSComments(from: end)
                    if p < n && bytes[p] == 0x7B /* { */ {
                        let (blockEnd, foundClose) = findBalancedBraceEnd(openBraceIndex: p)
                        let sliceEnd = foundClose ? max(p + 1, blockEnd - 1) : blockEnd
                        let innerSlice = Array(bytes[min(p + 1, sliceEnd)..<sliceEnd])
                        var innerTranspiler = JSModuleTranspiler(
                            bytes: innerSlice,
                            moduleURL: moduleURL,
                            escapedModuleURL: escapedModuleURL,
                            importMap: importMap,
                            sbCounter: sbCounter,
                            depCounter: depCounter,
                            seenDeps: seenDeps,
                            staticDeps: staticDeps
                        )
                        innerTranspiler.transpileLoop(startAt: 0, allowTopLevelESM: false)
                        sbCounter = innerTranspiler.sbCounter
                        depCounter = innerTranspiler.depCounter
                        seenDeps = innerTranspiler.seenDeps
                        staticDeps = innerTranspiler.staticDeps

                        let name = "#_$sb\(sbCounter)"
                        sbCounter += 1
                        out += "static \(name)=(()=>{\(innerTranspiler.out)})();"
                        i = blockEnd
                        regexExpected = true
                        prevWord = ""
                        prevWasDot = false
                        lastSigByte = 0x3B
                        sawNewlineSinceToken = false
                        pendingForHeader = false
                        continue
                    }
                }

                // 2. `import.meta` / dynamic `import(...)` / top-level `import`
                if !prevWasDot && word == "import" {
                    let p = skipWSComments(from: end)
                    if p < n && bytes[p] == 0x2E /* . */ {
                        let p2 = skipWSComments(from: p + 1)
                        let metaEnd = scanIdent(from: p2)
                        let metaWord = String(decoding: bytes[p2..<metaEnd], as: UTF8.self)
                        if metaWord == "meta" {
                            let p3 = skipWSComments(from: metaEnd)
                            if p3 < n && bytes[p3] == 0x2E {
                                let p4 = skipWSComments(from: p3 + 1)
                                let propEnd = scanIdent(from: p4)
                                let prop = String(decoding: bytes[p4..<propEnd], as: UTF8.self)
                                if prop == "url" {
                                    ensureSeparatorIfNeeded()
                                    out += "\"\(escapedModuleURL)\""
                                    i = propEnd
                                    regexExpected = false; prevWord = ""; prevWasDot = false; lastSigByte = 0x22
                                    sawNewlineSinceToken = false; pendingForHeader = false
                                    continue
                                } else if prop == "resolve" {
                                    ensureSeparatorIfNeeded()
                                    out += "((s)=>__clResolveMeta(s,\"\(escapedModuleURL)\"))"
                                    i = propEnd
                                    regexExpected = false; prevWord = ""; prevWasDot = false; lastSigByte = 0x29
                                    sawNewlineSinceToken = false; pendingForHeader = false
                                    continue
                                }
                            }
                            ensureSeparatorIfNeeded()
                            out += "({url:\"\(escapedModuleURL)\",resolve:(s)=>__clResolveMeta(s,\"\(escapedModuleURL)\")})"
                            i = metaEnd
                            regexExpected = false; prevWord = ""; prevWasDot = false; lastSigByte = 0x29
                            sawNewlineSinceToken = false; pendingForHeader = false
                            continue
                        }
                    } else if p < n && bytes[p] == 0x28 /* ( */ {
                        // Do NOT rewrite class/object method definitions like `{ import(x) { ... } }`
                        let afterParen = findBalancedParenEnd(openParenIndex: p)
                        let afterClose = skipWSComments(from: afterParen)
                        let isMethodDef = afterClose < n && bytes[afterClose] == 0x7B
                        if !isMethodDef {
                            ensureSeparatorIfNeeded()
                            out += "__clDyn(\"\(escapedModuleURL)\","
                            parenStack.append(.normal)
                            i = p + 1
                            regexExpected = true; prevWord = ""; prevWasDot = false; lastSigByte = 0x28
                            sawNewlineSinceToken = false; pendingForHeader = false
                            continue
                        }
                    } else if allowTopLevelESM && normalDepth == 0 && parenStack.isEmpty {
                        let nextAfter = parseTopLevelImport(from: end)
                        i = nextAfter
                        regexExpected = true; prevWord = ""; prevWasDot = false; lastSigByte = 0x3B
                        sawNewlineSinceToken = false; pendingForHeader = false
                        continue
                    }
                }

                // 3. Top-level `export` declaration
                if allowTopLevelESM && !prevWasDot && normalDepth == 0 && parenStack.isEmpty && word == "export" {
                    let nextAfter = parseTopLevelExport(from: end)
                    i = nextAfter
                    regexExpected = true; prevWord = ""; prevWasDot = false; lastSigByte = 0x3B
                    sawNewlineSinceToken = false; pendingForHeader = false
                    continue
                }

                if allowTopLevelESM && !prevWasDot && normalDepth == 0 && parenStack.isEmpty && word == "await" {
                    // Only treat bare statement-level `await` as TLA (not `async` arrows at depth 0)
                    // Note: conservative check only if statement clearly starts at root level without surrounding `=>`
                    if lastSigByte == 0 || lastSigByte == 0x3B || lastSigByte == 0x7D || sawNewlineSinceToken {
                        hasTopLevelAwait = true
                    }
                }

                appendRange(i..<end)
                i = end
                let inFor = (parenStack.last == .forHeader)
                if !prevWasDot {
                    if word == "for" {
                        pendingForHeader = true
                    } else if pendingForHeader && word == "await" {
                        pendingForHeader = true
                    } else {
                        pendingForHeader = false
                    }
                    regexExpected = Self.regexKeywords.contains(word) || (inFor && word == "of")
                } else {
                    pendingForHeader = false
                    regexExpected = false
                }
                prevWord = word
                prevWasDot = false
                lastSigByte = bytes[end - 1]
                sawNewlineSinceToken = false
                continue
            }

            appendByte(c)
            i += 1
            sawNewlineSinceToken = false
            pendingForHeader = false
        }
    }

    // MARK: - Top-level ESM Rewriters

    private mutating func addDep(_ spec: String) -> String {
        let resolved = ClaudeJSTranspiler.resolveModuleURL(spec, baseURL: moduleURL, importMap: importMap)
        if !seenDeps.contains(resolved) {
            seenDeps.insert(resolved)
            staticDeps.append(resolved)
        }
        return resolved
    }

    private func consumeImportAttributes(from start: Int) -> Int {
        var cur = skipWSComments(from: start)
        if cur < n && isIdentStart(at: cur) {
            let wEnd = scanIdent(from: cur)
            let kw = String(decoding: bytes[cur..<wEnd], as: UTF8.self)
            if kw == "with" || kw == "assert" {
                let bPos = skipWSComments(from: wEnd)
                if bPos < n && bytes[bPos] == 0x7B {
                    let (bEnd, _) = findBalancedBraceEnd(openBraceIndex: bPos)
                    cur = skipWSComments(from: bEnd)
                }
            }
        }
        if cur < n && bytes[cur] == 0x3B { cur += 1 }
        return cur
    }

    private mutating func parseTopLevelImport(from afterImport: Int) -> Int {
        let p = skipWSComments(from: afterImport)
        guard p < n else { return n }

        // import "side.js" [with { ... }]
        if bytes[p] == 0x22 || bytes[p] == 0x27 {
            let strEnd = scanStringLiteral(from: p, quote: bytes[p])
            let spec = decodeJSStringToken(p..<strEnd)
            _ = addDep(spec)
            return consumeImportAttributes(from: strEnd)
        }

        // Scan import clause up to `from` while properly skipping comments & string literals
        let clauseStart = p
        var fromKeywordStart = p
        var cur = p
        var braceD = 0
        while cur < n {
            let ws = wsByteLength(at: cur)
            if ws > 0 { cur += ws; continue }
            let c = bytes[cur]
            if c == 0x2F && cur + 1 < n {
                if bytes[cur + 1] == 0x2F { cur = scanLineCommentEnd(from: cur + 2); continue }
                if bytes[cur + 1] == 0x2A { cur = scanBlockCommentEnd(from: cur + 2); continue }
            }
            if c == 0x22 || c == 0x27 {
                cur = scanStringLiteral(from: cur, quote: c)
                continue
            }
            if c == 0x7B { braceD += 1; cur += 1; continue }
            if c == 0x7D { braceD = max(0, braceD - 1); cur += 1; continue }
            if braceD == 0 && isIdentStart(at: cur) {
                let wEnd = scanIdent(from: cur)
                if String(decoding: bytes[cur..<wEnd], as: UTF8.self) == "from" {
                    fromKeywordStart = cur
                    cur = wEnd
                    break
                }
                cur = wEnd
                continue
            }
            cur += 1
        }
        cur = skipWSComments(from: cur)
        guard cur < n && (bytes[cur] == 0x22 || bytes[cur] == 0x27) else {
            return cur
        }
        let strEnd = scanStringLiteral(from: cur, quote: bytes[cur])
        let spec = decodeJSStringToken(cur..<strEnd)
        let resolved = addDep(spec)
        let escResolved = Self.jsStringEscape(resolved)
        let end = consumeImportAttributes(from: strEnd)

        let clauseRange = clauseStart..<fromKeywordStart
        let parsedClause = parseImportClause(in: clauseRange)

        if let ns = parsedClause.namespace, let def = parsedClause.defaultName {
            let tmp = "_$d\(depCounter)"; depCounter += 1
            out += ";var \(tmp)=__clGet(\"\(escResolved)\"),\(def)=\(tmp).default,\(ns)=\(tmp);"
        } else if !parsedClause.named.isEmpty, let def = parsedClause.defaultName {
            let obj = formatDestructurePairs(parsedClause.named)
            let tmp = "_$d\(depCounter)"; depCounter += 1
            out += ";var \(tmp)=__clGet(\"\(escResolved)\"),\(def)=\(tmp).default,\(obj)=\(tmp);"
        } else if !parsedClause.named.isEmpty {
            let obj = formatDestructurePairs(parsedClause.named)
            out += ";var \(obj)=__clGet(\"\(escResolved)\");"
        } else if let ns = parsedClause.namespace {
            out += ";var \(ns)=__clGet(\"\(escResolved)\");"
        } else if let def = parsedClause.defaultName {
            out += ";var \(def)=__clGet(\"\(escResolved)\").default;"
        }

        return end
    }

    private struct ParsedImportClause {
        var defaultName: String?
        var namespace: String?
        var named: [(imported: String, isString: Bool, local: String)] = []
    }

    private func parseImportClause(in range: Range<Int>) -> ParsedImportClause {
        var res = ParsedImportClause()
        var cur = skipWSComments(from: range.lowerBound, limit: range.upperBound)
        while cur < range.upperBound {
            let c = bytes[cur]
            if c == 0x2C /* , */ {
                cur = skipWSComments(from: cur + 1, limit: range.upperBound)
                continue
            }
            if c == 0x7B /* { */ {
                let (bEnd, _) = findBalancedBraceEnd(openBraceIndex: cur)
                let innerEnd = min(bEnd, range.upperBound)
                res.named = parseSpecifierPairs(from: cur + 1, to: max(cur + 1, innerEnd - 1))
                cur = skipWSComments(from: bEnd, limit: range.upperBound)
                continue
            }
            if c == 0x2A /* * */ {
                cur = skipWSComments(from: cur + 1, limit: range.upperBound)
                if cur < range.upperBound && isIdentStart(at: cur) {
                    let kwEnd = scanIdent(from: cur)
                    if String(decoding: bytes[cur..<kwEnd], as: UTF8.self) == "as" {
                        let nsStart = skipWSComments(from: kwEnd, limit: range.upperBound)
                        if nsStart < range.upperBound && isIdentStart(at: nsStart) {
                            let nsEnd = scanIdent(from: nsStart)
                            res.namespace = String(decoding: bytes[nsStart..<nsEnd], as: UTF8.self)
                            cur = skipWSComments(from: nsEnd, limit: range.upperBound)
                            continue
                        }
                    }
                }
                cur += 1
                continue
            }
            if isIdentStart(at: cur) {
                let idEnd = scanIdent(from: cur)
                res.defaultName = String(decoding: bytes[cur..<idEnd], as: UTF8.self)
                cur = skipWSComments(from: idEnd, limit: range.upperBound)
                continue
            }
            cur += 1
        }
        return res
    }

    private func parseSpecifierPairs(from start: Int, to end: Int) -> [(imported: String, isString: Bool, local: String)] {
        var pairs: [(String, Bool, String)] = []
        var cur = skipWSComments(from: start, limit: end)
        while cur < end {
            if bytes[cur] == 0x2C {
                cur = skipWSComments(from: cur + 1, limit: end)
                continue
            }
            if bytes[cur] == 0x7D { break }

            let firstToken: String
            let firstIsStr: Bool
            if bytes[cur] == 0x22 || bytes[cur] == 0x27 {
                let sEnd = scanStringLiteral(from: cur, quote: bytes[cur])
                firstToken = decodeJSStringToken(cur..<min(sEnd, end))
                firstIsStr = true
                cur = sEnd
            } else if isIdentStart(at: cur) {
                let iEnd = scanIdent(from: cur)
                firstToken = String(decoding: bytes[cur..<min(iEnd, end)], as: UTF8.self)
                firstIsStr = false
                cur = iEnd
            } else {
                cur += 1
                continue
            }

            var secondToken = firstToken
            cur = skipWSComments(from: cur, limit: end)
            if cur < end && isIdentStart(at: cur) {
                let kwEnd = scanIdent(from: cur)
                if String(decoding: bytes[cur..<min(kwEnd, end)], as: UTF8.self) == "as" {
                    cur = skipWSComments(from: kwEnd, limit: end)
                    if cur < end && (bytes[cur] == 0x22 || bytes[cur] == 0x27) {
                        let s2End = scanStringLiteral(from: cur, quote: bytes[cur])
                        secondToken = decodeJSStringToken(cur..<min(s2End, end))
                        cur = s2End
                    } else if cur < end && isIdentStart(at: cur) {
                        let i2End = scanIdent(from: cur)
                        secondToken = String(decoding: bytes[cur..<min(i2End, end)], as: UTF8.self)
                        cur = i2End
                    }
                }
            }
            pairs.append((firstToken, firstIsStr, secondToken))
            cur = skipWSComments(from: cur, limit: end)
        }
        return pairs
    }

    private func formatDestructurePairs(_ pairs: [(imported: String, isString: Bool, local: String)]) -> String {
        let items = pairs.map { p -> String in
            if p.isString {
                return "\"\(Self.jsStringEscape(p.imported))\": \(p.local)"
            }
            return p.imported == p.local ? p.local : "\(p.imported): \(p.local)"
        }
        return "{\(items.joined(separator: ","))}"
    }

    private mutating func parseTopLevelExport(from afterExport: Int) -> Int {
        let p = skipWSComments(from: afterExport)
        guard p < n else { return n }

        // 1. export { a as b, "c-d" as e } [from "..."] [with { ... }]
        if bytes[p] == 0x7B {
            let (closeIdx, foundClose) = findBalancedBraceEnd(openBraceIndex: p)
            let innerEnd = foundClose ? max(p + 1, closeIdx - 1) : closeIdx
            var afterBrace = skipWSComments(from: closeIdx)

            var reexportURL: String? = nil
            if afterBrace < n && isIdentStart(at: afterBrace) {
                let wEnd = scanIdent(from: afterBrace)
                if String(decoding: bytes[afterBrace..<wEnd], as: UTF8.self) == "from" {
                    let qPos = skipWSComments(from: wEnd)
                    if qPos < n && (bytes[qPos] == 0x22 || bytes[qPos] == 0x27) {
                        let sEnd = scanStringLiteral(from: qPos, quote: bytes[qPos])
                        reexportURL = addDep(decodeJSStringToken(qPos..<sEnd))
                        afterBrace = consumeImportAttributes(from: sEnd)
                    }
                }
            }
            if reexportURL == nil && afterBrace < n && bytes[afterBrace] == 0x3B {
                afterBrace += 1
            }

            let specs = parseSpecifierPairs(from: p + 1, to: innerEnd)
            var defs = ""
            for pair in specs {
                let escExport = Self.jsStringEscape(pair.local)
                if let srcURL = reexportURL {
                    let escSrc = Self.jsStringEscape(srcURL)
                    let escImp = Self.jsStringEscape(pair.imported)
                    defs += "__clDef(__exp,\"\(escExport)\",function(){return __clGet(\"\(escSrc)\")[\"\(escImp)\"];});"
                } else {
                    defs += "__clDef(__exp,\"\(escExport)\",function(){return \(pair.imported);});"
                }
            }
            if reexportURL != nil {
                out += ";\(defs)"
            } else {
                out += ";"
                footerExports += defs
            }
            return afterBrace
        }

        // 2. export * [as ns | as "ns"] from "..." [with { ... }]
        if bytes[p] == 0x2A /* * */ {
            var cur = skipWSComments(from: p + 1)
            var nsAlias: String? = nil
            if cur < n && isIdentStart(at: cur) {
                let w1 = scanIdent(from: cur)
                if String(decoding: bytes[cur..<w1], as: UTF8.self) == "as" {
                    let idStart = skipWSComments(from: w1)
                    if idStart < n && (bytes[idStart] == 0x22 || bytes[idStart] == 0x27) {
                        let sEnd = scanStringLiteral(from: idStart, quote: bytes[idStart])
                        nsAlias = decodeJSStringToken(idStart..<sEnd)
                        cur = skipWSComments(from: sEnd)
                    } else if idStart < n && isIdentStart(at: idStart) {
                        let idEnd = scanIdent(from: idStart)
                        nsAlias = String(decoding: bytes[idStart..<idEnd], as: UTF8.self)
                        cur = skipWSComments(from: idEnd)
                    }
                }
            }
            if cur < n && isIdentStart(at: cur) {
                let fwEnd = scanIdent(from: cur)
                if String(decoding: bytes[cur..<fwEnd], as: UTF8.self) == "from" {
                    let qPos = skipWSComments(from: fwEnd)
                    if qPos < n && (bytes[qPos] == 0x22 || bytes[qPos] == 0x27) {
                        let sEnd = scanStringLiteral(from: qPos, quote: bytes[qPos])
                        let resolved = addDep(decodeJSStringToken(qPos..<sEnd))
                        let esc = Self.jsStringEscape(resolved)
                        let end = consumeImportAttributes(from: sEnd)
                        if let ns = nsAlias {
                            let escNs = Self.jsStringEscape(ns)
                            out += ";__clDef(__exp,\"\(escNs)\",function(){return __clGet(\"\(esc)\");});"
                        } else {
                            out += ";__clReexport(__exp,__clGet(\"\(esc)\"));"
                        }
                        return end
                    }
                }
            }
        }

        // 3. Identifier-led exports: default, async function, function, class, var, let, const
        if isIdentStart(at: p) {
            let wEnd = scanIdent(from: p)
            let kw = String(decoding: bytes[p..<wEnd], as: UTF8.self)

            if kw == "default" {
                let dPos = skipWSComments(from: wEnd)
                if dPos < n && isIdentStart(at: dPos) {
                    let dEnd = scanIdent(from: dPos)
                    let dkw = String(decoding: bytes[dPos..<dEnd], as: UTF8.self)
                    if dkw == "async" {
                        let fnKwPos = skipWSComments(from: dEnd)
                        if fnKwPos < n && isIdentStart(at: fnKwPos) {
                            let fnKwEnd = scanIdent(from: fnKwPos)
                            if String(decoding: bytes[fnKwPos..<fnKwEnd], as: UTF8.self) == "function" {
                                let namePos = skipOptionalStar(from: fnKwEnd)
                                if namePos < n && isIdentStart(at: namePos) {
                                    let nameEnd = scanIdent(from: namePos)
                                    let fnName = String(decoding: bytes[namePos..<nameEnd], as: UTF8.self)
                                    hoistedExports += "__clDef(__exp,\"default\",function(){return \(fnName);});"
                                    out += ";async function"
                                    return fnKwEnd
                                }
                            }
                        }
                    } else if dkw == "function" {
                        let namePos = skipOptionalStar(from: dEnd)
                        if namePos < n && isIdentStart(at: namePos) {
                            let nameEnd = scanIdent(from: namePos)
                            let fnName = String(decoding: bytes[namePos..<nameEnd], as: UTF8.self)
                            hoistedExports += "__clDef(__exp,\"default\",function(){return \(fnName);});"
                            out += ";function"
                            return dEnd
                        }
                    } else if dkw == "class" {
                        let namePos = skipWSComments(from: dEnd)
                        if namePos < n && isIdentStart(at: namePos) {
                            let nameEnd = scanIdent(from: namePos)
                            let clsName = String(decoding: bytes[namePos..<nameEnd], as: UTF8.self)
                            footerExports += "__clDef(__exp,\"default\",function(){return \(clsName);});"
                            out += ";class"
                            return dEnd
                        }
                    }
                }
                out += ";__exp.default="
                return wEnd
            }

            if kw == "async" {
                let p2 = skipWSComments(from: wEnd)
                if p2 < n && isIdentStart(at: p2) {
                    let w2End = scanIdent(from: p2)
                    if String(decoding: bytes[p2..<w2End], as: UTF8.self) == "function" {
                        let fnPos = skipOptionalStar(from: w2End)
                        if fnPos < n && isIdentStart(at: fnPos) {
                            let nameEnd = scanIdent(from: fnPos)
                            let fnName = String(decoding: bytes[fnPos..<nameEnd], as: UTF8.self)
                            if !fnName.isEmpty {
                                hoistedExports += "__clDef(__exp,\"\(fnName)\",function(){return \(fnName);});"
                            }
                        }
                        out += ";async function"
                        return w2End
                    }
                }
            }

            if kw == "function" {
                let fnPos = skipOptionalStar(from: wEnd)
                if fnPos < n && isIdentStart(at: fnPos) {
                    let nameEnd = scanIdent(from: fnPos)
                    let fnName = String(decoding: bytes[fnPos..<nameEnd], as: UTF8.self)
                    if !fnName.isEmpty {
                        hoistedExports += "__clDef(__exp,\"\(fnName)\",function(){return \(fnName);});"
                    }
                }
                out += ";function"
                return wEnd
            }

            if kw == "class" {
                let clsPos = skipWSComments(from: wEnd)
                if clsPos < n && isIdentStart(at: clsPos) {
                    let nameEnd = scanIdent(from: clsPos)
                    let clsName = String(decoding: bytes[clsPos..<nameEnd], as: UTF8.self)
                    if !clsName.isEmpty {
                        footerExports += "__clDef(__exp,\"\(clsName)\",function(){return \(clsName);});"
                    }
                }
                out += ";class"
                return wEnd
            }

            if kw == "var" || kw == "let" || kw == "const" {
                let names = extractVarDeclNames(afterKeyword: wEnd)
                for nm in names {
                    if kw == "var" {
                        hoistedExports += "__clDef(__exp,\"\(nm)\",function(){return \(nm);});"
                    } else {
                        footerExports += "__clDef(__exp,\"\(nm)\",function(){return \(nm);});"
                    }
                }
                out += ";\(kw)"
                return wEnd
            }
        }

        return p
    }

    // MARK: - Binding Pattern & Statement Helpers

    private func skipOptionalStar(from idx: Int) -> Int {
        var p = skipWSComments(from: idx)
        if p < n && bytes[p] == 0x2A {
            p = skipWSComments(from: p + 1)
        }
        return p
    }

    private func extractVarDeclNames(afterKeyword start: Int) -> [String] {
        var names: [String] = []
        var cur = skipWSComments(from: start)

        while cur < n {
            // Parse binding pattern (`ident`, `{ a, b: c = 1, [k]: d }`, `[x, , ...y]`)
            cur = parseBindingPattern(from: cur, into: &names)
            cur = skipWSComments(from: cur)

            // Optional initializer `= expr`
            if cur < n && bytes[cur] == 0x3D {
                cur = skipInitializerExpression(from: cur + 1)
                cur = skipWSComments(from: cur)
            }

            if cur < n && bytes[cur] == 0x2C /* , */ {
                cur = skipWSComments(from: cur + 1)
                continue
            }
            break
        }
        return names
    }

    private func parseBindingPattern(from start: Int, into names: inout [String]) -> Int {
        var cur = skipWSComments(from: start)
        guard cur < n else { return cur }
        let c = bytes[cur]

        if c == 0x7B /* { */ {
            cur = skipWSComments(from: cur + 1)
            while cur < n {
                if bytes[cur] == 0x7D { return cur + 1 }
                if bytes[cur] == 0x2C { cur = skipWSComments(from: cur + 1); continue }
                // ...rest
                if cur + 2 < n && bytes[cur] == 0x2E && bytes[cur + 1] == 0x2E && bytes[cur + 2] == 0x2E {
                    cur = parseBindingPattern(from: cur + 3, into: &names)
                    cur = skipWSComments(from: cur)
                    continue
                }
                // Computed key `[expr]: target`
                if bytes[cur] == 0x5B {
                    cur = skipBalancedBrackets(openIdx: cur)
                    cur = skipWSComments(from: cur)
                    if cur < n && bytes[cur] == 0x3A {
                        cur = parseBindingPattern(from: cur + 1, into: &names)
                        cur = skipWSComments(from: cur)
                        if cur < n && bytes[cur] == 0x3D {
                            cur = skipDefaultExpressionInPattern(from: cur + 1, stopChar: 0x7D)
                        }
                    }
                    continue
                }
                // String / numeric key `"k": target` or `123: target`
                if bytes[cur] == 0x22 || bytes[cur] == 0x27 {
                    cur = scanStringLiteral(from: cur, quote: bytes[cur])
                    cur = skipWSComments(from: cur)
                    if cur < n && bytes[cur] == 0x3A {
                        cur = parseBindingPattern(from: cur + 1, into: &names)
                        cur = skipWSComments(from: cur)
                        if cur < n && bytes[cur] == 0x3D {
                            cur = skipDefaultExpressionInPattern(from: cur + 1, stopChar: 0x7D)
                        }
                    }
                    continue
                }
                if isDigit(bytes[cur]) {
                    cur = scanNumber(from: cur)
                    cur = skipWSComments(from: cur)
                    if cur < n && bytes[cur] == 0x3A {
                        cur = parseBindingPattern(from: cur + 1, into: &names)
                        cur = skipWSComments(from: cur)
                        if cur < n && bytes[cur] == 0x3D {
                            cur = skipDefaultExpressionInPattern(from: cur + 1, stopChar: 0x7D)
                        }
                    }
                    continue
                }
                if isIdentStart(at: cur) {
                    let idEnd = scanIdent(from: cur)
                    let keyIdent = String(decoding: bytes[cur..<idEnd], as: UTF8.self)
                    cur = skipWSComments(from: idEnd)
                    if cur < n && bytes[cur] == 0x3A /* : */ {
                        cur = parseBindingPattern(from: cur + 1, into: &names)
                    } else {
                        names.append(keyIdent)
                    }
                    cur = skipWSComments(from: cur)
                    if cur < n && bytes[cur] == 0x3D {
                        cur = skipDefaultExpressionInPattern(from: cur + 1, stopChar: 0x7D)
                    }
                    continue
                }
                cur += 1
            }
            return cur
        }

        if c == 0x5B /* [ */ {
            cur = skipWSComments(from: cur + 1)
            while cur < n {
                if bytes[cur] == 0x5D { return cur + 1 }
                if bytes[cur] == 0x2C { cur = skipWSComments(from: cur + 1); continue }
                if cur + 2 < n && bytes[cur] == 0x2E && bytes[cur + 1] == 0x2E && bytes[cur + 2] == 0x2E {
                    cur = parseBindingPattern(from: cur + 3, into: &names)
                } else {
                    cur = parseBindingPattern(from: cur, into: &names)
                }
                cur = skipWSComments(from: cur)
                if cur < n && bytes[cur] == 0x3D {
                    cur = skipDefaultExpressionInPattern(from: cur + 1, stopChar: 0x5D)
                }
                cur = skipWSComments(from: cur)
            }
            return cur
        }

        if isIdentStart(at: cur) {
            let idEnd = scanIdent(from: cur)
            names.append(String(decoding: bytes[cur..<idEnd], as: UTF8.self))
            return idEnd
        }

        return cur
    }

    private func skipBalancedBrackets(openIdx: Int) -> Int {
        var cur = openIdx + 1
        var depth = 1
        while cur < n && depth > 0 {
            let c = bytes[cur]
            if c == 0x5B { depth += 1; cur += 1 }
            else if c == 0x5D { depth -= 1; cur += 1 }
            else if c == 0x22 || c == 0x27 { cur = scanStringLiteral(from: cur, quote: c) }
            else if c == 0x60 { cur = skipFullTemplateLiteral(from: cur + 1) }
            else if c == 0x2F && cur + 1 < n && (bytes[cur + 1] == 0x2F || bytes[cur + 1] == 0x2A) {
                cur = bytes[cur + 1] == 0x2F ? scanLineCommentEnd(from: cur + 2) : scanBlockCommentEnd(from: cur + 2)
            } else {
                cur += 1
            }
        }
        return cur
    }

    private func skipDefaultExpressionInPattern(from start: Int, stopChar: UInt8) -> Int {
        var cur = start
        var braceD = 0
        var parenD = 0
        var bracketD = 0
        while cur < n {
            let c = bytes[cur]
            if c == 0x22 || c == 0x27 { cur = scanStringLiteral(from: cur, quote: c); continue }
            if c == 0x60 { cur = skipFullTemplateLiteral(from: cur + 1); continue }
            if c == 0x2F && cur + 1 < n {
                if bytes[cur + 1] == 0x2F { cur = scanLineCommentEnd(from: cur + 2); continue }
                if bytes[cur + 1] == 0x2A { cur = scanBlockCommentEnd(from: cur + 2); continue }
            }
            if c == 0x7B { braceD += 1; cur += 1; continue }
            if c == 0x7D {
                if braceD == 0 && parenD == 0 && bracketD == 0 && stopChar == 0x7D { return cur }
                braceD = max(0, braceD - 1); cur += 1; continue
            }
            if c == 0x28 { parenD += 1; cur += 1; continue }
            if c == 0x29 { parenD = max(0, parenD - 1); cur += 1; continue }
            if c == 0x5B { bracketD += 1; cur += 1; continue }
            if c == 0x5D {
                if braceD == 0 && parenD == 0 && bracketD == 0 && stopChar == 0x5D { return cur }
                bracketD = max(0, bracketD - 1); cur += 1; continue
            }
            if braceD == 0 && parenD == 0 && bracketD == 0 && c == 0x2C {
                return cur
            }
            cur += 1
        }
        return cur
    }

    private func skipInitializerExpression(from start: Int) -> Int {
        var cur = start
        var braceStack: [BraceKind] = []
        var parenStack: [ParenKind] = []
        var reExp = true
        var prevWord = ""
        var prevDot = false

        while cur < n {
            let ws = wsByteLength(at: cur)
            if ws > 0 {
                if isLineTerminator(at: cur), braceStack.isEmpty, parenStack.isEmpty {
                    let nxt = skipWSComments(from: cur + ws)
                    if nxt >= n { return cur }
                    let nc = bytes[nxt]
                    // Continue only on explicit binary/accessor/comma continuation or if previous ended with continuation operator
                    if !reExp && nc != 0x2C && nc != 0x3B && nc != 0x2E && nc != 0x28 && nc != 0x5B && nc != 0x3F && nc != 0x3A {
                        if !Self.isBinaryContinuationOperator(at: nxt, bytes: bytes) {
                            return cur
                        }
                    }
                }
                cur += ws
                continue
            }

            let c = bytes[cur]
            if c == 0x2F && cur + 1 < n {
                if bytes[cur + 1] == 0x2F { cur = scanLineCommentEnd(from: cur + 2); continue }
                if bytes[cur + 1] == 0x2A { cur = scanBlockCommentEnd(from: cur + 2); continue }
            }
            if c == 0x2F {
                if reExp {
                    let (_, _, end) = scanRegexLiteral(from: cur)
                    cur = end; reExp = false; prevWord = ""; prevDot = false; continue
                } else {
                    cur += 1; reExp = true; prevWord = ""; prevDot = false; continue
                }
            }
            if c == 0x22 || c == 0x27 {
                cur = scanStringLiteral(from: cur, quote: c); reExp = false; prevWord = ""; prevDot = false; continue
            }
            if c == 0x60 {
                let (end, ent) = scanTemplateSegment(from: cur + 1)
                cur = end
                if ent { braceStack.append(.templateExpr); reExp = true } else { reExp = false }
                prevWord = ""; prevDot = false; continue
            }
            if c == 0x7B { braceStack.append(.block); cur += 1; reExp = true; prevWord = ""; prevDot = false; continue }
            if c == 0x7D {
                if let top = braceStack.last, top == .templateExpr {
                    braceStack.removeLast()
                    let (end, ent) = scanTemplateSegment(from: cur + 1)
                    cur = end
                    if ent { braceStack.append(.templateExpr); reExp = true } else { reExp = false }
                    prevWord = ""; prevDot = false; continue
                }
                if braceStack.isEmpty && parenStack.isEmpty { return cur }
                braceStack.removeLast()
                cur += 1; reExp = false; prevWord = ""; prevDot = false; continue
            }
            if c == 0x28 {
                parenStack.append((!prevDot && Self.controlConditionKeywords.contains(prevWord)) ? .controlCondition : .normal)
                cur += 1; reExp = true; prevWord = ""; prevDot = false; continue
            }
            if c == 0x29 {
                let pk = parenStack.popLast() ?? .normal
                cur += 1; reExp = (pk == .controlCondition); prevWord = ""; prevDot = false; continue
            }
            if c == 0x5B { parenStack.append(.normal); cur += 1; reExp = true; prevWord = ""; prevDot = false; continue }
            if c == 0x5D {
                _ = parenStack.popLast()
                cur += 1; reExp = false; prevWord = ""; prevDot = false; continue
            }
            if braceStack.isEmpty && parenStack.isEmpty && (c == 0x3B || c == 0x2C) {
                return cur
            }
            if c == 0x2E {
                if cur + 2 < n && bytes[cur + 1] == 0x2E && bytes[cur + 2] == 0x2E {
                    cur += 3; reExp = true; prevDot = false; prevWord = ""
                } else {
                    cur += 1; reExp = false; prevDot = true; prevWord = ""
                }
                continue
            }
            if isDigit(c) {
                cur = scanNumber(from: cur); reExp = false; prevWord = ""; prevDot = false; continue
            }
            if isIdentStart(at: cur) {
                let end = scanIdent(from: cur)
                let w = String(decoding: bytes[cur..<end], as: UTF8.self)
                reExp = (!prevDot && Self.regexKeywords.contains(w))
                prevWord = w; prevDot = false; cur = end; continue
            }
            if isPunctRegexExpected(c) {
                if (c == 0x2B || c == 0x2D), cur + 1 < n, bytes[cur + 1] == c {
                    cur += 2; reExp = false
                } else {
                    cur += 1; reExp = true
                }
                prevWord = ""; prevDot = false; continue
            }
            cur += 1; prevWord = ""; prevDot = false
        }
        return cur
    }

    private static func isBinaryContinuationOperator(at idx: Int, bytes: [UInt8]) -> Bool {
        let c = bytes[idx]
        switch c {
        case 0x2B, 0x2D, 0x2A, 0x2F, 0x25, 0x26, 0x7C, 0x5E, 0x3D, 0x3C, 0x3E:
            return true
        default:
            return false
        }
    }

    // MARK: - Balanced Brace / Paren Scanners (Full Lexer State)

    private func findBalancedBraceEnd(openBraceIndex: Int) -> (end: Int, foundClose: Bool) {
        var i = openBraceIndex + 1
        var braceStack: [BraceKind] = [.block]
        var parenStack: [ParenKind] = []
        var regexExp = true
        var prevWord = ""
        var prevWasDot = false
        var pendingFor = false

        while i < n && !braceStack.isEmpty {
            let ws = wsByteLength(at: i)
            if ws > 0 {
                if isLineTerminator(at: i) && !prevWasDot && Self.asiLineKeywords.contains(prevWord) {
                    regexExp = true
                }
                i += ws
                continue
            }
            let c = bytes[i]
            if c == 0x23 && i + 1 < n && isIdentStart(at: i + 1) {
                i = scanIdent(from: i + 1)
                regexExp = false; prevWord = ""; prevWasDot = false; pendingFor = false
                continue
            }
            if c == 0x2F {
                if i + 1 < n && bytes[i + 1] == 0x2F { i = scanLineCommentEnd(from: i + 2); continue }
                if i + 1 < n && bytes[i + 1] == 0x2A { i = scanBlockCommentEnd(from: i + 2); continue }
                if regexExp {
                    let (_, _, end) = scanRegexLiteral(from: i)
                    i = end; regexExp = false; prevWord = ""; prevWasDot = false; pendingFor = false
                    continue
                } else {
                    i += 1; regexExp = true; prevWord = ""; prevWasDot = false; pendingFor = false
                    continue
                }
            }
            if c == 0x22 || c == 0x27 {
                i = scanStringLiteral(from: i, quote: c)
                regexExp = false; prevWord = ""; prevWasDot = false; pendingFor = false
                continue
            }
            if c == 0x60 {
                let (end, entered) = scanTemplateSegment(from: i + 1)
                i = end
                if entered { braceStack.append(.templateExpr); regexExp = true }
                else { regexExp = false }
                prevWord = ""; prevWasDot = false; pendingFor = false
                continue
            }
            if c == 0x7B {
                braceStack.append(.block)
                i += 1; regexExp = true; prevWord = ""; prevWasDot = false; pendingFor = false
                continue
            }
            if c == 0x7D {
                let closed = braceStack.popLast() ?? .block
                if closed == .templateExpr {
                    if braceStack.isEmpty { return (i + 1, true) }
                    let (end, entered) = scanTemplateSegment(from: i + 1)
                    i = end
                    if entered { braceStack.append(.templateExpr); regexExp = true }
                    else { regexExp = false }
                    prevWord = ""; prevWasDot = false; pendingFor = false
                    continue
                }
                i += 1
                if braceStack.isEmpty { return (i, true) }
                regexExp = true; prevWord = ""; prevWasDot = false; pendingFor = false
                continue
            }
            if c == 0x28 {
                let kind: ParenKind = pendingFor ? .forHeader : ((!prevWasDot && Self.controlConditionKeywords.contains(prevWord)) ? .controlCondition : .normal)
                pendingFor = false
                parenStack.append(kind)
                i += 1; regexExp = true; prevWord = ""; prevWasDot = false
                continue
            }
            if c == 0x29 {
                let pk = parenStack.popLast() ?? .normal
                i += 1; regexExp = (pk == .controlCondition || pk == .forHeader); prevWord = ""; prevWasDot = false; pendingFor = false
                continue
            }
            if c == 0x5D {
                i += 1; regexExp = false; prevWord = ""; prevWasDot = false; pendingFor = false
                continue
            }
            if c == 0x2E {
                if i + 2 < n && bytes[i + 1] == 0x2E && bytes[i + 2] == 0x2E {
                    i += 3; regexExp = true; prevWasDot = false; prevWord = ""
                } else {
                    i += 1; regexExp = false; prevWasDot = true; prevWord = ""
                }
                continue
            }
            if isDigit(c) {
                i = scanNumber(from: i); regexExp = false; prevWord = ""; prevWasDot = false; pendingFor = false; continue
            }
            if isIdentStart(at: i) {
                let end = scanIdent(from: i)
                let w = String(decoding: bytes[i..<end], as: UTF8.self)
                let inFor = (parenStack.last == .forHeader)
                if !prevWasDot {
                    pendingFor = (w == "for") || (pendingFor && w == "await")
                    regexExp = Self.regexKeywords.contains(w) || (inFor && w == "of")
                } else {
                    pendingFor = false; regexExp = false
                }
                prevWord = w; prevWasDot = false; i = end
                continue
            }
            if isPunctRegexExpected(c) {
                if (c == 0x2B || c == 0x2D), i + 1 < n, bytes[i + 1] == c {
                    i += 2; regexExp = false
                } else {
                    i += 1; regexExp = true
                }
                prevWord = ""; prevWasDot = false; pendingFor = false
                continue
            }
            i += 1; prevWord = ""; prevWasDot = false; pendingFor = false
        }
        return (i, false)
    }

    private func findBalancedParenEnd(openParenIndex: Int) -> Int {
        var i = openParenIndex + 1
        var depth = 1
        while i < n && depth > 0 {
            let c = bytes[i]
            if c == 0x28 { depth += 1; i += 1 }
            else if c == 0x29 { depth -= 1; i += 1 }
            else if c == 0x22 || c == 0x27 { i = scanStringLiteral(from: i, quote: c) }
            else if c == 0x60 { i = skipFullTemplateLiteral(from: i + 1) }
            else if c == 0x2F && i + 1 < n && (bytes[i + 1] == 0x2F || bytes[i + 1] == 0x2A) {
                i = bytes[i + 1] == 0x2F ? scanLineCommentEnd(from: i + 2) : scanBlockCommentEnd(from: i + 2)
            } else {
                i += 1
            }
        }
        return i
    }

    // MARK: - Low-level Scanners

    private func scanLineCommentEnd(from p: Int) -> Int {
        var i = p
        while i < n && !isLineTerminator(at: i) { i += 1 }
        return i
    }

    private func scanBlockCommentEnd(from p: Int) -> Int {
        var i = p
        while i + 1 < n {
            if bytes[i] == 0x2A && bytes[i + 1] == 0x2F { return i + 2 }
            i += 1
        }
        return n
    }

    private func scanStringLiteral(from start: Int, quote: UInt8) -> Int {
        var i = start + 1
        while i < n {
            let c = bytes[i]
            if c == 0x5C { i += 2; continue }
            if c == quote { return i + 1 }
            i += 1
        }
        return n
    }

    private func scanTemplateSegment(from start: Int) -> (Int, Bool) {
        var i = start
        while i < n {
            let c = bytes[i]
            if c == 0x5C { i += 2; continue }
            if c == 0x24 && i + 1 < n && bytes[i + 1] == 0x7B { return (i + 2, true) }
            if c == 0x60 { return (i + 1, false) }
            i += 1
        }
        return (n, false)
    }

    private func skipFullTemplateLiteral(from startAfterTick: Int) -> Int {
        var i = startAfterTick
        var braceDepth = 0
        while i < n {
            let c = bytes[i]
            if c == 0x5C { i += 2; continue }
            if c == 0x24 && i + 1 < n && bytes[i + 1] == 0x7B { braceDepth += 1; i += 2; continue }
            if c == 0x7D && braceDepth > 0 { braceDepth -= 1; i += 1; continue }
            if c == 0x60 && braceDepth == 0 { return i + 1 }
            i += 1
        }
        return n
    }

    private func scanRegexLiteral(from start: Int) -> (String, String, Int) {
        func scan(allowNestedClass: Bool) -> (Int, Int, String) {
            var j = start + 1
            var classDepth = 0
            while j < n {
                let c = bytes[j]
                if c == 0x5C { j += 2; continue }
                if c == 0x5B {
                    classDepth = allowNestedClass ? (classDepth + 1) : 1
                } else if c == 0x5D && classDepth > 0 {
                    classDepth -= 1
                } else if c == 0x2F && classDepth == 0 {
                    break
                } else if c == 0x0A || c == 0x0D || isUnicodeLSPS(at: j) {
                    break
                }
                j += 1
            }
            let patEnd = min(j, n)
            var k = (j < n && bytes[j] == 0x2F) ? j + 1 : patEnd
            let fs = k
            while k < n && isAlpha(bytes[k]) { k += 1 }
            let flags = String(decoding: bytes[fs..<k], as: UTF8.self)
            return (patEnd, k, flags)
        }

        var (patEnd, endIdx, flags) = scan(allowNestedClass: false)
        if flags.contains("v") {
            let nested = scan(allowNestedClass: true)
            patEnd = nested.0
            endIdx = nested.1
            flags = nested.2
        }
        let pat = String(decoding: bytes[(start + 1)..<patEnd], as: UTF8.self)
        return (pat, flags, endIdx)
    }

    private func needsLookbehindRuntime(pat: String, flags: String) -> Bool {
        if flags.contains("v") { return true }
        let u = Array(pat.utf8)
        let len = u.count
        var i = 0
        var inClass = false
        while i < len {
            let c = u[i]
            if c == 0x5C { i += 2; continue }
            if c == 0x5B { inClass = true; i += 1; continue }
            if c == 0x5D && inClass { inClass = false; i += 1; continue }
            if !inClass && c == 0x28 && i + 3 < len && u[i + 1] == 0x3F && u[i + 2] == 0x3C && (u[i + 3] == 0x3D || u[i + 3] == 0x21) {
                return true
            }
            i += 1
        }
        return false
    }

    private func scanNumber(from start: Int) -> Int {
        var i = start + 1
        while i < n {
            let c = bytes[i]
            if isAlphaNum(c) || c == 0x2E || c == 0x5F {
                i += 1
                continue
            }
            // Scientific exponent sign `1e-5` / `1E+5`
            if (c == 0x2B || c == 0x2D) && i > start && (bytes[i - 1] == 0x65 || bytes[i - 1] == 0x45) {
                i += 1
                continue
            }
            break
        }
        return i
    }

    private func scanIdent(from start: Int) -> Int {
        var i = start
        while i < n && isIdentPart(at: i) { i += 1 }
        return i
    }

    private func skipWSComments(from start: Int, limit: Int? = nil) -> Int {
        let cap = limit ?? n
        var i = start
        while i < cap {
            let ws = wsByteLength(at: i)
            if ws > 0 { i += ws; continue }
            let c = bytes[i]
            if c == 0x2F && i + 1 < cap {
                if bytes[i + 1] == 0x2F { i = min(cap, scanLineCommentEnd(from: i + 2)); continue }
                if bytes[i + 1] == 0x2A { i = min(cap, scanBlockCommentEnd(from: i + 2)); continue }
            }
            break
        }
        return i
    }

    private func skipSameLineWSComments(from start: Int) -> Int {
        var i = start
        while i < n {
            if isLineTerminator(at: i) { break }
            let ws = wsByteLength(at: i)
            if ws > 0 { i += ws; continue }
            let c = bytes[i]
            if c == 0x2F && i + 1 < n {
                if bytes[i + 1] == 0x2F { i = scanLineCommentEnd(from: i + 2); break }
                if bytes[i + 1] == 0x2A {
                    let end = scanBlockCommentEnd(from: i + 2)
                    if bytes[i..<end].contains(where: { $0 == 0x0A || $0 == 0x0D }) { break }
                    i = end
                    continue
                }
            }
            break
        }
        return i
    }

    private func decodeJSStringToken(_ range: Range<Int>) -> String {
        guard range.upperBound - range.lowerBound >= 2 else { return "" }
        let raw = String(decoding: bytes[(range.lowerBound + 1)..<(range.upperBound - 1)], as: UTF8.self)
        if !raw.contains("\\") { return raw }
        var outStr = ""
        var idx = raw.startIndex
        while idx < raw.endIndex {
            let ch = raw[idx]
            if ch == "\\" {
                let nxt = raw.index(after: idx)
                if nxt < raw.endIndex {
                    let esc = raw[nxt]
                    switch esc {
                    case "n": outStr.append("\n")
                    case "r": outStr.append("\r")
                    case "t": outStr.append("\t")
                    case "\\": outStr.append("\\")
                    case "\"": outStr.append("\"")
                    case "'": outStr.append("'")
                    default: outStr.append(esc)
                    }
                    idx = raw.index(after: nxt)
                    continue
                }
            }
            outStr.append(ch)
            idx = raw.index(after: idx)
        }
        return outStr
    }

    private mutating func ensureSeparatorIfNeeded() {
        if let last = out.utf8.last, (isAlphaNum(last) || last == 0x5F || last == 0x24 || last >= 0x80) {
            out += " "
        }
    }

    private mutating func appendByte(_ b: UInt8) {
        out.append(Character(UnicodeScalar(b)))
    }

    private mutating func appendRange(_ range: Range<Int>) {
        out += String(decoding: bytes[range], as: UTF8.self)
    }

    private func isUnicodeLSPS(at i: Int) -> Bool {
        i + 2 < n && bytes[i] == 0xE2 && bytes[i + 1] == 0x80 && (bytes[i + 2] == 0xA8 || bytes[i + 2] == 0xA9)
    }

    private func isLineTerminator(at i: Int) -> Bool {
        bytes[i] == 0x0A || bytes[i] == 0x0D || isUnicodeLSPS(at: i)
    }

    private func wsByteLength(at i: Int) -> Int {
        let c = bytes[i]
        if c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D || c == 0x0B || c == 0x0C { return 1 }
        if c == 0xC2 && i + 1 < n && bytes[i + 1] == 0xA0 { return 2 }
        if isUnicodeLSPS(at: i) { return 3 }
        if c == 0xEF && i + 2 < n && bytes[i + 1] == 0xBB && bytes[i + 2] == 0xBF { return 3 }
        return 0
    }

    private func isDigit(_ c: UInt8) -> Bool { c >= 0x30 && c <= 0x39 }
    private func isAlpha(_ c: UInt8) -> Bool { (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) }
    private func isAlphaNum(_ c: UInt8) -> Bool { isAlpha(c) || isDigit(c) }
    private func isIdentStart(at i: Int) -> Bool {
        let c = bytes[i]
        if isAlpha(c) || c == 0x5F || c == 0x24 { return true }
        return c >= 0x80 && wsByteLength(at: i) == 0
    }
    private func isIdentPart(at i: Int) -> Bool {
        let c = bytes[i]
        if isAlphaNum(c) || c == 0x5F || c == 0x24 { return true }
        return c >= 0x80 && wsByteLength(at: i) == 0
    }

    private static func isExprBracePunct(_ b: UInt8) -> Bool {
        switch b {
        case 0x3D, 0x3A, 0x2C, 0x28, 0x5B, 0x3F, 0x21, 0x7E,
             0x2B, 0x2D, 0x2A, 0x25, 0x26, 0x7C, 0x5E, 0x3C, 0x3E, 0x2F:
            return true
        default:
            return false
        }
    }

    private func isPunctRegexExpected(_ c: UInt8) -> Bool {
        switch c {
        case 0x28, 0x5B, 0x2C, 0x3B, 0x3A, 0x3F, 0x21, 0x7E,
             0x2B, 0x2D, 0x2A, 0x25, 0x26, 0x7C, 0x5E, 0x3D, 0x3C, 0x3E:
            return true
        default:
            return false
        }
    }

    private static func jsStringEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }

    private static func jsRegexPatternEscape(_ s: String) -> String {
        var res = ""
        res.reserveCapacity(s.count + 16)
        for ch in s {
            switch ch {
            case "\\": res += "\\\\"
            case "\"": res += "\\\""
            case "\n": res += "\\n"
            case "\r": res += "\\r"
            case "\u{2028}": res += "\\u2028"
            case "\u{2029}": res += "\\u2029"
            default: res.append(ch)
            }
        }
        return res
    }
}
