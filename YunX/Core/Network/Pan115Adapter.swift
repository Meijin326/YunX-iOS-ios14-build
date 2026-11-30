import Foundation

// MARK: - 115 网盘适配器

/// 移植自 Android 版 `Pan115Api.kt` / `Pan115ResolveRepository.kt` / `Pan115Constants.kt`。
///
/// 只做「分享 → 目录 → 直链」三件事（对应 Android 的 `createSession` / `listFiles` /
/// `getShareDownloadLink`）：
/// - 打开分享：`GET /share/snap` 探根目录，拿分享者 `user_id` 与标题；
/// - 列目录：`GET /share/snap`（cid = 目录 id，根目录 "0"），offset 索引分页；
/// - 取链：`GET /share/downurl`（匿名可用），失败且已登录时给出转存提示。
///
/// 与 Android 一致的两个关键点：
/// 1. 取链的 `user_id` 必须是**分享者**的 UID（只在 snap 的 `userinfo` 里出现），
///    所以打开分享时把它随 stoken 一起带走（格式 `<receive_code>|<分享者UID>`）；
/// 2. 下载直链必须带 `Referer: https://115.com/`，取链响应头下发的 CDN Cookie 也要一起带。
///
/// 刻意不移植：登录、个人盘管理、上传、转存到网盘、电脑端 RSA/XOR 加密取链（见文末风险说明）。
final class Pan115Adapter: PanAPI {

    static let shared = Pan115Adapter()

    let platform: SharePlatform = .pan115

    // MARK: 常量（对应 Pan115Constants）

    private static let apiBase = "https://webapi.115.com"
    private static let shareHost = "https://115cdn.com"
    private static let referer = "https://115.com/"
    private static let downloadReferer = "https://115.com/"

    /// 网页 UA（列表 / 探分享用），带 Cookie 时声明 X-Requested-With
    private static let webUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
        + "(KHTML, like Gecko) Chrome/127.0.0.0 Safari/537.36"
    /// 115 客户端版本查询接口（免登录）
    private static let appVersionURL = "https://appversion.115.com/1/web/1.0/api/chrome"
    /// 取链强制客户端 UA 的版本兜底值（服务端会校验版本，过低返回 50029）
    private static let clientUAVersionFallback = "36.0.1"

    private static let rootCID = "0"
    private static let sharePageLimit = 100
    private static let maxPages = 100

    private static let shareSnapPath = "/share/snap"
    private static let shareDownurlPath = "/share/downurl"

    // 115 业务错误码（对应 Pan115Constants.ERRNO_*）
    private static let errnoLoginTimeout: Int64 = 990001
    private static let errnoNeedCode: Int64 = 4100012
    private static let errnoWrongCode: Int64 = 4100008
    private static let errnoShareGone: Int64 = 4100026
    private static let errnoEmptyFolder: Int64 = 4100016
    private static let errnoBusy: Int64 = 990009
    private static let errnoWebSizeLimit: Int64 = 50028
    private static let errnoClientTooOld: Int64 = 50029

    private let client = HTTPClient.desktop

    /// 客户端 UA（进程内共享单例，取链前由 refreshClientVersion 刷新一次）
    private var clientUA = ""
    private var clientVersionFetched = false

    private init() {
        clientUA = "Mozilla/5.0 115Browser/" + Self.clientUAVersionFallback
    }

    // MARK: - 1. 打开分享

    func snapshot(share: ParsedShare, cookie: String) async throws -> ShareSnapshot {
        guard !share.shareId.isEmpty else {
            throw PanError.shareUnavailable("链接里没有读到分享 id")
        }
        let receiveCode = (share.pwd ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        // 先探分享根目录：既校验提取码，又拿到分享者 UID（取链 user_id 只能是分享者）
        let page = try await getSharePage(
            shareCode: share.shareId,
            receiveCode: receiveCode,
            cid: Self.rootCID,
            cookie: cookie,
            offset: 0,
            limit: Self.sharePageLimit
        )

        var snapshot = ShareSnapshot(
            platform: .pan115,
            shareId: share.shareId,
            title: page.title.isEmpty ? share.shareId : page.title,
            stoken: Self.encodeShareToken(receiveCode, page.userId)
        )
        snapshot.entries = try await entries(in: snapshot, dirId: Self.rootCID, cookie: cookie)
        return snapshot
    }

    // MARK: - 2. 列目录

    func entries(in snapshot: ShareSnapshot, dirId: String, cookie: String) async throws -> [ShareEntry] {
        let (receiveCode, _) = Self.decodeShareToken(snapshot.stoken)
        let cid = dirId.isEmpty ? Self.rootCID : dirId

        var all: [ShareEntry] = []
        var seen = Set<String>()
        var offset = 0

        // 115 的 offset 是索引分页：空页 / 不足一页 / 已取满 count 都说明到底了
        for _ in 0..<Self.maxPages {
            let page = try await getSharePage(
                shareCode: snapshot.shareId,
                receiveCode: receiveCode,
                cid: cid,
                cookie: cookie,
                offset: offset,
                limit: Self.sharePageLimit
            )
            if page.files.isEmpty { break }

            var added = 0
            for file in page.files where seen.insert(file.id).inserted {
                all.append(file)
                added += 1
            }
            if added == 0 { break }

            offset += page.files.count
            let done = page.files.count < Self.sharePageLimit
                || (page.total > 0 && all.count >= page.total)
            if done { break }
        }

        // 文件夹在前、文件在后，各自按名字排序（与网盘网页端一致）
        return all.sorted { left, right in
            if left.isFolder != right.isFolder { return left.isFolder }
            return left.name.localizedStandardCompare(right.name) == .orderedAscending
        }
    }

    // MARK: - 3. 取直链

    func downloadLink(for entry: ShareEntry, in snapshot: ShareSnapshot, cookie: String) async throws -> ShareDownloadLink {
        guard !entry.isFolder else {
            throw PanError.message("文件夹不能直接下载，请打开后选择具体文件")
        }
        let (receiveCode, userId) = Self.decodeShareToken(snapshot.stoken)
        guard !userId.isEmpty else {
            throw PanError.message("缺少分享者 ID，请重新解析该分享")
        }

        // 115 按 UA 判定客户端版本，版本过低连取链都会被拒（50029）；进程内只拉一次
        await refreshClientVersion()

        var components = URLComponents(string: "\(Self.apiBase)\(Self.shareDownurlPath)")
        var query: [URLQueryItem] = [
            URLQueryItem(name: "dl", value: "1"),
            URLQueryItem(name: "user_id", value: userId),
            URLQueryItem(name: "share_code", value: snapshot.shareId),
            URLQueryItem(name: "file_id", value: entry.id)
        ]
        if !receiveCode.isEmpty { query.append(URLQueryItem(name: "receive_code", value: receiveCode)) }
        components?.queryItems = query
        guard let url = components?.url?.absoluteString else {
            throw PanError.message("下载地址构造失败")
        }

        let headers = Self.headers(
            referer: Self.shareReferer(snapshot.shareId, receiveCode),
            userAgent: clientUA,
            cookie: cookie
        )

        let response: HTTPResponse
        do {
            response = try await client.get(url, headers: headers)
        } catch let error as HTTPError {
            throw Self.mapHTTPError(error)
        }
        guard let json = response.jsonObject as? [String: Any] else {
            if !response.isOK { throw Self.mapHTTPError(.status(response.status, response.text)) }
            throw PanError.message("取链响应格式异常")
        }
        // 响应头下发的「下载专用 Cookie」，CDN 直链必须带上
        let cdnCookie = Self.downloadCookie(from: response.headers)

        do {
            try Self.checkState(json, fallback: "获取下载地址失败")
        } catch let error as PanError {
            switch error {
            case .needPasscode, .wrongPasscode:
                throw error
            default:
                if Self.hasLoginCookie(cookie) {
                    throw PanError.message(
                        "该文件需转存到网盘后才能下载，iOS 版暂未实现转存兜底；"
                            + "请先在 115 网页端下载，或改用电脑端（\(error.errorDescription ?? "取链被拒")）"
                    )
                }
                throw error
            }
        }

        let data = JSONSearch.dictionary(in: json, path: ["data"])
        var link = JSONSearch.str(data, "file_url_302")
        if link.isEmpty { link = JSONSearch.str(data, "file_url") }
        if link.isEmpty { link = JSONSearch.str(JSONSearch.dictionary(in: data, path: ["url"]), "url") }
        guard !link.isEmpty else {
            throw PanError.message("接口没有返回下载地址，该文件可能限制了直接下载（需要转存）")
        }
        link = Self.httpsURL(link)

        var name = JSONSearch.str(data, "fn")
        if name.isEmpty { name = entry.name }
        let size = JSONSearch.num(data, "fs")

        // 直链请求头：Referer 必须是 115.com，Cookie = 登录 Cookie + CDN Cookie
        var downloadHeaders = Self.headers(referer: Self.downloadReferer, userAgent: clientUA, cookie: "")
        let merged = Self.mergeCookies(cookie, cdnCookie)
        if !merged.isEmpty { downloadHeaders["Cookie"] = merged }

        return ShareDownloadLink(
            url: link,
            fileName: name,
            size: size > 0 ? size : entry.size,
            headers: downloadHeaders,
            platform: .pan115
        )
    }

    // MARK: - 分享页（列表 + 探会话）

    private struct SharePage {
        var files: [ShareEntry] = []
        var total: Int = 0
        var userId: String = ""
        var title: String = ""
    }

    /// `GET /share/snap`：cid = "0" 为分享根；同时带回分享者 UID 与标题。匿名可用。
    private func getSharePage(
        shareCode: String,
        receiveCode: String,
        cid: String,
        cookie: String,
        offset: Int,
        limit: Int
    ) async throws -> SharePage {
        var components = URLComponents(string: "\(Self.apiBase)\(Self.shareSnapPath)")
        components?.queryItems = [
            URLQueryItem(name: "share_code", value: shareCode),
            URLQueryItem(name: "receive_code", value: receiveCode),
            URLQueryItem(name: "offset", value: String(offset)),
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "asc", value: "0"),
            URLQueryItem(name: "cid", value: cid.isEmpty ? Self.rootCID : cid),
            URLQueryItem(name: "format", value: "json")
        ]
        guard let url = components?.url?.absoluteString else {
            throw PanError.message("分享页地址构造失败")
        }

        let headers = Self.headers(
            referer: Self.shareReferer(shareCode, receiveCode),
            userAgent: Self.webUA,
            cookie: cookie
        )
        let json = try await getJSON(url, headers: headers)
        try Self.checkState(json, fallback: "获取分享文件列表失败")

        let data = JSONSearch.dictionary(in: json, path: ["data"])
        let shareInfo = JSONSearch.dictionary(in: data, path: ["shareinfo"])
        var page = SharePage()
        page.files = Self.parseShareFiles(data)
        page.total = Int(JSONSearch.num(data, "count"))
        page.userId = JSONSearch.str(JSONSearch.dictionary(in: data, path: ["userinfo"]), "user_id")
        page.title = JSONSearch.str(shareInfo, "share_title")
        return page
    }

    /// 分享列表解析：`fc == 0`（或没有 fid）为目录，目录 id 取 `cid`、文件 id 取 `fid`。
    private static func parseShareFiles(_ data: [String: Any]) -> [ShareEntry] {
        var output: [ShareEntry] = []
        for item in JSONSearch.array(in: data, path: ["list"]) {
            guard let dict = item as? [String: Any] else { continue }
            let fid = JSONSearch.str(dict, "fid")
            let hasFC = dict["fc"] != nil
            let fc = JSONSearch.num(dict, "fc")

            // 与 Kotlin 一致：fc 缺省时按 fid 是否为空推断（空 = 目录）
            let isFolder: Bool
            if fid.isEmpty {
                isFolder = true
            } else if hasFC {
                isFolder = fc == 0
            } else {
                isFolder = false
            }

            let id = isFolder ? JSONSearch.str(dict, "cid") : fid
            guard !id.isEmpty else { continue }
            let name = JSONSearch.str(dict, "n")
            let size = isFolder ? 0 : JSONSearch.num(dict, "s")
            output.append(ShareEntry(
                id: id,
                name: name.isEmpty ? "未命名" : name,
                isFolder: isFolder,
                size: size,
                updatedText: formatTime(JSONSearch.str(dict, "t")),
                mimeHint: "",
                token: ""
            ))
        }
        return output
    }

    // MARK: - 客户端版本

    /// 从 `appversion.115.com` 拉当前 Windows 客户端版本号刷新取链 UA（进程内只拉一次）。
    private func refreshClientVersion() async {
        guard !clientVersionFetched else { return }
        clientVersionFetched = true
        guard let json = try? await client.getJSON(
            Self.appVersionURL,
            headers: Self.headers(referer: Self.referer, userAgent: Self.webUA, cookie: "")
        ) else { return }
        guard let data = json["data"] as? [String: Any],
              let win = data["win"] as? [String: Any] else { return }
        applyClientVersion(JSONSearch.str(win, "version_code"))
    }

    /// 形如 `36.0.1` / `36.0.10` 才接受，异常值保留兜底版本。
    private func applyClientVersion(_ version: String) {
        let value = version.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty,
              let first = value.first, first.isNumber,
              value.count <= 16,
              value.allSatisfy({ $0.isNumber || $0 == "." }) else { return }
        clientUA = "Mozilla/5.0 115Browser/\(value)"
    }

    // MARK: - stoken（对应 Pan115Constants.encode/decodeShareToken）

    /// `<提取码>|<分享者UID>`（ShareSnapshot 只有 stoken 一个自由字段，UID 只能随它带走）。
    private static func encodeShareToken(_ receiveCode: String, _ userId: String) -> String {
        "\(receiveCode)|\(userId)"
    }

    /// 按第一个 `|` 拆分；格式异常时整串当提取码、UID 视为空。
    private static func decodeShareToken(_ token: String) -> (receiveCode: String, userId: String) {
        guard let index = token.firstIndex(of: "|") else { return (token, "") }
        return (String(token[..<index]), String(token[token.index(after: index)...]))
    }

    // MARK: - 请求 / 错误映射

    private func getJSON(_ url: String, headers: [String: String]) async throws -> [String: Any] {
        do {
            return try await client.getJSON(url, headers: headers)
        } catch let error as HTTPError {
            throw Self.mapHTTPError(error)
        }
    }

    private static func headers(referer: String, userAgent: String, cookie: String) -> [String: String] {
        var headers: [String: String] = [
            "User-Agent": userAgent,
            "Accept": "application/json, text/plain, */*",
            "X-Requested-With": "XMLHttpRequest",
            "Referer": referer
        ]
        if !cookie.isEmpty { headers["Cookie"] = cookie }
        return headers
    }

    private static func mapHTTPError(_ error: HTTPError) -> PanError {
        switch error {
        case .status(let code, let body):
            if code == 401 || code == 403 { return .needLogin(.pan115) }
            if code == 404 {
                return .message("115 接口地址不存在（404），平台可能已改版；服务端返回：\(excerpt(body))")
            }
            return .message("服务端返回 \(code)：\(excerpt(body))")
        case .network(let detail):
            return .network(detail)
        case .invalidURL, .decode:
            return .message(error.errorDescription ?? "请求失败")
        }
    }

    /// 成功判定：`state == true`；失败按抓包错误码给出可读提示（对应 Pan115Api.checkState）。
    private static func checkState(_ json: [String: Any], fallback: String) throws {
        if JSONSearch.bool(json, "state") { return }

        let errno = JSONSearch.num(json, "errno") != 0
            ? JSONSearch.num(json, "errno")
            : JSONSearch.num(json, "errNo")
        let raw = firstNonBlank(JSONSearch.str(json, "error"), JSONSearch.str(json, "msg"))

        switch errno {
        case Self.errnoNeedCode:
            throw PanError.needPasscode
        case Self.errnoWrongCode:
            throw PanError.wrongPasscode
        default:
            break
        }

        let message: String
        switch errno {
        case Self.errnoLoginTimeout:
            message = "115 登录已过期，请重新登录"
        case Self.errnoShareGone:
            message = "分享不存在或已被删除"
        case Self.errnoEmptyFolder:
            message = "该分享是空文件夹"
        case Self.errnoBusy:
            message = "上一次操作尚未完成，请稍后重试"
        case Self.errnoWebSizeLimit:
            message = "文件大小超出网页端限制，请使用 115 电脑端下载"
        case Self.errnoClientTooOld:
            message = "当前客户端版本过低，请升级到最新版本下载"
        default:
            message = raw.isEmpty ? fallback : raw
        }
        let suffix = (errno != 0 && !message.contains("\(errno)")) ? "（errno \(errno)）" : ""
        throw PanError.message(message + suffix)
    }

    // MARK: - 工具

    /// 分享页 Referer（与 alist / Android 一致：`https://115cdn.com/s/<code>?password=<code>&`）。
    private static func shareReferer(_ shareCode: String, _ receiveCode: String) -> String {
        if receiveCode.isEmpty { return "\(shareHost)/s/\(shareCode)" }
        return "\(shareHost)/s/\(shareCode)?password=\(receiveCode)&"
    }

    /// Cookie 中某字段的值。
    private static func cookieValue(_ cookie: String, _ name: String) -> String? {
        let prefix = name + "="
        for item in cookie.components(separatedBy: ";") {
            let pair = item.trimmingCharacters(in: .whitespacesAndNewlines)
            if pair.hasPrefix(prefix) {
                let value = String(pair.dropFirst(prefix.count))
                if !value.isEmpty { return value }
            }
        }
        return nil
    }

    /// 登录态是否有效：与 Android `hasLoginCookie` 一致，只校验 UID。
    private static func hasLoginCookie(_ cookie: String) -> Bool {
        cookieValue(cookie, "UID") != nil
    }

    /// 合并多段 Cookie（登录 Cookie + 直链响应下发的 CDN Cookie）。
    private static func mergeCookies(_ parts: String...) -> String {
        parts.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: "; ")
    }

    /// 从 Set-Cookie 里取直链 CDN 专用 Cookie：优先 path 绑定的那条，否则取第一条。
    private static func downloadCookie(from headers: [String: String]) -> String {
        let raw = headers["set-cookie"] ?? ""
        var fallback = ""
        for part in raw.components(separatedBy: ",") {
            let segments = part.components(separatedBy: ";")
            let pair = segments.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !pair.isEmpty, pair.contains("=") else { continue }
            let name = pair.components(separatedBy: "=").first ?? ""
            if ["expires", "path", "domain"].contains(name.lowercased()) { continue }
            if fallback.isEmpty { fallback = pair }
            if let pathSegment = segments.first(where: {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("path=")
            }) {
                let value = String(pathSegment.components(separatedBy: "=").dropFirst().joined(separator: "="))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty && value != "/" { return pair }
            }
        }
        return fallback
    }

    /// 时间字段：115 的 `t` 多为字符串日期；纯数字视为秒/毫秒时间戳并格式化。
    private static func formatTime(_ raw: String) -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }
        if text.allSatisfy({ $0.isNumber }), let value = Double(text), value > 0 {
            let seconds = value > 1e11 ? value / 1000 : value
            let formatter = DateFormatter()
            formatter.calendar = Calendar(identifier: .gregorian)
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd HH:mm"
            return formatter.string(from: Date(timeIntervalSince1970: seconds))
        }
        return text
    }

    private static func httpsURL(_ raw: String) -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return "" }
        if text.hasPrefix("//") { return "https:" + text }
        if text.hasPrefix("http://") || text.hasPrefix("https://") { return text }
        return "https://" + text
    }

    private static func firstNonBlank(_ values: String...) -> String {
        for value in values {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return ""
    }

    private static func excerpt(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count > 140 ? String(trimmed.prefix(140)) + "…" : trimmed
    }
}
