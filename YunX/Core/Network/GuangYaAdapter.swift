import Foundation

// MARK: - 光鸭云盘适配器

/// 移植自 Android 版 `GuangYaApi.kt` / `GuangYaResolveRepository.kt` / `GuangYaConstants.kt`。
///
/// 只实现分享解析三件套：
/// 1. `snapshot`：摘要接口取标题、`get_share_access_token` 换 accessToken；
/// 2. `entries`：`get_share_page_files_list` 游标翻页列目录；
/// 3. `downloadLink`：`get_share_download_url` 取 signedURL 直链。
///
/// 登录 / 上传 / 个人盘 / 转存一律跳过。分享接口匿名可用：业务请求只带
/// did / dt / traceparent 公共头，不带 Authorization；受限分享（code 207）在
/// `downloadLink` 里抛清晰的 `PanError.message`，不留空实现。
final class GuangYaAdapter: PanAPI {

    static let shared = GuangYaAdapter()

    let platform: SharePlatform = .guangya

    private static let apiBase = "https://api.guangyapan.com"
    private static let webSite = "https://www.guangyapan.com"
    /// 下载直链必须携带的 Referer（与 Android `DOWNLOAD_REFERER` 一致）
    private static let downloadReferer = "https://www.guangyapan.com/"
    private static let webUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
    private static let pageSize = 100
    /// 分享根目录 id（Android `ROOT_PARENT_ID` 是空串，PanAPI 约定根为 "0"）
    private static let rootParentID = ""

    private let client = HTTPClient.desktop
    private let publicDeviceId: String

    /// 提取码缓存（shareId → code）。accessToken 会过期，列目录 / 取链前按 Android
    /// 的 `freshShareToken` 做法重取一次；失败则退回快照里那枚，至少还能再试一次。
    private var sharePwdCache: [String: String] = [:]

    private init() {
        publicDeviceId = GuangYaAdapter.randomHex(32)
    }

    // MARK: 协议

    func snapshot(share: ParsedShare, cookie: String) async throws -> ShareSnapshot {
        guard !share.shareId.isEmpty else {
            throw PanError.shareUnavailable("链接里没有读到分享 id")
        }
        let code = share.pwd ?? ""
        sharePwdCache[share.shareId] = code

        let accessToken = try await requestAccessToken(shareId: share.shareId, code: code)
        let title = await requestTitle(shareId: share.shareId)

        var snapshot = ShareSnapshot(
            platform: .guangya,
            shareId: share.shareId,
            title: title.isEmpty ? SharePlatform.guangya.displayName : title,
            stoken: accessToken
        )
        snapshot.entries = try await entries(in: snapshot, dirId: "0", cookie: cookie)
        return snapshot
    }

    func entries(in snapshot: ShareSnapshot, dirId: String, cookie: String) async throws -> [ShareEntry] {
        let parentID = dirId == "0" ? GuangYaAdapter.rootParentID : dirId
        let token = await freshShareToken(shareId: snapshot.shareId, fallback: snapshot.stoken)

        var all: [ShareEntry] = []
        var seen = Set<String>()
        var cursor = ""
        var page = 0

        while page < 1000 {
            var body: [String: Any] = [
                "parentId": parentID,
                "pageSize": GuangYaAdapter.pageSize,
                "orderBy": 0,
                "sortType": 0,
                "accessToken": token
            ]
            if !cursor.isEmpty {
                // 网页端游标是数值偏移：数字原样回传，非数字才按字符串发
                if let offset = Int64(cursor) {
                    body["cursor"] = offset
                } else {
                    body["cursor"] = cursor
                }
            }

            let json = try await businessJSON(
                GuangYaAdapter.endpoint("/userres/v1/get_share_page_files_list"),
                body: body
            )
            try GuangYaAdapter.checkBusiness(json, hasPasscode: true, fallback: "获取分享文件列表失败")

            let data = GuangYaAdapter.dataOf(json) ?? [:]
            let items = GuangYaAdapter.listArray(in: data)

            var added = 0
            for item in items {
                guard let dict = item as? [String: Any] else { continue }
                guard let entry = GuangYaAdapter.parseFile(dict) else { continue }
                guard seen.insert(entry.id).inserted else { continue }
                all.append(entry)
                added += 1
            }
            if items.isEmpty || added == 0 { break }

            let next = GuangYaAdapter.firstNonBlank(JSONSearch.str(data, "cursor"))
            // 翻页判定三级回落（与 Android listShareFiles 的网页端口径一致）：
            // ① hasMore；② 游标偏移 < total；③ 本页满 100 条且给了游标
            let hasMore: Bool
            if data["hasMore"] != nil {
                hasMore = JSONSearch.bool(data, "hasMore")
            } else if data["total"] != nil {
                let total = JSONSearch.num(data, "total")
                let offset = Int64(next) ?? Int64(items.count)
                hasMore = total > 0 && offset < total
            } else {
                hasMore = items.count >= GuangYaAdapter.pageSize && !next.isEmpty
            }
            if !hasMore || next.isEmpty { break }
            cursor = next
            page += 1
        }

        return all.sorted { left, right in
            if left.isFolder != right.isFolder { return left.isFolder }
            return left.name.localizedStandardCompare(right.name) == .orderedAscending
        }
    }

    func downloadLink(for entry: ShareEntry, in snapshot: ShareSnapshot, cookie: String) async throws -> ShareDownloadLink {
        guard !entry.isFolder else {
            throw PanError.message("文件夹不能直接下载，请打开后选择具体文件")
        }
        guard !entry.id.isEmpty else {
            throw PanError.message("文件 id 为空，无法换取直链；请下拉刷新分享后重试")
        }

        let token = await freshShareToken(shareId: snapshot.shareId, fallback: snapshot.stoken)
        let json = try await businessJSON(
            GuangYaAdapter.endpoint("/userres/v1/get_share_download_url"),
            body: ["fileId": entry.id, "accessToken": token]
        )

        // 207 = 分享者未开启免登录下载：需登录 + 转存到个人盘再取链。
        // iOS 版按需求跳过转存，给出可执行的明确提示，不抛裸错误也不留占位。
        if JSONSearch.str(json, "code") == "207" {
            throw PanError.message("该分享未开启免登录下载，需要登录并把文件转存到自己的网盘后才能下载；iOS 版暂未实现转存，请在网页端登录后下载")
        }
        try GuangYaAdapter.checkBusiness(json, hasPasscode: false, fallback: "获取下载地址失败")

        let data = GuangYaAdapter.dataOf(json) ?? [:]
        let url = GuangYaAdapter.firstNonBlank(
            JSONSearch.str(data, "signedURL"),
            JSONSearch.str(data, "signedUrl"),
            JSONSearch.str(data, "downloadUrl"),
            JSONSearch.str(data, "download_url"),
            JSONSearch.str(data, "url"),
            JSONSearch.str(data, "cdnUrl")
        )
        guard !url.isEmpty else {
            throw PanError.message("接口没有返回有效的下载直链（signedURL 为空）")
        }
        let size = JSONSearch.num(data, "size")

        // 光鸭 CDN 防盗链：Referer 必须是官网域名，UA 用网页端同款
        let headers: [String: String] = [
            "User-Agent": GuangYaAdapter.webUA,
            "Referer": GuangYaAdapter.downloadReferer
        ]
        return ShareDownloadLink(
            url: GuangYaAdapter.httpsURL(url),
            fileName: entry.name.isEmpty ? "下载文件" : entry.name,
            size: size > 0 ? size : entry.size,
            headers: headers,
            platform: .guangya
        )
    }

    // MARK: 分享接口

    /// 提取码换分享访问令牌（业务码 209 = 提取码错误）。
    private func requestAccessToken(shareId: String, code: String) async throws -> String {
        let json = try await businessJSON(
            GuangYaAdapter.endpoint("/userres/v1/get_share_access_token"),
            body: ["shareId": shareId, "code": code]
        )
        try GuangYaAdapter.checkBusiness(json, hasPasscode: !code.isEmpty, fallback: "获取分享访问令牌失败")
        let data = GuangYaAdapter.dataOf(json) ?? [:]
        let token = GuangYaAdapter.firstNonBlank(
            JSONSearch.str(data, "accessToken"),
            JSONSearch.str(data, "access_token")
        )
        guard !token.isEmpty else {
            throw PanError.shareUnavailable("分享访问令牌为空，链接可能已失效或提取码不正确")
        }
        return token
    }

    /// 分享摘要取标题。Android 侧 `getShareSummary` 是 best-effort（runCatching → null），
    /// 这里同样失败即返回空串，由调用方回退到平台名，不阻断解析。
    private func requestTitle(shareId: String) async -> String {
        do {
            let json = try await businessJSON(
                GuangYaAdapter.endpoint("/userres/v1/get_share_summary"),
                body: ["shareId": shareId]
            )
            try GuangYaAdapter.checkBusiness(json, hasPasscode: true, fallback: "获取分享摘要失败")
            let data = GuangYaAdapter.dataOf(json) ?? [:]
            return GuangYaAdapter.firstNonBlank(
                JSONSearch.str(data, "title"),
                JSONSearch.str(data, "shareName")
            )
        } catch {
            return ""
        }
    }

    /// 列目录 / 取链前重取一次令牌（与 Android `freshShareToken` 一致）。
    private func freshShareToken(shareId: String, fallback: String) async -> String {
        let code = sharePwdCache[shareId] ?? ""
        do {
            return try await requestAccessToken(shareId: shareId, code: code)
        } catch {
            return fallback
        }
    }

    // MARK: 请求

    /// 业务请求公共头：`did / dt / traceparent` + 网页端 Origin / Referer / UA。
    /// 匿名分享不需要 Authorization，也不发 Cookie。
    private func headers() -> [String: String] {
        return [
            "Accept": "application/json, text/plain, */*",
            "Content-Type": "application/json",
            "User-Agent": GuangYaAdapter.webUA,
            "Origin": GuangYaAdapter.webSite,
            "Referer": GuangYaAdapter.downloadReferer,
            "did": publicDeviceId,
            "dt": "4",
            "traceparent": GuangYaAdapter.randomTraceparent()
        ]
    }

    /// 所有业务请求都走 `postJSON`（body 是 JSON 对象），并把 HTTPError 翻成 PanError。
    private func businessJSON(_ url: String, body: [String: Any]) async throws -> [String: Any] {
        do {
            return try await client.postJSON(
                url,
                body: body,
                headers: headers(),
                referer: GuangYaAdapter.downloadReferer
            )
        } catch let error as HTTPError {
            throw GuangYaAdapter.mapHTTPError(error)
        }
    }

    private static func mapHTTPError(_ error: HTTPError) -> PanError {
        switch error {
        case .status(let code, let body):
            if code == 401 || code == 403 {
                return .message("光鸭云盘拒绝了本次请求（HTTP \(code)），可能需要登录或触发了风控；\(excerpt(body))")
            }
            if code == 404 {
                return .message("光鸭云盘接口地址不存在（404），平台可能已改版")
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

    // MARK: 业务码 / 数据解析

    /// Android `isSuccess`：`success != false`、`error` 为空、`code` 为空或 "0"。
    private static func isSuccess(_ json: [String: Any]) -> Bool {
        if let success = json["success"] {
            if let flag = success as? Bool {
                if !flag { return false }
            } else if let number = success as? Int, number == 0 {
                return false
            } else if let text = success as? String,
                      text == "0" || text.lowercased() == "false" {
                return false
            }
        }
        let error = JSONSearch.str(json, "error")
        if !error.isEmpty && error != "null" { return false }
        let code = JSONSearch.str(json, "code")
        return code.isEmpty || code == "0"
    }

    /// Android `checkBusiness` 的 PanError 版本。
    private static func checkBusiness(_ json: [String: Any], hasPasscode: Bool, fallback: String) throws {
        if isSuccess(json) { return }
        let code = JSONSearch.str(json, "code")
        let serverMsg = firstNonBlank(
            JSONSearch.str(json, "msg"),
            JSONSearch.str(json, "message"),
            JSONSearch.str(json, "error_description")
        )
        switch code {
        case "209":
            throw hasPasscode ? PanError.wrongPasscode : PanError.needPasscode
        case "200", "201", "202":
            throw PanError.shareUnavailable(serverMsg.isEmpty ? "分享不存在或已失效" : serverMsg)
        case "205", "206", "207", "504":
            throw PanError.message(serverMsg.isEmpty ? "该文件需要登录并转存后才能下载（iOS 版暂未实现转存）" : serverMsg)
        case "157":
            throw PanError.message("网盘空间不足，无法完成该操作")
        default:
            throw PanError.message(serverMsg.isEmpty ? "\(fallback)（code \(code)）" : "\(serverMsg)（code \(code)）")
        }
    }

    /// 业务响应通常裹在 `data` 里，少数接口（如分享摘要）字段直接在顶层。
    private static func dataOf(_ json: [String: Any]) -> [String: Any]? {
        if let data = json["data"] as? [String: Any] { return data }
        return json.isEmpty ? nil : json
    }

    /// 光鸭不同版本列表字段名不统一，逐个兼容（Android `listArray`）。
    private static func listArray(in data: [String: Any]) -> [Any] {
        for key in ["list", "items", "files", "records", "content"] {
            if let array = data[key] as? [Any] { return array }
        }
        return []
    }

    /// Android `parseFile` 的 Swift 版。
    private static func parseFile(_ item: [String: Any]) -> ShareEntry? {
        let id = firstNonBlank(
            JSONSearch.str(item, "fileId"), JSONSearch.str(item, "file_id"),
            JSONSearch.str(item, "id"), JSONSearch.str(item, "resId"),
            JSONSearch.str(item, "resourceId")
        )
        guard !id.isEmpty else { return nil }

        let name = firstNonBlank(
            JSONSearch.str(item, "fileName"), JSONSearch.str(item, "name"),
            JSONSearch.str(item, "filename"), JSONSearch.str(item, "dirName"),
            JSONSearch.str(item, "title")
        )

        var size = JSONSearch.num(item, "fileSize")
        if size == 0 { size = JSONSearch.num(item, "size") }
        if size == 0 { size = JSONSearch.num(item, "file_size") }

        let resType = JSONSearch.str(item, "resType")
        let dirType = JSONSearch.str(item, "dirType")
        let type = JSONSearch.str(item, "type").lowercased()
        let fileType = JSONSearch.str(item, "fileType").lowercased()
        let isDir: Bool
        if resType == "2" {
            isDir = true
        } else if resType == "1" {
            isDir = false
        } else {
            let folderTypes: Set<String> = ["folder", "dir", "directory", "0"]
            isDir = JSONSearch.bool(item, "isDir") || JSONSearch.bool(item, "isdir")
                || JSONSearch.bool(item, "dir") || JSONSearch.bool(item, "isFolder")
                || JSONSearch.bool(item, "folder")
                || !JSONSearch.str(item, "dirName").isEmpty
                || folderTypes.contains(type) || folderTypes.contains(fileType)
                || (!name.contains(".") && dirType == "1")
        }

        let rawTime = firstNonBlank(
            JSONSearch.str(item, "updatedAt"), JSONSearch.str(item, "updateAt"),
            JSONSearch.str(item, "updated_at"), JSONSearch.str(item, "updateTime"),
            JSONSearch.str(item, "mtime"), JSONSearch.str(item, "utime"),
            JSONSearch.str(item, "createdAt"), JSONSearch.str(item, "createTime"),
            JSONSearch.str(item, "ctime")
        )

        return ShareEntry(
            id: id,
            name: name.isEmpty ? "未命名" : name,
            isFolder: isDir,
            size: isDir ? 0 : size,
            updatedText: GuangYaAdapter.displayTime(rawTime),
            mimeHint: "",
            token: ""
        )
    }

    // MARK: 工具

    private static func endpoint(_ path: String) -> String {
        return apiBase + path
    }

    /// 32 位十六进制设备 id / 随机 trace id（Android `newDeviceId` / `newTraceparent`）。
    private static func randomHex(_ count: Int) -> String {
        var text = ""
        while text.count < count {
            text += UUID().uuidString.replacingOccurrences(of: "-", with: "")
        }
        return String(text.prefix(count))
    }

    private static func randomTraceparent() -> String {
        return "00-\(randomHex(32))-\(randomHex(16))-01"
    }

    private static func firstNonBlank(_ values: String...) -> String {
        for value in values {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && trimmed != "null" { return trimmed }
        }
        return ""
    }

    /// 时间戳（秒 / 毫秒）转成 `yyyy-MM-dd HH:mm`；非纯数字则原样展示。
    /// 用 DateFormatter 而不是 iOS 15+ 的 `Date.formatted`。
    private static func displayTime(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count >= 10,
              trimmed.allSatisfy({ $0.isNumber }),
              let value = Double(trimmed) else { return trimmed }
        let seconds = trimmed.count >= 13 ? value / 1000 : value
        guard seconds > 0 else { return trimmed }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        formatter.locale = Locale(identifier: "zh_CN")
        return formatter.string(from: Date(timeIntervalSince1970: seconds))
    }

    private static func httpsURL(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("http://") {
            value = "https://" + String(value.dropFirst(7))
        }
        return value
    }
}
