import Foundation

/// Lexical JS transpiler + ESM dependency extractor for running ES2022+ Rolldown modules on iOS 16.0 WebKit.
/// Transforms:
/// 1. RegExp literals containing lookbehind `(?<=` / `(?<!` -> `__claudeRX("pattern","flags")`
/// 2. Class `static { ... }` blocks -> `static _$sbN=(function(){...}).call(this);`
/// 3. `import.meta.url` / `import.meta.resolve` / dynamic `import(...)` -> runtime bridges
/// 4. Top-level ESM `import` / `export` declarations -> synchronous module factory using `__clGet` / `__clDef`
enum ClaudeJSTranspiler {
    struct TranspileResult {
        let code: String
        let staticDeps: [String]
    }

    static func resolveModuleURL(_ specifier: String, baseURL: String, importMap: [String: String]) -> String {
        if let mapped = importMap[specifier], !mapped.isEmpty {
            return mapped
        }
        if specifier.hasPrefix("http://") || specifier.hasPrefix("https://") {
            return importMap[specifier] ?? specifier
        }
        guard let base = URL(string: baseURL),
              let resolved = URL(string: specifier, relativeTo: base)?.absoluteString else {
            return specifier
        }
        return importMap[resolved] ?? resolved
    }

    static func canonicalKey(_ urlString: String) -> String {
        guard var comps = URLComponents(string: urlString) else { return urlString }
        // Normalize ?again=1 cache-bust param when matching importmap vs raw URL
        if comps.query == "again=1" {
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
    private var hoistedExports = ""
    private var footerExports = ""
    private var staticDeps: [String] = []
    private var seenDeps: Set<String> = []
    private var sbCounter = 0
    private var depCounter = 0

    private static let regexKeywords: Set<String> = [
        "return", "throw", "case", "delete", "void", "typeof",
        "await", "yield", "in", "instanceof", "new", "else",
        "do", "export", "default", "of"
    ]

    private static let controlConditionKeywords: Set<String> = [
        "if", "while", "for", "with"
    ]

    private enum BraceKind {
        case normal
        case templateExpr
    }

    private enum ParenKind {
        case normal
        case controlCondition
    }

    init(source: String, moduleURL: String, importMap: [String: String]) {
        self.bytes = Array(source.utf8)
        self.n = self.bytes.count
        self.moduleURL = moduleURL
        self.escapedModuleURL = Self.jsStringEscape(moduleURL)
        self.importMap = importMap
        self.out.reserveCapacity(self.n + 2048)
    }

    mutating func run() -> ClaudeJSTranspiler.TranspileResult {
        var i = 0
        var regexExpected = true
        var braceStack: [BraceKind] = []
        var parenStack: [ParenKind] = []
        var prevWord = ""
        var prevWasDot = false
        var lastSigByte: UInt8 = 0

        while i < n {
            let c = bytes[i]

            if isWS(c) {
                appendByte(c)
                i += 1
                continue
            }

            if c == 0x2F /* / */ && i + 1 < n {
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
                if regexExpected {
                    let (pat, flags, end) = scanRegexLiteral(from: i)
                    if pat.contains("(?<=") || pat.contains("(?<!") {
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
                    continue
                } else if !braceStack.isEmpty {
                    braceStack.removeLast()
                }
                appendByte(0x7D)
                i += 1
                regexExpected = true
                prevWord = ""
                prevWasDot = false
                lastSigByte = 0x7D
                continue
            }

            if c == 0x7B /* { */ {
                braceStack.append(.normal)
                appendByte(0x7B)
                i += 1
                regexExpected = true
                prevWord = ""
                prevWasDot = false
                lastSigByte = 0x7B
                continue
            }

            if c == 0x28 /* ( */ {
                let kind: ParenKind = (!prevWasDot && Self.controlConditionKeywords.contains(prevWord)) ? .controlCondition : .normal
                parenStack.append(kind)
                appendByte(0x28)
                i += 1
                regexExpected = true
                prevWord = ""
                prevWasDot = false
                lastSigByte = 0x28
                continue
            }

            if c == 0x29 /* ) */ {
                let kind = parenStack.popLast() ?? .normal
                appendByte(0x29)
                i += 1
                regexExpected = (kind == .controlCondition)
                prevWord = ""
                prevWasDot = false
                lastSigByte = 0x29
                continue
            }

            if c == 0x5D /* ] */ {
                appendByte(c)
                i += 1
                regexExpected = false
                prevWord = ""
                prevWasDot = false
                lastSigByte = c
                continue
            }

            if c == 0x2E /* . */ {
                appendByte(c)
                i += 1
                regexExpected = false
                prevWord = ""
                prevWasDot = true
                lastSigByte = c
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
                continue
            }

            if isIdentStart(c) {
                let end = scanIdent(from: i)
                let word = String(decoding: bytes[i..<end], as: UTF8.self)
                let normalDepth = braceStack.reduce(0) { $0 + ($1 == .normal ? 1 : 0) }
                let afterSep = (prevWord == "" && !prevWasDot && (lastSigByte == 0 || lastSigByte == 0x3B || lastSigByte == 0x7D || lastSigByte == 0x0A || lastSigByte == 0x7B))

                // 1. Class static { ... } block
                if !prevWasDot && word == "static" {
                    let p = skipWSComments(from: end)
                    if p < n && bytes[p] == 0x7B /* { */ {
                        let blockEnd = findBalancedBraceEnd(openBraceIndex: p)
                        let innerSource = String(decoding: bytes[(p + 1)..<(blockEnd - 1)], as: UTF8.self)
                        let innerTranspiled = ClaudeJSTranspiler.transpileModule(
                            source: innerSource,
                            moduleURL: moduleURL,
                            importMap: importMap
                        )
                        // Merge any regex deps if discovered inside static block
                        for d in innerTranspiled.staticDeps where !seenDeps.contains(d) {
                            seenDeps.insert(d)
                            staticDeps.append(d)
                        }
                        let name = "_$sb\(sbCounter)"
                        sbCounter += 1
                        out += "static \(name)=(function(){\(innerTranspiled.code)}).call(this);"
                        i = blockEnd
                        regexExpected = true
                        prevWord = ""
                        prevWasDot = false
                        lastSigByte = 0x3B
                        continue
                    }
                }

                // 2. import.meta / dynamic import(...) / top-level import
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
                                    continue
                                } else if prop == "resolve" {
                                    ensureSeparatorIfNeeded()
                                    out += "((s)=>new URL(s,\"\(escapedModuleURL)\").href)"
                                    i = propEnd
                                    regexExpected = false; prevWord = ""; prevWasDot = false; lastSigByte = 0x29
                                    continue
                                }
                            }
                            ensureSeparatorIfNeeded()
                            out += "({url:\"\(escapedModuleURL)\",resolve:(s)=>new URL(s,\"\(escapedModuleURL)\").href})"
                            i = metaEnd
                            regexExpected = false; prevWord = ""; prevWasDot = false; lastSigByte = 0x29
                            continue
                        }
                    } else if p < n && bytes[p] == 0x28 /* ( */ {
                        ensureSeparatorIfNeeded()
                        out += "__clDyn(\"\(escapedModuleURL)\","
                        parenStack.append(.normal)
                        i = p + 1
                        regexExpected = true; prevWord = ""; prevWasDot = false; lastSigByte = 0x28
                        continue
                    } else if normalDepth == 0 {
                        let nextAfter = parseTopLevelImport(from: end)
                        i = nextAfter
                        regexExpected = true; prevWord = ""; prevWasDot = false; lastSigByte = 0x3B
                        continue
                    }
                }

                // 3. Top-level export declaration
                if !prevWasDot && normalDepth == 0 && word == "export" {
                    let nextAfter = parseTopLevelExport(from: end)
                    i = nextAfter
                    regexExpected = true; prevWord = ""; prevWasDot = false; lastSigByte = 0x3B
                    continue
                }

                _ = afterSep
                appendRange(i..<end)
                i = end
                regexExpected = !prevWasDot && Self.regexKeywords.contains(word)
                prevWord = word
                prevWasDot = false
                lastSigByte = bytes[end - 1]
                continue
            }

            appendByte(c)
            i += 1
        }

        let combined = hoistedExports + out + footerExports
        return ClaudeJSTranspiler.TranspileResult(code: combined, staticDeps: staticDeps)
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

    private mutating func parseTopLevelImport(from afterImport: Int) -> Int {
        var p = skipWSComments(from: afterImport)
        guard p < n else { return n }

        // import "side.js"
        if bytes[p] == 0x22 || bytes[p] == 0x27 {
            let strEnd = scanStringLiteral(from: p, quote: bytes[p])
            let spec = unquote(p..<strEnd)
            _ = addDep(spec)
            var end = skipWSComments(from: strEnd)
            if end < n && bytes[end] == 0x3B { end += 1 }
            return end
        }

        // Collect import clause until `from`
        let clauseStart = p
        var fromKeywordStart = p
        var cur = p
        var braceD = 0
        while cur < n {
            let c = bytes[cur]
            if isWS(c) { cur += 1; continue }
            if c == 0x7B { braceD += 1; cur += 1; continue }
            if c == 0x7D { braceD = max(0, braceD - 1); cur += 1; continue }
            if braceD == 0 && isIdentStart(c) {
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
        let clause = String(decoding: bytes[clauseStart..<fromKeywordStart], as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        cur = skipWSComments(from: cur)
        guard cur < n && (bytes[cur] == 0x22 || bytes[cur] == 0x27) else {
            return cur
        }
        let strEnd = scanStringLiteral(from: cur, quote: bytes[cur])
        let spec = unquote(cur..<strEnd)
        let resolved = addDep(spec)
        let escResolved = Self.jsStringEscape(resolved)
        var end = skipWSComments(from: strEnd)
        if end < n && bytes[end] == 0x3B { end += 1 }

        if clause.hasPrefix("{") {
            let inner = convertExportImportAliases(clause)
            out += ";var \(inner)=__clGet(\"\(escResolved)\");"
        } else if clause.hasPrefix("*") {
            // * as ns
            if let range = clause.range(of: "as") {
                let ns = clause[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                out += ";var \(ns)=__clGet(\"\(escResolved)\");"
            }
        } else if let braceOpen = clause.firstIndex(of: "{"),
                  let commaIdx = clause[..<braceOpen].lastIndex(of: ",") {
            let defName = clause[..<commaIdx].trimmingCharacters(in: .whitespacesAndNewlines)
            let namedPart = convertExportImportAliases(String(clause[braceOpen...]))
            let tmp = "_$d\(depCounter)"; depCounter += 1
            out += ";var \(tmp)=__clGet(\"\(escResolved)\"),\(defName)=\(tmp).default,\(namedPart)=\(tmp);"
        } else if let starIdx = clause.firstIndex(of: "*"),
                  let commaIdx = clause[..<starIdx].lastIndex(of: ",") {
            let defName = clause[..<commaIdx].trimmingCharacters(in: .whitespacesAndNewlines)
            let rest = clause[starIdx...]
            if let range = rest.range(of: "as") {
                let ns = rest[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                let tmp = "_$d\(depCounter)"; depCounter += 1
                out += ";var \(tmp)=__clGet(\"\(escResolved)\"),\(defName)=\(tmp).default,\(ns)=\(tmp);"
            }
        } else if !clause.isEmpty {
            out += ";var \(clause)=__clGet(\"\(escResolved)\").default;"
        }

        return end
    }

    private mutating func parseTopLevelExport(from afterExport: Int) -> Int {
        var p = skipWSComments(from: afterExport)
        guard p < n else { return n }

        // 1. export { a as b, c } [from "..."]
        if bytes[p] == 0x7B {
            let closeIdx = findBalancedBraceEnd(openBraceIndex: p)
            let inner = String(decoding: bytes[(p + 1)..<(closeIdx - 1)], as: UTF8.self)
            var afterBrace = skipWSComments(from: closeIdx)

            var reexportURL: String? = nil
            if afterBrace < n && isIdentStart(bytes[afterBrace]) {
                let wEnd = scanIdent(from: afterBrace)
                if String(decoding: bytes[afterBrace..<wEnd], as: UTF8.self) == "from" {
                    let qPos = skipWSComments(from: wEnd)
                    if qPos < n && (bytes[qPos] == 0x22 || bytes[qPos] == 0x27) {
                        let sEnd = scanStringLiteral(from: qPos, quote: bytes[qPos])
                        reexportURL = addDep(unquote(qPos..<sEnd))
                        afterBrace = skipWSComments(from: sEnd)
                    }
                }
            }
            if afterBrace < n && bytes[afterBrace] == 0x3B { afterBrace += 1 }

            let specs = splitTopLevelCommas(inner)
            var defs = ""
            for s in specs {
                let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty { continue }
                let (localName, exportName) = parseAliasPair(trimmed)
                if let srcURL = reexportURL {
                    let esc = Self.jsStringEscape(srcURL)
                    defs += "__clDef(__exp,\"\(exportName)\",function(){return __clGet(\"\(esc)\")[\"\(localName)\"];});"
                } else {
                    defs += "__clDef(__exp,\"\(exportName)\",function(){return \(localName);});"
                }
            }
            if reexportURL != nil {
                out += ";\(defs)"
            } else {
                // Keep semicolon in stream to preserve ASI safety & defer getters until end
                out += ";"
                footerExports += defs
            }
            return afterBrace
        }

        // 2. export * [as ns] from "..."
        if bytes[p] == 0x2A /* * */ {
            var cur = skipWSComments(from: p + 1)
            var nsAlias: String? = nil
            if cur < n && isIdentStart(bytes[cur]) {
                let w1 = scanIdent(from: cur)
                let kw = String(decoding: bytes[cur..<w1], as: UTF8.self)
                if kw == "as" {
                    let idStart = skipWSComments(from: w1)
                    let idEnd = scanIdent(from: idStart)
                    nsAlias = String(decoding: bytes[idStart..<idEnd], as: UTF8.self)
                    cur = skipWSComments(from: idEnd)
                }
            }
            if cur < n && isIdentStart(bytes[cur]) {
                let fwEnd = scanIdent(from: cur)
                if String(decoding: bytes[cur..<fwEnd], as: UTF8.self) == "from" {
                    let qPos = skipWSComments(from: fwEnd)
                    if qPos < n && (bytes[qPos] == 0x22 || bytes[qPos] == 0x27) {
                        let sEnd = scanStringLiteral(from: qPos, quote: bytes[qPos])
                        let resolved = addDep(unquote(qPos..<sEnd))
                        let esc = Self.jsStringEscape(resolved)
                        var end = skipWSComments(from: sEnd)
                        if end < n && bytes[end] == 0x3B { end += 1 }
                        if let ns = nsAlias {
                            out += ";__clDef(__exp,\"\(ns)\",function(){return __clGet(\"\(esc)\");});"
                        } else {
                            out += ";__clReexport(__exp,__clGet(\"\(esc)\"));"
                        }
                        return end
                    }
                }
            }
        }

        // 3. Identifier-led exports: async function, function, class, var, let, const, default
        if isIdentStart(bytes[p]) {
            let wEnd = scanIdent(from: p)
            let kw = String(decoding: bytes[p..<wEnd], as: UTF8.self)
            if kw == "default" {
                out += ";__exp.default="
                return wEnd
            }
            if kw == "async" {
                let p2 = skipWSComments(from: wEnd)
                if p2 < n && isIdentStart(bytes[p2]) {
                    let w2End = scanIdent(from: p2)
                    if String(decoding: bytes[p2..<w2End], as: UTF8.self) == "function" {
                        let fnPos = skipOptionalStar(from: w2End)
                        let nameEnd = scanIdent(from: fnPos)
                        let fnName = String(decoding: bytes[fnPos..<nameEnd], as: UTF8.self)
                        if !fnName.isEmpty {
                            hoistedExports += "__clDef(__exp,\"\(fnName)\",function(){return \(fnName);});"
                        }
                        out += ";async function"
                        return w2End
                    }
                }
            }
            if kw == "function" {
                let fnPos = skipOptionalStar(from: wEnd)
                let nameEnd = scanIdent(from: fnPos)
                let fnName = String(decoding: bytes[fnPos..<nameEnd], as: UTF8.self)
                if !fnName.isEmpty {
                    hoistedExports += "__clDef(__exp,\"\(fnName)\",function(){return \(fnName);});"
                }
                out += ";function"
                return wEnd
            }
            if kw == "class" {
                let clsPos = skipWSComments(from: wEnd)
                let nameEnd = scanIdent(from: clsPos)
                let clsName = String(decoding: bytes[clsPos..<nameEnd], as: UTF8.self)
                if !clsName.isEmpty {
                    footerExports += "__clDef(__exp,\"\(clsName)\",function(){return \(clsName);});"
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

        // Fallback: drop export token safely
        return p
    }

    // MARK: - Statement & Lexical Helpers

    private func skipOptionalStar(from idx: Int) -> Int {
        var p = skipWSComments(from: idx)
        if p < n && bytes[p] == 0x2A {
            p = skipWSComments(from: p + 1)
        }
        return p
    }

    private func extractVarDeclNames(afterKeyword start: Int) -> [String] {
        var names: [String] = []
        var cur = start
        var braceD = 0
        var parenD = 0
        var bracketD = 0
        var expectIdent = true
        var regexExp = true

        while cur < n {
            let c = bytes[cur]
            if isWS(c) {
                if c == 0x0A && braceD == 0 && parenD == 0 && bracketD == 0 && !expectIdent {
                    let nxt = skipWSComments(from: cur + 1)
                    if nxt < n && isIdentStart(bytes[nxt]) {
                        let nwEnd = scanIdent(from: nxt)
                        let nw = String(decoding: bytes[nxt..<nwEnd], as: UTF8.self)
                        if ["export", "import", "function", "var", "let", "const", "class", "if", "for", "while", "try"].contains(nw) {
                            break
                        }
                    }
                }
                cur += 1
                continue
            }
            if c == 0x2F && cur + 1 < n {
                if bytes[cur + 1] == 0x2F { cur = scanLineCommentEnd(from: cur + 2); continue }
                if bytes[cur + 1] == 0x2A { cur = scanBlockCommentEnd(from: cur + 2); continue }
                if regexExp {
                    let (_, _, end) = scanRegexLiteral(from: cur)
                    cur = end; regexExp = false; continue
                }
            }
            if c == 0x22 || c == 0x27 {
                cur = scanStringLiteral(from: cur, quote: c); regexExp = false; continue
            }
            if c == 0x60 {
                var tCur = cur + 1
                var tmplDepth = 0
                while tCur < n {
                    let tc = bytes[tCur]
                    if tc == 0x5C { tCur += 2; continue }
                    if tc == 0x24 && tCur + 1 < n && bytes[tCur + 1] == 0x7B { tmplDepth += 1; tCur += 2; continue }
                    if tc == 0x7D && tmplDepth > 0 { tmplDepth -= 1; tCur += 1; continue }
                    if tc == 0x60 && tmplDepth == 0 { tCur += 1; break }
                    tCur += 1
                }
                cur = tCur; regexExp = false; continue
            }

            if c == 0x7B { braceD += 1; cur += 1; regexExp = true; continue }
            if c == 0x7D {
                if braceD == 0 && parenD == 0 && bracketD == 0 { break }
                braceD -= 1; cur += 1; regexExp = true; continue
            }
            if c == 0x28 { parenD += 1; cur += 1; regexExp = true; continue }
            if c == 0x29 { parenD = max(0, parenD - 1); cur += 1; regexExp = false; continue }
            if c == 0x5B { bracketD += 1; cur += 1; regexExp = true; continue }
            if c == 0x5D { bracketD = max(0, bracketD - 1); cur += 1; regexExp = false; continue }

            if braceD == 0 && parenD == 0 && bracketD == 0 {
                if c == 0x3B /* ; */ { break }
                if c == 0x2C /* , */ {
                    expectIdent = true; cur += 1; regexExp = true; continue
                }
                if expectIdent && isIdentStart(c) {
                    let idEnd = scanIdent(from: cur)
                    names.append(String(decoding: bytes[cur..<idEnd], as: UTF8.self))
                    expectIdent = false
                    cur = idEnd
                    regexExp = false
                    continue
                }
                if isIdentStart(c) {
                    let idEnd = scanIdent(from: cur)
                    let w = String(decoding: bytes[cur..<idEnd], as: UTF8.self)
                    regexExp = Self.regexKeywords.contains(w)
                    cur = idEnd
                    continue
                }
            }
            regexExp = isPunctRegexExpected(c)
            cur += 1
        }
        return names
    }

    private func convertExportImportAliases(_ braced: String) -> String {
        // { a, b as c } -> { a, b: c }
        let inner = braced.trimmingCharacters(in: CharacterSet(charactersIn: "{} \t\r\n"))
        let parts = splitTopLevelCommas(inner)
        let mapped = parts.map { part -> String in
            let t = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty { return "" }
            let (imported, local) = parseAliasPair(t)
            return imported == local ? local : "\(imported): \(local)"
        }.filter { !$0.isEmpty }
        return "{\(mapped.joined(separator: ","))}"
    }

    private func parseAliasPair(_ item: String) -> (String, String) {
        // Handle `foo as bar` or `"foo" as bar`
        let tokens = item.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
        if tokens.count >= 3, tokens[1] == "as" {
            return (tokens[0], tokens[2])
        }
        return (item, item)
    }

    private func splitTopLevelCommas(_ s: String) -> [String] {
        s.split(separator: ",").map(String.init)
    }

    private func findBalancedBraceEnd(openBraceIndex: Int) -> Int {
        var i = openBraceIndex + 1
        var depth = 1
        var regexExp = true
        var braceStack: [BraceKind] = []
        while i < n && depth > 0 {
            let c = bytes[i]
            if isWS(c) { i += 1; continue }
            if c == 0x2F && i + 1 < n {
                if bytes[i + 1] == 0x2F { i = scanLineCommentEnd(from: i + 2); continue }
                if bytes[i + 1] == 0x2A { i = scanBlockCommentEnd(from: i + 2); continue }
                if regexExp { let (_, _, end) = scanRegexLiteral(from: i); i = end; regexExp = false; continue }
            }
            if c == 0x22 || c == 0x27 { i = scanStringLiteral(from: i, quote: c); regexExp = false; continue }
            if c == 0x60 {
                let (end, entered) = scanTemplateSegment(from: i + 1)
                i = end
                if entered { braceStack.append(.templateExpr); depth += 1; regexExp = true }
                else { regexExp = false }
                continue
            }
            if c == 0x7B { braceStack.append(.normal); depth += 1; i += 1; regexExp = true; continue }
            if c == 0x7D {
                depth -= 1
                if let top = braceStack.last, top == .templateExpr {
                    braceStack.removeLast()
                    if depth == 0 { return i + 1 }
                    let (end, entered) = scanTemplateSegment(from: i + 1)
                    i = end
                    if entered { braceStack.append(.templateExpr); depth += 1; regexExp = true }
                    else { regexExp = false }
                    continue
                } else if !braceStack.isEmpty {
                    braceStack.removeLast()
                }
                i += 1
                regexExp = true
                continue
            }
            if isDigit(c) { i = scanNumber(from: i); regexExp = false; continue }
            if isIdentStart(c) {
                let end = scanIdent(from: i)
                let w = String(decoding: bytes[i..<end], as: UTF8.self)
                regexExp = Self.regexKeywords.contains(w)
                i = end
                continue
            }
            regexExp = isPunctRegexExpected(c)
            i += 1
        }
        return i
    }

    private func scanLineCommentEnd(from p: Int) -> Int {
        var i = p
        while i < n && bytes[i] != 0x0A && bytes[i] != 0x0D { i += 1 }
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

    private func scanRegexLiteral(from start: Int) -> (String, String, Int) {
        var j = start + 1
        var inClass = false
        while j < n {
            let c = bytes[j]
            if c == 0x5C { j += 2; continue }
            if c == 0x5B { inClass = true }
            else if c == 0x5D && inClass { inClass = false }
            else if c == 0x2F && !inClass { break }
            else if c == 0x0A || c == 0x0D { break }
            j += 1
        }
        let patternEnd = min(j, n)
        let pat = String(decoding: bytes[(start + 1)..<patternEnd], as: UTF8.self)
        var k = (j < n && bytes[j] == 0x2F) ? j + 1 : patternEnd
        let flagStart = k
        while k < n && isAlpha(bytes[k]) { k += 1 }
        let flags = String(decoding: bytes[flagStart..<k], as: UTF8.self)
        return (pat, flags, k)
    }

    private func scanNumber(from start: Int) -> Int {
        var i = start + 1
        while i < n && (isAlphaNum(bytes[i]) || bytes[i] == 0x2E || bytes[i] == 0x5F) { i += 1 }
        return i
    }

    private func scanIdent(from start: Int) -> Int {
        var i = start
        while i < n && isIdentPart(bytes[i]) { i += 1 }
        return i
    }

    private func skipWSComments(from start: Int) -> Int {
        var i = start
        while i < n {
            let c = bytes[i]
            if isWS(c) { i += 1; continue }
            if c == 0x2F && i + 1 < n {
                if bytes[i + 1] == 0x2F { i = scanLineCommentEnd(from: i + 2); continue }
                if bytes[i + 1] == 0x2A { i = scanBlockCommentEnd(from: i + 2); continue }
            }
            break
        }
        return i
    }

    private func unquote(_ range: Range<Int>) -> String {
        guard range.upperBound - range.lowerBound >= 2 else { return "" }
        return String(decoding: bytes[(range.lowerBound + 1)..<(range.upperBound - 1)], as: UTF8.self)
    }

    private mutating func ensureSeparatorIfNeeded() {
        if let last = out.utf8.last, isIdentPart(last) {
            out += " "
        }
    }

    private mutating func appendByte(_ b: UInt8) {
        out.append(Character(UnicodeScalar(b)))
    }

    private mutating func appendRange(_ range: Range<Int>) {
        out += String(decoding: bytes[range], as: UTF8.self)
    }

    private func isWS(_ c: UInt8) -> Bool { c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D }
    private func isDigit(_ c: UInt8) -> Bool { c >= 0x30 && c <= 0x39 }
    private func isAlpha(_ c: UInt8) -> Bool { (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) }
    private func isAlphaNum(_ c: UInt8) -> Bool { isAlpha(c) || isDigit(c) }
    private func isIdentStart(_ c: UInt8) -> Bool { isAlpha(c) || c == 0x5F || c == 0x24 || c >= 0x80 }
    private func isIdentPart(_ c: UInt8) -> Bool { isAlphaNum(c) || c == 0x5F || c == 0x24 || c >= 0x80 }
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
