import Foundation
import WebKit
import CryptoKit

/// Fetches, caches, transpiles, and evaluates ES modules from assets-proxy.anthropic.com
/// inside WKWebView's `.page` content world (completely bypassing CSP and iOS 16.0 syntax gaps).
@MainActor
final class ClaudeModuleLoader {
    struct CachedModule: Codable, Sendable {
        let code: String
        let staticDeps: [String]
        let hasTopLevelAwait: Bool
    }

    private final class WebViewState {
        var navEpoch: Int = 0
        var evaluatedCanons: Set<String> = []
        var activeCanons: Set<String> = []
        var importMap: [String: String] = [:]
        var serialBootTask: Task<Void, Never>?
        var evalLockTask: Task<Void, Never>?
        var activeTasks: [UUID: Task<Void, Never>] = [:]
    }

    private let session: URLSession
    private let cacheDir: URL
    private var memoryCache: [String: CachedModule] = [:]
    private var statesByWebView: [ObjectIdentifier: WebViewState] = [:]

    init() {
        let cfg = URLSessionConfiguration.default
        cfg.httpMaximumConnectionsPerHost = 12
        cfg.requestCachePolicy = .returnCacheDataElseLoad
        cfg.timeoutIntervalForRequest = 25
        self.session = URLSession(configuration: cfg)

        let baseCache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.cacheDir = baseCache.appendingPathComponent("ClaudeModulesV4", isDirectory: true)
        try? FileManager.default.createDirectory(at: self.cacheDir, withIntermediateDirectories: true)
    }

    private func state(for webView: WKWebView) -> WebViewState {
        let id = ObjectIdentifier(webView)
        if let existing = statesByWebView[id] {
            return existing
        }
        let s = WebViewState()
        statesByWebView[id] = s
        return s
    }

    func navigationEpoch(for webView: WKWebView) -> Int {
        state(for: webView).navEpoch
    }

    func resetForNewNavigation(webView: WKWebView) {
        let st = state(for: webView)
        st.navEpoch += 1
        st.evaluatedCanons.removeAll()
        st.activeCanons.removeAll()
        st.importMap.removeAll()
        st.serialBootTask?.cancel()
        st.serialBootTask = nil
        st.evalLockTask?.cancel()
        st.evalLockTask = nil
        for (_, task) in st.activeTasks {
            task.cancel()
        }
        st.activeTasks.removeAll()
    }

    func clearCache() {
        memoryCache.removeAll()
        try? FileManager.default.removeItem(at: cacheDir)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
    }

    func updateImportMap(_ importMap: [String: String], for webView: WKWebView) {
        let st = state(for: webView)
        for (k, v) in importMap {
            st.importMap[k] = v
        }
    }

    func handleBootEntry(
        entryURL: String,
        importMap: [String: String],
        userAgent: String,
        webView: WKWebView,
        controller: ClaudeWebController,
        epoch: Int
    ) {
        let st = state(for: webView)
        guard epoch == st.navEpoch else { return }
        if controller.currentCompatMode == .htmlOnly { return }
        for (k, v) in importMap { st.importMap[k] = v }

        let effectiveEntry = ClaudeJSTranspiler.resolveModuleURL(entryURL, baseURL: entryURL, importMap: st.importMap)
        let canon = ClaudeJSTranspiler.canonicalKey(effectiveEntry)
        guard !st.evaluatedCanons.contains(canon), !st.activeCanons.contains(canon) else { return }
        st.activeCanons.insert(canon)

        let prevTask = st.serialBootTask
        st.serialBootTask = Task { @MainActor [weak self, weak webView, weak controller] in
            if let prevTask { _ = await prevTask.result }
            guard !Task.isCancelled, let self, let webView, let controller else { return }
            let curSt = self.state(for: webView)
            guard epoch == curSt.navEpoch else { return }
            defer {
                if epoch == curSt.navEpoch {
                    curSt.activeCanons.remove(canon)
                }
            }
            do {
                let ordered = try await self.resolveClosure(
                    rootURL: effectiveEntry,
                    importMap: curSt.importMap,
                    evaluatedSet: curSt.evaluatedCanons,
                    userAgent: userAgent
                )
                guard !Task.isCancelled, epoch == curSt.navEpoch else { return }
                _ = try await self.evaluateSerialized(
                    ordered,
                    in: webView,
                    controller: controller,
                    state: curSt,
                    epoch: epoch
                )
                guard !Task.isCancelled, epoch == curSt.navEpoch else { return }
                if webView === controller.mainWebView {
                    controller.captureDOMSnapshot()
                }
            } catch {
                if !Task.isCancelled, !(error is CancellationError), epoch == curSt.navEpoch {
                    let msg = "ModuleLoader(\(URL(string: effectiveEntry)?.lastPathComponent ?? effectiveEntry)): \(self.detailedJSError(error))"
                    if !controller.capturedJSErrors.contains(msg) {
                        controller.capturedJSErrors.append(msg)
                    }
                    controller.captureDOMSnapshot()
                }
            }
        }
    }

    func handleInlineModule(
        code: String,
        baseURL: String,
        inlineId: String,
        importMap: [String: String],
        userAgent: String,
        webView: WKWebView,
        controller: ClaudeWebController,
        epoch: Int
    ) {
        let st = state(for: webView)
        guard epoch == st.navEpoch else { return }
        if controller.currentCompatMode == .htmlOnly { return }
        for (k, v) in importMap { st.importMap[k] = v }

        let pseudoURL = "\(baseURL)#__inline_\(inlineId)"
        let canon = ClaudeJSTranspiler.canonicalKey(pseudoURL)
        guard !st.evaluatedCanons.contains(canon), !st.activeCanons.contains(canon) else { return }
        st.activeCanons.insert(canon)

        let capturedMap = st.importMap
        let prevTask = st.serialBootTask
        st.serialBootTask = Task { @MainActor [weak self, weak webView, weak controller] in
            if let prevTask { _ = await prevTask.result }
            guard !Task.isCancelled, let self, let webView, let controller else { return }
            let curSt = self.state(for: webView)
            guard epoch == curSt.navEpoch else { return }
            defer {
                if epoch == curSt.navEpoch {
                    curSt.activeCanons.remove(canon)
                }
            }
            do {
                let transpiled = await Self.transpileOffMain(source: code, moduleURL: baseURL, importMap: capturedMap)
                guard !Task.isCancelled, epoch == curSt.navEpoch else { return }
                var depOrdered: [(url: String, module: CachedModule)] = []
                for dep in transpiled.staticDeps {
                    let dc = ClaudeJSTranspiler.canonicalKey(dep)
                    if curSt.evaluatedCanons.contains(dc) { continue }
                    let sub = try await self.resolveClosure(
                        rootURL: dep,
                        importMap: curSt.importMap,
                        evaluatedSet: curSt.evaluatedCanons,
                        userAgent: userAgent
                    )
                    depOrdered.append(contentsOf: sub)
                }
                let inlineMod = CachedModule(
                    code: transpiled.code,
                    staticDeps: transpiled.staticDeps,
                    hasTopLevelAwait: transpiled.hasTopLevelAwait
                )
                depOrdered.append((url: pseudoURL, module: inlineMod))
                guard !Task.isCancelled, epoch == curSt.navEpoch else { return }
                _ = try await self.evaluateSerialized(
                    depOrdered,
                    in: webView,
                    controller: controller,
                    state: curSt,
                    epoch: epoch
                )
                guard !Task.isCancelled, epoch == curSt.navEpoch else { return }
                if webView === controller.mainWebView {
                    controller.captureDOMSnapshot()
                }
            } catch {
                if !Task.isCancelled, !(error is CancellationError), epoch == curSt.navEpoch {
                    let msg = "InlineModule(\(inlineId)): \(self.detailedJSError(error))"
                    if !controller.capturedJSErrors.contains(msg) {
                        controller.capturedJSErrors.append(msg)
                    }
                    controller.captureDOMSnapshot()
                }
            }
        }
    }

    func handleDynamicImport(
        targetURL: String,
        callId: Int,
        importMap: [String: String],
        userAgent: String,
        webView: WKWebView,
        controller: ClaudeWebController,
        epoch: Int
    ) {
        let st = state(for: webView)
        guard epoch == st.navEpoch else { return }
        for (k, v) in importMap { st.importMap[k] = v }

        let taskId = UUID()
        let task = Task { @MainActor [weak self, weak webView, weak controller] in
            defer {
                if let self, let webView {
                    self.state(for: webView).activeTasks.removeValue(forKey: taskId)
                }
            }
            guard !Task.isCancelled, let self, let webView, let controller else { return }
            let curSt = self.state(for: webView)
            guard epoch == curSt.navEpoch else { return }
            let resolvedURL = ClaudeJSTranspiler.resolveModuleURL(targetURL, baseURL: targetURL, importMap: curSt.importMap)
            let modFile = URL(string: resolvedURL)?.lastPathComponent ?? ""
            let mode = controller.currentCompatMode
            if mode == .htmlOnly || mode == .bootOnly || Self.shouldSkipDynamicRoot(modFile, compatMode: mode) {
                _ = try? await self.evalPageJS("window.__clRejectDyn(\(callId),\"compat_skipped\");", in: webView)
                return
            }
            do {
                let ordered = try await self.resolveClosure(
                    rootURL: resolvedURL,
                    importMap: curSt.importMap,
                    evaluatedSet: curSt.evaluatedCanons,
                    userAgent: userAgent
                )
                guard !Task.isCancelled, epoch == curSt.navEpoch else { return }
                _ = try await self.evaluateSerialized(
                    ordered,
                    in: webView,
                    controller: controller,
                    state: curSt,
                    epoch: epoch
                )
                guard !Task.isCancelled, epoch == curSt.navEpoch else { return }
                guard let wvURL = webView.url, wvURL.scheme != "about" else {
                    throw NSError(domain: "ClaudeModuleEval", code: -3, userInfo: [
                        NSLocalizedDescriptionKey: "Aborted DynImport resolve: frame at \(webView.url?.absoluteString ?? "nil")"
                    ])
                }
                let esc = Self.jsEscape(resolvedURL)
                _ = try await self.evalPageJS("window.__clResolveDyn(\(callId),\"\(esc)\");", in: webView)
            } catch {
                if !Task.isCancelled, !(error is CancellationError), epoch == curSt.navEpoch {
                    let errDetail = self.detailedJSError(error)
                    let msg = "DynImport(\(URL(string: resolvedURL)?.lastPathComponent ?? resolvedURL)): \(errDetail)"
                    if !controller.capturedJSErrors.contains(msg) {
                        controller.capturedJSErrors.append(msg)
                    }
                    let errEsc = Self.jsEscape(errDetail)
                    _ = try? await self.evalPageJS("window.__clRejectDyn(\(callId),\"\(errEsc)\");", in: webView)
                }
            }
        }
        st.activeTasks[taskId] = task
    }

    // MARK: - Dependency Closure + Parallel Off-Main Fetch & Transpilation

    private func resolveClosure(
        rootURL: String,
        importMap: [String: String],
        evaluatedSet: Set<String>,
        userAgent: String
    ) async throws -> [(url: String, module: CachedModule)] {
        var fetched: [String: (url: String, module: CachedModule)] = [:]
        var frontier: [String] = [rootURL]

        while !frontier.isEmpty {
            try Task.checkCancellation()
            var batchMap: [String: String] = [:]
            for u in frontier {
                let resolved = ClaudeJSTranspiler.resolveModuleURL(u, baseURL: u, importMap: importMap)
                let c = ClaudeJSTranspiler.canonicalKey(resolved)
                if fetched[c] == nil && !evaluatedSet.contains(c) && batchMap[c] == nil {
                    batchMap[c] = resolved
                }
            }
            frontier.removeAll()
            if batchMap.isEmpty { break }

            let pairs = Array(batchMap.values)
            var nextURLs: [String] = []

            for start in stride(from: 0, to: pairs.count, by: 12) {
                let slice = Array(pairs[start..<min(start + 12, pairs.count)])
                var cachedHits: [(String, CachedModule)] = []
                var fetchQueue: [(urlStr: String, canon: String, diskFile: URL)] = []

                for urlStr in slice {
                    let canon = ClaudeJSTranspiler.canonicalKey(urlStr)
                    if let cached = memoryCache[canon] {
                        cachedHits.append((urlStr, cached))
                    } else {
                        let diskFile = cacheDir.appendingPathComponent(Self.sha256Hex(canon) + ".json")
                        fetchQueue.append((urlStr, canon, diskFile))
                    }
                }

                let sessionRef = self.session
                let waveResults = try await withThrowingTaskGroup(of: (String, String, CachedModule).self) { group in
                    for item in fetchQueue {
                        group.addTask {
                            let mod = try await Self.fetchOrLoadDiskModule(
                                urlStr: item.urlStr,
                                diskFile: item.diskFile,
                                importMap: importMap,
                                userAgent: userAgent,
                                session: sessionRef
                            )
                            return (item.urlStr, item.canon, mod)
                        }
                    }
                    var out: [(String, CachedModule)] = cachedHits
                    for try await (urlStr, canon, mod) in group {
                        self.memoryCache[canon] = mod
                        out.append((urlStr, mod))
                    }
                    return out
                }

                for (urlStr, mod) in waveResults {
                    let c = ClaudeJSTranspiler.canonicalKey(urlStr)
                    fetched[c] = (urlStr, mod)
                    for dep in mod.staticDeps {
                        let dc = ClaudeJSTranspiler.canonicalKey(dep)
                        if fetched[dc] == nil && !evaluatedSet.contains(dc) {
                            nextURLs.append(dep)
                        }
                    }
                }
            }
            frontier = nextURLs
        }

        // Topological DFS post-order
        var ordered: [(url: String, module: CachedModule)] = []
        var state: [String: Int] = [:] // 1 = visiting, 2 = done

        func dfs(_ canon: String) {
            if state[canon] != nil { return }
            guard let item = fetched[canon] else { return }
            state[canon] = 1
            for dep in item.module.staticDeps {
                let dc = ClaudeJSTranspiler.canonicalKey(dep)
                if fetched[dc] != nil {
                    dfs(dc)
                }
            }
            state[canon] = 2
            ordered.append(item)
        }

        dfs(ClaudeJSTranspiler.canonicalKey(rootURL))
        for k in fetched.keys.sorted() where state[k] == nil {
            dfs(k)
        }
        return ordered
    }

    private nonisolated static func transpileOffMain(
        source: String,
        moduleURL: String,
        importMap: [String: String]
    ) async -> ClaudeJSTranspiler.TranspileResult {
        await Task.detached(priority: .userInitiated) {
            ClaudeJSTranspiler.transpileModule(source: source, moduleURL: moduleURL, importMap: importMap)
        }.value
    }

    private nonisolated static func fetchOrLoadDiskModule(
        urlStr: String,
        diskFile: URL,
        importMap: [String: String],
        userAgent: String,
        session: URLSession
    ) async throws -> CachedModule {
        if let data = try? Data(contentsOf: diskFile),
           let decoded = try? JSONDecoder().decode(CachedModule.self, from: data) {
            return decoded
        }

        guard let url = URL(string: urlStr) else {
            throw URLError(.badURL)
        }
        var req = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 25)
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("https://claude.ai/", forHTTPHeaderField: "Referer")
        req.setValue("https://claude.ai", forHTTPHeaderField: "Origin")

        let (data, response) = try await session.data(for: req)
        if let http = response as? HTTPURLResponse {
            guard (200...299).contains(http.statusCode) else {
                throw NSError(domain: "ClaudeModuleLoader", code: http.statusCode, userInfo: [
                    NSLocalizedDescriptionKey: "HTTP \(http.statusCode) fetching \(url.lastPathComponent)"
                ])
            }
            let ctype = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
            if ctype.contains("text/html") {
                throw NSError(domain: "ClaudeModuleLoader", code: -2, userInfo: [
                    NSLocalizedDescriptionKey: "Expected JS but got HTML (\(http.statusCode)) for \(url.lastPathComponent)"
                ])
            }
        }

        let rawText = String(decoding: data, as: UTF8.self)
        // JSON module support (`import ... with { type: "json" }`)
        if url.pathExtension.lowercased() == "json" {
            let escapedJSON = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            let code = "__exp.default=\(escapedJSON.isEmpty ? "null" : escapedJSON);"
            let mod = CachedModule(code: code, staticDeps: [], hasTopLevelAwait: false)
            if let encoded = try? JSONEncoder().encode(mod) {
                try? encoded.write(to: diskFile, options: .atomic)
            }
            return mod
        }

        let transpiled = ClaudeJSTranspiler.transpileModule(
            source: rawText,
            moduleURL: urlStr,
            importMap: importMap
        )
        let mod = CachedModule(
            code: transpiled.code,
            staticDeps: transpiled.staticDeps,
            hasTopLevelAwait: transpiled.hasTopLevelAwait
        )
        if let encoded = try? JSONEncoder().encode(mod) {
            try? encoded.write(to: diskFile, options: .atomic)
        }
        return mod
    }

    // MARK: - Batch Evaluation in `.page` ContentWorld with Single-Module Diagnostic Isolation

    private nonisolated static func shouldSkipDynamicRoot(_ modFile: String, compatMode: WebCompatMode) -> Bool {
        guard compatMode == .noThirdParty else { return false }
        let blockedPrefixes = [
            "attestation-",
            "sift-",
            "telemetry",
            "vitals-",
            "chunk-Cz2yBo9r",
            "chunk-BcntlnsD",
            "rumIntake-",
            "signInPrerender-"
        ]
        return blockedPrefixes.contains { modFile.hasPrefix($0) }
    }

    private func evaluateSerialized(
        _ modules: [(url: String, module: CachedModule)],
        in webView: WKWebView,
        controller: ClaudeWebController,
        state: WebViewState,
        epoch: Int
    ) async throws -> Int {
        let prevTask = state.evalLockTask
        let evalTask = Task<Int, Error> { @MainActor [weak self, weak webView, weak controller] in
            if let prevTask { _ = await prevTask.result }
            try Task.checkCancellation()
            guard let self, let webView, let controller else { return 0 }
            guard epoch == state.navEpoch else { return 0 }
            return try await self.evaluateModules(
                modules,
                in: webView,
                controller: controller,
                state: state,
                epoch: epoch
            )
        }
        state.evalLockTask = Task { _ = await evalTask.result }
        return try await withTaskCancellationHandler {
            try await evalTask.value
        } onCancel: {
            evalTask.cancel()
        }
    }

    private func evaluateModules(
        _ modules: [(url: String, module: CachedModule)],
        in webView: WKWebView,
        controller: ClaudeWebController,
        state: WebViewState,
        epoch: Int
    ) async throws -> Int {
        var evaluatedCount = 0
        var batchEntries: [(url: String, canon: String, wrapped: String)] = []
        var batchBytes = 0

        func flushBatch() async throws {
            guard !batchEntries.isEmpty else { return }
            guard !Task.isCancelled, epoch == state.navEpoch else { return }
            guard let wvURL = webView.url, wvURL.scheme != "about" else {
                throw NSError(domain: "ClaudeModuleEval", code: -3, userInfo: [
                    NSLocalizedDescriptionKey: "Aborted eval: WebView at \(webView.url?.absoluteString ?? "nil") (epoch \(epoch))"
                ])
            }

            let batchNames = batchEntries.map { URL(string: $0.url)?.lastPathComponent ?? $0.url }
            if webView === controller.mainWebView {
                controller.inFlightModules = batchNames
            }
            defer {
                if webView === controller.mainWebView {
                    controller.inFlightModules = []
                }
            }

            let script = batchEntries.map(\.wrapped).joined(separator: "\n")
            do {
                _ = try await evalPageJS(script, in: webView)
                for entry in batchEntries {
                    state.evaluatedCanons.insert(entry.canon)
                }
                if webView === controller.mainWebView {
                    controller.transpiledModulesCount += batchEntries.count
                    controller.recentModules.append(contentsOf: batchNames)
                    if controller.recentModules.count > 16 {
                        controller.recentModules.removeFirst(controller.recentModules.count - 16)
                    }
                }
                evaluatedCount += batchEntries.count
            } catch {
                guard !Task.isCancelled, epoch == state.navEpoch else { return }
                // Isolate the exact failing module out of the batch so errors are never masked by WKErrorDomain Code=4
                if batchEntries.count == 1 {
                    let modName = URL(string: batchEntries[0].url)?.lastPathComponent ?? batchEntries[0].url
                    throw NSError(domain: "ClaudeModuleEval", code: -1, userInfo: [
                        NSLocalizedDescriptionKey: "Eval failed [\(modName)]: \(detailedJSError(error))"
                    ])
                }
                var firstErr: Error?
                for entry in batchEntries {
                    guard !Task.isCancelled, epoch == state.navEpoch else { return }
                    let modName = URL(string: entry.url)?.lastPathComponent ?? entry.url
                    if webView === controller.mainWebView {
                        controller.inFlightModules = [modName]
                    }
                    do {
                        _ = try await evalPageJS(entry.wrapped, in: webView)
                        state.evaluatedCanons.insert(entry.canon)
                        evaluatedCount += 1
                        if webView === controller.mainWebView {
                            controller.transpiledModulesCount += 1
                            controller.recentModules.append(modName)
                            if controller.recentModules.count > 16 {
                                controller.recentModules.removeFirst(controller.recentModules.count - 16)
                            }
                        }
                    } catch let singleErr {
                        guard !Task.isCancelled, epoch == state.navEpoch else { return }
                        let msg = "ModuleEvalSyntax/Runtime [\(modName)]: \(detailedJSError(singleErr))"
                        if !controller.capturedJSErrors.contains(msg) {
                            controller.capturedJSErrors.append(msg)
                        }
                        if firstErr == nil { firstErr = singleErr }
                    }
                }
                if let firstErr { throw firstErr }
            }

            batchEntries.removeAll(keepingCapacity: true)
            batchBytes = 0
        }

        for item in modules {
            let canon = ClaudeJSTranspiler.canonicalKey(item.url)
            if state.evaluatedCanons.contains(canon) { continue }
            let modFile = URL(string: item.url)?.lastPathComponent ?? ""
            // Landing-page marketing sections bundle triggers iOS 16.0 WebContent crash during autoplay hero/video/DOM hydration;
            // sign-in buttons/auth flows live exclusively in signin-*.js and do not depend on sections-*.js.
            if (modFile.hasPrefix("sections-") && modFile.hasSuffix(".js"))
                || Self.shouldSkipDynamicRoot(modFile, compatMode: controller.currentCompatMode) {
                state.evaluatedCanons.insert(canon)
                continue
            }

            let escUrl = Self.jsEscape(item.url)
            let escCanon = Self.jsEscape(canon)
            let aliases = (escUrl == escCanon) ? "[\"\(escUrl)\"]" : "[\"\(escUrl)\",\"\(escCanon)\"]"
            let runner = item.module.hasTopLevelAwait ? "window.__clRunAsync" : "window.__clRun"
            let fnHdr = item.module.hasTopLevelAwait ? "async function(__exp)" : "function(__exp)"
            let wrapped = """
            if(typeof window.__clRun!=="function"||typeof window.__clRunAsync!=="function"){throw new Error("cl16 hook missing @ "+location.href+" ("+document.readyState+")");}
            \(runner)(\(aliases),\(fnHdr){
            \(item.module.code)
            });
            """
            let maxBatch = controller.transpiledModulesCount < 40 ? 1 : 8
            if !batchEntries.isEmpty && (batchBytes + wrapped.utf8.count > 900_000 || batchEntries.count >= maxBatch) {
                try await flushBatch()
            }
            batchEntries.append((item.url, canon, wrapped))
            batchBytes += wrapped.utf8.count
        }
        try await flushBatch()
        return evaluatedCount
    }

    private func detailedJSError(_ error: Error) -> String {
        let ns = error as NSError
        if let jsMsg = ns.userInfo["WKJavaScriptExceptionMessage"] as? String {
            let line = ns.userInfo["WKJavaScriptExceptionLineNumber"] as? Int
            return line != nil ? "\(jsMsg) (line \(line!))" : jsMsg
        }
        return error.localizedDescription
    }

    private func evalPageJS(_ js: String, in webView: WKWebView) async throws -> Any? {
        // Always terminate with `;true;` so WKWebView never fails with WKErrorDomain Code=5
        // trying to bridge a module's null-prototype exports object (`Object.create(null)`).
        let safeJS = js + "\n;true;"
        return try await withCheckedThrowingContinuation { continuation in
            webView.evaluateJavaScript(safeJS, in: nil, in: .page) { result in
                switch result {
                case .success(let value):
                    continuation.resume(returning: value)
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private nonisolated static func sha256Hex(_ s: String) -> String {
        let digest = SHA256.hash(data: Data(s.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private nonisolated static func jsEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
    }
}
