import Foundation

// MARK: - 迅雷网盘适配器

/// 移植自 Android 版 `XunleiApi.kt` / `XunleiResolveRepository.kt` 的分享解析三件套。
///
/// 接口链路（host `https://api-pan.xunlei.com`，抓包确认无需 x-signature）：
/// - 顶层：`GET /drive/v1/share?share_id=&pass_code=&limit=100&page_token=&thumbnail_size=SIZE_SMALL`
///   → `data.files[] / title / pass_code_token / next_page_token`；
/// - 子目录：`GET /drive/v1/share/detail?share_id=&parent_id=&pass_code_token=&...`；
/// - 取链：`GET /drive/v1/files/{fid}?_magic=2021&usage=PLAY&...`
///   → `data.links["application/octet-stream"].url` 或 `data.web_content_link`。
///
/// ★ 游客（未登录）时 `token` 传空串，**不发 Authorization 头，也不带 captcha**：
///   迅雷分享接口允许匿名访问，带上失效的 `Bearer ` 反而会被判 unauthenticated。
/// ★ 登录态的 access_token / device_id / captcha_token 必须属于同一账号：
///   `cookie` 支持原始 JWT、JSON（`access_token` / `device_id` / `captcha_token`）与
///   `key=value; ...` 三种形态；缺 device_id 时用本单例固定生成的随机值，
///   缺 captcha_token 时用该 deviceId + JWT 里的 sub 现签 captcha/init。
///
/// 登录、转存、个人盘、口令解析不在本文件范围内。
final class XunleiAdapter: PanAPI {

    static let shared = XunleiAdapter()

    let platform: SharePlatform = .xunlei

    // MARK: 常量（对应 XunleiConstants）

    private static let panBase = "https://api-pan.xunlei.com"
    private static let authBase = "https://xluser-ssl.xunlei.com"
    private static let shareURL = panBase + "/drive/v1/share"
    private static let shareDetailURL = panBase + "/drive/v1/share/detail"
    private static let filesURL = panBase + "/drive/v1/files"
    private static let captchaInitURL = authBase + "/v1/shield/captcha/init"

    private static let appClientID = "Xp6vsxz_7IYVw2BB"
    private static let clientVersion = "8.31.0.9726"
    private static let packageName = "com.xunlei.downloadprovider"
    private static let redirectURI = "xlaccsdk01://xunlei.com/callback?state=harbor"

    /// captcha_sign 的 10 个盐（alist / 官方 app 抓包，顺序不可改）
    private static let captchaSalts = [
        "9uJNVj/wLmdwKrJaVj/omlQ",
        "Oz64Lp0GigmChHMf/6TNfxx7O9PyopcczMsnf",
        "Eb+L7Ce+Ej48u",
        "jKY0",
        "ASr0zCl6v8W4aidjPK5KHd1Lq3t+vBFf41dqv5+fnOd",
        "wQlozdg6r1qxh0eRmt3QgNXOvSZO6q/GXK",
        "gmirk+ciAvIgA/cxUUCema47jr/YToixTT+Q6O",
        "5IiCoM9B1/788ntB",
        "P07JH0h6qoM6TSUAK2aL9T5s2QBVeY9JWvalf",
        "+oK0AN"
    ]

    private static let webUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36"
    private static let appUA = "ANDROID-com.xunlei.downloadprovider/8.31.0.9726 netWorkType/5G appid/40 "
        + "deviceName/Xiaomi_M2004j7ac deviceModel/M2004J7AC OSVersion/12 protocolVersion/301 "
        + "platformVersion/10 sdkVersion/512000 Oauth2Client/0.9 (Linux 4_14_186-perf-gddfs8vbb238b) (JAVA 0)"
    private static let origin = "https://pan.xunlei.com"
    private static let referer = "https://pan.xunlei.com/"

    private static let pageSize = 100
    private static let maxPages = 100

    private let client = HTTPClient.desktop

    /// 游客态与「凭证里没带 device_id」时使用的固定设备标识（进程内只生成一次）
    private let generatedDeviceID = UUID().uuidString.replacingOccurrences(of: "-", with: "")

    /// 本机现签的 captcha（按 deviceId 缓存，提前 30s 视为过期）
    private var captchaCache: [String: (token: String, expiresAt: Date)] = [:]
    /// shareId →（提取码，pass_code_token），供根目录 / 子目录翻页复用（对应 Android passCodes + ShareSession）
    private var shareState: [String: (passCode: String, passCodeToken: String)] = [:]

    private init() {}

    // MARK: - 一次请求的身份

    private struct Identity {
        /// 空串 = 游客：不带 Authorization / X-Captcha-Token
        var accessToken: String
        var deviceID: String
        var captchaToken: String

        var isGuest: Bool { accessToken.isEmpty }
    }

    /// 凭证解析：原始 JWT / JSON 三元组 / `key=value; ...` 都支持。
    private struct Credential {
        var accessToken: String = ""
        var deviceID: String = ""
        var captchaToken: String = ""

        init(_ raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }

            if trimmed.hasPrefix("{"),
               let data = trimmed.data(using: .utf8),
               let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                accessToken = Self.first(object, ["access_token", "accessToken", "token"])
                deviceID = Self.first(object, ["device_id", "deviceId"])
                captchaToken = Self.first(object, ["captcha_token", "captchaToken", "x-captcha-token"])
            } else {
                let keys = ["access_token", "accessToken", "token",
                            "device_id", "deviceId", "captcha_token", "captchaToken"]
                var matched = false
                for pair in trimmed.components(separatedBy: ";") {
                    let kv = pair.trimmingCharacters(in: .whitespacesAndNewlines)
                    for key in keys where kv.hasPrefix(key + "=") {
                        matched = true
                        let value = String(kv.dropFirst(key.count + 1))
                        if key == "device_id" || key == "deviceId" {
                            if deviceID.isEmpty { deviceID = value }
                        } else if key == "captcha_token" || key == "captchaToken" {
                            if captchaToken.isEmpty { captchaToken = value }
                        } else if accessToken.isEmpty {
                            accessToken = value
                        }
                    }
                }
                if !matched { accessToken = trimmed }
            }

            if accessToken.lowercased().hasPrefix("bearer ") {
                accessToken = String(accessToken.dropFirst(7))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        private static func first(_ object: [String: Any], _ keys: [String]) -> String {
            for key in keys {
                let value = JSONSearch.str(object, key)
                if !value.isEmpty { return value }
            }
            return ""
        }
    }

    /// `action` 决定现签 captcha 的用途，必须与后续请求一致（Android initPanCaptcha 同款）。
    private func identity(for cookie: String, action: String) async throws -> Identity {
        let credential = Credential(cookie)
        let deviceID = credential.deviceID.isEmpty ? generatedDeviceID : credential.deviceID

        // 游客：列表接口匿名可用，绝不刷新 captcha，也绝不发 Authorization
        guard !credential.accessToken.isEmpty else {
            return Identity(accessToken: "", deviceID: deviceID, captchaToken: "")
        }

        var captcha = credential.captchaToken
        if captcha.isEmpty {
            captcha = validCachedCaptcha(deviceID) ?? ""
        }
        if captcha.isEmpty {
            // 同一 deviceId + 同一账号的 sub 现签，保证三元组属于同一账号
            captcha = (try? await refreshCaptcha(deviceID: deviceID,
                                                 accessToken: credential.accessToken,
                                                 action: action)) ?? ""
        }
        return Identity(accessToken: credential.accessToken,
                        deviceID: deviceID,
                        captchaToken: captcha)
    }

    // MARK: - 1. 打开分享

    func snapshot(share: ParsedShare, cookie: String) async throws -> ShareSnapshot {
        guard !share.shareId.isEmpty else {
            throw PanError.shareUnavailable("链接里没有读到分享 id")
        }
        let passCode = (share.pwd ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let identity = try await identity(for: cookie, action: "GET:/drive/v1/share")

        let first = try await fetchSharePage(shareID: share.shareId,
                                             passCode: passCode,
                                             pageToken: "",
                                             identity: identity)
        var files = first.files
        var next = first.nextPageToken
        var pages = 1
        while !next.isEmpty && pages < Self.maxPages {
            let more = try await fetchSharePage(shareID: share.shareId,
                                                passCode: passCode,
                                                pageToken: next,
                                                identity: identity)
            files.append(contentsOf: more.files)
            next = more.nextPageToken
            pages += 1
        }

        shareState[share.shareId] = (passCode, first.passCodeToken)
        let title = first.title.isEmpty
            ? (files.first?.name ?? SharePlatform.xunlei.displayName)
            : first.title
        var snapshot = ShareSnapshot(
            platform: .xunlei,
            shareId: share.shareId,
            title: title,
            stoken: first.passCodeToken
        )
        snapshot.entries = Self.sorted(files)
        return snapshot
    }

    // MARK: - 2. 列目录

    func entries(in snapshot: ShareSnapshot, dirId: String, cookie: String) async throws -> [ShareEntry] {
        let isRoot = dirId == "0" || dirId.isEmpty
        let cached = shareState[snapshot.shareId]
        let passCode = cached?.passCode ?? ""
        let passCodeToken = isRoot
            ? (cached?.passCodeToken ?? "")
            : (snapshot.stoken.isEmpty ? (cached?.passCodeToken ?? "") : snapshot.stoken)
        let action = isRoot ? "GET:/drive/v1/share" : "GET:/drive/v1/share/detail"
        let identity = try await identity(for: cookie, action: action)

        var all: [ShareEntry] = []
        var pageToken = ""
        for _ in 0..<Self.maxPages {
            let files: [ShareEntry]
            let next: String
            if isRoot {
                let page = try await fetchSharePage(shareID: snapshot.shareId,
                                                    passCode: passCode,
                                                    pageToken: pageToken,
                                                    identity: identity)
                files = page.files
                next = page.nextPageToken
            } else {
                let page = try await fetchShareDetailPage(shareID: snapshot.shareId,
                                                          parentID: dirId,
                                                          passCodeToken: passCodeToken,
                                                          pageToken: pageToken,
                                                          identity: identity)
                files = page.files
                next = page.nextPageToken
            }
            all.append(contentsOf: files)
            if next.isEmpty { break }
            pageToken = next
        }
        return Self.sorted(all)
    }

    private struct SharePage {
        var title: String = ""
        var files: [ShareEntry] = []
        var passCodeToken: String = ""
        var nextPageToken: String = ""
    }

    /// 顶层 getShare。提取码状态在 HTTP 200 时由 `share_status` 给出，必须先识别。
    private func fetchSharePage(shareID: String, passCode: String,
                                pageToken: String, identity: Identity) async throws -> SharePage {
        guard var components = URLComponents(string: Self.shareURL) else {
            throw PanError.message("迅雷分享地址构造失败")
        }
        // 与 Android 一致：pass_code / page_token 即使为空也照常发送
        components.queryItems = [
            URLQueryItem(name: "share_id", value: shareID),
            URLQueryItem(name: "pass_code", value: passCode),
            URLQueryItem(name: "limit", value: String(Self.pageSize)),
            URLQueryItem(name: "page_token", value: pageToken),
            URLQueryItem(name: "thumbnail_size", value: "SIZE_SMALL")
        ]
        guard let url = components.url?.absoluteString else {
            throw PanError.message("迅雷分享地址构造失败")
        }
        let data = try await panJSON(url, identity: identity, action: "GET:/drive/v1/share")

        switch JSONSearch.str(data, "share_status") {
        case "PASS_CODE_EMPTY", "PASS_CODE_NEED":
            throw PanError.needPasscode
        case "PASS_CODE_ERROR":
            throw PanError.wrongPasscode
        default:
            break
        }

        return SharePage(
            title: JSONSearch.str(data, "title"),
            files: Self.parseFiles(data["files"]),
            passCodeToken: JSONSearch.str(data, "pass_code_token"),
            nextPageToken: JSONSearch.str(data, "next_page_token")
        )
    }

    /// 子目录 getShareDetail：parent_id + pass_code_token 定位，不重发提取码。
    private func fetchShareDetailPage(shareID: String, parentID: String, passCodeToken: String,
                                      pageToken: String, identity: Identity) async throws -> SharePage {
        guard var components = URLComponents(string: Self.shareDetailURL) else {
            throw PanError.message("迅雷目录地址构造失败")
        }
        components.queryItems = [
            URLQueryItem(name: "share_id", value: shareID),
            URLQueryItem(name: "parent_id", value: parentID),
            URLQueryItem(name: "pass_code_token", value: passCodeToken),
            URLQueryItem(name: "limit", value: String(Self.pageSize)),
            URLQueryItem(name: "page_token", value: pageToken),
            URLQueryItem(name: "thumbnail_size", value: "SIZE_SMALL")
        ]
        guard let url = components.url?.absoluteString else {
            throw PanError.message("迅雷目录地址构造失败")
        }
        let data = try await panJSON(url, identity: identity, action: "GET:/drive/v1/share/detail")

        switch JSONSearch.str(data, "share_status") {
        case "PASS_CODE_EMPTY", "PASS_CODE_NEED":
            throw PanError.needPasscode
        case "PASS_CODE_ERROR":
            throw PanError.wrongPasscode
        default:
            break
        }

        return SharePage(
            title: "",
            files: Self.parseFiles(data["files"]),
            passCodeToken: passCodeToken,
            nextPageToken: JSONSearch.str(data, "next_page_token")
        )
    }

    // MARK: - 3. 取直链

    func downloadLink(for entry: ShareEntry, in snapshot: ShareSnapshot,
                      cookie: String) async throws -> ShareDownloadLink {
        guard !entry.isFolder else {
            throw PanError.message("文件夹不能直接下载，请打开后选择具体文件")
        }
        // 列目录可匿名，取链必须登录：cookie 在这里就是 access_token（JWT 可原样使用）
        guard !cookie.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw PanError.needLogin(.xunlei)
        }
        let action = "GET:/drive/v1/files/\(entry.id)"
        let identity = try await identity(for: cookie, action: action)
        guard !identity.isGuest else { throw PanError.needLogin(.xunlei) }

        let encodedID = entry.id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? entry.id
        guard var components = URLComponents(string: "\(Self.filesURL)/\(encodedID)") else {
            throw PanError.message("迅雷下载地址构造失败")
        }
        components.queryItems = [
            URLQueryItem(name: "_magic", value: "2021"),
            URLQueryItem(name: "usage", value: "PLAY"),
            URLQueryItem(name: "thumbnail_size", value: "SIZE_LARGE"),
            URLQueryItem(name: "with", value: "hdr10"),
            URLQueryItem(name: "with", value: "subtitle_files"),
            URLQueryItem(name: "with", value: "task"),
            URLQueryItem(name: "with", value: "public_share_tag")
        ]
        guard let url = components.url?.absoluteString else {
            throw PanError.message("迅雷下载地址构造失败")
        }
        let data = try await panJSON(url, identity: identity, action: action)

        let links = data["links"] as? [String: Any] ?? [:]
        let octet = links["application/octet-stream"] as? [String: Any] ?? [:]
        var link = JSONSearch.str(octet, "url")
        if link.isEmpty { link = JSONSearch.str(data, "web_content_link") }
        guard !link.isEmpty else {
            throw PanError.message("迅雷没有返回下载直链：该文件可能需要先转存到自己的网盘后才能下载")
        }
        let size = JSONSearch.num(data, "size")
        let name = JSONSearch.str(data, "name")

        // links 里的 URL 已带签名，CDN 只按来源校验；不附加 Authorization / Cookie
        let headers: [String: String] = [
            "User-Agent": Self.webUA,
            "Referer": Self.referer,
            "Origin": Self.origin
        ]
        return ShareDownloadLink(
            url: Self.httpsURL(link),
            fileName: name.isEmpty ? entry.name : name,
            size: size > 0 ? size : entry.size,
            headers: headers,
            platform: .xunlei
        )
    }

    // MARK: - pan 请求 / 错误映射

    private static func panHeaders(_ identity: Identity) -> [String: String] {
        var headers: [String: String] = [
            "User-Agent": webUA,
            "X-Device-Id": identity.deviceID,
            "X-Client-Version": clientVersion,
            "Content-Type": "application/json",
            "Origin": origin,
            "Referer": referer,
            "Accept": "application/json;charset=UTF-8"
        ]
        // ★ 游客绝不携带空的 Authorization / X-Captcha-Token
        if !identity.accessToken.isEmpty {
            headers["Authorization"] = "Bearer \(identity.accessToken)"
        }
        if !identity.captchaToken.isEmpty {
            headers["X-Captcha-Token"] = identity.captchaToken
        }
        return headers
    }

    /// 统一请求入口：HTTPError → PanError；业务 error 里只针对 captcha_invalid 自动刷新重试一次。
    private func panJSON(_ url: String, identity: Identity, action: String,
                         body: [String: Any]? = nil) async throws -> [String: Any] {
        var current = identity
        for attempt in 0..<2 {
            let headers = Self.panHeaders(current)
            do {
                let json: [String: Any]
                if let body = body {
                    json = try await client.postJSON(url, body: body, headers: headers, referer: Self.referer)
                } else {
                    json = try await client.getJSON(url, headers: headers, referer: Self.referer)
                }
                if let error = Self.businessError(json) {
                    if attempt == 0, error == "captcha_invalid", !current.isGuest,
                       let refreshed = try? await refreshCaptcha(deviceID: current.deviceID,
                                                                 accessToken: current.accessToken,
                                                                 action: action) {
                        current.captchaToken = refreshed
                        continue
                    }
                    throw Self.mapBusinessError(json, error: error, isGuest: current.isGuest)
                }
                return (json["data"] as? [String: Any]) ?? json
            } catch let error as HTTPError {
                throw Self.mapHTTPError(error)
            }
        }
        throw PanError.message("迅雷请求重试后仍然失败，请稍后再试")
    }

    private static func businessError(_ json: [String: Any]) -> String? {
        guard let value = json["error"] else { return nil }
        if let text = value as? String, !text.isEmpty, text != "null" { return text }
        return nil
    }

    private static func mapBusinessError(_ json: [String: Any], error: String, isGuest: Bool) -> PanError {
        let detail = firstNonBlank(JSONSearch.str(json, "error_description"),
                                   JSONSearch.str(json, "message"), error)
        if error == "unauthenticated" || detail.localizedCaseInsensitiveContains("登录") {
            return isGuest ? PanError.message(detail) : PanError.needLogin(.xunlei)
        }
        if error == "captcha_invalid" || detail.localizedCaseInsensitiveContains("captcha") {
            return PanError.blocked("迅雷验证码校验失败，请稍后重试；持续失败请重新登录迅雷网盘")
        }
        if detail.contains("失效") || detail.contains("不存在") || detail.contains("删除") {
            return PanError.shareUnavailable(detail)
        }
        return PanError.message(detail.isEmpty ? "迅雷请求失败（\(error)）" : detail)
    }

    private static func mapHTTPError(_ error: HTTPError) -> PanError {
        switch error {
        case .status(let code, let body):
            if code == 401 || code == 403 { return .needLogin(.xunlei) }
            if code == 404 {
                return .message("迅雷接口地址不存在（404），平台可能已改版；服务端返回：\(excerpt(body))")
            }
            return .message("服务端返回 \(code)：\(excerpt(body))")
        case .network(let detail):
            return .network(detail)
        case .invalidURL, .decode:
            return .message(error.errorDescription ?? "请求失败")
        }
    }

    // MARK: - captcha/init（仅登录态取链需要）

    private func validCachedCaptcha(_ deviceID: String) -> String? {
        guard let cached = captchaCache[deviceID], cached.expiresAt > Date() else { return nil }
        return cached.token
    }

    /// 对齐 Android `initPanCaptcha`：10 层 md5(raw + salt)，sign 前缀 "1."。
    /// 现签的 captcha 只配本次 deviceId 与 token 的 sub 使用，避免三元组串账号。
    private func refreshCaptcha(deviceID: String, accessToken: String,
                                action: String) async throws -> String {
        let timestamp = String(Int64(Date().timeIntervalSince1970 * 1000))
        let body: [String: Any] = [
            "client_id": Self.appClientID,
            "action": action,
            "device_id": deviceID,
            "redirect_uri": Self.redirectURI,
            "meta": [
                "client_version": Self.clientVersion,
                "package_name": Self.packageName,
                "timestamp": timestamp,
                "captcha_sign": Self.captchaSign(deviceID: deviceID, timestamp: timestamp),
                "user_id": Self.jwtSubject(accessToken)
            ] as [String: Any],
            "captcha_token": ""
        ]
        let headers: [String: String] = [
            "User-Agent": Self.appUA,
            "Accept": "application/json;charset=UTF-8",
            "Content-Type": "application/json",
            "X-Client-Id": Self.appClientID,
            "X-Device-Id": deviceID,
            "X-Client-Version": Self.clientVersion
        ]
        do {
            let json = try await client.postJSON(Self.captchaInitURL, body: body,
                                                 headers: headers, referer: Self.referer)
            let token = JSONSearch.str(json, "captcha_token")
            guard !token.isEmpty else {
                let detail = Self.firstNonBlank(JSONSearch.str(json, "error_description"),
                                                JSONSearch.str(json, "message"),
                                                JSONSearch.str(json, "error"))
                throw PanError.blocked(detail.isEmpty ? "迅雷验证码令牌刷新失败" : detail)
            }
            // 网页 token 只有 300s，提前 30s 过期
            captchaCache[deviceID] = (token, Date().addingTimeInterval(240))
            return token
        } catch let error as HTTPError {
            throw Self.mapHTTPError(error)
        }
    }

    private static func captchaSign(deviceID: String, timestamp: String) -> String {
        var hash = appClientID + clientVersion + packageName + deviceID + timestamp
        for salt in captchaSalts { hash = md5Hex(hash + salt) }
        return "1." + hash
    }

    /// JWT 的 sub（user_id）；captcha/init 的 meta.user_id 为空会拿到降级 token。
    private static func jwtSubject(_ token: String) -> String {
        let parts = token.components(separatedBy: ".")
        guard parts.count >= 2 else { return "" }
        var payload = parts[1].replacingOccurrences(of: "-", with: "+")
                              .replacingOccurrences(of: "_", with: "/")
        let remainder = payload.count % 4
        if remainder != 0 { payload += String(repeating: "=", count: 4 - remainder) }
        guard let data = Data(base64Encoded: payload, options: [.ignoreUnknownCharacters]),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return "" }
        return JSONSearch.str(json, "sub")
    }

    // MARK: - 纯 Swift MD5（captcha_sign 用，不依赖 CommonCrypto）

    private static let md5Shift: [UInt32] = [
        7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
        5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20,
        4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
        6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21
    ]

    private static let md5Table: [UInt32] = (0..<64).map {
        UInt32(floor(abs(sin(Double($0) + 1)) * 4_294_967_296.0))
    }

    private static func md5Hex(_ text: String) -> String {
        var message = Array(text.utf8)
        let bitLength = UInt64(message.count) * 8
        message.append(0x80)
        while message.count % 64 != 56 { message.append(0) }
        for i in 0..<8 {
            message.append(UInt8((bitLength >> UInt64(8 * i)) & 0xFF))
        }

        var a: UInt32 = 0x67452301
        var b: UInt32 = 0xEFCDAB89
        var c: UInt32 = 0x98BADCFE
        var d: UInt32 = 0x10325476

        var offset = 0
        while offset < message.count {
            var m = [UInt32](repeating: 0, count: 16)
            for j in 0..<16 {
                let p = offset + j * 4
                m[j] = UInt32(message[p])
                    | (UInt32(message[p + 1]) << 8)
                    | (UInt32(message[p + 2]) << 16)
                    | (UInt32(message[p + 3]) << 24)
            }
            var A = a, B = b, C = c, D = d
            for i in 0..<64 {
                let f: UInt32
                let g: Int
                switch i {
                case 0..<16:
                    f = (B & C) | (~B & D)
                    g = i
                case 16..<32:
                    f = (D & B) | (~D & C)
                    g = (5 * i + 1) % 16
                case 32..<48:
                    f = B ^ C ^ D
                    g = (3 * i + 5) % 16
                default:
                    f = C ^ (B | ~D)
                    g = (7 * i) % 16
                }
                let sum = A &+ f &+ md5Table[i] &+ m[g]
                let rotated = (sum << md5Shift[i]) | (sum >> (32 - md5Shift[i]))
                A = D
                D = C
                C = B
                B = B &+ rotated
            }
            a = a &+ A
            b = b &+ B
            c = c &+ C
            d = d &+ D
            offset += 64
        }

        var output = ""
        for value in [a, b, c, d] {
            output += String(format: "%02x%02x%02x%02x",
                             CUnsignedInt(value & 0xFF),
                             CUnsignedInt((value >> 8) & 0xFF),
                             CUnsignedInt((value >> 16) & 0xFF),
                             CUnsignedInt((value >> 24) & 0xFF))
        }
        return output
    }

    // MARK: - 工具

    private static func parseFiles(_ value: Any?) -> [ShareEntry] {
        guard let array = value as? [Any] else { return [] }
        var output: [ShareEntry] = []
        for item in array {
            guard let dict = item as? [String: Any] else { continue }
            let id = JSONSearch.str(dict, "id")
            guard !id.isEmpty else { continue }
            let isFolder = JSONSearch.str(dict, "kind") == "drive#folder"
            output.append(ShareEntry(
                id: id,
                name: {
                    let name = JSONSearch.str(dict, "name")
                    return name.isEmpty ? "未命名" : name
                }(),
                isFolder: isFolder,
                size: isFolder ? 0 : JSONSearch.num(dict, "size"),
                updatedText: JSONSearch.str(dict, "modified_time"),
                mimeHint: "",
                token: ""
            ))
        }
        return output
    }

    private static func sorted(_ entries: [ShareEntry]) -> [ShareEntry] {
        entries.sorted { left, right in
            if left.isFolder != right.isFolder { return left.isFolder }
            return left.name.localizedStandardCompare(right.name) == .orderedAscending
        }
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

    private static func httpsURL(_ url: String) -> String {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "" }
        if trimmed.hasPrefix("//") { return "https:" + trimmed }
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") { return trimmed }
        return "https://" + trimmed
    }
}
