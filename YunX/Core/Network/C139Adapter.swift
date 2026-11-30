import Foundation
#if canImport(CommonCrypto)
import CommonCrypto
#endif
#if canImport(Compression)
import Compression
#endif

// MARK: - 139 网盘（和彩云）适配器

/// 移植自 Android 版 `C139Api.kt` / `C139ResolveRepository.kt` 的分享解析三件套。
///
/// 接口链路（host `share-kd-njs.yun.139.com`；请求体与响应体都是 AES-CBC 加密的 Base64，
/// 前 16 字节是 IV，密钥固定；明文 JSON 见下）：
/// - `getOutLinkGeneral`：匿名，拿标题与服务端明文回吐的提取码；
/// - `getOutLinkInfoV6`：匿名列目录（body.account 固定空串，不带 Authorization / mcloud-sign），
///   子文件夹在 `caLst`、文件在 `coLst`，`pCaID` 根目录传 `"root"`，按 bNum/eNum 每页 200 条翻页；
/// - `dlFromOutLinkV3`：需登录，从 cookie 提取 account / authorization，
///   返回的 `data.redrUrl` 是 OBS 预签名直链（约 900s 有效）。
///
/// 分享没有会话 token：shareId 即 linkID，`stoken` 暂存提取码。
/// 本文件**只**实现 `PanAPI` 的 snapshot / entries / downloadLink；登录、上传、个人盘、转存不在范围内。
final class C139Adapter: PanAPI {

    static let shared = C139Adapter()

    let platform: SharePlatform = .c139

    private static let shareBase = "https://share-kd-njs.yun.139.com"
    private static let listURL = "\(shareBase)/yun-share/richlifeApp/devapp/IOutLink/getOutLinkInfoV6"
    private static let linkURL = "\(shareBase)/yun-share/richlifeApp/devapp/IOutLink/dlFromOutLinkV3"
    private static let generalURL = "\(shareBase)/yun-share/richlifeApp/devapp/IOutLink/getOutLinkGeneral"

    private static let origin = "https://yun.139.com"
    private static let referer = "https://yun.139.com/"

    /// §14 分享 JSON 接口的固定密钥（16 字节）。口令 XML 接口的 24 字节密钥不在本文件范围内。
    private static let aesKey = "PVGDwmcvfs1uV3d1"

    private static let shareUA = "Mozilla/5.0 (Linux; Android 10; K) AppleWebKit/537.36 (KHTML, like Gecko) "
        + "Chrome/150.0.0.0 Mobile Safari/537.36"

    private static let pageSize = 200
    private static let maxBegin = 20_000

    private static let client = HTTPClient.desktop

    private init() {}

    // MARK: 协议

    func snapshot(share: ParsedShare, cookie: String) async throws -> ShareSnapshot {
        guard !share.shareId.isEmpty else {
            throw PanError.shareUnavailable("链接里没有读到分享 id（linkID）")
        }
        // 密码优先级：用户手输 > getOutLinkGeneral 明文回吐的 passwd（避免取链报 9188）。
        let general = await Self.generalInfo(linkId: share.shareId)
        let typed = (share.pwd ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let passwd = typed.isEmpty ? (general?.passwd ?? "") : typed
        let title = general?.title ?? ""

        var snapshot = ShareSnapshot(
            platform: .c139,
            shareId: share.shareId,
            title: title.isEmpty ? share.shareId : title,
            stoken: passwd
        )
        snapshot.entries = try await entries(in: snapshot, dirId: "0", cookie: cookie)
        return snapshot
    }

    func entries(in snapshot: ShareSnapshot, dirId: String, cookie: String) async throws -> [ShareEntry] {
        // pCaID 根目录必须是 "root"（传空串服务端会报「pCaID 不能为空」），子目录传父级 caID / coID。
        let pcaId = (dirId == "0" || dirId.isEmpty) ? "root" : dirId
        var all: [ShareEntry] = []
        var seen = Set<String>()
        var begin = 1

        while begin <= Self.maxBegin {
            let batch = try await Self.shareFiles(
                linkId: snapshot.shareId,
                pcaId: pcaId,
                passwd: snapshot.stoken,
                begin: begin,
                end: begin + Self.pageSize - 1,
                passwordProvided: !snapshot.stoken.isEmpty
            )
            for item in batch {
                if seen.insert(item.id).inserted { all.append(item) }
            }
            // 与 Android 一致：整页才继续翻，不足 200 条即末页；封顶 20000 防异常死循环。
            if batch.count < Self.pageSize { break }
            begin += Self.pageSize
        }

        // 文件夹在前、文件在后，各自按名字排序（与网盘网页端一致）。
        return all.sorted { left, right in
            if left.isFolder != right.isFolder { return left.isFolder }
            return left.name.localizedStandardCompare(right.name) == .orderedAscending
        }
    }

    func downloadLink(for entry: ShareEntry, in snapshot: ShareSnapshot, cookie: String) async throws -> ShareDownloadLink {
        guard !entry.isFolder else {
            throw PanError.message("文件夹不能直接下载，请打开后选择具体文件")
        }
        // 列目录匿名可用，但 dlFromOutLinkV3 需要登录态：cookie 里必须能取出完整账号。
        guard !cookie.isEmpty,
              let account = Self.extractAccountFull(cookie), !account.isEmpty else {
            throw PanError.needLogin(.c139)
        }
        let authorization = Self.extractAuthorization(cookie)

        let item: [String: Any] = ["item": [entry.id]]
        let common: [String: Any] = ["account": account, "accountType": 1]
        let requestV3: [String: Any] = [
            "account": account,
            "linkID": snapshot.shareId,
            "coIDLst": item,
            "commonAccountInfo": common
        ]
        let plain = Self.jsonString(["dlFromOutLinkReqV3": requestV3])
        let json = try await Self.postShare(url: Self.linkURL, plain: plain,
                                            authorization: authorization, signed: true)
        try Self.check(json, passwordProvided: true)

        guard let data = json["data"] as? [String: Any] else {
            throw PanError.message("139 没有返回下载信息（data 为空）")
        }
        var link = JSONSearch.str(data, "redrUrl")
        guard !link.isEmpty else {
            throw PanError.message("139 没有返回下载地址（redrUrl 为空），该文件可能需要登录或已失效")
        }
        link = TextUtil.httpsURL(link)

        var name = JSONSearch.str(data, "fileName")
        if name.isEmpty { name = JSONSearch.str(data, "coName") }
        if name.isEmpty { name = entry.name }
        let size = JSONSearch.num(data, "coSize")

        // OBS 签名地址本身已带鉴权参数；只补 UA / Referer / Origin，不附加 cookie。
        let headers: [String: String] = [
            "User-Agent": HTTPClient.uaDesktop,
            "Referer": Self.referer,
            "Origin": Self.origin
        ]
        return ShareDownloadLink(
            url: link,
            fileName: name,
            size: size > 0 ? size : entry.size,
            headers: headers,
            platform: .c139
        )
    }

    // MARK: 分享接口

    /// getOutLinkGeneral：标题与提取码。辅助信息，失败返回 nil，不阻断列目录。
    private static func generalInfo(linkId: String) async -> (title: String?, passwd: String?)? {
        let request: [String: Any] = ["linkID": linkId, "isPasswd": 1, "account": ""]
        let plain = jsonString(["getOutLinkGeneralReq": request])
        do {
            let json = try await postShare(url: generalURL, plain: plain, authorization: nil, signed: false)
            try check(json, passwordProvided: false)
            guard let data = json["data"] as? [String: Any],
                  let resp = data["getOutLinkGeneralResp"] as? [String: Any],
                  let list = resp["outLinkGeneral"] as? [[String: Any]],
                  let first = list.first else { return nil }
            let rawTitle = JSONSearch.str(first, "lkName")
            let rawPasswd = JSONSearch.str(first, "passwd")
            return (rawTitle.isEmpty ? nil : rawTitle, rawPasswd.isEmpty ? nil : rawPasswd)
        } catch {
            return nil
        }
    }

    /// getOutLinkInfoV6 单页：子文件夹 (caLst) + 文件 (coLst) 合并。
    private static func shareFiles(linkId: String, pcaId: String, passwd: String,
                                   begin: Int, end: Int,
                                   passwordProvided: Bool) async throws -> [ShareEntry] {
        let request: [String: Any] = [
            "account": "",
            "linkID": linkId,
            "passwd": passwd,
            "caSrt": 1,
            "coSrt": 1,
            "srtDr": 0,
            "bNum": begin,
            "pCaID": pcaId,
            "eNum": end
        ]
        let plain = jsonString(["getOutLinkInfoReq": request])
        let json = try await postShare(url: listURL, plain: plain, authorization: nil, signed: false)
        try check(json, passwordProvided: passwordProvided)

        guard json["data"] is [String: Any] else { return [] }
        var output: [ShareEntry] = []

        // ★ 139 把子文件夹放在 caLst，文件放在 coLst；只读 coLst 会让「顶层是文件夹」的分享显示为空。
        for raw in JSONSearch.array(in: json, path: ["data", "caLst"]) {
            if let item = raw as? [String: Any] {
                let id = JSONSearch.str(item, "caID")
                guard !id.isEmpty else { continue }
                let name = JSONSearch.str(item, "caName")
                let updated = firstNonEmpty(JSONSearch.str(item, "udTime"), JSONSearch.str(item, "ctTime"))
                output.append(ShareEntry(
                    id: id,
                    name: name.isEmpty ? "未命名" : name,
                    isFolder: true,
                    size: 0,
                    updatedText: updated,
                    mimeHint: "",
                    token: ""
                ))
            }
        }

        // coLst 里 coType == 2 也可能是文件夹，按 isdir / coType 判定。
        for raw in JSONSearch.array(in: json, path: ["data", "coLst"]) {
            if let item = raw as? [String: Any] {
                let id = JSONSearch.str(item, "coID")
                guard !id.isEmpty else { continue }
                let name = JSONSearch.str(item, "coName")
                let isDir = Self.isDirectory(item)
                let updated = firstNonEmpty(JSONSearch.str(item, "udTime"), JSONSearch.str(item, "ctTime"))
                output.append(ShareEntry(
                    id: id,
                    name: name.isEmpty ? "未命名" : name,
                    isFolder: isDir,
                    size: isDir ? 0 : JSONSearch.num(item, "coSize"),
                    updatedText: updated,
                    mimeHint: "",
                    token: ""
                ))
            }
        }
        return output
    }

    private static func isDirectory(_ item: [String: Any]) -> Bool {
        if let value = item["isdir"] as? Bool { return value }
        if let value = item["isdir"] as? NSNumber { return value.boolValue }
        if let value = item["isdir"] as? String { return value == "1" || value == "true" }
        return JSONSearch.num(item, "coType") == 2
    }

    // MARK: 请求（统一把 HTTPError 翻成 PanError）

    /// 分享专用 POST：body 加密发送，响应解密（兼容网关明文透传）。
    /// `signed` 只对取链等需登录接口为 true：mcloud-sign 按**明文**计算，匿名列目录不能带。
    private static func postShare(url: String, plain: String,
                                  authorization: String?, signed: Bool) async throws -> [String: Any] {
        let encrypted = encryptBody(plain)
        var headers: [String: String] = [
            "hcy-cool-flag": "1",
            "x-deviceinfo": "||3|12.27.0|||||chrome 150.0.0.0|360X444|zh-cn|||",
            "x-huawei-channelsrc": "10245500",
            "x-mm-source": "0002",
            "Content-Type": "application/json;charset=UTF-8",
            "User-Agent": shareUA,
            "Origin": origin,
            "Referer": referer,
            "Accept": "application/json, text/plain, */*"
        ]
        if signed { headers["mcloud-sign"] = signHeader(plain) }
        if let authorization, !authorization.isEmpty { headers["Authorization"] = authorization }

        let response: HTTPResponse
        do {
            response = try await client.request(
                url,
                method: "POST",
                headers: headers,
                body: Data(encrypted.utf8),
                referer: referer
            )
        } catch let error as HTTPError {
            throw mapHTTPError(error)
        }
        guard response.isOK else { throw statusError(response.status, response.text) }

        let text = response.text
        if let decrypted = decryptBody(text),
           let object = (try? JSONSerialization.jsonObject(with: Data(decrypted.utf8))) as? [String: Any] {
            return object
        }
        // 少数网关没触发加密、直接透传明文 JSON。
        if let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] {
            return object
        }
        throw PanError.message("139 返回的数据格式异常（既不是加密 Base64 也不是 JSON）")
    }

    private static func mapHTTPError(_ error: HTTPError) -> PanError {
        switch error {
        case .status(let code, let body):
            return statusError(code, body)
        case .network(let detail):
            return .network(detail)
        case .invalidURL, .decode:
            return .message(error.errorDescription ?? "139 请求失败")
        }
    }

    private static func statusError(_ code: Int, _ body: String) -> PanError {
        if code == 401 || code == 403 { return .needLogin(.c139) }
        if code == 404 {
            return .message("139 接口地址不存在（404），平台可能已改版；服务端返回：\(excerpt(body))")
        }
        return .message("服务端返回 \(code)：\(excerpt(body))")
    }

    private static func excerpt(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count > 140 ? String(trimmed.prefix(140)) + "…" : trimmed
    }

    // MARK: 业务码

    /// 分享接口成功判定：`resultCode` 为 "0"（或缺失）且 `success` 不为 false。
    /// 9188 = 提取码缺失/错误；其它非 0 码按描述给出语义化错误。
    private static func check(_ json: [String: Any], passwordProvided: Bool) throws {
        let code = JSONSearch.str(json, "resultCode")
        let desc = JSONSearch.str(json, "desc")
        let message = JSONSearch.str(json, "message")
        let success = bool(json, "success", default: true)

        if !code.isEmpty && code != "0" {
            if code == "9188" {
                throw passwordProvided ? PanError.wrongPasscode : PanError.needPasscode
            }
            if desc.contains("登录") || message.contains("登录") || code == "401" || code == "403" {
                throw PanError.needLogin(.c139)
            }
            if desc.contains("不存在") || desc.contains("失效") || desc.contains("删除")
                || message.contains("不存在") || message.contains("失效") {
                let detail = desc.isEmpty ? message : desc
                throw PanError.shareUnavailable(detail.isEmpty ? "分享不存在或已失效" : detail)
            }
            let detail = desc.isEmpty ? message : desc
            throw PanError.message(detail.isEmpty ? "139 请求失败（code \(code)）" : "\(detail)（code \(code)）")
        }
        if !success {
            let detail = desc.isEmpty ? message : desc
            throw PanError.message(detail.isEmpty ? "139 请求失败" : detail)
        }
    }

    private static func bool(_ dict: [String: Any], _ key: String, default fallback: Bool) -> Bool {
        guard let value = dict[key] else { return fallback }
        if let value = value as? Bool { return value }
        if let value = value as? NSNumber { return value.boolValue }
        if let value = value as? String { return value == "true" || value == "1" }
        return fallback
    }

    // MARK: Cookie 解析

    /// `authorization=` 的值（形如 `Basic base64(pc:账号:authToken)`）。
    private static func extractAuthorization(_ cookie: String) -> String? {
        guard !cookie.isEmpty else { return nil }
        for part in cookie.components(separatedBy: ";") {
            let kv = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if kv.hasPrefix("authorization=") {
                let value = String(kv.dropFirst("authorization=".count))
                if !value.isEmpty { return value }
            }
        }
        return nil
    }

    /// 完整账号：ORCHES-I-ACCOUNT-ENCRYPT (base64) → authorization 解码 → Login_UserNumber。
    private static func extractAccountFull(_ cookie: String) -> String? {
        guard !cookie.isEmpty else { return nil }
        let parts = cookie.components(separatedBy: ";")
        for part in parts {
            let kv = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if kv.hasPrefix("ORCHES-I-ACCOUNT-ENCRYPT=") {
                let value = String(kv.dropFirst("ORCHES-I-ACCOUNT-ENCRYPT=".count))
                if !value.isEmpty, let decoded = base64Text(value), !decoded.isEmpty { return decoded }
            }
        }
        if let auth = extractAuthorization(cookie),
           let account = accountFromAuthorization(auth), !account.isEmpty {
            return account
        }
        for part in parts {
            let kv = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if kv.hasPrefix("Login_UserNumber=") {
                let value = String(kv.dropFirst("Login_UserNumber=".count))
                if !value.isEmpty { return value }
            }
        }
        return nil
    }

    private static func accountFromAuthorization(_ authorization: String) -> String? {
        let b64: String
        if authorization.hasPrefix("Basic") {
            b64 = String(authorization.dropFirst("Basic".count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            b64 = authorization.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let decoded = base64Text(b64) else { return nil }
        let pieces = decoded.components(separatedBy: ":")
        guard pieces.count > 1, !pieces[1].isEmpty else { return nil }
        return pieces[1]
    }

    private static func base64Text(_ text: String) -> String? {
        guard let data = (Data(base64Encoded: text) ?? Data(base64Encoded: text, options: .ignoreUnknownCharacters)) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    // MARK: §14 加解密

    private static func encryptBody(_ plain: String) -> String {
        guard let input = plain.data(using: .utf8),
              let key = aesKey.data(using: .utf8) else { return "" }
        var ivBytes = [UInt8](repeating: 0, count: 16)
        for index in ivBytes.indices { ivBytes[index] = UInt8.random(in: 0...255) }
        let iv = Data(ivBytes)
        guard let cipher = aesCBC(input, key: key, iv: iv, encrypt: true) else { return "" }
        return (iv + cipher).base64EncodedString()
    }

    private static func decryptBody(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let raw = (Data(base64Encoded: trimmed) ?? Data(base64Encoded: trimmed, options: .ignoreUnknownCharacters)),
              raw.count > 16,
              let key = aesKey.data(using: .utf8),
              let plain = aesCBC(raw.dropFirst(16), key: key, iv: raw.prefix(16), encrypt: false) else {
            return nil
        }
        return String(data: maybeGunzip(plain), encoding: .utf8)
    }

    private static func aesCBC(_ data: Data, key: Data, iv: Data, encrypt: Bool) -> Data? {
        guard key.count == 16, iv.count == 16 else { return nil }
        let operation: CCOperation = encrypt ? CCOperation(kCCEncrypt) : CCOperation(kCCDecrypt)
        let blockSize = kCCBlockSizeAES128
        var output = [UInt8](repeating: 0, count: data.count + blockSize)
        let outputCount = output.count
        var moved = 0
        let status = key.withUnsafeBytes { keyBuffer in
            iv.withUnsafeBytes { ivBuffer in
                data.withUnsafeBytes { dataBuffer in
                    CCCrypt(
                        operation,
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionPKCS7Padding),
                        keyBuffer.baseAddress, key.count,
                        ivBuffer.baseAddress,
                        dataBuffer.baseAddress, data.count,
                        &output, outputCount,
                        &moved
                    )
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        return Data(output.prefix(moved))
    }

    /// 解密结果首两字节是 1f 8b 时按 gzip 解压（与 Android 端 alist YunCrypto 兼容逻辑一致）。
    private static func maybeGunzip(_ input: Data) -> Data {
        guard input.count >= 2, input[0] == 0x1f, input[1] == 0x8b else { return input }
#if canImport(Compression)
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) != COMPRESSION_STATUS_ERROR else {
            return input
        }
        defer { compression_stream_destroy(stream) }

        let source = UnsafeMutablePointer<UInt8>.allocate(capacity: input.count)
        defer { source.deallocate() }
        input.copyBytes(to: source, count: input.count)
        stream.pointee.src_ptr = UnsafePointer<UInt8>(source)
        stream.pointee.src_size = input.count

        let bufferSize = 64 * 1024
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }

        var output = Data()
        var status = COMPRESSION_STATUS_OK
        while status == COMPRESSION_STATUS_OK {
            stream.pointee.dst_ptr = buffer
            stream.pointee.dst_size = bufferSize
            status = compression_stream_process(stream, 0)
            let produced = bufferSize - Int(stream.pointee.dst_size)
            if produced > 0 { output.append(buffer, count: produced) }
        }
        return status == COMPRESSION_STATUS_END ? output : input
#else
        return input
#endif
    }

    // MARK: §4 签名

    /// mcloud-sign 头值：`<ts>,<rand>,<sign>`；签名基于发送的**明文** JSON。
    private static func signHeader(_ plain: String) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        let ts = formatter.string(from: Date())

        let pool = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        var rand = ""
        for _ in 0..<16 { rand.append(pool[Int.random(in: 0..<pool.count)]) }
        return "\(ts),\(rand),\(calSign(plain, ts: ts, rand: rand))"
    }

    private static func calSign(_ body: String, ts: String, rand: String) -> String {
        let encoded = encodeURIComponent(body)
        let sorted = String(Array(encoded).sorted())
        let b64 = Data(sorted.utf8).base64EncodedString()
        let combined = md5(b64) + md5("\(ts):\(rand)")
        return md5(combined).uppercased()
    }

    /// 对齐 Kotlin `encodeURIComponent`：URLEncoder 后再把 +→%20 并还原 ! ' ( ) *。
    private static func encodeURIComponent(_ text: String) -> String {
        var allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        allowed.insert(charactersIn: "-._*!()'")
        return text.addingPercentEncoding(withAllowedCharacters: allowed) ?? text
    }

    private static func md5(_ text: String) -> String {
        guard let data = text.data(using: .utf8) else { return "" }
        var digest = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        data.withUnsafeBytes { buffer in
            _ = CC_MD5(buffer.baseAddress, CC_LONG(data.count), &digest)
        }
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: 小工具

    private static func jsonString(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: []),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }

    private static func firstNonEmpty(_ values: String...) -> String {
        for value in values where !value.isEmpty { return value }
        return ""
    }
}
