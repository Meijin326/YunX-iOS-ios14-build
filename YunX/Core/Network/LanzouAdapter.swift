import Foundation

// MARK: - 蓝奏云适配器

/// 移植自上游 `LanzouApi.kt` / `LanzouResolveRepository.kt`。
///
/// 匿名分享，无需账号。流程：分享页 HTML → 解析 JS 变量 →
/// `filemoreajax.php` 翻目录 / `ajaxm.php` 取下载地址 → HEAD 探测真实 CDN 直链。
/// 处理了 acw_sc__v2 人机校验 Cookie 与下载节点的 down_ip=1。
final class LanzouAdapter: PanAPI {

    static let shared = LanzouAdapter()

    let platform: SharePlatform = .lanzou

    private struct FolderParams {
        let lx: String, fid: String, t: String, k: String
    }

    private struct Page {
        var shareURL: String
        var baseURL: String
        var title: String
        var isFolder: Bool
        var needsPwd: Bool
        var fileId: String?
        var folderParams: FolderParams?
        var html: String
        var singleFile: ShareEntry?
    }

    private static let webUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"

    private let client = HTTPClient.desktop
    private var pages: [String: Page] = [:]
    private var cookies: [String: [String: String]] = [:]

    private init() {}

    // MARK: 协议

    func snapshot(share: ParsedShare, cookie: String) async throws -> ShareSnapshot {
        let raw = share.sourceURL.isEmpty ? ShareLinkParser.webURL(for: share) : share.sourceURL
        let shareURL = Self.normalized(raw)
        let html = try await fetchPageFollowingLanzou(shareURL)
        guard let parsed = URL(string: shareURL), let host = parsed.host else {
            throw PanError.message("分享链接格式不正确")
        }
        let baseURL = "\(parsed.scheme ?? "https")://\(host)"

        let title = Self.extractTitle(html)
        let needsPwd = html.contains("请输入密码") || html.contains("id=\"pwbox\"")
            || html.contains("input_password") || html.contains("密码不正确") || html.contains("function down_p(")
        let isFolder = html.contains("filemoreajax") || html.contains("class=\"filemore\"") || html.contains("file_more")
        let fileId = Self.match("(?:ajaxm|ajaxfile)\\.php\\?file=(\\d+)", in: html)?[1]
            ?? Self.match("name=[\"']file[\"']\\s+value=[\"'](\\d+)[\"']", in: html)?[1]
            ?? Self.match("file=(\\d+)", in: html)?[1]

        var folderParams: FolderParams?
        if isFolder {
            if let lx = Self.jsVar(html, "lx"),
               let fid = Self.jsVar(html, "fid") ?? parsed.path.components(separatedBy: "/").last,
               let t = Self.jsVar(html, "t"),
               let k = Self.jsVar(html, "k") {
                folderParams = FolderParams(lx: lx, fid: fid, t: t, k: k)
            }
        }

        let shareId = parsed.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .components(separatedBy: "/").last ?? share.shareId
        let displaySize = Self.parseDisplaySize(
            Self.match("(?:文件大小|大小)\\s*[:：]\\s*([\\d.]+)\\s*([KMGT]?)(?:i?B)?", in: html, options: .caseInsensitive)
                .map { "\($0[1]) \($0[2])" } ?? ""
        )
        let singleFile = isFolder ? nil : ShareEntry(
            id: shareId,
            name: title.isEmpty ? "蓝奏分享" : title,
            isFolder: false,
            size: displaySize,
            updatedText: "",
            mimeHint: "",
            token: ""
        )

        let page = Page(
            shareURL: shareURL,
            baseURL: baseURL,
            title: title.isEmpty ? "蓝奏分享" : title,
            isFolder: isFolder,
            needsPwd: needsPwd,
            fileId: fileId,
            folderParams: folderParams,
            html: html,
            singleFile: singleFile
        )
        pages[share.shareId] = page

        var snapshot = ShareSnapshot(
            platform: .lanzou,
            shareId: share.shareId,
            title: page.title,
            stoken: share.pwd ?? ""
        )
        if needsPwd && (share.pwd ?? "").isEmpty { throw PanError.needPasscode }
        snapshot.entries = try await entries(in: snapshot, dirId: "0", cookie: cookie)
        return snapshot
    }

    func entries(in snapshot: ShareSnapshot, dirId: String, cookie: String) async throws -> [ShareEntry] {
        guard let page = pages[snapshot.shareId] else {
            throw PanError.message("分享会话已过期，请重新解析")
        }
        if !page.isFolder { return page.singleFile.map { [$0] } ?? [] }
        guard let params = page.folderParams else {
            throw PanError.message("这个分享的目录参数不完整，网页端可能改版了")
        }

        var all: [ShareEntry] = []
        var seen = Set<String>()
        var pg = 1
        var retries = 0

        while pg <= 500 {
            if pg > 1 || retries > 0 {
                let delay = retries > 0 ? 600 * (retries + 1) : 250
                try await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000)
            }
            let fields: [(String, String)] = [
                ("lx", params.lx), ("fid", params.fid), ("t", params.t), ("k", params.k),
                ("pwd", snapshot.stoken), ("pg", String(pg))
            ]
            let json: [String: Any]
            do {
                json = try await formPost("\(page.baseURL)/filemoreajax.php", fields: fields,
                                          referer: page.shareURL, origin: page.baseURL)
            } catch {
                retries += 1
                if retries > 2 { throw PanError.blocked("蓝奏云请求过于频繁，请稍后再试") }
                continue
            }
            let zt = Self.num(json, "zt")
            if zt == 4 {
                retries += 1
                if retries > 2 { throw PanError.blocked("蓝奏云请求过于频繁，请稍后再试") }
                continue
            }
            retries = 0
            if zt == 2 { break }
            if zt == 3 { throw PanError.wrongPasscode }
            guard zt == 1, let list = json["text"] as? [[String: Any]], !list.isEmpty else {
                throw PanError.message(Self.str(json, "inf").isEmpty ? "目录解析失败" : Self.str(json, "inf"))
            }

            var added = 0
            for item in list {
                let reference = Self.str(item, "id")
                let id = reference.components(separatedBy: "?").first ?? reference
                guard !id.isEmpty, seen.insert(id).inserted else { continue }
                let name = Self.firstNonBlank(Self.str(item, "name_all"), Self.str(item, "name"))
                all.append(ShareEntry(
                    id: id,
                    name: name.isEmpty ? "未命名" : name,
                    isFolder: false,
                    size: Self.parseDisplaySize(Self.str(item, "size")),
                    updatedText: Self.str(item, "time"),
                    mimeHint: "",
                    token: reference.contains("?") ? "\(page.baseURL)/\(reference)" : ""
                ))
                added += 1
            }
            if added == 0 { throw PanError.message("目录内容重复，请重新解析") }
            pg += 1
        }
        return all
    }

    func downloadLink(for entry: ShareEntry, in snapshot: ShareSnapshot, cookie: String) async throws -> ShareDownloadLink {
        guard let page = pages[snapshot.shareId] else {
            throw PanError.message("分享会话已过期，请重新解析")
        }
        let pwd = snapshot.stoken
        let memberURL = entry.token.isEmpty ? nil : entry.token
        var referer = memberURL ?? page.shareURL
        var html = memberURL != nil ? try await fetchPageFollowingLanzou(memberURL!) : page.html

        if let src = Self.match("<iframe[^>]+src=[\"']([^\"']+)[\"']", in: html)?[1] {
            let absolute = Self.absolutize(page.baseURL, src)
            if Self.hostOf(absolute) == Self.hostOf(referer) {
                html = try await fetchPage(absolute, referer: referer)
                referer = absolute
            }
        }

        let fileId = page.fileId
            ?? Self.match("(?:ajaxm|ajaxfile)\\.php\\?file=(\\d+)", in: html)?[1]
            ?? Self.match("file=(\\d+)", in: html)?[1]
            ?? { _ = 0; return "" }()
        guard !fileId.isEmpty else { throw PanError.message("没有在分享页里找到文件参数，网页端可能改版了") }

        let passwordRequired = page.needsPwd || html.contains("function down_p(")
        if passwordRequired && pwd.isEmpty { throw PanError.needPasscode }
        let withPwd = passwordRequired && !pwd.isEmpty

        let ajaxURL = Self.resolveAjaxURL(html, page.baseURL, fileId, withPwd)
        let downData = Self.dataObjects(html).last { ($0["action"] ?? "") == "downprocess" && !($0["sign"] ?? "").isEmpty }
        let sign = downData?["sign"] ?? Self.jsVar(html, "wp_sign") ?? Self.jsVar(html, "sign")
            ?? Self.inputValue(html, "sign") ?? ""
        guard !sign.isEmpty else { throw PanError.message("分享页缺少下载签名，请重新解析") }

        var fields: [(String, String)] = [("action", "downprocess"), ("sign", sign)]
        if withPwd {
            fields.append(("p", pwd))
            fields.append(("kd", "1"))
        } else {
            let ajaxData = Self.jsVar(html, "ajaxdata") ?? downData?["signs"] ?? ""
            let key = downData?["websignkey"]?.isEmpty == false
                ? downData!["websignkey"]!
                : (ajaxData.isEmpty ? (Self.jsVar(html, "websignkey") ?? Self.inputValue(html, "websignkey") ?? "") : ajaxData)
            guard !key.isEmpty else { throw PanError.message("分享页缺少下载参数，请确认提取码是否正确") }
            if !ajaxData.isEmpty { fields.append(("signs", ajaxData)) }
            fields.append(("websignkey", key))
            fields.append(("websign", downData?["websign"] ?? Self.jsVar(html, "websign") ?? ""))
            fields.append(("kd", "1"))
            fields.append(("ves", "1"))
        }

        let json = try await formPost(ajaxURL, fields: fields, referer: referer, origin: page.baseURL)
        guard Self.num(json, "zt") == 1 else {
            let inf = Self.str(json, "inf")
            throw PanError.message(inf.isEmpty ? "取下载地址失败" : inf)
        }
        let dom = Self.str(json, "dom")
        let rel = Self.str(json, "url")
        guard !dom.isEmpty, !rel.isEmpty, !rel.hasPrefix("/"), !rel.contains("://"),
              let domURL = URL(string: dom), let scheme = domURL.scheme, let host = domURL.host else {
            throw PanError.message("下载地址格式异常")
        }
        let jump = "\(scheme)://\(host)/file/\(rel)"
        let (finalURL, size) = try await probeAndVerify(jump, shareOrigin: page.baseURL)

        return ShareDownloadLink(
            url: finalURL,
            fileName: entry.name.isEmpty ? Self.str(json, "inf") : entry.name,
            size: size > 0 ? size : entry.size,
            headers: Self.downloadHeaders(referer: page.shareURL),
            platform: .lanzou
        )
    }

    // MARK: 页面抓取

    private func fetchPageFollowingLanzou(_ url: String) async throws -> String {
        var current = url
        var challenged = Set<String>()
        for _ in 0..<8 {
            let host = Self.hostOf(current)
            var headers = Self.pageHeaders(referer: current)
            let c = cookieHeader(host)
            if !c.isEmpty { headers["Cookie"] = c }
            let response = try await raw(current, headers: headers)

            if (300...399).contains(response.status) {
                guard let location = response.headers["location"] else {
                    throw PanError.message("分享链接跳转失败")
                }
                let next = Self.absolutize(current, location)
                let nextHost = Self.hostOf(next)
                guard Self.isLanzouHost(nextHost) else {
                    throw PanError.shareUnavailable("分享链接跳到了非蓝奏云域名")
                }
                current = next
                continue
            }
            let body = String(decoding: response.data, as: UTF8.self)
            if body.count > 2_000_000 { throw PanError.message("分享页内容过大") }
            if let challenge = Self.challengeCookie(body) {
                if !challenged.insert(host).inserted { throw PanError.blocked("蓝奏云人机校验未通过") }
                setCookie(host, "acw_sc__v2", challenge)
                continue
            }
            if body.contains("文件已取消") || body.contains("不存在") {
                throw PanError.shareUnavailable("分享已被取消或不存在")
            }
            if body.contains("请求过于频繁") || body.contains("稍后再试") {
                throw PanError.blocked("蓝奏云请求过于频繁，请稍后再试")
            }
            return body
        }
        throw PanError.message("分享链接跳转次数过多")
    }

    private func fetchPage(_ url: String, referer: String) async throws -> String {
        var headers = Self.pageHeaders(referer: referer)
        let c = cookieHeader(Self.hostOf(url))
        if !c.isEmpty { headers["Cookie"] = c }
        let response = try await raw(url, headers: headers)
        return String(decoding: response.data, as: UTF8.self)
    }

    /// HEAD 探测下载节点：跟随跳转、处理 acw 校验、拿文件大小。
    private func probeAndVerify(_ jump: String, shareOrigin: String) async throws -> (String, Int64) {
        var url = jump
        setCookie(Self.hostOf(jump), "down_ip", "1")
        var visited = Set<String>()
        var challenges = Set<String>()

        for _ in 0..<8 {
            guard let uri = URL(string: url), let host = uri.host else {
                throw PanError.message("下载地址不可用")
            }
            if !visited.insert(url).inserted { throw PanError.message("下载地址出现循环跳转") }
            var headers = Self.pageHeaders(referer: "\(shareOrigin)/")
            let c = cookieHeader(host)
            if !c.isEmpty { headers["Cookie"] = c }
            let response = try await raw(url, method: "HEAD", headers: headers)

            if (300...399).contains(response.status) {
                guard let location = response.headers["location"] else {
                    throw PanError.message("下载地址跳转失败")
                }
                url = Self.absolutize("\(uri.scheme ?? "https")://\(host)", location)
                continue
            }
            if response.status == 200 || response.status == 206 {
                let contentType = response.headers["content-type"] ?? ""
                let rawSize = response.headers["content-range"]?.components(separatedBy: "/").last
                    ?? response.headers["content-length"] ?? "0"
                let size = Self.parseDisplaySize(rawSize)
                if contentType.contains("text/html") {
                    let body = String(decoding: response.data, as: UTF8.self)
                    if let challenge = Self.challengeCookie(body) {
                        if !challenges.insert(host).inserted { throw PanError.blocked("下载节点人机校验未通过") }
                        setCookie(host, "acw_sc__v2", challenge)
                        visited.remove(url)
                        continue
                    }
                    throw PanError.message("下载节点要求验证，请在浏览器打开后再试")
                }
                return (url, size)
            }
            if [403, 404, 410].contains(response.status) { throw PanError.message("下载地址已过期") }
            if response.status == 429 { throw PanError.blocked("下载请求过于频繁") }
            throw PanError.message("下载地址不可用（HTTP \(response.status)）")
        }
        throw PanError.message("下载地址跳转次数过多")
    }

    // MARK: 表单 / 网络

    private func formPost(_ url: String, fields: [(String, String)],
                          referer: String, origin: String) async throws -> [String: Any] {
        var headers: [String: String] = [
            "User-Agent": Self.webUA,
            "Referer": referer,
            "Origin": origin,
            "X-Requested-With": "XMLHttpRequest",
            "Content-Type": "application/x-www-form-urlencoded"
        ]
        let c = cookieHeader(Self.hostOf(url))
        if !c.isEmpty { headers["Cookie"] = c }
        let response = try await client.postForm(
            url,
            fields: Dictionary(uniqueKeysWithValues: fields),
            headers: headers,
            referer: referer
        )
        guard let json = response.jsonObject as? [String: Any] else {
            throw PanError.message("蓝奏云接口返回的不是 JSON，可能触发了人机校验")
        }
        return json
    }

    /// 不跟随重定向的原始请求（需要逐跳检查域名 / 读 Location）。
    private func raw(_ url: String, method: String = "GET",
                     headers: [String: String], body: Data? = nil) async throws -> (status: Int, headers: [String: String], data: Data) {
        guard let target = URL(string: url) else { throw PanError.message("链接格式不正确") }
        var request = URLRequest(url: target)
        request.httpMethod = method
        request.httpBody = body
        request.timeoutInterval = 20
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        let session = URLSession(configuration: config, delegate: NoRedirectDelegate.shared, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw PanError.network("响应不是 HTTP") }
        var normalized: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            normalized[String(describing: key).lowercased()] = String(describing: value)
        }
        return (http.statusCode, normalized, data)
    }

    private func cookieHeader(_ host: String) -> String {
        (cookies[host] ?? [:]).map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
    }

    private func setCookie(_ host: String, _ name: String, _ value: String) {
        var entry = cookies[host] ?? [:]
        entry[name] = value
        cookies[host] = entry
    }

    // MARK: 静态工具

    private static func pageHeaders(referer: String) -> [String: String] {
        return ["User-Agent": webUA, "Referer": referer, "Accept": "text/html,application/xhtml+xml,*/*"]
    }

    private static func downloadHeaders(referer: String) -> [String: String] {
        return ["User-Agent": webUA, "Referer": referer, "Cookie": "down_ip=1"]
    }

    private static func normalized(_ url: String) -> String {
        var value = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("http://") { value = "https://" + value.dropFirst(7) }
        value = value.components(separatedBy: "#").first ?? value
        return value.hasSuffix("/") ? String(value.dropLast()) : value
    }

    private static func hostOf(_ url: String) -> String {
        URL(string: url)?.host ?? ""
    }

    private static func isLanzouHost(_ host: String) -> Bool {
        let pattern = "^(?:[a-z0-9-]+\\.)*(?:lanzou[a-z]?|lan[zs]o[ux]|lanzn)\\.(?:com|net|org|cn)$"
        return match(pattern, in: host.lowercased()) != nil
    }

    private static func extractTitle(_ html: String) -> String {
        if let title = match("<title>([^<]*)</title>", in: html)?[1] {
            let clean = title.replacingOccurrences(of: " - 蓝奏云", with: "")
                .replacingOccurrences(of: "蓝奏云", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty && !clean.contains("密码") { return clean }
        }
        if let name = match("class=[\"']n[\"']>([^<]+)<", in: html)?[1] {
            return name.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return match("var\\s+filename\\s*=\\s*['\"]([^'\"]+)['\"]", in: html)?[1] ?? ""
    }

    private static func jsVar(_ html: String, _ name: String) -> String? {
        match("(?:(?:var|let|const)\\s+)?\(name)\\s*=\\s*['\"]([^'\"]*)['\"]", in: html)?[1]
    }

    private static func inputValue(_ html: String, _ name: String) -> String? {
        match("<input[^>]*name=[\"']\(name)[\"'][^>]*value=[\"']([^\"']*)[\"']", in: html)?[1]
            ?? match("<input[^>]*value=[\"']([^\"']*)[\"'][^>]*name=[\"']\(name)[\"']", in: html)?[1]
    }

    private static func resolveAjaxURL(_ html: String, _ origin: String, _ fileId: String, _ withPwd: Bool) -> String {
        if let found = match("['\"]?url['\"]?\\s*:\\s*['\"]((?:\\./)?[^'\"]*ajax(?:m|file)\\.php\\?file=\\d+[^'\"]*)['\"]", in: html),
           !found[1].isEmpty {
            return absolutize(origin, found[1])
        }
        if let domain1 = jsVar(html, "domain1"), domain1.contains("/ajax") { return domain1 }
        if let domain2 = jsVar(html, "domain2"), domain2.contains("/ajax") { return domain2 }
        if let absolute = match("https?://[^'\"\\s]+/(?:ajaxm|ajaxfile)\\.php\\?file=\\d+", in: html) {
            return absolute[0]
        }
        return withPwd ? "\(origin)/ajaxfile.php?file=\(fileId)" : "\(origin)/ajaxm.php?file=\(fileId)"
    }

    private static func dataObjects(_ html: String) -> [[String: String]] {
        matches("\\bdata\\s*:\\s*\\{([^{}]*)\\}", in: html, options: .dotMatchesLineSeparators)
            .map { properties($0[1], in: html) }
    }

    private static func properties(_ source: String, in page: String) -> [String: String] {
        var result: [String: String] = [:]
        let pattern = "(?:['\"]([A-Za-z_][\\w]*)['\"]|([A-Za-z_][\\w]*))\\s*:\\s*('(?:\\\\.|[^'\\\\])*'|\"(?:\\\\.|[^\"\\\\])*\"|[A-Za-z_][\\w]*|\\d+)"
        for item in matches(pattern, in: source) {
            let key = !item[1].isEmpty ? item[1] : item[2]
            let raw = item[3]
            var value = ""
            if raw.hasPrefix("'") || raw.hasPrefix("\"") {
                value = String(raw.dropFirst().dropLast())
            } else if !raw.isEmpty && raw.allSatisfy({ $0.isNumber }) {
                value = raw
            } else {
                value = jsVar(page, raw) ?? ""
            }
            if !value.isEmpty { result[key] = value }
        }
        return result
    }

    private static func absolutize(_ base: String, _ target: String) -> String {
        if target.hasPrefix("http://") || target.hasPrefix("https://") { return target }
        guard let baseURL = URL(string: base) else { return target }
        if target.hasPrefix("//") { return "\(baseURL.scheme ?? "https"):\(target)" }
        return URL(string: target, relativeTo: baseURL)?.absoluteString ?? target
    }

    private static func parseDisplaySize(_ text: String) -> Int64 {
        guard let item = match("([\\d.]+)\\s*([KMGT]?)", in: text, options: .caseInsensitive),
              let value = Double(item[1]) else { return 0 }
        let factor: Int64
        switch item[2].uppercased() {
        case "K": factor = 1024
        case "M": factor = 1024 * 1024
        case "G": factor = 1024 * 1024 * 1024
        case "T": factor = 1024 * 1024 * 1024 * 1024
        default: factor = 1
        }
        return Int64(value * Double(factor))
    }

    /// acw_sc__v2 挑战 cookie：固定置换表 + 固定掩码异或。
    private static func challengeCookie(_ source: String) -> String? {
        guard let arg1 = match("\\barg1\\s*=\\s*'([0-9A-Fa-f]{40})'", in: source)?[1] else { return nil }
        let positions = [15, 35, 29, 24, 33, 16, 1, 38, 10, 9, 19, 31, 40, 27, 22, 23, 25, 13, 6, 11,
                         39, 18, 20, 8, 14, 21, 32, 26, 2, 30, 7, 4, 17, 5, 3, 28, 34, 37, 12, 36]
        let mask = "3000176000856006061501533003690027800375"
        let chars = Array(arg1)
        var shuffled = [Character](repeating: "0", count: positions.count)
        for x in chars.indices {
            for z in positions.indices where positions[z] == x + 1 {
                shuffled[z] = chars[x]
            }
        }
        let ordered = String(shuffled)
        var output = ""
        var index = 0
        while index + 2 <= ordered.count && index + 2 <= mask.count {
            let a = Int(String(ordered[ordered.index(ordered.startIndex, offsetBy: index)..<ordered.index(ordered.startIndex, offsetBy: index + 2)]), radix: 16) ?? 0
            let b = Int(String(mask[mask.index(mask.startIndex, offsetBy: index)..<mask.index(mask.startIndex, offsetBy: index + 2)]), radix: 16) ?? 0
            output += String(format: "%02x", a ^ b)
            index += 2
        }
        return output
    }

    private static func match(_ pattern: String, in text: String,
                              options: NSRegularExpression.Options = []) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return nil }
        let ns = text as NSString
        guard let result = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        var groups: [String] = []
        for index in 0..<result.numberOfRanges {
            let range = result.range(at: index)
            groups.append(range.location == NSNotFound ? "" : ns.substring(with: range))
        }
        return groups
    }

    private static func matches(_ pattern: String, in text: String,
                                options: NSRegularExpression.Options = []) -> [[String]] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return [] }
        let ns = text as NSString
        let range = NSRange(location: 0, length: ns.length)
        return regex.matches(in: text, range: range).map { result in
            (0..<result.numberOfRanges).map { index in
                let r = result.range(at: index)
                return r.location == NSNotFound ? "" : ns.substring(with: r)
            }
        }
    }

    private static func str(_ dict: [String: Any], _ key: String) -> String {
        if let value = dict[key] as? String { return value }
        if let value = dict[key] as? Int { return String(value) }
        if let value = dict[key] as? Int64 { return String(value) }
        if let value = dict[key] as? Double { return String(Int64(value)) }
        return ""
    }

    private static func num(_ dict: [String: Any], _ key: String) -> Int64 {
        if let value = dict[key] as? Int64 { return value }
        if let value = dict[key] as? Int { return Int64(value) }
        if let value = dict[key] as? Double { return Int64(value) }
        if let value = dict[key] as? String, let number = Int64(value) { return number }
        return 0
    }

    private static func firstNonBlank(_ values: String...) -> String {
        for value in values {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return ""
    }
}

// MARK: - 不跟随重定向

private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
    static let shared = NoRedirectDelegate()

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
