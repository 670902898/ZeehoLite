import SwiftUI

/// 双模式登录页（手机号短信验证码 + 手动导入 Token）
struct LoginView: View {
    @EnvironmentObject private var appState: AppState

    enum Mode: Int, CaseIterable {
        case sms = 0
        case token = 1

        var title: String {
            self == .sms ? "短信验证码" : "手动导入 Token"
        }
    }

    @State private var mode: Mode = .sms
    @State private var phone = ""
    @State private var smsCode = ""
    @State private var rawToken = ""
    @State private var manualUserId = ""
    @State private var countdown = 0
    @State private var busy = false
    @State private var statusError: String?
    @State private var showGatewaySheet = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 22) {
                    // 顶部品牌头
                    VStack(spacing: 10) {
                        ZStack {
                            Circle()
                                .fill(ZeehoTheme.cyan.opacity(0.15))
                                .frame(width: 76, height: 76)
                            Image(systemName: "bolt.circle.fill")
                                .font(.system(size: 46))
                                .foregroundStyle(ZeehoTheme.cyan)
                        }
                        Text("ZeehoLite")
                            .font(.largeTitle.weight(.heavy))
                            .foregroundStyle(.white)
                        Text("极核精简原生客户端 · AE3 Pro 双蓝牙 / 控车 / 签到 / 投屏")
                            .font(.footnote)
                            .foregroundStyle(ZeehoTheme.textSecondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(.top, 20)

                    // 登录方式切换
                    Picker("登录方式", selection: $mode) {
                        ForEach(Mode.allCases, id: \.rawValue) { m in
                            Text(m.title).tag(m)
                        }
                    }
                    .pickerStyle(.segmented)

                    // 表单卡片
                    VStack(spacing: 14) {
                        if mode == .sms {
                            smsForm
                        } else {
                            tokenForm
                        }

                        if let statusError {
                            Text(statusError)
                                .font(.footnote)
                                .foregroundStyle(ZeehoTheme.red)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }

                        Button {
                            Task { await submitLogin() }
                        } label: {
                            HStack {
                                if busy { ProgressView().tint(.black) }
                                Text(mode == .sms ? "登录极核账号" : "验证并导入 Token")
                                    .font(.headline.weight(.bold))
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(ZeehoTheme.cyan)
                            .foregroundStyle(.black)
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        .disabled(busy)
                    }
                    .dashboardCard()

                    // 底部网关参数入口
                    Button {
                        showGatewaySheet = true
                    } label: {
                        Label("高级：网关签名与密钥配置", systemImage: "key.horizontal")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(ZeehoTheme.textSecondary)
                    }
                    .padding(.top, 4)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 32)
            }
            .background(ZeehoTheme.bg.ignoresSafeArea())
            .sheet(isPresented: $showGatewaySheet) {
                GatewayConfigSheet()
            }
        }
    }

    private var smsForm: some View {
        VStack(spacing: 12) {
            TextField("请输入 11 位手机号", text: $phone)
                .keyboardType(.numberPad)
                .textContentType(.telephoneNumber)
                .padding(14)
                .background(ZeehoTheme.cardElevated)
                .clipShape(RoundedRectangle(cornerRadius: 12))

            HStack(spacing: 10) {
                TextField("短信验证码", text: $smsCode)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    .padding(14)
                    .background(ZeehoTheme.cardElevated)
                    .clipShape(RoundedRectangle(cornerRadius: 12))

                Button {
                    Task { await sendSMS() }
                } label: {
                    Text(countdown > 0 ? "\(countdown)s" : "获取验证码")
                        .font(.subheadline.weight(.semibold))
                        .frame(width: 106)
                        .padding(.vertical, 14)
                        .background(countdown > 0 ? ZeehoTheme.cardElevated : ZeehoTheme.cyan.opacity(0.22))
                        .foregroundStyle(countdown > 0 ? ZeehoTheme.textSecondary : ZeehoTheme.cyan)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                }
                .disabled(countdown > 0 || busy)
            }

            Text("说明：与官方 App 走同一验证码网关（tapi.zeehoev.com），不会向第三方服务器转发凭据。")
                .font(.caption)
                .foregroundStyle(ZeehoTheme.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var tokenForm: some View {
        VStack(spacing: 12) {
            TextEditor(text: $rawToken)
                .frame(minHeight: 100)
                .scrollContentBackground(.hidden)
                .padding(10)
                .background(ZeehoTheme.cardElevated)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(alignment: .topLeading) {
                    if rawToken.isEmpty {
                        Text("粘贴 Bearer Token、Authorization 请求头或抓包 JSON（含 access_token）")
                            .font(.footnote)
                            .foregroundStyle(ZeehoTheme.textSecondary.opacity(0.7))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 16)
                            .allowsHitTesting(false)
                    }
                }

            TextField("可选：User ID（留空时自动探测）", text: $manualUserId)
                .padding(14)
                .background(ZeehoTheme.cardElevated)
                .clipShape(RoundedRectangle(cornerRadius: 12))
        }
    }

    private func sendSMS() async {
        statusError = nil
        busy = true
        defer { busy = false }
        do {
            try await ZeehoAPIClient.shared.requestSMSCode(phone: phone)
            appState.showToast("验证码已发送，请查收短信")
            countdown = 60
            Task {
                while countdown > 0 {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    countdown -= 1
                }
            }
        } catch {
            statusError = error.localizedDescription
        }
    }

    private func submitLogin() async {
        statusError = nil
        busy = true
        defer { busy = false }
        do {
            if mode == .sms {
                _ = try await ZeehoAPIClient.shared.loginBySMS(phone: phone, code: smsCode)
            } else {
                _ = try await ZeehoAPIClient.shared.importToken(rawInput: rawToken, manualUserId: manualUserId)
            }
            await appState.onLoginSucceeded()
        } catch {
            statusError = error.localizedDescription
        }
    }
}
