import SwiftUI

struct OnboardingView: View {
    @EnvironmentObject private var engine: SyncEngine
    @State private var manualMode = false
    @State private var serverURL = ""
    @State private var pairingCode = ""
    @State private var busy = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text("步骤 \(engine.onboardingStep) / 3")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)

                    if engine.onboardingStep == 1 {
                        stepOneConnect
                    } else if engine.onboardingStep == 2 {
                        stepTwoCategories
                    } else {
                        stepThreeNotifications
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 28)
            }
            .background(Color(.systemGroupedBackground))
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom) {
                if engine.onboardingStep == 2 {
                    VStack(spacing: 0) {
                        Divider()
                        Button {
                            Task { await requestHealthAuthorization() }
                        } label: {
                            HStack(spacing: 8) {
                                if busy {
                                    ProgressView().tint(Color(.systemBackground))
                                    Text("正在请求授权…")
                                } else {
                                    Text(engine.enabledHealthCategories.isEmpty ? "继续设置通知" : "授权健康数据并继续")
                                }
                            }
                        }
                        .disabled(busy || engine.enabledCategories.isEmpty)
                        .buttonStyle(PrimaryWideButtonStyle())
                        .padding(.horizontal, 16)
                        .padding(.top, 10)
                        .padding(.bottom, 10)
                    }
                    .background(Color(.systemGroupedBackground))
                }
            }
        }
    }

    @ViewBuilder
    private var stepOneConnect: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("连接服务器")
                .font(.title2.weight(.semibold))
            Text("扫描网页控制台「设备与同步」中的配对二维码。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }

        if let errorMessage {
            errorText(errorMessage)
        }

        if !manualMode {
            QRScannerCardView { scanned in
                handleScanned(scanned)
            }
            .frame(height: 236)

            Button("手动输入地址与配对码") {
                manualMode = true
                errorMessage = nil
            }
            .buttonStyle(SecondaryWideButtonStyle())
        } else {
            PanelCard {
                HStack(spacing: 12) {
                    Text("服务器")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(width: 56, alignment: .leading)
                    TextField("https://healthlens.example.com", text: $serverURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .font(.subheadline)
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 46)

                Divider().padding(.leading, 16)

                HStack(spacing: 12) {
                    Text("配对码")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(width: 56, alignment: .leading)
                    TextField("XXXX-XXXX", text: $pairingCode)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .font(.system(.subheadline, design: .monospaced).weight(.medium))
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 46)
            }

            VStack(spacing: 10) {
                Button {
                    Task { await submitManualPair() }
                } label: {
                    HStack(spacing: 8) {
                        if busy {
                            ProgressView().tint(Color(.systemBackground))
                            Text("正在连接…")
                        } else {
                            Text("连接并配对")
                        }
                    }
                }
                .disabled(
                    busy
                        || serverURL.trimmingCharacters(in: .whitespaces).isEmpty
                        || pairingCode.trimmingCharacters(in: .whitespaces).isEmpty
                )
                .buttonStyle(PrimaryWideButtonStyle())

                Button("返回扫码连接") {
                    manualMode = false
                    errorMessage = nil
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 40)
            }
        }
    }

    @ViewBuilder
    private var stepTwoCategories: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("选择同步指标")
                .font(.title2.weight(.semibold))
            Text("只上传你开启的健康分类，之后可随时增减。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }

        if let errorMessage {
            errorText(errorMessage)
        }

        VStack(alignment: .leading, spacing: 8) {
            SectionHeaderLabel(
                title: "健康分类",
                trailing: "已选 \(engine.enabledHealthCategories.count) / \(HealthCategory.healthKitCases.count)"
            )

            PanelCard {
                ForEach(Array(HealthCategory.healthKitCases.enumerated()), id: \.element.id) { idx, category in
                    let enabled = engine.enabledCategories.contains(category)
                    if idx > 0 {
                        Divider().padding(.leading, 16)
                    }
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(category.displayName)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                            Text(category.isSensitive ? "\(category.shortSummary) · 默认关闭" : category.shortSummary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 10)

                        Toggle("", isOn: Binding(
                            get: { enabled },
                            set: { engine.toggleCategory(category, enabled: $0) }
                        ))
                        .labelsHidden()
                        .tint(QuietPalette.toggleTint)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 11)
                }
            }
        }

        VStack(alignment: .leading, spacing: 8) {
            SectionHeaderLabel(title: "位置、日程、闹钟与生活上下文（可选）")

            PanelCard {
                ForEach(Array(HealthCategory.contextCases.enumerated()), id: \.element.id) { idx, category in
                    let enabled = engine.enabledCategories.contains(category)
                    if idx > 0 {
                        Divider().padding(.leading, 16)
                    }
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(category.displayName)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                            Text("\(category.shortSummary) · 默认关闭")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }

                        Spacer(minLength: 10)

                        Toggle("", isOn: Binding(
                            get: { enabled },
                            set: { engine.toggleCategory(category, enabled: $0) }
                        ))
                        .labelsHidden()
                        .tint(QuietPalette.toggleTint)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 11)
                }
            }
        }
    }

    @ViewBuilder
    private var stepThreeNotifications: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("开启解锁同步提醒")
                .font(.title2.weight(.semibold))
            Text("手机锁屏无法自动同步时，允许已授权的 AI 应用发送提醒，点击即可同步最新数据。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineSpacing(2)
        }

        VStack(alignment: .leading, spacing: 8) {
            SectionHeaderLabel(title: "通知示例")

            PanelCard {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("健康透镜")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("现在")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    Text("Nova 请求刷新你的健康数据")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .padding(.top, 2)
                    Text("上次同步于 3 小时前，点击解锁并同步最新数据。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(14)
            }
        }

        VStack(spacing: 10) {
            Button("开启通知并开始同步") {
                Task { await engine.completeOnboarding(enableNotifications: true) }
            }
            .buttonStyle(PrimaryWideButtonStyle())

            Button("暂不开启") {
                Task { await engine.completeOnboarding(enableNotifications: false) }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, minHeight: 40)
        }
        .padding(.top, 6)
    }

    private func errorText(_ message: String) -> some View {
        Text(message)
            .font(.footnote)
            .foregroundStyle(QuietPalette.destructive)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                QuietPalette.destructive.opacity(0.08),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
    }

    private func handleScanned(_ raw: String) {
        guard let parsed = PairingLinkParser.parse(qrOrText: raw) else {
            errorMessage = "未识别到有效的健康透镜配对二维码"
            return
        }
        serverURL = parsed.serverURL
        pairingCode = parsed.code
        Task { await submitManualPair() }
    }

    private func submitManualPair() async {
        busy = true
        errorMessage = nil
        defer { busy = false }
        do {
            try await engine.pair(serverURL: serverURL, code: pairingCode)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func requestHealthAuthorization() async {
        busy = true
        errorMessage = nil
        defer { busy = false }
        do {
            #if targetEnvironment(simulator)
            try await engine.authorizeHealthKit(
                includeSimulatorWrite: true,
                promptPerObject: engine.enabledCategories.contains(.medications)
            )
            #else
            try await engine.authorizeHealthKit(
                includeSimulatorWrite: false,
                promptPerObject: engine.enabledCategories.contains(.medications)
            )
            #endif
            engine.onboardingStep = 3
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
