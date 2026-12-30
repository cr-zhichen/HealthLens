import CoreLocation
import SwiftUI
import UIKit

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
                                Text(engine.isSyncing ? (engine.wearableSyncProgress?.phaseTitle ?? "正在同步…") : engine.serverHostLabel)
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

                            if let prog = engine.wearableSyncProgress {
                                Divider().padding(.leading, 14)
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack(spacing: 8) {
                                        Text(prog.phaseTitle)
                                            .font(.footnote.weight(.medium))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Spacer(minLength: 8)
                                        Text("\(Int((prog.fractionCompleted * 100).rounded()))%")
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    GeometryReader { geo in
                                        let ratio = max(0, min(1, CGFloat(prog.fractionCompleted)))
                                        ZStack(alignment: .leading) {
                                            RoundedRectangle(cornerRadius: 1.5)
                                                .fill(Color(.systemFill))
                                            RoundedRectangle(cornerRadius: 1.5)
                                                .fill(QuietPalette.statusOnline)
                                                .frame(width: geo.size.width * ratio)
                                        }
                                    }
                                    .frame(height: 3)
                                    Text("已从 \(prog.sourceName) 拉取 \(prog.fetchedSoFar) 条 · 已写入系统「健康」 \(prog.writtenSoFar) 条")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                .padding(14)
                            } else if let report = engine.oppoSyncReport {
                                Divider().padding(.leading, 14)
                                Button {
                                    engine.selectedTab = .settings
                                } label: {
                                    HStack(spacing: 10) {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text("\(report.sourceName)历史数据")
                                                .font(.subheadline)
                                                .foregroundStyle(.primary)
                                            Text(wearableHistoryLine(report))
                                                .font(.caption.monospacedDigit())
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                        Spacer(minLength: 8)
                                        if !engine.deniedWearableWriteLabels.isEmpty {
                                            Text("缺少写权限")
                                                .font(.caption.weight(.medium))
                                                .foregroundStyle(QuietPalette.warning)
                                        } else if report.historyComplete {
                                            Text("已同步")
                                                .font(.footnote)
                                                .foregroundStyle(.secondary)
                                        } else {
                                            Text("待续传")
                                                .font(.caption.weight(.medium))
                                                .foregroundStyle(QuietPalette.warning)
                                        }
                                        Image(systemName: "chevron.right")
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(.tertiary)
                                    }
                                    .padding(14)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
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
                                                .lineLimit(3)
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

    private func wearableHistoryLine(_ report: WearableSyncReport) -> String {
        let span: String
        if let e = report.earliestDate, let l = report.latestDate {
            span = e == l ? e : "\(e) 至 \(l)"
        } else {
            span = "暂无历史记录"
        }
        return "\(span) · 已写入 \(report.totalWrittenToHealthKit) 条"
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
                            trailing: "已开启 \(engine.enabledHealthCategories.count) / \(HealthCategory.healthKitCases.count)"
                        )

                        PanelCard {
                            ForEach(Array(HealthCategory.healthKitCases.enumerated()), id: \.element.id) { idx, category in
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
                                        VStack(alignment: .leading, spacing: 10) {
                                            Text(category.itemLabels.joined(separator: " · "))
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineSpacing(4)

                                            if category == .activity && enabled {
                                                Divider()
                                                HStack(spacing: 12) {
                                                    VStack(alignment: .leading, spacing: 2) {
                                                        Text("实时动作与锁屏步数")
                                                            .font(.footnote.weight(.medium))
                                                            .foregroundStyle(.primary)
                                                        Text("识别久坐与乘车状态，并在锁屏后台刷新今日步数")
                                                            .font(.caption2)
                                                            .foregroundStyle(.secondary)
                                                    }
                                                    Spacer(minLength: 8)
                                                    Toggle("", isOn: Binding(
                                                        get: { engine.motionTrackingEnabled },
                                                        set: { engine.setMotionTrackingEnabled($0) }
                                                    ))
                                                    .labelsHidden()
                                                    .tint(QuietPalette.toggleTint)
                                                }
                                            }

                                            if category == .workouts && enabled {
                                                Divider()
                                                HStack(spacing: 12) {
                                                    VStack(alignment: .leading, spacing: 2) {
                                                        Text("同步户外运动路线轨迹")
                                                            .font(.footnote.weight(.medium))
                                                            .foregroundStyle(.primary)
                                                        Text("上传每公里分段配速与运动路线供复盘")
                                                            .font(.caption2)
                                                            .foregroundStyle(.secondary)
                                                    }
                                                    Spacer(minLength: 8)
                                                    Toggle("", isOn: Binding(
                                                        get: { engine.syncWorkoutRoutes },
                                                        set: { engine.setSyncWorkoutRoutes($0) }
                                                    ))
                                                    .labelsHidden()
                                                    .tint(QuietPalette.toggleTint)
                                                }
                                            }

                                            if category == .medications && enabled {
                                                Divider()
                                                Button {
                                                    Task { await engine.requestMedicationPermissions() }
                                                } label: {
                                                    HStack {
                                                        Text("选择允许同步的药物")
                                                            .font(.footnote.weight(.medium))
                                                            .foregroundStyle(.primary)
                                                        Spacer()
                                                        Image(systemName: "chevron.right")
                                                            .font(.system(size: 10, weight: .semibold))
                                                            .foregroundStyle(.tertiary)
                                                    }
                                                    .contentShape(Rectangle())
                                                }
                                                .buttonStyle(.plain)
                                            }
                                        }
                                        .padding(.horizontal, 16)
                                        .padding(.bottom, 12)
                                    }
                                }
                            }
                        }

                        SectionFooterLabel(text: "点击分类查看包含的健康指标，新开启的分类会自动同步全部历史记录。")
                    }

                    locationSection
                    scheduleSection
                    alarmsSection
                    signalsSection
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 32)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("指标")
            .sheet(isPresented: $showAddFenceSheet) {
                LocationFencePickerSheet()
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

    @ViewBuilder
    private var scheduleSection: some View {
        let enabled = engine.enabledCategories.contains(.schedule)

        VStack(alignment: .leading, spacing: 8) {
            SectionHeaderLabel(title: "日历与提醒事项")

            PanelCard {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(HealthCategory.schedule.displayName)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                        Text(enabled ? engine.scheduleManager.statusDescription : "未开启")
                            .font(.caption)
                            .foregroundStyle(enabled ? .secondary : .tertiary)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 10)
                    Toggle("", isOn: Binding(
                        get: { enabled },
                        set: { engine.toggleCategory(.schedule, enabled: $0) }
                    ))
                    .labelsHidden()
                    .tint(QuietPalette.toggleTint)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 11)

                if enabled {
                    if !engine.scheduleManager.isAnyAuthorized {
                        Divider().padding(.leading, 16)
                        Button {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        } label: {
                            HStack {
                                Text("前往系统设置开启日历与提醒事项权限")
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
                    } else {
                        Divider().padding(.leading, 16)
                        Button {
                            Task { await engine.syncScheduleManually() }
                        } label: {
                            HStack {
                                Text("立即同步日程与待办")
                                    .font(.subheadline)
                                    .foregroundStyle(.primary)
                                Spacer()
                                Text(syncSubtitle(for: .schedule, enabled: true))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 16)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if !engine.availableCalendars.isEmpty {
                            Divider().padding(.leading, 16)
                            ForEach(Array(engine.availableCalendars.prefix(8).enumerated()), id: \.element.id) { idx, cal in
                                if idx > 0 {
                                    Divider().padding(.leading, 16)
                                }
                                let isSelected = engine.selectedCalendarIds.isEmpty || engine.selectedCalendarIds.contains(cal.id)
                                Button {
                                    engine.toggleCalendarSelection(cal.id)
                                } label: {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(cal.title)
                                                .font(.footnote)
                                                .foregroundStyle(.primary)
                                            Text(cal.sourceTitle)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        Image(systemName: isSelected ? "checkmark" : "circle")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(isSelected ? QuietPalette.statusOnline : .secondary)
                                    }
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 9)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }

            SectionFooterLabel(text: "同步前后 14 天日程与未完成待办，并支持已授权 AI 应用写入系统日历与提醒。")
        }
    }

    @ViewBuilder
    private var alarmsSection: some View {
        let enabled = engine.enabledCategories.contains(.alarms)

        VStack(alignment: .leading, spacing: 8) {
            SectionHeaderLabel(title: "系统闹钟与倒计时")

            PanelCard {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(HealthCategory.alarms.displayName)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                        Text(enabled ? engine.alarmManager.statusDescription : "未开启")
                            .font(.caption)
                            .foregroundStyle(enabled ? .secondary : .tertiary)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 10)
                    Toggle("", isOn: Binding(
                        get: { enabled },
                        set: { engine.toggleCategory(.alarms, enabled: $0) }
                    ))
                    .labelsHidden()
                    .tint(QuietPalette.toggleTint)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 11)

                if enabled && !engine.activeAlarms.isEmpty {
                    ForEach(engine.activeAlarms) { alarm in
                        Divider().padding(.leading, 16)
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(alarm.title)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                Text(alarmSummaryText(alarm))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("取消闹钟") {
                                Task { await engine.cancelActiveAlarm(id: alarm.id) }
                            }
                            .font(.caption.weight(.medium))
                            .foregroundStyle(QuietPalette.destructive)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                    }
                }
            }

            SectionFooterLabel(text: "创建可穿透静音与专注模式的系统闹钟，仅管理健康透镜创建的闹钟。")
        }
    }

    @ViewBuilder
    private var signalsSection: some View {
        let enabled = engine.enabledCategories.contains(.signals)

        VStack(alignment: .leading, spacing: 8) {
            SectionHeaderLabel(title: "场景信号与随手记")

            PanelCard {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(HealthCategory.signals.displayName)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                        Text(enabled ? "可在系统「快捷指令」自动化与 Siri 中上报状态" : "未开启")
                            .font(.caption)
                            .foregroundStyle(enabled ? .secondary : .tertiary)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 10)
                    Toggle("", isOn: Binding(
                        get: { enabled },
                        set: { engine.toggleCategory(.signals, enabled: $0) }
                    ))
                    .labelsHidden()
                    .tint(QuietPalette.toggleTint)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 11)

                if enabled {
                    ForEach(engine.recentSignals.prefix(5)) { sig in
                        Divider().padding(.leading, 16)
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(sig.title)
                                    .font(.footnote.weight(.medium))
                                    .foregroundStyle(.primary)
                                if let val = sig.valueText, !val.isEmpty {
                                    Text(val)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Text(Date(timeIntervalSince1970: Double(sig.recordedAt) / 1000.0), format: .dateTime.month().day().hour().minute())
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                    }

                    if !engine.recentSignals.isEmpty {
                        Divider().padding(.leading, 16)
                        Button {
                            Task { await engine.clearContextSignals() }
                        } label: {
                            HStack {
                                Text("清空信号记录")
                                    .font(.subheadline)
                                    .foregroundStyle(QuietPalette.destructive)
                                Spacer()
                            }
                            .padding(.horizontal, 16)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            SectionFooterLabel(text: "在「快捷指令」中搜索健康透镜即可配置起床闹钟、专注模式或操作按钮随手记。")
        }
    }

    private func alarmSummaryText(_ alarm: DeviceAlarmPayload) -> String {
        if alarm.kind == "fixed", let ms = alarm.fixedAt {
            let dt = Date(timeIntervalSince1970: Double(ms) / 1000.0)
            return dt.formatted(date: .abbreviated, time: .shortened)
        }
        if alarm.kind == "relative", let h = alarm.hour, let m = alarm.minute {
            return String(format: "%02d:%02d", h, m)
        }
        if let dur = alarm.durationSec {
            return "倒计时 \(max(1, dur / 60)) 分钟"
        }
        switch alarm.state {
        case "countdown": return "倒计时中"
        case "paused": return "已暂停"
        case "alerting": return "响铃中"
        default: return "已设定"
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

private struct SettingsTabView: View {
    @EnvironmentObject private var engine: SyncEngine
    @State private var showRenameAlert = false
    @State private var draftName = ""
    @State private var showDisconnectSheet = false
    @State private var showOppoLoginSheet = false
    @State private var showDisconnectOppoSheet = false
    @State private var showOppoDebugSheet = false
    @State private var showResyncHistoryConfirm = false
    @State private var showWearableBreakdown = true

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

                    wearableSourcesSection

                    VStack(alignment: .leading, spacing: 8) {
                        SectionHeaderLabel(title: "数据与设备")

                        PanelCard {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("附带设备运行状态")
                                        .font(.subheadline)
                                        .foregroundStyle(.primary)
                                    Text("同步时附带时区偏移、充电与低电量状态")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 10)
                                Toggle("", isOn: Binding(
                                    get: { engine.shareDeviceRuntime },
                                    set: { engine.setShareDeviceRuntime($0) }
                                ))
                                .labelsHidden()
                                .tint(QuietPalette.toggleTint)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 11)

                            Divider().padding(.leading, 16)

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
            .confirmationDialog(
                "断开后将停止从 OPPO 健康同步数据，已写入系统「健康」与服务器的记录会保留。",
                isPresented: $showDisconnectOppoSheet,
                titleVisibility: .visible
            ) {
                Button("断开连接", role: .destructive) {
                    Task { await engine.disconnectWearable(providerId: WearableProviderDescriptor.oppo.id) }
                }
                Button("取消", role: .cancel) {}
            }
            .confirmationDialog(
                "将从 OPPO 健康重新拉取全部历史记录并补齐写入系统「健康」，已有记录不会重复。",
                isPresented: $showResyncHistoryConfirm,
                titleVisibility: .visible
            ) {
                Button("重新同步全部历史") {
                    Task { await engine.resyncWearableFullHistory() }
                }
                Button("取消", role: .cancel) {}
            }
            .sheet(isPresented: $showOppoLoginSheet) {
                OppoLoginSheet { status in
                    await engine.handleWearableConnected(status)
                }
            }
            .sheet(isPresented: $showOppoDebugSheet) {
                OppoDebugDumpSheet()
                    .environmentObject(engine)
            }
        }
    }

    @ViewBuilder
    private var wearableSourcesSection: some View {
        let oppoStatus = engine.wearableSources.first { $0.provider == WearableProviderDescriptor.oppo.id }

        VStack(alignment: .leading, spacing: 8) {
            SectionHeaderLabel(title: "第三方穿戴数据源")

            PanelCard {
                if let status = oppoStatus {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Text(WearableSourceLabel.deviceSourceText(for: status))
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                            Spacer()
                            let isWorking = engine.isSyncingWearable
                            let badgeText = isWorking
                                ? "同步中"
                                : (status.status == "connected" ? "已连接" : (status.status == "expired" ? "需重新验证" : "同步异常"))
                            let badgeColor = isWorking
                                ? QuietPalette.warning
                                : (status.status == "connected" ? QuietPalette.statusOnline : QuietPalette.warning)
                            Text(badgeText)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(badgeColor)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(badgeColor.opacity(0.12), in: Capsule())
                        }

                        Text(wearableSubtitle(for: status))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)

                    if let prog = engine.wearableSyncProgress {
                        Divider().padding(.leading, 16)
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                Text(prog.phaseTitle)
                                    .font(.footnote.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer(minLength: 8)
                                Text("\(Int((prog.fractionCompleted * 100).rounded()))%")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            GeometryReader { geo in
                                let ratio = max(0, min(1, CGFloat(prog.fractionCompleted)))
                                ZStack(alignment: .leading) {
                                    RoundedRectangle(cornerRadius: 1.5)
                                        .fill(Color(.systemFill))
                                    RoundedRectangle(cornerRadius: 1.5)
                                        .fill(QuietPalette.statusOnline)
                                        .frame(width: geo.size.width * ratio)
                                }
                            }
                            .frame(height: 3)
                            Text("已拉取 \(prog.fetchedSoFar) 条 · 已写入系统「健康」 \(prog.writtenSoFar) 条")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 11)
                    }

                    if !engine.deniedWearableWriteLabels.isEmpty {
                        Divider().padding(.leading, 16)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("未开启系统「健康」写入权限：\(engine.deniedWearableWriteLabels.joined(separator: "、"))")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(QuietPalette.warning)
                            Text("请在系统「设置 → 健康 → 数据访问与设备 → 健康透镜」中开启对应写入开关。")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                    }

                    if let report = engine.oppoSyncReport {
                        Divider().padding(.leading, 16)
                        Button {
                            withAnimation(.easeOut(duration: 0.18)) {
                                showWearableBreakdown.toggle()
                            }
                        } label: {
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(report.historyComplete ? "云端历史已完整同步" : "云端历史待继续同步")
                                        .font(.footnote.weight(.medium))
                                        .foregroundStyle(.primary)
                                    Text(wearableCoverageSubtitle(report))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 8)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.tertiary)
                                    .rotationEffect(.degrees(showWearableBreakdown ? 90 : 0))
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 11)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if showWearableBreakdown && !report.groups.isEmpty {
                            ForEach(report.groups) { group in
                                Divider().padding(.leading, 16)
                                HStack(spacing: 12) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(group.title)
                                            .font(.footnote)
                                            .foregroundStyle(.primary)
                                        Text(wearableGroupDateLine(group))
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(
                                                group.writtenCount == 0 && group.unauthorizedCount > 0
                                                    ? QuietPalette.warning
                                                    : .secondary
                                            )
                                    }
                                    Spacer(minLength: 8)
                                    if group.writtenCount > 0 {
                                        VStack(alignment: .trailing, spacing: 1) {
                                            Text("\(group.writtenCount) 条")
                                                .font(.footnote.weight(.medium).monospacedDigit())
                                                .foregroundStyle(.primary)
                                            Text(group.destination == "healthkit" ? "系统「健康」" : "健康透镜")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                    } else if group.unauthorizedCount > 0 {
                                        Text("缺少写权限")
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(QuietPalette.warning)
                                    } else {
                                        Text("0 条")
                                            .font(.footnote.monospacedDigit())
                                            .foregroundStyle(.tertiary)
                                    }
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 9)
                            }
                        }
                    }

                    Divider().padding(.leading, 16)

                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("将心率变异性写入系统「健康」")
                                .font(.subheadline)
                                .foregroundStyle(.primary)
                            Text("OPPO 采用 RMSSD 口径，默认仅同步至健康透镜以避免与 Apple Watch 的 SDNN 混算")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 10)
                        Toggle("", isOn: Binding(
                            get: { engine.bridgeHrvToHealthKit },
                            set: { engine.setBridgeHrvToHealthKit($0) }
                        ))
                        .labelsHidden()
                        .tint(QuietPalette.toggleTint)
                        .disabled(engine.isSyncing || engine.isSyncingWearable)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 11)

                    Divider().padding(.leading, 16)

                    if status.status == "expired" {
                        Button {
                            showOppoLoginSheet = true
                        } label: {
                            HStack {
                                Text("重新验证账号")
                                    .font(.subheadline.weight(.medium))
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
                    } else {
                        Button {
                            Task { await engine.syncWearableManually() }
                        } label: {
                            HStack {
                                let primaryTitle: String = if engine.isSyncing || engine.isSyncingWearable {
                                    "正在同步穿戴数据…"
                                } else if engine.oppoSyncReport?.historyComplete == true {
                                    "立即增量同步"
                                } else {
                                    "继续同步全部历史数据"
                                }
                                Text(primaryTitle)
                                    .font(.subheadline)
                                    .foregroundStyle(engine.isSyncing || engine.isSyncingWearable ? .secondary : .primary)
                                Spacer()
                                if engine.isSyncing || engine.isSyncingWearable {
                                    ProgressView()
                                }
                            }
                            .padding(.horizontal, 16)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .disabled(engine.isSyncing || engine.isSyncingWearable)
                        .buttonStyle(.plain)

                        Divider().padding(.leading, 16)

                        Button {
                            showResyncHistoryConfirm = true
                        } label: {
                            HStack {
                                Text("重新同步全部历史数据")
                                    .font(.subheadline)
                                    .foregroundStyle(engine.isSyncing || engine.isSyncingWearable ? .secondary : .primary)
                                Spacer()
                            }
                            .padding(.horizontal, 16)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .disabled(engine.isSyncing || engine.isSyncingWearable)
                        .buttonStyle(.plain)
                    }

                    Divider().padding(.leading, 16)

                    Button {
                        showOppoDebugSheet = true
                    } label: {
                        HStack {
                            Text("导出原始样例数据")
                                .font(.subheadline)
                                .foregroundStyle(.primary)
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

                    Divider().padding(.leading, 16)

                    Button {
                        showDisconnectOppoSheet = true
                    } label: {
                        HStack {
                            Text("断开连接")
                                .font(.subheadline)
                                .foregroundStyle(QuietPalette.destructive)
                            Spacer()
                        }
                        .padding(.horizontal, 16)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                } else {
                    Button {
                        showOppoLoginSheet = true
                    } label: {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("连接 OPPO 健康")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                Text("将 OPPO 手表/手环数据同步到系统「健康」并标注第三方来源")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 8)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }

            SectionFooterLabel(text: "第三方穿戴数据会在控制台中静默标注来源，且不会覆盖 Apple Watch 已有记录。")
        }
    }

    private func wearableSubtitle(for status: WearableSourceStatusPayload) -> String {
        var parts: [String] = []
        if let account = status.accountLabel, !account.isEmpty {
            parts.append("账号 \(account)")
        }
        if let lastMs = status.lastSyncAt, lastMs > 0 {
            let dt = Date(timeIntervalSince1970: Double(lastMs) / 1000.0)
            let mins = max(0, Int(Date().timeIntervalSince(dt) / 60))
            if mins < 1 { parts.append("上次同步：刚刚") }
            else if mins < 60 { parts.append("上次同步：\(mins) 分钟前") }
            else { parts.append("上次同步：\(mins / 60) 小时前") }
        } else {
            parts.append("等待首次同步")
        }
        return parts.joined(separator: " · ")
    }

    private func wearableCoverageSubtitle(_ report: WearableSyncReport) -> String {
        var parts: [String] = []
        if let e = report.earliestDate, let l = report.latestDate {
            parts.append(e == l ? e : "\(e) 至 \(l)")
        } else {
            parts.append("云端暂无历史记录")
        }
        parts.append("系统「健康」 \(report.totalWrittenToHealthKit) 条")
        if report.totalDirectSupplements > 0 {
            parts.append("补充 \(report.totalDirectSupplements) 条")
        }
        return parts.joined(separator: " · ")
    }

    private func wearableGroupDateLine(_ group: WearableMetricGroupSummary) -> String {
        if let e = group.earliestDate, let l = group.latestDate {
            return e == l ? e : "\(e) 至 \(l)"
        }
        if group.unauthorizedCount > 0 {
            return "未开启系统「健康」写入权限"
        }
        return "云端暂无记录"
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


private struct OppoDebugDumpSheet: View {
    @EnvironmentObject private var engine: SyncEngine
    @Environment(\.dismiss) private var dismiss

    @State private var isLoading = false
    @State private var progressText = "准备抓取 OPPO 原始样例…"
    @State private var dump: OppoHealthProvider.DebugSampleDump?
    @State private var errorMessage: String?
    @State private var copied = false

    var body: some View {
        NavigationStack {
            List {
                if isLoading {
                    Section {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text(progressText)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 6)
                    }
                } else if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.subheadline)
                            .foregroundStyle(.red)
                        Button("重新抓取") {
                            Task { await runDump() }
                        }
                    }
                } else if let dump {
                    Section {
                        ShareLink(item: dump.fileURL) {
                            Label("保存或分享 JSON", systemImage: "square.and.arrow.up")
                        }
                        Button {
                            UIPasteboard.general.string = dump.jsonText
                            copied = true
                        } label: {
                            Label(copied ? "已复制 JSON" : "复制 JSON", systemImage: copied ? "checkmark" : "doc.on.doc")
                        }
                    } footer: {
                        Text("仅包含各指标最新 1–2 条样例与键名，账号和设备标识已自动脱敏。")
                    }

                    Section("抓取结果") {
                        ForEach(dump.summaries) { item in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(item.title)
                                        .font(.subheadline.weight(.medium))
                                    Spacer()
                                    Text("版本 \(item.versionCount) · 样例 \(item.sampleCount)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                if !item.keys.isEmpty {
                                    Text(item.keys.joined(separator: ", "))
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(3)
                                }
                                if let err = item.errorNote {
                                    Text(err)
                                        .font(.caption2)
                                        .foregroundStyle(.orange)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
            .navigationTitle("导出原始样例")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                if dump != nil && !isLoading {
                    ToolbarItem(placement: .primaryAction) {
                        Button("重新抓取") {
                            Task { await runDump() }
                        }
                    }
                }
            }
            .task {
                if dump == nil && !isLoading {
                    await runDump()
                }
            }
        }
    }

    private func runDump() async {
        isLoading = true
        errorMessage = nil
        copied = false
        progressText = "准备抓取 OPPO 原始样例…"
        do {
            let result = try await engine.exportOppoDebugSample { status in
                Task { @MainActor in
                    self.progressText = status
                }
            }
            dump = result
        } catch {
            errorMessage = "抓取失败：\(error.localizedDescription)。请确认网络正常且 OPPO 健康已连接后重试。"
        }
        isLoading = false
    }
}
