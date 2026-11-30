import Foundation

// MARK: - 123 云盘适配器

/// 移植自 Android 版 `Pan123Api.kt` / `Pan123ResolveRepository.kt` / `Pan123Constants.kt`。
///
/// 只做「分享 → 目录 → 直链」三件事：
/// - 列表：`GET https://yun.123pan.cn/b/api/share/get`（匿名、无签名，自动翻页）；
/// - 取链：`POST https://www.123865.com/b/api/share/download/info`（Bearer + auth-key/auth-value 签名头）；
/// - 直链下载必须带 `Referer: https://yun.123pan.cn/`。
///
/// 账号密码登录、个人盘、转存刻意不移植：iOS 侧凭证由账号页手工粘贴 authorToken，
/// 这里只把 `cookie` 参数当作 Bearer token 使用。
final class Pan123Adapter: PanAPI {

    static let shared = Pan123Adapter()

    let platform: SharePlatform = .pan123

    // MARK: 常量（对应 Pan123Constants）

    private static let apiBase = "https://yun.123pan.cn"
    private static let downloadBase = "https://www.123865.com"
    private static let shareGetPath = "/b/api/share/get"
    private static let downloadInfoPath = "/b/api/share/download/info"
    private static let downloadReferer = "https://yun.123pan.cn/"
    private static let webUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/127.0.0.0 Safari/537.36"
    private static let dartUA = "Dart/3.12 (dart:io)"
    private static let platformAndroid = "android"
    private static let appVersionAndroid = "39"
    /// 数字 0-9 的替换表；索引 = 数字值
    private static let signTable = Array("adefghlmyijnopkqrstubcvwsz")
    /// 签名内部固定 web/3，与请求头 platform/app-version 无关
    private static let signOS = "web"
    private static let signVER = "3"
    /// timeSign 时间基准偏移（+16h，UTC 格式化）
    private static let signOffset: Int64 = 57_600
    private static let maxPages = 50
    private static let maxRedirects = 5

    private static let client = HTTPClient.desktop
    /// 设备标识不参与签名，实例内固定一次即可（Android 侧由 Pan123DeviceId 持久化）
    private let loginUUID = UUID().uuidString.replacingOccurrences(of: "-", with: "")

    private init() {}

    // MARK: - 1. 打开分享

    func snapshot(share: ParsedShare, cookie: String) async throws -> ShareSnapshot {
        guard !share.shareId.isEmpty else {
            throw PanError.shareUnavailable("链接里没有读到分享 id")
        }
        let pwd = (share.pwd ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var snapshot = ShareSnapshot(
            platform: .pan123,
            shareId: share.shareId,
            title: share.shareId,
            stoken: pwd
        )
        let list = try await entries(in: snapshot, dirId: "0", cookie: cookie)
        snapshot.entries = list
        // Android Repository 用首个文件名当标题，拿不到就用 shareKey 占位
        if let first = list.first, !first.name.isEmpty { snapshot.title = first.name }
        return snapshot
    }

    // MARK: - 2. 列目录

    func entries(in snapshot: ShareSnapshot, dirId: String, cookie: String) async throws -> [ShareEntry] {
        var all: [ShareEntry] = []
        var seen = Set<String>()

        // alist / Android 实证：next 固定 "0"，翻页靠 Page 递增；Next == "-1" 表示末页
        for page in 1...Self.maxPages {
            let (items, hasMore) = try await fetchPage(
                shareKey: snapshot.shareId,
                pwd: snapshot.stoken,
                parentFileId: dirId,
                page: page
            )
            if items.isEmpty { break }
            var added = 0
            for item in items {
                guard seen.insert(item.id).inserted else { continue }
                all.append(item)
                added += 1
            }
            if added == 0 { break }
            if !hasMore { break }
        }
        // 文件夹在前、文件在后，各自按名字排序（与网盘网页端一致）
        return all.sorted { left, right in
            if left.isFolder != right.isFolder { return left.isFolder }
            return left.name.localizedStandardCompare(right.name) == .orderedAscending
        }
    }

    private func fetchPage(shareKey: String, pwd: String, parentFileId: String, page: Int) async throws -> ([ShareEntry], Bool) {
        guard var components = URLComponents(string: "\(Self.apiBase)\(Self.shareGetPath)") else {
            throw PanError.message("分享列表地址构造失败")
        }
        var query: [URLQueryItem] = [
            URLQueryItem(name: "limit", value: "100"),
            URLQueryItem(name: "next", value: "0"),
            URLQueryItem(name: "orderBy", value: "file_name"),
            URLQueryItem(name: "orderDirection", value: "asc"),
            URLQueryItem(name: "shareKey", value: shareKey),
            URLQueryItem(name: "ParentFileId", value: parentFileId),
            URLQueryItem(name: "Page", value: String(page))
        ]
        // ⚠️ 无提取码时不要传 SharePwd（空值会被服务端当成无效参数返回 400）
        if !pwd.isEmpty { query.append(URLQueryItem(name: "SharePwd", value: pwd)) }
        components.queryItems = query
        guard let url = components.url?.absoluteString else {
            throw PanError.message("分享列表地址构造失败")
        }

        let json = try await getJSON(url, headers: ["User-Agent": Self.dartUA])
        try Self.check(json, pwd: pwd, fallback: "获取文件列表失败")

        let data = JSONSearch.dictionary(in: json, path: ["data"])
        if JSONSearch.bool(data, "Expired") {
            throw PanError.shareUnavailable("分享已失效")
        }
        var output: [ShareEntry] = []
        for item in JSONSearch.array(in: data, path: ["InfoList"]) {
            guard let dict = item as? [String: Any], let entry = Self.mapEntry(dict) else { continue }
            output.append(entry)
        }
        let next = JSONSearch.str(data, "Next")
        return (output, next != "-1")
    }

    private static func mapEntry(_ dict: [String: Any]) -> ShareEntry? {
        let id = JSONSearch.str(dict, "FileId")
        guard !id.isEmpty else { return nil }
        let isFolder = JSONSearch.num(dict, "Type") == 1
        let name = JSONSearch.str(dict, "FileName")
        let size = isFolder ? 0 : JSONSearch.num(dict, "Size")
        let updated = JSONSearch.str(dict, "UpdateAt")
        // 取链需要的三元组编码进 token："S3KeyFlag|Etag|StorageNode"（Android 的 fidToken）
        let s3 = JSONSearch.str(dict, "S3KeyFlag")
        let etag = JSONSearch.str(dict, "Etag")
        let node = JSONSearch.str(dict, "StorageNode")
        return ShareEntry(
            id: id,
            name: name.isEmpty ? "未命名" : name,
            isFolder: isFolder,
            size: size,
            updatedText: updated,
            mimeHint: "",
            token: "\(s3)|\(etag)|\(node)"
        )
    }

    // MARK: - 3. 取直链

    func downloadLink(for entry: ShareEntry, in snapshot: ShareSnapshot, cookie: String) async throws -> ShareDownloadLink {
        // 未带凭证：界面据此引导用户去「账号」页手工粘贴 authorToken
        let rawToken = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawToken.isEmpty else { throw PanError.needLogin(.pan123) }
        let token: String
        if rawToken.lowercased().hasPrefix("bearer ") {
            token = String(rawToken.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            token = rawToken
        }
        guard !token.isEmpty else { throw PanError.needLogin(.pan123) }

        guard !entry.isFolder else {
            throw PanError.message("文件夹不能直接下载，请打开后选择具体文件")
        }
        guard !entry.token.isEmpty else {
            throw PanError.message("文件缺少 fidToken，请下拉刷新分享后重试")
        }
        let parts = entry.token.components(separatedBy: "|")
        let s3KeyFlag = parts.count > 0 ? parts[0] : ""
        let etag = parts.count > 1 ? parts[1] : ""

        let body: [String: Any] = [
            "ShareKey": snapshot.shareId,
            "FileID": entry.id,
            "S3KeyFlag": s3KeyFlag,
            "Size": entry.size,
            "Etag": etag
        ]
        let url = "\(Self.downloadBase)\(Self.downloadInfoPath)"
        let json = try await postAuth(url, path: Self.downloadInfoPath, body: body, token: token)
        try Self.check(json, pwd: snapshot.stoken, fallback: "获取下载地址失败")

        let data = JSONSearch.dictionary(in: json, path: ["data"])
        let raw = JSONSearch.str(data, "DownloadURL")
        guard !raw.isEmpty else {
            throw PanError.message("接口没有返回 DownloadURL，该文件可能限制了直接下载")
        }
        let decoded = Self.decodeDownloadUrl(raw) ?? raw
        let finalURL = await Self.followRedirectUrl(Self.httpsURL(decoded))

        return ShareDownloadLink(
            url: finalURL,
            fileName: entry.name,
            size: entry.size,
            headers: [
                "Referer": Self.downloadReferer,
                "User-Agent": Self.webUA
            ],
            platform: .pan123
        )
    }

    // MARK: - 鉴权请求 / 签名

    private func postAuth(_ url: String, path: String, body: [String: Any], token: String) async throws -> [String: Any] {
        let sign = Self.makeSign(path: path)
        let headers: [String: String] = [
            "platform": Self.platformAndroid,
            "app-version": Self.appVersionAndroid,
            "authorization": "Bearer \(token)",
            "loginuuid": loginUUID,
            "auth-key": sign.key,
            "auth-value": sign.value,
            "Content-Type": "application/json;charset=UTF-8",
            "User-Agent": Self.webUA
        ]
        do {
            return try await Self.client.postJSON(url, body: body, headers: headers)
        } catch let error as HTTPError {
            throw Self.mapHTTPError(error)
        }
    }

    /// 照搬 Android `makeSign`（文档 §6.2）：
    /// 1. auth-key = CRC32(UTC "yyyyMMddHHmm"，基准 ts+57600s，逐数字按 SIGN_TABLE 替换)；
    /// 2. auth-value = "ts-random-crc32(ts|random|path|web|3|authKey)"。
    /// path 含 /b 前缀、不含 host 与 query；签名内部 OS/VER 固定 web/3。
    private static func makeSign(path: String) -> (key: String, value: String) {
        let ts = Int64(Date().timeIntervalSince1970)
        let shifted = Date(timeIntervalSince1970: Double(ts + Self.signOffset))

        // 不用 Date.formatted(_:)（iOS 15+）；DateFormatter + en_US_POSIX 兼容 iOS 14
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMddHHmm"
        let minute = formatter.string(from: shifted)

        var substituted = ""
        for ch in minute {
            if let digit = ch.wholeNumberValue, digit >= 0, digit < Self.signTable.count {
                substituted.append(Self.signTable[digit])
            } else {
                substituted.append(ch)
            }
        }
        let authKey = crc32Hex(substituted)

        let random = Int.random(in: 0..<10_000_000)
        let data = "\(ts)|\(random)|\(path)|\(Self.signOS)|\(Self.signVER)|\(authKey)"
        let authValue = "\(ts)-\(random)-\(crc32Hex(data))"
        return (authKey, authValue)
    }

    /// CRC-32 IEEE（反射多项式 0xEDB88320），纯位运算，无外部库。
    /// 刻意与 Kotlin `java.lang.Long.toHexString(crc & 0xFFFFFFFFL)` 一致：小写、不补前导零
    /// （服务端按 Web 端 `crc32(...).toString(16)` 同款算法校验，补零会在首位为 0 时失败）。
    private static func crc32Hex(_ text: String) -> String {
        var crc: UInt32 = 0xFFFFFFFF
        for byte in text.utf8 {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                if (crc & 1) != 0 {
                    crc = (crc >> 1) ^ 0xEDB88320
                } else {
                    crc >>= 1
                }
            }
        }
        return String((crc ^ 0xFFFFFFFF), radix: 16)
    }

    // MARK: - URL 解码 / 跳转

    /// 兼容两种形态（文档 §5.3.1）：整段 base64；download-v2?params=<base64url>。
    private static func decodeDownloadUrl(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if !trimmed.contains("://") {
            guard let decoded = decodeBase64(trimmed), decoded.lowercased().hasPrefix("http") else { return nil }
            return decoded
        }
        guard let marker = trimmed.range(of: "params=") else { return nil }
        let tail = String(trimmed[marker.upperBound...])
        let params = tail.components(separatedBy: "&").first ?? ""
        guard !params.isEmpty else { return nil }
        return decodeBase64(params)
    }

    private static func decodeBase64(_ raw: String) -> String? {
        var value = raw.replacingOccurrences(of: "-", with: "+")
                       .replacingOccurrences(of: "_", with: "/")
        // 服务端给的 base64url 常省略 padding，Foundation 默认要求补齐
        let remainder = value.count % 4
        if remainder != 0 { value += String(repeating: "=", count: 4 - remainder) }
        guard let data = Data(base64Encoded: value, options: [.ignoreUnknownCharacters]) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// 跟随 CDN 的 data.redirect_url（auto_redirect=0 时返回小 JSON 而非文件流），最多 5 跳。
    /// 每跳只在 Content-Length ≤ 8KB 且响应体是 JSON 时读取，避免把真实文件当跳转页。
    private static func followRedirectUrl(_ initial: String) async -> String {
        var url = initial
        let headers = ["User-Agent": dartUA, "Referer": downloadReferer]
        for _ in 0..<maxRedirects {
            do {
                let response = try await Self.client.get(url, headers: headers)
                guard let lengthText = response.headers["content-length"],
                      let length = Int(lengthText), length >= 0, length <= 8192 else { return url }
                let body = response.text
                guard body.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") else { return url }
                guard let json = response.jsonObject as? [String: Any] else { return url }
                let next = JSONSearch.str(JSONSearch.dictionary(in: json, path: ["data"]), "redirect_url")
                guard !next.isEmpty else { return url }
                url = httpsURL(next)
            } catch {
                return url
            }
        }
        return url
    }

    private static func httpsURL(_ url: String) -> String {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "" }
        if trimmed.hasPrefix("//") { return "https:" + trimmed }
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") { return trimmed }
        return "https://" + trimmed
    }

    // MARK: - 请求 / 错误映射

    private func getJSON(_ url: String, headers: [String: String]) async throws -> [String: Any] {
        do {
            return try await Self.client.getJSON(url, headers: headers)
        } catch let error as HTTPError {
            throw Self.mapHTTPError(error)
        }
    }

    private static func mapHTTPError(_ error: HTTPError) -> PanError {
        switch error {
        case .status(let code, let body):
            if code == 401 || code == 403 { return .needLogin(.pan123) }
            if code == 404 {
                return .message("123 云盘接口地址不存在（404），平台可能已改版；服务端返回：\(excerpt(body))")
            }
            return .message("服务端返回 \(code)：\(excerpt(body))")
        case .network(let detail):
            return .network(detail)
        case .invalidURL, .decode:
            return .message(error.errorDescription ?? "请求失败")
        }
    }

    private static func excerpt(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count > 140 ? String(trimmed.prefix(140)) + "…" : trimmed
    }

    /// 业务码判定：123 的 `code == 0` 才算成功（HTTP 200 不代表业务成功）。
    private static func check(_ json: [String: Any], pwd: String, fallback: String) throws {
        let code = JSONSearch.num(json, "code")
        if code == 0 { return }
        let message = firstNonBlank(JSONSearch.str(json, "message"), fallback)

        if message.contains("提取码") || message.contains("密码") || message.lowercased().contains("passcode") {
            throw pwd.isEmpty ? PanError.needPasscode : PanError.wrongPasscode
        }
        if message.contains("失效") || message.contains("过期") || message.contains("不存在")
            || message.contains("删除") || code == 404 {
            throw PanError.shareUnavailable(message)
        }
        if message.contains("登录") || message.contains("授权") || message.lowercased().contains("token") {
            throw PanError.needLogin(.pan123)
        }
        throw PanError.message("\(message)（code \(code)）")
    }

    private static func firstNonBlank(_ values: String...) -> String {
        for value in values {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return ""
    }
}
