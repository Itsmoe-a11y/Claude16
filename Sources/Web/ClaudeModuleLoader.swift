import Foundation
import WebKit
import CryptoKit

/// Fetches, caches, transpiles, and evaluates ES modules from assets-proxy.anthropic.com
/// inside WKWebView's `.page` content world (completely bypassing CSP and iOS 16.0 syntax gaps).
@MainActor
final class ClaudeModuleLoader {
    struct CachedModule: Codable {
        let code: String
        let staticDeps: [String]
    }

    private let session: URLSession
    private let cacheDir: URL
    private var memoryCache: [String: CachedModule] = [:]
    private var evaluatedInCurrentNav: Set<String> = []
    private var currentNavEpoch: Int = 0
    private var activeImports: Set<String> = []

    init() {
        let cfg = URLSessionConfiguration.default
        cfg.httpMaximumConnectionsPerHost = 12
        cfg.requestCachePolicy = .returnCacheDataElseLoad
        cfg.timeoutIntervalForRequest = 25
        self.session = URLSession(configuration: cfg)

        let baseCache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.cacheDir = baseCache.appendingPathComponent("ClaudeModulesV1", isDirectory: true)
        try? FileManager.default.createDirectory(at: self.cacheDir, withIntermediateDirectories: true)
    }

    func resetForNewNavigation() {
        currentNavEpoch += 1
        evaluatedInCurrentNav.removeAll()
        activeImports.removeAll()
    }

    var navigationEpoch: Int { currentNavEpoch }

    func handleBootEntry(
        entryURL: String,
        importMap: [String: String],
        userAgent: String,
        webView: WKWebView,
        controller: ClaudeWebController,
        epoch: Int
    ) {
        let canon = ClaudeJSTranspiler.canonicalKey(entryURL)
        guard epoch == currentNavEpoch else { return }
        guard !evaluatedInCurrentNav.contains(canon), !activeImports.contains(canon) else { return }
        activeImports.insert(canon)

        Task { @MainActor in
            do {
                let ordered = try await resolveClosure(
                    rootURL: entryURL,
                    importMap: importMap,
                    userAgent: userAgent
                )
                guard epoch == self.currentNavEpoch else { return }
                let loadedCount = try await evaluateModules(
                    ordered,
                    canonicalAliasMap: [canon: entryURL],
                    in: webView,
                    epoch: epoch
                )
                controller.transpiledModulesCount += loadedCount
                controller.captureDOMSnapshot()
            } catch {
                if epoch == self.currentNavEpoch {
                    let msg = "ModuleLoader(\(entryURL)): \(error.localizedDescription)"
                    if !controller.capturedJSErrors.contains(msg) {
                        controller.capturedJSErrors.append(msg)
                    }
                }
            }
            self.activeImports.remove(canon)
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
        Task { @MainActor in
            let resolvedURL = ClaudeJSTranspiler.resolveModuleURL(targetURL, baseURL: targetURL, importMap: importMap)
            do {
                let ordered = try await resolveClosure(
                    rootURL: resolvedURL,
                    importMap: importMap,
                    userAgent: userAgent
                )
                guard epoch == self.currentNavEpoch else { return }
                let loadedCount = try await evaluateModules(
                    ordered,
                    canonicalAliasMap: [ClaudeJSTranspiler.canonicalKey(resolvedURL): resolvedURL],
                    in: webView,
                    epoch: epoch
                )
                controller.transpiledModulesCount += loadedCount
                let esc = Self.jsEscape(resolvedURL)
                _ = try? await evalPageJS("window.__clResolveDyn(\(callId),\"\(esc)\");", in: webView)
            } catch {
                if epoch == self.currentNavEpoch {
                    let errEsc = Self.jsEscape(error.localizedDescription)
                    _ = try? await evalPageJS("window.__clRejectDyn(\(callId),\"\(errEsc)\");", in: webView)
                }
            }
        }
    }

    // MARK: - Dependency Closure + Parallel Fetch

    private func resolveClosure(
        rootURL: String,
        importMap: [String: String],
        userAgent: String
    ) async throws -> [(url: String, module: CachedModule)] {
        var fetched: [String: (url: String, module: CachedModule)] = [:]
        var frontier: [String] = [rootURL]

        while !frontier.isEmpty {
            var batchMap: [String: String] = [:]
            for u in frontier {
                let c = ClaudeJSTranspiler.canonicalKey(u)
                if fetched[c] == nil && !evaluatedInCurrentNav.contains(c) && batchMap[c] == nil {
                    batchMap[c] = u
                }
            }
            frontier.removeAll()
            if batchMap.isEmpty { break }

            let pairs = Array(batchMap.values)
            var nextURLs: [String] = []

            // Fetch up to 12 in parallel per wave
            for start in stride(from: 0, to: pairs.count, by: 12) {
                let slice = Array(pairs[start..<min(start + 12, pairs.count)])
                let waveResults = try await withThrowingTaskGroup(of: (String, CachedModule).self) { group in
                    for urlStr in slice {
                        group.addTask {
                            let mod = try await self.loadTranspiledModule(urlStr: urlStr, importMap: importMap, userAgent: userAgent)
                            return (urlStr, mod)
                        }
                    }
                    var out: [(String, CachedModule)] = []
                    for try await item in group {
                        out.append(item)
                    }
                    return out
                }

                for (urlStr, mod) in waveResults {
                    let c = ClaudeJSTranspiler.canonicalKey(urlStr)
                    fetched[c] = (urlStr, mod)
                    for dep in mod.staticDeps {
                        let dc = ClaudeJSTranspiler.canonicalKey(dep)
                        if fetched[dc] == nil && !evaluatedInCurrentNav.contains(dc) {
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

    private func loadTranspiledModule(
        urlStr: String,
        importMap: [String: String],
        userAgent: String
    ) async throws -> CachedModule {
        let canon = ClaudeJSTranspiler.canonicalKey(urlStr)
        if let cached = memoryCache[canon] {
            return cached
        }

        let diskFile = cacheDir.appendingPathComponent(Self.sha256Hex(canon) + ".json")
        if let data = try? Data(contentsOf: diskFile),
           let decoded = try? JSONDecoder().decode(CachedModule.self, from: data) {
            memoryCache[canon] = decoded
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
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw NSError(domain: "ClaudeModuleLoader", code: http.statusCode, userInfo: [
                NSLocalizedDescriptionKey: "HTTP \(http.statusCode) fetching \(url.lastPathComponent)"
            ])
        }
        let rawJS = String(decoding: data, as: UTF8.self)
        let transpiled = ClaudeJSTranspiler.transpileModule(
            source: rawJS,
            moduleURL: urlStr,
            importMap: importMap
        )
        let mod = CachedModule(code: transpiled.code, staticDeps: transpiled.staticDeps)
        memoryCache[canon] = mod
        if let encoded = try? JSONEncoder().encode(mod) {
            try? encoded.write(to: diskFile, options: .atomic)
        }
        return mod
    }

    // MARK: - Batch Evaluation in `.page` ContentWorld

    private func evaluateModules(
        _ modules: [(url: String, module: CachedModule)],
        canonicalAliasMap: [String: String],
        in webView: WKWebView,
        epoch: Int
    ) async throws -> Int {
        var evaluatedCount = 0
        var batchChunks: [String] = []
        var batchBytes = 0
        var batchCanons: [String] = []

        func flushBatch() async throws {
            guard !batchChunks.isEmpty else { return }
            guard epoch == currentNavEpoch else { return }
            let script = batchChunks.joined(separator: "\n")
            _ = try await evalPageJS(script, in: webView)
            for c in batchCanons {
                evaluatedInCurrentNav.insert(c)
            }
            evaluatedCount += batchCanons.count
            batchChunks.removeAll(keepingCapacity: true)
            batchCanons.removeAll(keepingCapacity: true)
            batchBytes = 0
        }

        for item in modules {
            let canon = ClaudeJSTranspiler.canonicalKey(item.url)
            if evaluatedInCurrentNav.contains(canon) { continue }

            let escUrl = Self.jsEscape(item.url)
            let escCanon = Self.jsEscape(canon)
            let aliases = (escUrl == escCanon) ? "[\"\(escUrl)\"]" : "[\"\(escUrl)\",\"\(escCanon)\"]"
            let wrapped = """
            window.__clRun(\(aliases),function(__exp){
            \(item.module.code)
            });
            """
            if !batchChunks.isEmpty && (batchBytes + wrapped.utf8.count > 900_000 || batchChunks.count >= 8) {
                try await flushBatch()
            }
            batchChunks.append(wrapped)
            batchCanons.append(canon)
            batchBytes += wrapped.utf8.count
        }
        try await flushBatch()
        return evaluatedCount
    }

    private func evalPageJS(_ js: String, in webView: WKWebView) async throws -> Any? {
        try await withCheckedThrowingContinuation { continuation in
            webView.evaluateJavaScript(js, in: nil, in: .page) { result in
                switch result {
                case .success(let value):
                    continuation.resume(returning: value)
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func sha256Hex(_ s: String) -> String {
        let digest = SHA256.hash(data: Data(s.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func jsEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
    }
}
