import SwiftUI

/// 双模式登录页（苹果极简白卡风：手机号短信验证码 + 手动导入 Token）
struct LoginView: View {
    @EnvironmentObject private var appState: AppState

    enum Mode: Int, CaseIterable {
        case sms = 0
        case token = 1

        var title: String {
            self == .sms ? "短信验证码" : "导入 Token"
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
                    VStack(spacing: 10) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 20, style: .continuous)
                                .fill(ZeehoTheme.blue.opacity(0.12))
                                .frame(width: 72, height: 72)
                            Image(systemName: "scooter")
                                .font(.system(size: 34, weight: .semibold))
                                .foregroundStyle(ZeehoTheme.blue)
                        }
                        Text("ZeehoLite")
                            .font(.largeTitle.weight(.bold))
                            .foregroundStyle(.primary)
                        Text("AE3 Pro 专属精简客户端")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.top, 24)

                    Picker("登录方式", selection: $mode) {
                        ForEach(Mode.allCases, id: \.rawValue) { m in
                            Text(m.title).tag(m)
                        }
                    }
                    .pickerStyle(.segmented)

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
                                if busy { ProgressView().tint(.white) }
                                Text(mode == .sms ? "登录极核账号" : "验证并导入 Token")
                                    .font(.headline.weight(.semibold))
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(ZeehoTheme.blue)
                            .foregroundStyle(.white)
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        .disabled(busy)
                    }
                    .dashboardCard()

                    Button {
                        showGatewaySheet = true
                    } label: {
                        Label("网关签名与密钥配置", systemImage: "key.horizontal")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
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
                        .frame(width: 104)
                        .padding(.vertical, 14)
                        .background(countdown > 0 ? ZeehoTheme.cardElevated : ZeehoTheme.blue.opacity(0.14))
                        .foregroundStyle(countdown > 0 ? .secondary : ZeehoTheme.blue)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                }
                .disabled(countdown > 0 || busy)
            }

            Text("直连极核官方网关（tapi.zeehoev.com），凭据仅保存在本机 Keychain。")
                .font(.caption)
                .foregroundStyle(.secondary)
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
                        Text("粘贴 Bearer Token、Authorization 请求头或抓包 JSON")
                            .font(.footnote)
                            .foregroundStyle(.secondary.opacity(0.75))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 16)
                            .allowsHitTesting(false)
                    }
                }

            TextField("可选：User ID（留空自动探测）", text: $manualUserId)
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
            Task { @MainActor in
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
