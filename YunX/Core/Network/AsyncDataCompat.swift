import Foundation

/// iOS 14 兼容：URLSession 的 async data(for:) / data(from:) 是 iOS 15+。
/// 用 dataTask + continuation 包装，13/14/15+ 全版本可用。
enum AsyncDataCompat {
    static func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await withCheckedThrowingContinuation { continuation in
            URLSession.shared.dataTask(with: request) { data, response, error in
                if let error = error {
                    continuation.resume(throwing: error)
                } else if let data = data, let response = response {
                    continuation.resume(returning: (data, response))
                } else {
                    continuation.resume(throwing: URLError(.badServerResponse))
                }
            }.resume()
        }
    }
}
