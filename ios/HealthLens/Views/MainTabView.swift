import CoreLocation
import SwiftUI

struct MainTabView: View {
    @EnvironmentObject private var engine: SyncEngine

    var body: some View {
        TabView(selection: $engine.selectedTab) {
            SyncTabView()
                .tabItem {
                    Label("同步", systemImage: "arrow.triangle.2.circlepath")
                }
                .tag(MainTab.sync)

            MetricsTabView()
                .tabItem {
                    Label("指标", systemImage: "heart")
                }
                .tag(MainTab.metrics)

            SettingsTabView()
                .tabItem {
                    Label("设置", systemImage: "gearshape")
                }
                .tag(MainTab.settings)
        }
        .tint(.primary)
    }
}

private struct SyncTabView: View {
    @EnvironmentObject private var engine: SyncEngine

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    PanelCard {
                        VStack(alignment: .leading, spacing: 14) {
                            HStack(spacing: 8) {
                                Circle()
                                    .fill(engine.isSyncing ? QuietPalette.warning : QuietPalette.statusOnline)
                                    .frame(width: 6, height: 6)
                                Text(engine.isSyncing ? "正在同步…" : engine.serverHostLabel)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 8)
                                Text("已开启 \(engine.enabledCategories.count) / \(HealthCategory.allCases.count) 类")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }

                            Divider()

                            HStack(spacing: 0) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("上次同步")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Text(engine.lastSyncDisplayText)
                                        .font(.title3.weight(.semibold).monospacedDigit())
                                        .foregroundStyle(.primary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)

                                Divider()
                                    .frame(height: 36)

                                VStack(alignment: .leading, spacing: 4) {
                                    Text("今日上传")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Text("\(engine.todayUploadedCount) 条")
                                        .font(.title3.weight(.semibold).monospacedDigit())
                                        .foregroundStyle(.primary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.leading, 16)
                            }

                            Button {
                                Task { await engine.syncNow(sourceLabel: "手动立即同步") }
                            } label: {
                                HStack(spacing: 8) {
                                    if engine.isSyncing {
                                        ProgressView().tint(Color(.systemBackground))
                                        Text("正在同步…")
                                    } else {
                                        Text("立即同步")
                                    }
                                }
                            }
                            .disabled(engine.isSyncing)
                            .buttonStyle(PrimaryWideButtonStyle())
                        }
                        .padding(16)
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        SectionHeaderLabel(title: "历史数据")

                        PanelCard {
                            if engine.backfillDone {
                                HStack {
                                    Text(engine.historyCompletedSummaryText)
                                        .font(.subheadline)
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    Text("已同步")
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(14)
                            } else {
                                VStack(alignment: .leading, spacing: 10) {
                                    HStack {
                                        Text(engine.backfillStatusDetail ?? "正在同步全部历史数据")
                                            .font(.subheadline)
                                            .foregroundStyle(.primary)
                                        Spacer()
                                        Text("\(engine.backfillProgress)%")
                                            .font(.footnote.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    GeometryReader { geo in
                                        let ratio = max(0, min(1, CGFloat(engine.backfillProgress) / 100))
                                        ZStack(alignment: .leading) {
                                            RoundedRectangle(cornerRadius: 1.5)
                                                .fill(Color(.systemFill))
                                            RoundedRectangle(cornerRadius: 1.5)
                                                .fill(Color.primary)
                                                .frame(width: geo.size.width * ratio)
                                        }
                                    }
                                    .frame(height: 3)
                                }
                                .padding(14)
                            }
                        }

                        if !engine.backfillDone {
                            SectionFooterLabel(
                                text: engine.isSyncing
                                    ? "保持应用开启即可一次性同步全部历史记录，中途离开也会自动续传。"
                                    : "点击上方「立即同步」即可继续同步剩余历史记录。"
                            )
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        SectionHeaderLabel(title: "最近同步")

                        PanelCard {
                            if engine.syncLogs.isEmpty {
                                Text("暂无同步记录")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .padding(16)
                            } else {
                                ForEach(Array(engine.syncLogs.prefix(8).enumerated()), id: \.element.id) { idx, log in
                                    if idx > 0 {
                                        Divider().padding(.leading, 16)
                                    }
                                    HStack(alignment: .top, spacing: 12) {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(log.source)
                                                .font(.subheadline)
                                                .foregroundStyle(.primary)
                                            Text(log.detail)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(2)
                                        }
                                        Spacer(minLength: 8)
                                        VStack(alignment: .trailing, spacing: 2) {
                                            Text(log.timestamp, format: .dateTime.hour().minute())
                                                .font(.caption.monospacedDigit())
                                                .foregroundStyle(.secondary)
                                            if !log.ok {
                                                Text(log.status)
                                                    .font(.caption2.weight(.medium))
                                                    .foregroundStyle(QuietPalette.warning)
                                            }
                                        }
                                        .fixedSize()
                                    }
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 11)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 32)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("同步")
            .refreshable {
                await engine.checkPendingRemoteRequests()
                await engine.syncNow(sourceLabel: "下拉立即同步")
            }
        }
    }
}

private struct MetricsTabView: View {
    @EnvironmentObject private var engine: SyncEngine
    @State private var expandedCategory: HealthCategory? = .heart
    @State private var showAddFenceSheet = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    VStack(alignment: .leading, spacing: 8) {
                        SectionHeaderLabel(
                            title: "健康分类",
                            trailing: "已开启 \(engine.enabledHealthCategories.count) / \(HealthCategory.healthCases.count)"
                        )

                        PanelCard {
                            ForEach(Array(HealthCategory.healthCases.enumerated()), id: \.element.id) { idx, category in
                                let enabled = engine.enabledCategories.contains(category)
                                let expanded = expandedCategory == category

                                if idx > 0 {
                                    Divider().padding(.leading, 16)
                                }

                                VStack(alignment: .leading, spacing: 0) {
                                    HStack(spacing: 12) {
                                        Button {
                                            withAnimation(.easeOut(duration: 0.18)) {
                                                expandedCategory = expanded ? nil : category
                                            }
                                        } label: {
                                            VStack(alignment: .leading, spacing: 2) {
                                                HStack(spacing: 5) {
                                                    Text(category.displayName)
                                                        .font(.subheadline.weight(.medium))
                                                        .foregroundStyle(.primary)
                                                    Image(systemName: "chevron.right")
                                                        .font(.system(size: 10, weight: .semibold))
                                                        .foregroundStyle(.tertiary)
                                                        .rotationEffect(.degrees(expanded ? 90 : 0))
                                                }
                                                Text(syncSubtitle(for: category, enabled: enabled))
                                                    .font(.caption)
                                                    .foregroundStyle(enabled ? .secondary : .tertiary)
                                            }
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)

                                        Toggle("", isOn: Binding(
                                            get: { enabled },
                                            set: { engine.toggleCategory(category, enabled: $0) }
                                        ))
                                        .labelsHidden()
                                        .tint(QuietPalette.toggleTint)
                                    }
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 11)

                                    if expanded {
                                        Text(category.itemLabels.joined(separator: " · "))
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineSpacing(4)
                                            .padding(.horizontal, 16)
                                            .padding(.bottom, 12)
                                    }
                                }
                            }
                        }

                        SectionFooterLabel(text: "点击分类查看包含的健康指标，新开启的分类会自动同步全部历史记录。")
                    }

                    locationSection
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 32)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("指标")
            .sheet(isPresented: $showAddFenceSheet) {
                AddLocationFenceSheet()
                    .environmentObject(engine)
            }
        }
    }

    @ViewBuilder
    private var locationSection: some View {
        let locEnabled = engine.enabledCategories.contains(.location)

        VStack(alignment: .leading, spacing: 8) {
            SectionHeaderLabel(title: "位置与停留")

            PanelCard {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(HealthCategory.location.displayName)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                        Text(locationSubtitle(enabled: locEnabled))
                            .font(.caption)
                            .foregroundStyle(locEnabled ? .secondary : .tertiary)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 10)
                    Toggle("", isOn: Binding(
                        get: { locEnabled },
                        set: { engine.toggleCategory(.location, enabled: $0) }
                    ))
                    .labelsHidden()
                    .tint(QuietPalette.toggleTint)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 11)

                if locEnabled {
                    if engine.locationAuthStatus != .authorizedAlways {
                        Divider().padding(.leading, 16)
                        Button {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        } label: {
                            HStack {
                                Text(engine.locationAuthStatus == .denied || engine.locationAuthStatus == .restricted ? "前往系统设置开启定位" : "前往系统设置开启始终定位")
                                    .font(.subheadline)
                                    .foregroundStyle(QuietPalette.warning)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 16)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }

                    Divider().padding(.leading, 16)

                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("保留近期停留点")
                                .font(.subheadline)
                                .foregroundStyle(.primary)
                            Text("最多保留最近 10 条停留摘要，关闭时只存最新位置")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 10)
                        Toggle("", isOn: Binding(
                            get: { engine.recordBriefVisits },
                            set: { engine.setRecordBriefVisits($0) }
                        ))
                        .labelsHidden()
                        .tint(QuietPalette.toggleTint)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 11)

                    Divider().padding(.leading, 16)

                    Button {
                        Task { await engine.refreshLocationManually() }
                    } label: {
                        HStack {
                            Text("立即刷新当前位置")
                                .font(.subheadline)
                                .foregroundStyle(.primary)
                            Spacer()
                            if let summary = engine.lastLocationSummary {
                                Text(summary)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .padding(.horizontal, 16)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }

            if locEnabled {
                PanelCard {
                    ForEach(Array(engine.locationFences.enumerated()), id: \.element.id) { idx, fence in
                        if idx > 0 {
                            Divider().padding(.leading, 16)
                        }
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(fence.label)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                Text("半径 \(Int(fence.radiusMeters)) 米")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("移除") {
                                engine.removeLocationFence(id: fence.id)
                            }
                            .font(.caption.weight(.medium))
                            .foregroundStyle(QuietPalette.destructive)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                    }

                    if !engine.locationFences.isEmpty {
                        Divider().padding(.leading, 16)
                    }

                    Button {
                        showAddFenceSheet = true
                    } label: {
                        HStack {
                            Text("添加常用地点围栏")
                                .font(.subheadline)
                                .foregroundStyle(.primary)
                            Spacer()
                            Text("\(engine.locationFences.count) / 20")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 16)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .disabled(engine.locationFences.count >= 20)
                    .buttonStyle(.plain)
                }
            }

            SectionFooterLabel(text: "低功耗后台上报仅保存最新位置与可选停留摘要，不会开启持续 GPS 追踪。")
        }
    }

    private func locationSubtitle(enabled: Bool) -> String {
        guard enabled else { return "未开启" }
        if engine.locationAuthStatus == .denied || engine.locationAuthStatus == .restricted {
            return "定位权限已关闭"
        }
        if let summary = engine.lastLocationSummary {
            return "\(summary) · \(syncSubtitle(for: .location, enabled: true))"
        }
        return engine.locationManager.statusDescription
    }

    private func syncSubtitle(for category: HealthCategory, enabled: Bool) -> String {
        guard enabled else { return "未开启" }
        guard let ts = engine.categoryLastSync[category.rawValue] else { return "等待同步" }
        let mins = max(0, Int(Date().timeIntervalSince(ts) / 60))
        if mins < 1 { return "上次同步：刚刚" }
        if mins < 60 { return "上次同步：\(mins) 分钟前" }
        return "上次同步：\(mins / 60) 小时前"
    }
}

private struct AddLocationFenceSheet: View {
    @EnvironmentObject private var engine: SyncEngine
    @Environment(\.dismiss) private var dismiss

    @State private var label = ""
    @State private var radiusMeters: Double = 200
    @State private var manualCoords = false
    @State private var latText = ""
    @State private var lonText = ""
    @State private var busy = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let errorMessage {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(QuietPalette.destructive)
                    }

                    PanelCard {
                        HStack(spacing: 12) {
                            Text("地点名称")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .frame(width: 64, alignment: .leading)
                            TextField("例如：家、公司", text: $label)
                                .font(.subheadline)
                        }
                        .padding(.horizontal, 16)
                        .frame(minHeight: 46)

                        Divider().padding(.leading, 16)

                        HStack(spacing: 8) {
                            ForEach(["家", "公司", "健身房"], id: \.self) { preset in
                                Button(preset) {
                                    label = preset
                                }
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            }
                            Spacer()
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)

                        Divider().padding(.leading, 16)

                        HStack(spacing: 12) {
                            Text("围栏半径")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .frame(width: 64, alignment: .leading)
                            Picker("围栏半径", selection: $radiusMeters) {
                                Text("100 米").tag(100.0)
                                Text("200 米").tag(200.0)
                                Text("500 米").tag(500.0)
                            }
                            .pickerStyle(.segmented)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                    }

                    Button {
                        Task { await saveWithCurrentLocation() }
                    } label: {
                        HStack(spacing: 8) {
                            if busy {
                                ProgressView().tint(Color(.systemBackground))
                                Text("正在定位…")
                            } else {
                                Text("使用当前位置保存")
                            }
                        }
                    }
                    .disabled(busy || label.trimmingCharacters(in: .whitespaces).isEmpty)
                    .buttonStyle(PrimaryWideButtonStyle())

                    Button(manualCoords ? "收起手动坐标" : "手动输入经纬度") {
                        manualCoords.toggle()
                        errorMessage = nil
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                    if manualCoords {
                        PanelCard {
                            HStack(spacing: 12) {
                                Text("纬度")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .frame(width: 48, alignment: .leading)
                                TextField("31.2304", text: $latText)
                                    .keyboardType(.numbersAndPunctuation)
                                    .font(.subheadline.monospacedDigit())
                            }
                            .padding(.horizontal, 16)
                            .frame(minHeight: 44)

                            Divider().padding(.leading, 16)

                            HStack(spacing: 12) {
                                Text("经度")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .frame(width: 48, alignment: .leading)
                                TextField("121.4737", text: $lonText)
                                    .keyboardType(.numbersAndPunctuation)
                                    .font(.subheadline.monospacedDigit())
                            }
                            .padding(.horizontal, 16)
                            .frame(minHeight: 44)
                        }

                        Button("保存手动坐标围栏") {
                            saveWithManualCoords()
                        }
                        .disabled(label.trimmingCharacters(in: .whitespaces).isEmpty)
                        .buttonStyle(SecondaryWideButtonStyle())
                    }
                }
                .padding(16)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("添加常用地点")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }

    private func saveWithCurrentLocation() async {
        busy = true
        errorMessage = nil
        defer { busy = false }
        do {
            try await engine.addCurrentLocationFence(label: label, radiusMeters: radiusMeters)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func saveWithManualCoords() {
        guard let lat = Double(latText.trimmingCharacters(in: .whitespaces)),
              let lon = Double(lonText.trimmingCharacters(in: .whitespaces)),
              (-90.0...90.0).contains(lat),
              (-180.0...180.0).contains(lon) else {
            errorMessage = "请输入有效的纬度（-90~90）和经度（-180~180）"
            return
        }
        engine.addLocationFence(label: label, latitude: lat, longitude: lon, radiusMeters: radiusMeters)
        dismiss()
    }
}

private struct SettingsTabView: View {
    @EnvironmentObject private var engine: SyncEngine
    @State private var showRenameAlert = false
    @State private var draftName = ""
    @State private var showDisconnectSheet = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    VStack(alignment: .leading, spacing: 8) {
                        SectionHeaderLabel(title: "连接与通知")

                        PanelCard {
                            HStack(spacing: 12) {
                                Text("服务器")
                                    .font(.subheadline)
                                    .foregroundStyle(.primary)
                                Spacer(minLength: 10)
                                Text(engine.serverHostLabel)
                                    .font(.footnote.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            .padding(.horizontal, 16)
                            .frame(minHeight: 46)

                            Divider().padding(.leading, 16)

                            Button {
                                draftName = engine.deviceName
                                showRenameAlert = true
                            } label: {
                                HStack(spacing: 8) {
                                    Text("设备名称")
                                        .font(.subheadline)
                                        .foregroundStyle(.primary)
                                    Spacer(minLength: 10)
                                    Text(engine.deviceName)
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(.horizontal, 16)
                                .frame(minHeight: 46)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            Divider().padding(.leading, 16)

                            HStack(spacing: 12) {
                                Text("远程唤醒与通知")
                                    .font(.subheadline)
                                    .foregroundStyle(.primary)
                                Spacer(minLength: 10)
                                Text(pushStatusText)
                                    .font(.footnote)
                                    .foregroundStyle(
                                        engine.pushChannelState == .denied
                                            ? QuietPalette.warning
                                            : .secondary
                                    )
                            }
                            .padding(.horizontal, 16)
                            .frame(minHeight: 46)

                            if engine.pushChannelState == .denied {
                                Divider().padding(.leading, 16)
                                Button {
                                    if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                                        UIApplication.shared.open(url)
                                    }
                                } label: {
                                    HStack {
                                        Text("前往系统设置开启通知")
                                            .font(.subheadline)
                                            .foregroundStyle(.primary)
                                        Spacer()
                                        Image(systemName: "chevron.right")
                                            .font(.system(size: 11, weight: .semibold))
                                            .foregroundStyle(.tertiary)
                                    }
                                    .padding(.horizontal, 16)
                                    .frame(minHeight: 46)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }

                        SectionFooterLabel(text: pushDescription)
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        SectionHeaderLabel(title: "数据与设备")

                        PanelCard {
                            Button {
                                Task { await engine.reconcileLast30Days() }
                            } label: {
                                HStack {
                                    Text(engine.isSyncing ? "正在核对近 30 天数据…" : "重新核对近 30 天数据")
                                        .font(.subheadline)
                                        .foregroundStyle(engine.isSyncing ? .secondary : .primary)
                                    Spacer()
                                    if engine.isSyncing {
                                        ProgressView()
                                    }
                                }
                                .padding(.horizontal, 16)
                                .frame(minHeight: 46)
                                .contentShape(Rectangle())
                            }
                            .disabled(engine.isSyncing)
                            .buttonStyle(.plain)

                            Divider().padding(.leading, 16)

                            Button {
                                showDisconnectSheet = true
                            } label: {
                                HStack {
                                    Text("断开设备配对")
                                        .font(.subheadline)
                                        .foregroundStyle(QuietPalette.destructive)
                                    Spacer()
                                }
                                .padding(.horizontal, 16)
                                .frame(minHeight: 46)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }

                        SectionFooterLabel(text: "重新核对会比对近 30 天记录，并清理已在系统「健康」中删除的数据。")
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 32)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("设置")
            .alert("修改设备名称", isPresented: $showRenameAlert) {
                TextField("设备名称", text: $draftName)
                Button("取消", role: .cancel) {}
                Button("保存名称") {
                    Task { await engine.renameDevice(draftName) }
                }
            }
            .confirmationDialog(
                "断开后这台 iPhone 将停止上传健康数据，服务器上的已有数据会保留。",
                isPresented: $showDisconnectSheet,
                titleVisibility: .visible
            ) {
                Button("断开设备配对", role: .destructive) {
                    Task { await engine.disconnect() }
                }
                Button("取消", role: .cancel) {}
            }
        }
    }

    private var pushStatusText: String {
        switch engine.pushChannelState {
        case .ready: return "已就绪"
        case .denied: return "通知已关闭"
        case .unsupported: return "仅本地同步"
        }
    }

    private var pushDescription: String {
        switch engine.pushChannelState {
        case .ready:
            return "后台自动同步与锁屏解锁提醒均已就绪。"
        case .denied:
            return "通知已在系统设置中关闭，锁屏无法同步时将收不到解锁提醒。"
        case .unsupported:
            return "当前环境不支持远程唤醒，打开 App 或手机解锁后台刷新时仍会自动同步。"
        }
    }
}
