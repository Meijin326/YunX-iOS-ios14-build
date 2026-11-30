import Foundation

// MARK: - 百度网盘适配器

/// 移植自 Android 版 `BaiduApi.kt` / `BaiduResolveRepository.kt` / `BaiduConstants.kt` 的分享解析三件套。
///
/// 抓包链路（百度用 `errno == 0` 判业务成功，HTTP 200 不代表成功）：
/// 1. `share/verify`（有提取码时）：pwd → randsk，作为 sekey；公共分享跳过校验，匿名即可列目录；
/// 2. `rest/2.0/xpan/share?method=list`：每页 200 条翻到空页，拿 `fs_id` / `path` / `share_id` / `uk`；
/// 3. 取链必须先转存：`gettemplatevariable` 拿 bdstoken → `share/transfer` 转存到临时目录
///    → `d.pcs.baidu.com/rest/2.0/pcs/file?method=locatedownload` 拿 appall 明文直链
///    → 立即 `api/filemanager?opera=delete` 清理（appall 直链自带 sign/expires，删除后仍有效）。
///
/// `cookie` 是用户手工粘贴的百度登录 Cookie（必须含 BDUSS）：列目录可匿名，取链强校验。
/// 登录、上传、个人盘完整管理刻意不移植，本文件只实现 `PanAPI`。
final class BaiduAdapter: PanAPI {

    static let shared = BaiduAdapter()

    let platform: SharePlatform = .baidu

    // MARK: 常量（对应 BaiduConstants）

    private static let apiBase = "https://pan.baidu.com"
    private static let pcsBase = "https://d.pcs.baidu.com"
    private static let appId = "250528"
    /// PC 网页 UA：share/verify、xpan/share、transfer 用
    private static let uaWeb = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"
    /// 百度客户端 UA：locatedownload、create、filemanager 用
    private static let uaNetdisk = "netdisk;12.24.6;piano;android-android;16;JSbridge4.4.0;jointBridge;1.1.0"
    private static let tempDirName = "YunX临时转存"
    /// 用户要求每页 200（Android 是 100）；翻到空页为止，封顶防死循环
    private static let pageSize = 200
    private static let maxPages = 100

    private static let client = HTTPClient.desktop

    // MARK: 会话状态

    /// surl -> sekey（verify 返回的 randsk）
    private var sekeys: [String: String] = [:]
    /// surl -> (share_id, uk)，transfer 必需；由 listShare 回填
    private var shareInfos: [String: (shareId: String, uk: String)] = [:]
    /// surl -> 标题（根目录列表返回）
    private var shareTitles: [String: String] = [:]
    /// bdstoken 与 cookie 绑定，cookie 变了必须重新取
    private var bdstokenCache: (cookie: String, token: String)?

    private init() {}

    private struct ShareListResult {
        var title: String = ""
        var shareId: String = ""
        var uk: String = ""
        var files: [ShareEntry] = []
    }

    // MARK: - 1. 打开分享

    func snapshot(share: ParsedShare, cookie: String) async throws -> ShareSnapshot {
        let surl = share.shareId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !surl.isEmpty else {
            throw PanError.shareUnavailable("链接里没有读到分享 id（surl）")
        }

        let pwd = (share.pwd ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        // 公共分享（无提取码）跳过 verify、sekey 置空，listShare 匿名直接列目录
        let sekey: String
        if pwd.isEmpty {
            sekey = ""
        } else {
            sekey = try await verifyShare(surl: surl, pwd: pwd, cookie: cookie)
        }
        sekeys[surl] = sekey

        var snapshot = ShareSnapshot(
            platform: .baidu,
            shareId: surl,
            title: "百度网盘分享",
            stoken: sekey
        )
        snapshot.entries = try await entries(in: snapshot, dirId: "0", cookie: cookie)
        let title = shareTitles[surl] ?? ""
        if !title.isEmpty { snapshot.title = title }
        return snapshot
    }

    // MARK: - 2. 列目录

    func entries(in snapshot: ShareSnapshot, dirId: String, cookie: String) async throws -> [ShareEntry] {
        let surl = snapshot.shareId
        let sekey = snapshot.stoken.isEmpty ? (sekeys[surl] ?? "") : snapshot.stoken
        let rawDir = dirId.trimmingCharacters(in: .whitespacesAndNewlines)
        let isRoot = rawDir.isEmpty || rawDir == "0" || rawDir == "/"
        let dir = isRoot ? "/" : rawDir

        var all: [ShareEntry] = []
        var seen = Set<String>()

        for page in 1...Self.maxPages {
            let result = try await listShare(
                surl: surl, sekey: sekey, dir: dir, cookie: cookie, page: page, isRoot: isRoot
            )
            if page == 1 {
                shareInfos[surl] = (shareId: result.shareId, uk: result.uk)
                if !result.title.isEmpty { shareTitles[surl] = result.title }
            }
            if result.files.isEmpty { break }
            var added = 0
            for item in result.files where seen.insert(item.id).inserted {
                all.append(item)
                added += 1
            }
            // 服务端忽略页码时会在同一页反复给相同条目，及时刹车
            if added == 0 { break }
        }

        return all.sorted { left, right in
            if left.isFolder != right.isFolder { return left.isFolder }
            return left.name.localizedStandardCompare(right.name) == .orderedAscending
        }
    }

    /// xpan/share list 单页。子目录 root=0 时必须带 BDCLND（值即 sekey），否则 errno=2。
    private func listShare(
        surl: String,
        sekey: String,
        dir: String,
        cookie: String,
        page: Int,
        isRoot: Bool
    ) async throws -> ShareListResult {
        let root = isRoot ? "1" : "0"
        var url = "\(Self.apiBase)/rest/2.0/xpan/share?method=list"
            + "&shorturl=\(Self.urlEncode(surl))&page=\(page)&num=\(Self.pageSize)"
            + "&root=\(root)&dir=\(Self.urlEncode(dir))"
        if !sekey.isEmpty { url += "&sekey=\(sekey)" }

        let headers = Self.requestHeaders(
            cookie: Self.withBDCLND(cookie, sekey: sekey),
            referer: Self.shareReferer(surl),
            userAgent: Self.uaWeb
        )
        let json = try await getJSON(url, headers: headers)
        let errno = JSONSearch.num(json, "errno")
        if errno != 0 {
            if sekey.isEmpty {
                // 无 sekey 却失败：多数是加密分享；errno=-6 是「身份验证失败」，别让用户白找提取码。
                let message = Self.errorMessage(json)
                if Self.isBlockedMessage(message) { throw PanError.blocked(message) }
                if errno == -6 { throw PanError.needLogin(.baidu) }
                throw PanError.needPasscode
            }
            try Self.checkErrno(json, fallback: "获取分享文件列表失败", passcodeProvided: true)
        }

        var result = ShareListResult()
        result.title = JSONSearch.str(json, "title")
        result.shareId = JSONSearch.str(json, "share_id")
        result.uk = JSONSearch.str(json, "uk")
        for item in JSONSearch.array(in: json, path: ["list"]) {
            guard let dict = item as? [String: Any], let entry = Self.mapEntry(dict) else { continue }
            result.files.append(entry)
        }
        return result
    }

    private static func mapEntry(_ dict: [String: Any]) -> ShareEntry? {
        let isFolder = JSONSearch.str(dict, "isdir") == "1"
        let path = JSONSearch.str(dict, "path")
        let fsId = JSONSearch.str(dict, "fs_id")
        // 目录用 path 作 id（翻子目录要用），文件用 fs_id（转存要用）
        let id = isFolder && !path.isEmpty ? path : fsId
        guard !id.isEmpty else { return nil }
        let name = JSONSearch.str(dict, "server_filename")
        return ShareEntry(
            id: id,
            name: name.isEmpty ? "未命名" : name,
            isFolder: isFolder,
            size: isFolder ? 0 : JSONSearch.num(dict, "size"),
            updatedText: formatTimestamp(JSONSearch.num(dict, "server_mtime")),
            mimeHint: "",
            // 百度取链靠 fs_id + share_id/uk，条目 token 用不上
            token: ""
        )
    }

    // MARK: - 3. 取直链（转存 → locatedownload → 清理）

    func downloadLink(for entry: ShareEntry, in snapshot: ShareSnapshot, cookie: String) async throws -> ShareDownloadLink {
        guard !entry.isFolder else {
            throw PanError.message("文件夹不能直接下载，请打开后选择具体文件")
        }
        // 列目录匿名可用；转存与取链必须 BDUSS
        let loginCookie = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !loginCookie.isEmpty, loginCookie.contains("BDUSS=") else {
            throw PanError.needLogin(.baidu)
        }

        let surl = snapshot.shareId
        let sekey = snapshot.stoken.isEmpty ? (sekeys[surl] ?? "") : snapshot.stoken
        let info = try await requireShareInfo(surl: surl, sekey: sekey, cookie: loginCookie)
        let bdstoken = try await requireBdstoken(cookie: loginCookie)

        let tempDir = await ensureTempDir(cookie: loginCookie, bdstoken: bdstoken)
        let transferred = try await transfer(
            shareId: info.shareId,
            uk: info.uk,
            sekey: sekey,
            fsId: entry.id,
            toDir: tempDir,
            cookie: loginCookie,
            bdstoken: bdstoken
        )
        let dlink = try await locateDownload(path: transferred.path, cookie: loginCookie)

        // appall 直链自带签名，不依赖转存文件存活：取到后立即删除，避免网盘留残留；失败不阻断。
        await deleteTransferred(
            path: transferred.path, cookie: loginCookie, bdstoken: bdstoken, tempDir: tempDir
        )

        return ShareDownloadLink(
            url: dlink,
            fileName: entry.name,
            size: entry.size,
            headers: [
                "User-Agent": Self.uaNetdisk,
                "Referer": "\(Self.apiBase)/"
            ],
            platform: .baidu,
            // 下载器若在下载完成后做二次清理，可直接用这个路径（客户端不消费时为空操作）
            cleanupId: transferred.path
        )
    }

    /// 列表接口已经缓存 share_id/uk；快照重建时补一次根目录列表。
    private func requireShareInfo(surl: String, sekey: String, cookie: String) async throws -> (shareId: String, uk: String) {
        if let cached = shareInfos[surl], !cached.shareId.isEmpty { return cached }
        let result = try await listShare(
            surl: surl, sekey: sekey, dir: "/", cookie: cookie, page: 1, isRoot: true
        )
        guard !result.shareId.isEmpty, !result.uk.isEmpty else {
            throw PanError.message("没有拿到分享的 share_id/uk，无法转存；请重新解析后重试")
        }
        let info = (shareId: result.shareId, uk: result.uk)
        shareInfos[surl] = info
        return info
    }

    // MARK: 个人盘辅助（仅服务于转存，不做完整 DriveAPI）

    /// gettemplatevariable 取 bdstoken；失败即视为登录态不可用。
    private func requireBdstoken(cookie: String) async throws -> String {
        if let cache = bdstokenCache, cache.cookie == cookie, !cache.token.isEmpty {
            return cache.token
        }
        let fields = Self.urlEncode("[\"bdstoken\"]")
        let url = "\(Self.apiBase)/api/gettemplatevariable?clienttype=0"
            + "&app_id=\(Self.appId)&web=1&fields=\(fields)"
        let headers = Self.requestHeaders(cookie: cookie, referer: "\(Self.apiBase)/", userAgent: Self.uaWeb)
        let json = try await getJSON(url, headers: headers)
        guard JSONSearch.num(json, "errno") == 0 else { throw PanError.needLogin(.baidu) }
        let token = JSONSearch.str(JSONSearch.dictionary(in: json, path: ["result"]), "bdstoken")
        guard !token.isEmpty else { throw PanError.needLogin(.baidu) }
        bdstokenCache = (cookie: cookie, token: token)
        return token
    }

    /// 临时转存目录不存在则创建；已存在或创建失败都回退到根目录（与 Android Repository 一致）。
    private func ensureTempDir(cookie: String, bdstoken: String) async -> String {
        let dir = "/\(Self.tempDirName)"
        if (try? await createDir(dir, cookie: cookie, bdstoken: bdstoken)) == true { return dir }
        return "/"
    }

    private func createDir(_ path: String, cookie: String, bdstoken: String) async throws -> Bool {
        let url = "\(Self.apiBase)/api/create?a=commit&channel=chunlei&web=1"
            + "&app_id=\(Self.appId)&clienttype=0&bdstoken=\(Self.urlEncode(bdstoken))"
        let pairs: [(String, String)] = [
            ("path", Self.urlEncode(path)),
            ("isdir", "1"),
            ("size", ""),
            ("block_list", "%5B%5D"),
            ("method", "post"),
            ("dataType", "json")
        ]
        let headers = Self.requestHeaders(
            cookie: cookie, referer: "https://yun.baidu.com/disk/main", userAgent: Self.uaNetdisk
        )
        let json = try await postForm(url, pairs: pairs, headers: headers)
        let errno = JSONSearch.num(json, "errno")
        if errno == 0 || errno == -8 { return true }
        let message = Self.errorMessage(json)
        if message.contains("存在") || message.contains("已创建") { return true }
        throw PanError.message(message.isEmpty ? "创建临时转存目录失败（errno \(errno)）" : message)
    }

    /// 转存分享文件到自己的网盘；返回新 fs_id 与转存后完整路径。
    private func transfer(
        shareId: String,
        uk: String,
        sekey: String,
        fsId: String,
        toDir: String,
        cookie: String,
        bdstoken: String
    ) async throws -> (fsId: String, path: String) {
        let url = "\(Self.apiBase)/share/transfer?shareid=\(Self.urlEncode(shareId))"
            + "&from=\(Self.urlEncode(uk))&channel=chunlei&sekey=\(sekey)"
            + "&ondup=newcopy&web=1&app_id=\(Self.appId)"
            + "&bdstoken=\(Self.urlEncode(bdstoken))&clienttype=0"
        let pairs: [(String, String)] = [
            ("fsidlist", "%5B%22\(Self.urlEncode(fsId))%22%5D"),
            ("path", Self.urlEncode(toDir))
        ]
        var headers = Self.requestHeaders(
            cookie: Self.withBDCLND(cookie, sekey: sekey),
            referer: "\(Self.apiBase)/s/",
            userAgent: Self.uaWeb
        )
        headers["Origin"] = Self.apiBase
        let json = try await postForm(url, pairs: pairs, headers: headers)
        try Self.checkErrno(json, fallback: "转存分享文件失败", passcodeProvided: true)

        let first: [String: Any] = (JSONSearch.array(in: json, path: ["extra", "list"]).first as? [String: Any]) ?? [:]
        let newFsId = JSONSearch.str(first, "to_fs_id")
        guard !newFsId.isEmpty else {
            throw PanError.message("转存结果里没有 to_fs_id，无法取链；请重试或检查提取码")
        }
        let newPath = JSONSearch.str(first, "to")
        return (fsId: newFsId, path: newPath.isEmpty ? toDir + "/" : newPath)
    }

    /// locatedownload 按转存后的完整路径取链；urls[] 里优先 encrypt=0 的 https 明文通道。
    private func locateDownload(path: String, cookie: String) async throws -> String {
        let time = Int64(Date().timeIntervalSince1970)
        let query: [(String, String)] = [
            ("method", "locatedownload"),
            ("app_id", Self.appId),
            ("clienttype", "17"),
            ("ver", "4.0"),
            ("ant", "1"),
            ("check_blue", "1"),
            ("es", "1"),
            ("esl", "1"),
            ("apn_id", "1_-1"),
            ("freeisp", "0"),
            ("queryfree", "0"),
            ("use", "1"),
            ("dtype", "1"),
            ("eck", "1"),
            ("ehps", "1"),
            ("err_ver", "1.0"),
            ("network_type", "WIFI"),
            ("channel", "0"),
            ("path", Self.urlEncode(path)),
            ("time", String(time)),
            ("rand", "5ed606e9da222cde0474cdf70eda884b"),
            ("devuid", "0F1E9FC2E084472DA5A61C4CF4C759AF"),
            ("cuid", "0F1E9FC2E084472DA5A61C4CF4C759AF"),
            ("deviceid", "348642637967375013"),
            ("psign", "860a071f77c860e8cea06e4e54c518f3"),
            ("version", "2.2.111.34"),
            ("version_app", "12.24.6"),
            ("vip", "0")
        ]
        let url = "\(Self.pcsBase)/rest/2.0/pcs/file?"
            + query.map { "\($0.0)=\($0.1)" }.joined(separator: "&")
        let headers = Self.requestHeaders(
            cookie: cookie, referer: "\(Self.apiBase)/", userAgent: Self.uaNetdisk
        )
        let json = try await postRaw(url, body: Data("0".utf8), headers: headers)
        try Self.checkErrno(json, fallback: "获取高速下载直链失败")

        var candidates: [(url: String, encrypt: Int64)] = []
        for item in JSONSearch.array(in: json, path: ["urls"]) {
            guard let dict = item as? [String: Any] else { continue }
            let candidate = JSONSearch.str(dict, "url")
            guard !candidate.isEmpty else { continue }
            // Kotlin optInt("encrypt", 1)：字段缺失按加密通道处理
            let encrypt: Int64 = dict["encrypt"] == nil ? 1 : JSONSearch.num(dict, "encrypt")
            candidates.append((url: candidate, encrypt: encrypt))
        }
        let link = candidates.filter { $0.encrypt == 0 && $0.url.hasPrefix("https") }.first
            ?? candidates.filter { $0.encrypt == 0 }.first
            ?? candidates.filter { $0.url.hasPrefix("https") }.first
            ?? candidates.first
        guard let resolved = link, !resolved.url.isEmpty else {
            throw PanError.message("接口没有返回可用的下载直链，该文件可能限制了下载")
        }
        return resolved.url
    }

    /// 尽力删除转存文件；转存在自建临时目录时再多删一次空目录，失败均不阻断下载。
    private func deleteTransferred(path: String, cookie: String, bdstoken: String, tempDir: String) async {
        _ = try? await deleteFile(path, cookie: cookie, bdstoken: bdstoken)
        if tempDir != "/" && path.hasPrefix(tempDir + "/") {
            _ = try? await deleteFile(tempDir, cookie: cookie, bdstoken: bdstoken)
        }
    }

    private func deleteFile(_ path: String, cookie: String, bdstoken: String) async throws -> Bool {
        let url = "\(Self.apiBase)/api/filemanager?async=2&onnest=fail&opera=delete"
            + "&bdstoken=\(Self.urlEncode(bdstoken))&newVerify=1&clienttype=0"
            + "&app_id=\(Self.appId)&web=1"
        let pairs: [(String, String)] = [
            ("filelist", "%5B%22\(Self.urlEncode(path))%22%5D")
        ]
        let headers = Self.requestHeaders(
            cookie: cookie, referer: "\(Self.apiBase)/", userAgent: Self.uaNetdisk
        )
        let json = try await postForm(url, pairs: pairs, headers: headers)
        return JSONSearch.num(json, "errno") == 0
    }

    // MARK: - 提取码校验

    private func verifyShare(surl: String, pwd: String, cookie: String) async throws -> String {
        let url = "\(Self.apiBase)/share/verify?surl=\(Self.urlEncode(surl))"
        let pairs: [(String, String)] = [
            ("pwd", Self.urlEncode(pwd)),
            ("vcode_str", ""),
            ("vcode", "")
        ]
        let headers = Self.requestHeaders(
            cookie: cookie, referer: Self.shareReferer(surl), userAgent: Self.uaWeb
        )
        let json = try await postForm(url, pairs: pairs, headers: headers)
        try Self.checkErrno(json, fallback: "提取码校验失败", passcodeProvided: true)
        // randsk 本身就是 URL 编码形式，直接当 sekey 用（不再二次编码）
        let sekey = JSONSearch.str(json, "randsk")
        guard !sekey.isEmpty else {
            throw PanError.message("提取码校验成功但服务端没有返回 sekey，请重试")
        }
        return sekey
    }

    // MARK: - 请求（统一把 HTTPError 翻成 PanError）

    private func getJSON(_ url: String, headers: [String: String]) async throws -> [String: Any] {
        do {
            return try await Self.client.getJSON(url, headers: headers)
        } catch let error as HTTPError {
            throw Self.mapHTTPError(error)
        }
    }

    /// 表单体手工拼装（值由调用方预先编码），与 Android URLEncoder 的语义一致。
    private func postForm(
        _ url: String, pairs: [(String, String)], headers: [String: String]
    ) async throws -> [String: Any] {
        let body = pairs.map { "\($0.0)=\($0.1)" }.joined(separator: "&")
        return try await postRaw(url, body: Data(body.utf8), headers: headers)
    }

    private func postRaw(
        _ url: String, body: Data, headers: [String: String]
    ) async throws -> [String: Any] {
        do {
            var finalHeaders = headers
            finalHeaders["Content-Type"] = "application/x-www-form-urlencoded; charset=UTF-8"
            let response = try await Self.client.request(
                url, method: "POST", headers: finalHeaders, body: body, referer: headers["Referer"]
            )
            return try Self.parse(response)
        } catch let error as HTTPError {
            throw Self.mapHTTPError(error)
        }
    }

    private static func parse(_ response: HTTPResponse) throws -> [String: Any] {
        guard response.isOK else {
            throw HTTPError.status(response.status, response.text)
        }
        guard let json = response.jsonObject as? [String: Any] else {
            let preview = String(decoding: response.data.prefix(160), as: UTF8.self)
            throw HTTPError.decode(preview)
        }
        return json
    }

    private static func mapHTTPError(_ error: HTTPError) -> PanError {
        switch error {
        case .status(let code, let body):
            if code == 401 { return .needLogin(.baidu) }
            if code == 403 {
                return .blocked("百度网盘拒绝了本次请求（403），可能触发风控或登录态失效：\(excerpt(body))")
            }
            if code == 429 { return .blocked("百度网盘请求过于频繁（429），请稍后重试") }
            if code == 404 {
                return .message("百度网盘接口地址不存在（404），平台可能已改版；服务端返回：\(excerpt(body))")
            }
            return .message("服务端返回 \(code)：\(excerpt(body))")
        case .network(let detail):
            return .network(detail)
        case .invalidURL, .decode:
            return .message(error.errorDescription ?? "请求失败")
        }
    }

    // MARK: - 工具

    /// 百度 errno 业务码：-12 提取码错误，-6 未登录/身份验证失败，31066 文件不存在，
    /// 403 分享已取消；err_msg / show_msg 里还会直接给中文原因，优先按文案归类。
    private static func checkErrno(
        _ json: [String: Any], fallback: String, passcodeProvided: Bool = false
    ) throws {
        let errno = JSONSearch.num(json, "errno")
        if errno == 0 { return }
        let message = errorMessage(json)
        if errno == -12 || message.contains("提取码") || message.contains("密码")
            || message.lowercased().contains("passcode") {
            throw passcodeProvided ? PanError.wrongPasscode : PanError.needPasscode
        }
        if errno == -6 || message.contains("未登录") || message.contains("登录")
            || message.contains("身份验证") || message.lowercased().contains("bduss") {
            throw PanError.needLogin(.baidu)
        }
        if isBlockedMessage(message) {
            throw PanError.blocked(message.isEmpty ? "百度网盘触发了风控，请稍后重试" : message)
        }
        if errno == 31066 || errno == 403 || message.contains("失效") || message.contains("不存在")
            || message.contains("取消") || message.contains("删除") {
            throw PanError.shareUnavailable(message.isEmpty ? "分享不存在或已失效" : message)
        }
        throw PanError.message(
            message.isEmpty ? "\(fallback)（errno \(errno)）" : "\(message)（errno \(errno)）"
        )
    }

    private static func errorMessage(_ json: [String: Any]) -> String {
        for key in ["err_msg", "show_msg", "error_msg", "message"] {
            let value = JSONSearch.str(json, key)
            if !value.isEmpty { return value }
        }
        return ""
    }

    private static func isBlockedMessage(_ message: String) -> Bool {
        ["验证码", "频繁", "风控", "稍后", "too many", "captcha"].contains { keyword in
            message.localizedCaseInsensitiveContains(keyword)
        }
    }

    /// 子目录列表与转存必须携带 BDCLND=<sekey>（verify 的 randsk），缺失会 errno=2。
    private static func withBDCLND(_ cookie: String, sekey: String) -> String {
        guard !sekey.isEmpty, !cookie.contains("BDCLND=") else { return cookie }
        return cookie.isEmpty ? "BDCLND=\(sekey)" : "\(cookie); BDCLND=\(sekey)"
    }

    private static func requestHeaders(cookie: String, referer: String, userAgent: String) -> [String: String] {
        var headers: [String: String] = [
            "User-Agent": userAgent,
            "Referer": referer,
            "Accept": "application/json, text/plain, */*",
            "Accept-Language": "zh-CN,zh;q=0.9"
        ]
        // 游客不要发空 Cookie 头
        if !cookie.isEmpty { headers["Cookie"] = cookie }
        return headers
    }

    private static func shareReferer(_ surl: String) -> String {
        "\(apiBase)/s/1\(surl)"
    }

    private static func urlEncode(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private static func formatTimestamp(_ seconds: Int64) -> String {
        guard seconds > 0 else { return "" }
        // Date.formatted(_:) 是 iOS 15+，这里用 DateFormatter 兼容 iOS 14
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter.string(from: Date(timeIntervalSince1970: TimeInterval(seconds)))
    }

    private static func excerpt(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count > 140 ? String(trimmed.prefix(140)) + "…" : trimmed
    }
}
