import SwiftUI

/// 提取码输入弹窗。iOS 15+ 用带 TextField 的 alert，
/// iOS 14 用自定义 sheet（旧 Alert 不支持文本输入）。
struct PasscodePrompt: ViewModifier {

    let isPresented: Binding<Bool>
    @Binding var input: String
    let onSubmit: (String) -> Void

    func body(content: Content) -> some View {
        if #available(iOS 15, *) {
            content.alert("该分享需要提取码", isPresented: isPresented) {
                TextField("提取码", text: $input)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                Button("取消") { input = "" }
                Button("确定") {
                    let code = input
                    input = ""
                    onSubmit(code)
                }
            } message: {
                Text("请输入分享者提供的提取码（一般在文案里）")
            }
        } else {
            content.sheet(isPresented: isPresented) {
                VStack(spacing: 20) {
                    Text("该分享需要提取码")
                        .font(.headline)
                    Text("请输入分享者提供的提取码（一般在文案里）")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    TextField("提取码", text: $input)
                        .textFieldStyle(RoundedBorderTextFieldStyle())
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                        .padding(.horizontal)
                    HStack(spacing: 16) {
                        Button("取消") { input = ""; isPresented.wrappedValue = false }
                        Button("确定") {
                            let code = input
                            input = ""
                            isPresented.wrappedValue = false
                            onSubmit(code)
                        }
                    }
                }
                .padding()
            }
        }
    }
}
