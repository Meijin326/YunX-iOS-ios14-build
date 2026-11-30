import SwiftUI

/// iOS 14 兼容占位：原版用 `Layout` 协议（iOS 16+），但项目里没有实际调用点，
/// 这里保留同名类型避免编译报错，功能由各页面自身的 HStack/frame 承担。
struct WeightedHStack {
    var spacing: CGFloat = 10
    var weights: [CGFloat]
}
