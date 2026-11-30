import Foundation
#if canImport(CommonCrypto)
import CommonCrypto
#endif

// MARK: - 蓝奏云优享版适配器

/// 移植自上游 `ILanzouApi.kt` / `ILanzouResolveRepository.kt`。
///
/// 分享解析**匿名可用**：不需要账号，只需要一个设备 uuid；
/// - 列表：`GET https://apix.ilanzou.com/unproved/share/list`（自动分页）
/// - 取链：`GET https://apix.ilanzou.com/unproved/file/redirect` → 302 Location
/// - 请求参数里的 `downloadId / timestamp / auth` 用 AES-ECB-PKCS7 加密（密钥 `lanZouY-disk-app`）
final class ILanzouAdapter: PanAPI {

    static let shared = ILanzouAdapter()

    let platform: SharePlatform = .ilanzou

    private static let apiBase = "https://apis.ilanzou.com"
    private static let shareBase = "https://apix.ilanzou.com"
    private static let webSite = "https://www.ilanzou.com"
    private static let aesKey = "lanZouY-disk-app"
    private static let devType = "6"
    private static let devVersion = "125"
    private static let pageSize = 60
    private static let webUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

    private static let client = HTTPClient.desktop
    private var cachedUUID: String?

    private init() {}

    // MARK: 协议

    func snapshot(share: ParsedShare, cookie: String) async throws -> ShareSnapshot {
        guard !share.shareId.isEmpty else {
            throw PanError.shareUnavailable("链接里没有读到分享 id")
        }
        var snapshot = ShareSnapshot(
            platform: .ilanzou,
            shareId: share.shareId,
            title: "蓝奏优享分享",
            stoken: share.pwd ?? ""
        )
        snapshot.entries = try await entries(in: snapshot, dirId: "0", cookie: cookie)
        return snapshot
    }

    func entries(in snapshot: ShareSnapshot, dirId: String, cookie: String) async throws -> [ShareEntry] {
        let uuid = try await ensureUUID()
        let folderId = dirId == "0" ? nil : dirId
        return try await shareList(shareId: snapshot.shareId, folderId: folderId, uuid: uuid)
    }

    func downloadLink(for entry: ShareEntry, in snapshot: ShareSnapshot, cookie: String) async throws -> ShareDownloadLink {
        guard !entry.isFolder else {
            throw PanError.message("文件夹不能直接下载，请打开后选择具体文件")
        }
        let uuid = try await ensureUUID()
        let fileId = entry.id.hasPrefix("f:") ? String(entry.id.dropFirst(2)) : entry.id
        let timestamp = Int64(Date().timeIntervalSince1970 * 1000)

        let params: [(String, String)] = [
            ("downloadId", Self.aesHex("\(fileId)|")),
            ("enable", "1"),
            ("devType", Self.devType),
            ("uuid", uuid),
            ("timestamp", Self.aesHex(String(timestamp))),
            ("auth", Self.aesHex("\(fileId)|\(timestamp)")),
            ("shareId", snapshot.shareId)
        ]
        let url = "\(Self.shareBase)/unproved/file/redirect?" + Self.query(params)
        let headers = Self.headers(referer: "\(Self.webSite)/s/\(snapshot.shareId)")

        var link: String?
        if let redirected = try? await Self.client.firstRedirectLocation(url, headers: headers),
           !redirected.isEmpty {
            link = redirected
        } else {
            let response = try await Self.client.get(url, headers: headers)
            if let json = response.jsonObject as? [String: Any] {
                link = JSONSearch.string(in: json, keys: ["url"])
                if link == nil {
                    let message = JSONSearch.string(in: json, keys: ["msg", "message"]) ?? ""
                    if !message.isEmpty { throw PanError.message(message) }
                }
            }
        }
        guard var resolved = link, !resolved.isEmpty else {
            throw PanError.message("没有拿到下载地址，分享可能需要登录或已失效")
        }
        resolved = TextUtil.httpsURL(resolved)

        return ShareDownloadLink(
            url: resolved,
            fileName: entry.name,
            size: entry.size,
            headers: headers,
            platform: .ilanzou
        )
    }

    // MARK: 列表

    private func shareList(shareId: String, folderId: String?, uuid: String) async throws -> [ShareEntry] {
        var all: [ShareEntry] = []
        var seen = Set<String>()
        var page = 1

        while page <= 1000 {
            let base: [(String, String)] = [
                ("uuid", uuid),
                ("devType", Self.devType),
                ("devCode", uuid),
                ("devModel", "Chrome"),
                ("devVersion", Self.devVersion),
                ("appVersion", ""),
                ("timestamp", Self.aesHex(String(Int64(Date().timeIntervalSince1970 * 1000)))),
                ("extra", "2"),
                ("shareId", shareId)
            ]
            var params = base
            if let folderId, !folderId.isEmpty { params.append(("folderId", folderId)) }
            params.append(("offset", String(page)))
            params.append(("limit", String(Self.pageSize)))

            let json = try await Self.shareJSON("\(Self.shareBase)/unproved/share/list?" + Self.query(params))
            guard let list = json["list"] as? [[String: Any]] else { break }
            if list.isEmpty { break }

            var added = 0
            for item in list {
                let isFolder = (item["fileType"] as? Int ?? 0) == 2
                let rawID = Self.str(item, isFolder ? "folderId" : "fileId")
                let id = rawID.isEmpty ? "0" : rawID
                guard id != "0", seen.insert(id).inserted else { continue }

                let name = Self.str(item, isFolder ? "folderName" : "fileName")
                let size = isFolder ? 0 : (Self.num(item, "fileSize") * 1024)
                let updated = Self.firstNonBlank(Self.str(item, "updTime"), Self.str(item, "addTime"))
                all.append(ShareEntry(
                    id: (isFolder ? "d:" : "f:") + id,
                    name: name.isEmpty ? "未命名" : name,
                    isFolder: isFolder,
                    size: size,
                    updatedText: updated,
                    mimeHint: "",
                    token: ""
                ))
                added += 1
            }
            if added == 0 { break }

            let totalPage = Self.num(json, "totalPage")
            if totalPage > 0 && Int64(page) >= totalPage { break }
            if totalPage <= 0 && list.count < Self.pageSize { break }
            page += 1
        }
        return all.sorted { left, right in
            if left.isFolder != right.isFolder { return left.isFolder }
            return left.name.localizedStandardCompare(right.name) == .orderedAscending
        }
    }

    // MARK: 设备标识

    private func ensureUUID() async throws -> String {
        if let cachedUUID { return cachedUUID }
        let params: [(String, String)] = [
            ("uuid", ""),
            ("devType", Self.devType),
            ("devCode", ""),
            ("devModel", "chrome"),
            ("devVersion", Self.devVersion),
            ("appVersion", ""),
            ("timestamp", Self.aesHex(String(Int64(Date().timeIntervalSince1970 * 1000)))),
            ("extra", "2")
        ]
        let url = "\(Self.apiBase)/unproved/getUuid?" + Self.query(params)
        let json = try await Self.client.getJSON(url, headers: Self.headers(referer: "\(Self.webSite)/"))
        let uuid = JSONSearch.str(json, "uuid")
        guard uuid.count >= 8, uuid.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else {
            throw PanError.message("蓝奏优享没有返回有效的设备标识，请稍后重试")
        }
        cachedUUID = uuid
        return uuid
    }

    // MARK: 工具

    private static func headers(referer: String) -> [String: String] {
        return [
            "User-Agent": webUA,
            "Origin": webSite,
            "Referer": referer,
            "Accept": "application/json, text/plain, */*",
            "Accept-Language": "zh-CN,zh;q=0.9",
            "sec-ch-ua": "\"Google Chrome\";v=\"131\", \"Chromium\";v=\"131\", \"Not_A Brand\";v=\"24\"",
            "sec-ch-ua-mobile": "?0"
        ]
    }

    private static func shareJSON(_ url: String) async throws -> [String: Any] {
        let response = try await Self.client.get(url, headers: headers(referer: "\(webSite)/"))
        guard let json = response.jsonObject as? [String: Any] else {
            throw PanError.message("蓝奏优享返回的数据格式异常")
        }
        let code = num(json, "code")
        if code != 200 {
            let message = firstNonBlank(str(json, "msg"), str(json, "message"))
            throw PanError.message(message.isEmpty ? "蓝奏优享请求失败（code \(code)）" : message)
        }
        return json
    }

    /// 与 Kotlin `encodeToken` 一致：query 编码后把 `%3A` 还原成字面冒号。
    private static func query(_ params: [(String, String)]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.~:")
        return params.map { key, value in
            let encoded = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(key)=\(encoded)"
        }.joined(separator: "&")
    }

    private static func aesHex(_ plain: String) -> String {
        guard let keyData = aesKey.data(using: .utf8),
              let input = plain.data(using: .utf8) else { return "" }
        var output = [UInt8](repeating: 0, count: input.count + Int(kCCBlockSizeAES128))
        var outputLength = 0
        let status = keyData.withUnsafeBytes { keyBytes in
            input.withUnsafeBytes { inputBytes in
                CCCrypt(
                    CCOperation(kCCEncrypt),
                    CCAlgorithm(kCCAlgorithmAES),
                    CCOptions(kCCOptionECBMode),
                    keyBytes.baseAddress, Int(kCCKeySizeAES128),
                    nil,
                    inputBytes.baseAddress, input.count,
                    &output, output.count,
                    &outputLength
                )
            }
        }
        guard status == kCCSuccess else { return "" }
        return output.prefix(outputLength).map { String(format: "%02x", $0) }.joined()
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
        values.first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}
