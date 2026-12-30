import SwiftUI
import UIKit

/// 首次启动或新增账号时的原生登录视图（内置 V2 滑块拼图验证码 + 短信登录 + 手动 Token/JSON 导入）
struct LoginScreenView: View {
    @EnvironmentObject private var appState: NativeAppState
    var isModalAddition: Bool = false
    @Environment(\.dismiss) private var dismiss

    enum LoginTab: String, CaseIterable, Identifiable {
        case sms = "手机号验证码"
        case token = "Token 导入"
        var id: String { rawValue }
    }

    @State private var tab: LoginTab = .sms
    @State private var phone: String = ""
    @State private var smsCode: String = ""
    @State private var rawTokenInput: String = ""
    @State private var manualUid: String = ""
    @State private var isBusy = false
    @State private var errorText: String?
    @State private var countdown = 0
    @State private var activeCaptcha: SliderCaptchaChallenge?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 22) {
                    VStack(spacing: 10) {
                        Image(systemName: "bolt.car.circle.fill")
                            .font(.system(size: 62))
                            .foregroundStyle(
                                LinearGradient(colors: [.blue, .cyan], startPoint: .topLeading, endPoint: .bottomTrailing)
                            )
                        Text("极核 AE3 Pro · 原生控制台")
                            .font(.title2.bold())
                        Text("100% 纯 Swift 原生架构 · iOS 液态玻璃 · 双蓝牙无感 3.0")
                            .font(.caption)
                            .foregroundStyle(Color.secondary)
                    }
                    .padding(.top, 20)

                    Picker("登录方式", selection: $tab) {
                        ForEach(LoginTab.allCases) { item in
                            Text(item.rawValue).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)

                    if tab == .sms {
                        smsCard
                    } else {
                        tokenCard
                    }

                    if let errorText {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            Text(errorText)
                                .font(.footnote)
                                .foregroundStyle(Color.primary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 32)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle(isModalAddition ? "添加极核账号" : "账号登录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if isModalAddition {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { dismiss() }
                    }
                }
            }
            .sheet(item: $activeCaptcha) { challenge in
                SliderCaptchaSheet(
                    phone: phone,
                    challenge: challenge,
                    onVerified: {
                        activeCaptcha = nil
                        startCountdown()
                        appState.showToast("短信验证码已发送")
                    },
                    onRefreshRequested: {
                        activeCaptcha = nil
                        Task { await requestCaptcha() }
                    }
                )
                .presentationDetents([.height(420)])
            }
        }
    }

    private var smsCard: some View {
        VStack(spacing: 14) {
            HStack {
                Text("+86")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.secondary)
                Divider().frame(height: 20)
                TextField("请输入 11 位手机号", text: $phone)
                    .keyboardType(.numberPad)
                    .textContentType(.telephoneNumber)
            }
            .padding(14)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))

            HStack(spacing: 10) {
                TextField("短信验证码", text: $smsCode)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    .padding(14)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))

                Button {
                    Task { await requestCaptcha() }
                } label: {
                    Text(countdown > 0 ? "\(countdown)s" : "获取验证码")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 14)
                        .background(Color.accentColor.opacity(countdown > 0 || phone.count != 11 ? 0.25 : 1.0), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .foregroundStyle(.white)
                }
                .disabled(isBusy || countdown > 0 || phone.count != 11)
            }

            Button {
                Task { await submitSmsLogin() }
            } label: {
                HStack {
                    if isBusy { ProgressView().tint(.white) }
                    Text("登录并同步车辆")
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 15)
                .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
                .foregroundStyle(.white)
            }
            .disabled(isBusy || phone.count != 11 || smsCode.count < 4)
        }
    }

    private var tokenCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("支持直接粘贴 access_token、`Bearer xxx` 或抓包返回的完整 JSON 响应：")
                .font(.caption)
                .foregroundStyle(Color.secondary)

            TextEditor(text: $rawTokenInput)
                .frame(height: 120)
                .font(.system(.footnote, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(10)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))

            TextField("可选：手动填写 userId（留空自动探测）", text: $manualUid)
                .font(.footnote)
                .padding(14)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))

            Button {
                Task { await submitTokenImport() }
            } label: {
                HStack {
                    if isBusy { ProgressView().tint(.white) }
                    Text("验证并导入 Token")
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 15)
                .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
                .foregroundStyle(.white)
            }
            .disabled(isBusy || rawTokenInput.trimmingCharacters(in: .whitespacesAndNewlines).count < 8)
        }
    }

    private func requestCaptcha() async {
        errorText = nil
        isBusy = true
        defer { isBusy = false }
        do {
            activeCaptcha = try await ZeehoCloudClient.shared.fetchSliderCaptcha(phone: phone)
        } catch {
            // 若 V2 滑块服务偶发维护，尝试旧版直发兜底
            do {
                try await ZeehoCloudClient.shared.requestLegacySMSCode(phone: phone)
                startCountdown()
                appState.showToast("验证码已发送")
            } catch let fallbackErr {
                errorText = error.localizedDescription.isEmpty ? fallbackErr.localizedDescription : error.localizedDescription
            }
        }
    }

    private func submitSmsLogin() async {
        errorText = nil
        isBusy = true
        defer { isBusy = false }
        do {
            let acc = try await ZeehoCloudClient.shared.loginBySMS(phone: phone, code: smsCode)
            await appState.registerLoggedInAccount(acc)
            if isModalAddition { dismiss() }
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func submitTokenImport() async {
        errorText = nil
        isBusy = true
        defer { isBusy = false }
        do {
            let (acc, vehicles) = try await ZeehoCloudClient.shared.importTokenAccount(rawInput: rawTokenInput, manualUserId: manualUid)
            await appState.registerLoggedInAccount(acc, initialVehicles: vehicles)
            if isModalAddition { dismiss() }
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func startCountdown() {
        countdown = 60
        Task {
            while countdown > 0 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                countdown -= 1
            }
        }
    }
}

/// V2 交互式滑块拼图验证弹窗（记录用户手指真实滑动轨迹并发送 authCode/V2）
private struct SliderCaptchaSheet: View {
    let phone: String
    let challenge: SliderCaptchaChallenge
    let onVerified: () -> Void
    let onRefreshRequested: () -> Void

    @State private var dragXPoints: CGFloat = 0
    @State private var samples: [SliderTrackSample] = []
    @State private var dragStartEpochMs: Int64 = 0
    @State private var dragStartUptimeMs: Int64 = 0
    @State private var isSubmitting = false
    @State private var statusError: String?

    var body: some View {
        VStack(spacing: 16) {
            HStack {
                Text("拖动滑块完成安全验证")
                    .font(.headline)
                Spacer()
                Button {
                    onRefreshRequested()
                } label: {
                    Label("换一张", systemImage: "arrow.clockwise")
                        .font(.subheadline)
                }
                .disabled(isSubmitting)
            }

            GeometryReader { geo in
                let displayW = geo.size.width
                let scale = displayW / 720.0
                let displayH = 360.0 * scale
                let pieceDisplayW = CGFloat(challenge.sliderWidth) * scale
                let maxPts = max(1, displayW - pieceDisplayW)

                VStack(spacing: 16) {
                    ZStack(alignment: .topLeading) {
                        Image(uiImage: challenge.backgroundImage)
                            .resizable()
                            .frame(width: displayW, height: displayH)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                        Image(uiImage: challenge.pieceImage)
                            .resizable()
                            .frame(width: pieceDisplayW, height: displayH)
                            .offset(x: min(maxPts, max(0, dragXPoints)))
                    }
                    .frame(width: displayW, height: displayH)

                    // 滑动轨道
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color(.tertiarySystemFill))
                            .frame(height: 48)
                        Text("向右拖动滑块对齐缺口")
                            .font(.footnote)
                            .foregroundStyle(Color.secondary)
                            .frame(maxWidth: .infinity)

                        Circle()
                            .fill(Color.accentColor)
                            .frame(width: 44, height: 44)
                            .overlay(
                                Image(systemName: isSubmitting ? "hourglass" : "arrow.right")
                                    .foregroundStyle(.white)
                            )
                            .offset(x: 2 + min(displayW - 48, max(0, dragXPoints * ((displayW - 48) / maxPts))))
                            .gesture(
                                DragGesture(minimumDistance: 0)
                                    .onChanged { value in
                                        guard !isSubmitting else { return }
                                        let nowUp = Int64(ProcessInfo.processInfo.systemUptime * 1000)
                                        if samples.isEmpty {
                                            dragStartEpochMs = Int64(Date().timeIntervalSince1970 * 1000)
                                            dragStartUptimeMs = nowUp
                                            samples = [SliderTrackSample(type: "down", x: 0, elapsedMs: 0)]
                                        }
                                        let clampedPts = min(maxPts, max(0, value.translation.width))
                                        dragXPoints = clampedPts
                                        let protoX = Int((clampedPts / scale).rounded())
                                        let elapsed = max(1, nowUp - dragStartUptimeMs)
                                        if samples.count < 1000 {
                                            samples.append(SliderTrackSample(type: "move", x: protoX, elapsedMs: elapsed))
                                        }
                                    }
                                    .onEnded { value in
                                        guard !isSubmitting, !samples.isEmpty else { return }
                                        let nowUp = Int64(ProcessInfo.processInfo.systemUptime * 1000)
                                        let clampedPts = min(maxPts, max(0, value.translation.width))
                                        let protoX = Int((clampedPts / scale).rounded())
                                        let elapsed = max(2, nowUp - dragStartUptimeMs)
                                        samples.append(SliderTrackSample(type: "up", x: protoX, elapsedMs: elapsed))
                                        let endEpoch = dragStartEpochMs + elapsed
                                        let captured = samples
                                        Task {
                                            await verifyTrack(startMs: dragStartEpochMs, endMs: endEpoch, track: captured)
                                        }
                                    }
                            )
                    }
                }
            }
            .frame(height: 250)

            if let statusError {
                Text(statusError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(20)
    }

    private func verifyTrack(startMs: Int64, endMs: Int64, track: [SliderTrackSample]) async {
        isSubmitting = true
        statusError = nil
        do {
            try await ZeehoCloudClient.shared.sendSmsWithSlider(
                phone: phone,
                captcha: challenge,
                startSlidingMs: startMs,
                endSlidingMs: endMs,
                samples: track
            )
            isSubmitting = false
            onVerified()
        } catch {
            isSubmitting = false
            statusError = error.localizedDescription
            withAnimation(.spring(duration: 0.25)) {
                dragXPoints = 0
            }
            samples.removeAll()
        }
    }
}

/// 多账号与车库管理页（支持切换账号、新增账号、车名/车牌修改、新车绑定与解绑）
struct GarageAndAccountsView: View {
    @EnvironmentObject private var appState: NativeAppState
    @State private var showAddAccount = false
    @State private var showBindSheet = false
    @State private var editingVehicle: Vehicle?
    @State private var editName = ""
    @State private var editPlate = ""
    @State private var unbindCandidate: Vehicle?

    var body: some View {
        List {
            Section("已登录账号（多账号车辆自动聚合）") {
                ForEach(appState.accountSnapshot.accounts) { acc in
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(acc.displayTitle).font(.body.weight(.medium))
                                if acc.id == appState.accountSnapshot.activeAccountId {
                                    Text("当前主账号")
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.accentColor.opacity(0.15), in: Capsule())
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                            Text("UID: \(acc.userId.isEmpty ? "自动探测" : acc.userId)")
                                .font(.caption)
                                .foregroundStyle(Color.secondary)
                        }
                        Spacer()
                        if acc.id != appState.accountSnapshot.activeAccountId {
                            Button("设为主账号") {
                                Task { await appState.switchAccount(acc) }
                            }
                            .font(.caption)
                            .buttonStyle(.bordered)
                        }
                    }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            appState.removeAccount(acc)
                        } label: {
                            Label("退出", systemImage: "trash")
                        }
                    }
                }

                Button {
                    showAddAccount = true
                } label: {
                    Label("添加另一个极核账号", systemImage: "person.badge.plus")
                }
            }

            Section("我的车库（共 \(appState.vehicles.count) 台）") {
                ForEach(appState.vehicles) { v in
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(v.name).font(.headline)
                                if let plate = v.plateNo, !plate.isEmpty {
                                    Text(plate)
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.blue.opacity(0.15), in: RoundedRectangle(cornerRadius: 5))
                                }
                            }
                            Text("\(v.modelName) · VIN …\(v.vinSuffix) · 电量 \(v.soc)%")
                                .font(.caption)
                                .foregroundStyle(Color.secondary)
                            if appState.selectedVehicle?.id == v.id, !appState.vehicleServiceStatus.endDateText.isEmpty {
                                let days = appState.vehicleServiceStatus.daysLeft.map { "（剩余 \($0) 天）" } ?? ""
                                Text("4G 服务到期：\(appState.vehicleServiceStatus.endDateText)\(days)")
                                    .font(.caption2)
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                        Spacer()
                        Button("编辑") {
                            editName = v.name
                            editPlate = v.plateNo ?? ""
                            editingVehicle = v
                        }
                        .font(.caption)
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        if appState.selectedVehicle?.id == v.id {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        appState.selectVehicle(v)
                    }
                    .contextMenu {
                        Button {
                            editName = v.name
                            editPlate = v.plateNo ?? ""
                            editingVehicle = v
                        } label: {
                            Label("修改车辆名称与车牌", systemImage: "pencil")
                        }
                        Button(role: .destructive) {
                            unbindCandidate = v
                        } label: {
                            Label("解绑该车辆", systemImage: "link.badge.minus")
                        }
                    }
                }

                Button {
                    showBindSheet = true
                } label: {
                    Label("通过车架号绑定新车辆", systemImage: "plus.circle")
                }
            }
        }
        .navigationTitle("多账号与车库")
        .sheet(isPresented: $showAddAccount) {
            LoginScreenView(isModalAddition: true)
                .environmentObject(appState)
        }
        .sheet(isPresented: $showBindSheet) {
            BindNewVehicleSheet()
                .environmentObject(appState)
        }
        .alert("编辑车辆信息", isPresented: Binding(get: { editingVehicle != nil }, set: { if !$0 { editingVehicle = nil } })) {
            TextField("车辆昵称", text: $editName)
            TextField("车牌号码（选填）", text: $editPlate)
            Button("取消", role: .cancel) { editingVehicle = nil }
            Button("保存") {
                guard let v = editingVehicle,
                      let acc = appState.accountSnapshot.accounts.first(where: { $0.id == v.ownerAccountId }) ?? appState.activeAccount else { return }
                editingVehicle = nil
                Task {
                    do {
                        try await ZeehoCloudClient.shared.saveVehicleAliasAndPlate(vin: v.vinNo, name: editName, plateNo: editPlate, token: acc.token, userId: acc.userId)
                        await appState.refreshAll(silent: false)
                        appState.showToast("车辆名称与车牌已更新")
                    } catch {
                        appState.showToast(error.localizedDescription)
                    }
                }
            }
        }
        .alert("确认解绑车辆？", isPresented: Binding(get: { unbindCandidate != nil }, set: { if !$0 { unbindCandidate = nil } })) {
            Button("取消", role: .cancel) { unbindCandidate = nil }
            Button("确认解绑", role: .destructive) {
                guard let v = unbindCandidate,
                      let acc = appState.accountSnapshot.accounts.first(where: { $0.id == v.ownerAccountId }) ?? appState.activeAccount else { return }
                unbindCandidate = nil
                Task {
                    do {
                        try await ZeehoCloudClient.shared.unbindVehicle(vin: v.vinNo, token: acc.token, userId: acc.userId)
                        await appState.refreshAll(silent: false)
                        appState.showToast("已解绑 \(v.name)")
                    } catch {
                        appState.showToast(error.localizedDescription)
                    }
                }
            }
        } message: {
            Text("解绑后将无法远程查看与控制 \(unbindCandidate?.name ?? "该车")（VIN …\(unbindCandidate?.vinSuffix ?? "")）。")
        }
    }
}

private struct BindNewVehicleSheet: View {
    @EnvironmentObject private var appState: NativeAppState
    @Environment(\.dismiss) private var dismiss
    @State private var frameNo = ""
    @State private var realName = ""
    @State private var idNumber = ""
    @State private var phone = ""
    @State private var isSubmitting = false

    var body: some View {
        NavigationStack {
            Form {
                Section("实名绑车信息（官方 bindCar_v3 接口）") {
                    TextField("15 或 17 位完整车架号 (VIN)", text: $frameNo)
                        .textInputAutocapitalization(.characters)
                    TextField("车主真实姓名（2~20 字）", text: $realName)
                    TextField("18 位居民身份证号", text: $idNumber)
                        .textInputAutocapitalization(.characters)
                }
            }
            .navigationTitle("绑定新车辆")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("绑定") {
                        guard let acc = appState.activeAccount else { return }
                        isSubmitting = true
                        Task {
                            do {
                                try await ZeehoCloudClient.shared.bindVehicle(
                                    frameNo: frameNo, realName: realName, idNumber: idNumber, phone: phone,
                                    token: acc.token, userId: acc.userId
                                )
                                await appState.refreshAll(silent: false)
                                appState.showToast("车辆绑定成功")
                                dismiss()
                            } catch {
                                appState.showToast(error.localizedDescription)
                            }
                            isSubmitting = false
                        }
                    }
                    .disabled(isSubmitting || !(frameNo.trimmingCharacters(in: .whitespaces).count == 15 || frameNo.trimmingCharacters(in: .whitespaces).count == 17) || realName.trimmingCharacters(in: .whitespaces).count < 2 || idNumber.trimmingCharacters(in: .whitespaces).count != 18)
                }
            }
        }
    }
}
