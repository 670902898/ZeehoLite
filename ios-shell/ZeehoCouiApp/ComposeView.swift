import SwiftUI

/// 纯 SwiftUI 根入口视图（消除 UIViewControllerRepresentable 内部二次嵌套 UIHostingController 引发的 AttributeGraph 重入闪退）
struct ComposeView: View {
    var body: some View {
        NativeRootView()
    }
}
