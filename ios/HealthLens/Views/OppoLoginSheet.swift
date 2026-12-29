import SwiftUI

struct OppoLoginSheet: View {
    @Environment(\.dismiss) private var dismiss
    let onConnected: (WearableSourceStatusPayload) async -> Void

    @State private var authSession = OppoAuthSession()
    @State private var phone: String = ""
    @State private var smsCode: String = ""
    @State private var secondaryInput: String = ""
    @State private var codeSent = false
    @State private var secondaryMethod: OppoSecondaryMethod?
    @State private var isBusy = false
    @State private var cooldownSec = 0
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("连接 OPPO 健康")
                            .font(.title3.weight(.semibold))
                        Text("通过手机短信验证登录 OPPO 账号，将手表健康数据同步写入系统「健康」并标注第三方来源。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineSpacing(2)
                    }

                    if let errorMessage {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(QuietPalette.destructive)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                QuietPalette.destructive.opacity(0.10),
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                            )
                    }

                    if let secondaryMethod {
                        secondaryStepView(method: secondaryMethod)
                    } else {
                        phoneSmsStepView
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 20)
            }
            .background(Color(.systemGroupedBackground))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                        .disabled(isBusy)
                }
            }
        }
        .task(id: cooldownSec) {
            guard cooldownSec > 0 else { return }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            if cooldownSec > 0 { cooldownSec -= 1 }
        }
    }

    private var phoneSmsStepView: some View {
        VStack(alignment: .leading, spacing: 14) {
            PanelCard {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 10) {
                        Text("+86")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                        TextField("输入 OPPO 账号手机号", text: $phone)
                            .keyboardType(.phonePad)
                            .textContentType(.telephoneNumber)
                            .font(.subheadline.monospacedDigit())
                            .disabled(isBusy)
                    }
                    .padding(.horizontal, 16)
                    .frame(minHeight: 46)

                    Divider().padding(.leading, 16)

                    HStack(spacing: 10) {
                        TextField("输入短信验证码", text: $smsCode)
                            .keyboardType(.numberPad)
                            .textContentType(.oneTimeCode)
                            .font(.subheadline.monospacedDigit())
                            .disabled(isBusy)
                        Button(cooldownSec > 0 ? "\(cooldownSec)s 后重发" : (codeSent ? "重新发送" : "发送验证码")) {
                            Task { await sendCode() }
                        }
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(canSendCode ? .primary : .secondary)
                        .disabled(!canSendCode)
                    }
                    .padding(.horizontal, 16)
                    .frame(minHeight: 46)
                }
            }

            Button {
                Task { await verifySmsCode() }
            } label: {
                if isBusy {
                    ProgressView()
                        .tint(Color(.systemBackground))
                } else {
                    Text("验证并连接 OPPO 健康")
                }
            }
            .buttonStyle(PrimaryWideButtonStyle())
            .disabled(isBusy || !codeSent || smsCode.trimmingCharacters(in: .whitespacesAndNewlines).count < 4)

            SectionFooterLabel(text: "登录凭证仅加密保存在本机钥匙串中，不上传到你的服务器。")
        }
    }

    private func secondaryStepView(method: OppoSecondaryMethod) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionHeaderLabel(title: "安全验证 · \(method.title)")

            PanelCard {
                Group {
                    if method == .password {
                        SecureField(method.prompt, text: $secondaryInput)
                            .textContentType(.password)
                    } else {
                        TextField(method.prompt, text: $secondaryInput)
                            .autocapitalization(.allCharacters)
                            .autocorrectionDisabled()
                    }
                }
                .font(.subheadline)
                .disabled(isBusy)
                .padding(.horizontal, 16)
                .frame(minHeight: 46)
            }

            Button {
                Task { await submitSecondary() }
            } label: {
                if isBusy {
                    ProgressView()
                        .tint(Color(.systemBackground))
                } else {
                    Text("完成验证并连接")
                }
            }
            .buttonStyle(PrimaryWideButtonStyle())
            .disabled(isBusy || secondaryInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            Button("返回重新验证短信") {
                secondaryMethod = nil
                secondaryInput = ""
                errorMessage = nil
                authSession = OppoAuthSession()
                codeSent = false
                smsCode = ""
            }
            .buttonStyle(SecondaryWideButtonStyle())
            .disabled(isBusy)
        }
    }

    private var canSendCode: Bool {
        !isBusy && cooldownSec == 0 && phone.filter(\.isNumber).count >= 6
    }

    private func sendCode() async {
        errorMessage = nil
        isBusy = true
        defer { isBusy = false }
        do {
            try await authSession.sendVerificationCode(phone: phone)
            codeSent = true
            cooldownSec = 60
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func verifySmsCode() async {
        errorMessage = nil
        isBusy = true
        defer { isBusy = false }
        do {
            let outcome = try await authSession.verifyCode(smsCode)
            switch outcome {
            case .completed(let status):
                dismiss()
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    await onConnected(status)
                }
            case .needsSecondary(let method):
                secondaryMethod = method
                secondaryInput = ""
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func submitSecondary() async {
        errorMessage = nil
        isBusy = true
        defer { isBusy = false }
        do {
            let status = try await authSession.submitSecondaryVerification(secondaryInput)
            dismiss()
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 350_000_000)
                await onConnected(status)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
