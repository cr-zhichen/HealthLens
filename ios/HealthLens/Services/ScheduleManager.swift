import EventKit
import Foundation
import UIKit

enum ScheduleAccessError: LocalizedError {
    case protectedDataLocked
    case notAuthorized
    case invalidCommand(String)
    case itemNotFound(String)

    var errorDescription: String? {
        switch self {
        case .protectedDataLocked:
            return "手机处于锁屏状态，暂无法访问系统日历与提醒事项"
        case .notAuthorized:
            return "未授权访问系统日历或提醒事项，请在系统设置中开启完全访问权限"
        case .invalidCommand(let msg):
            return msg
        case .itemNotFound(let msg):
            return msg
        }
    }
}

struct CalendarSourceOption: Identifiable, Equatable {
    let id: String
    let title: String
    let sourceTitle: String
}

/// 双向 EventKit 管理器：负责同步 iPhone 原生「日历」与「提醒事项」并执行 AI 下发的创建、修改、完成与删除指令。
@MainActor
final class ScheduleManager: ObservableObject {
    private let store = EKEventStore()

    @Published private(set) var eventAuthStatus: EKAuthorizationStatus
    @Published private(set) var reminderAuthStatus: EKAuthorizationStatus

    init() {
        self.eventAuthStatus = EKEventStore.authorizationStatus(for: .event)
        self.reminderAuthStatus = EKEventStore.authorizationStatus(for: .reminder)
    }

    var isEventsAuthorized: Bool {
        eventAuthStatus == .fullAccess
    }

    var isRemindersAuthorized: Bool {
        reminderAuthStatus == .fullAccess
    }

    var isAnyAuthorized: Bool {
        isEventsAuthorized || isRemindersAuthorized
    }

    var statusDescription: String {
        switch (isEventsAuthorized, isRemindersAuthorized) {
        case (true, true): return "日历与提醒事项均已授权"
        case (true, false): return "已授权日历（提醒事项未授权）"
        case (false, true): return "已授权提醒事项（日历未授权）"
        case (false, false): return "尚未授权日历与提醒事项"
        }
    }

    func refreshAuthorizationStatus() {
        eventAuthStatus = EKEventStore.authorizationStatus(for: .event)
        reminderAuthStatus = EKEventStore.authorizationStatus(for: .reminder)
    }

    func requestFullAccess() async -> Bool {
        let evGranted = (try? await store.requestFullAccessToEvents()) ?? false
        let remGranted = (try? await store.requestFullAccessToReminders()) ?? false
        refreshAuthorizationStatus()
        return evGranted || remGranted
    }

    func availableEventCalendars() -> [CalendarSourceOption] {
        guard isEventsAuthorized else { return [] }
        return store.calendars(for: .event).map {
            CalendarSourceOption(
                id: $0.calendarIdentifier,
                title: $0.title,
                sourceTitle: $0.source.title
            )
        }
        .sorted { $0.title.localizedCompare($1.title) == .orderedAscending }
    }

    func collectSnapshot(
        selectedCalendarIds: [String],
        syncRequestId: String? = nil,
        now: Date = Date()
    ) async throws -> ScheduleSyncRequest {
        refreshAuthorizationStatus()
        guard UIApplication.shared.isProtectedDataAvailable else {
            throw ScheduleAccessError.protectedDataLocked
        }
        guard isAnyAuthorized else {
            throw ScheduleAccessError.notAuthorized
        }

        let windowStart = now.addingTimeInterval(-14 * 86_400)
        let windowEnd = now.addingTimeInterval(14 * 86_400)
        let ymdFmt = HealthKitManager.ymdFormatter()

        var eventPayloads: [CalendarEventPayload] = []
        if isEventsAuthorized {
            let allCals = store.calendars(for: .event)
            let selectedSet = Set(selectedCalendarIds)
            let targetCals = selectedSet.isEmpty
                ? allCals
                : allCals.filter { selectedSet.contains($0.calendarIdentifier) }
            if !targetCals.isEmpty {
                let predicate = store.predicateForEvents(
                    withStart: windowStart,
                    end: windowEnd,
                    calendars: targetCals
                )
                let events = store.events(matching: predicate)
                    .filter { $0.status != .canceled }
                    .sorted { $0.startDate < $1.startDate }
                    .prefix(400)
                for ev in events {
                    guard let rawId = ev.eventIdentifier, !rawId.isEmpty else { continue }
                    let startMs = Int64(ev.startDate.timeIntervalSince1970 * 1000)
                    let endMs = Int64(ev.endDate.timeIntervalSince1970 * 1000)
                    // 对重复日程按实例起始时间区分唯一 ID，使用 `#occ:` 分隔符避免与 EventKit 原生 ID 内的冒号冲突
                    let itemId = ev.hasRecurrenceRules ? "\(rawId)#occ:\(startMs)" : rawId
                    eventPayloads.append(CalendarEventPayload(
                        id: String(itemId.prefix(160)),
                        calendarTitle: String((ev.calendar?.title ?? "").prefix(120)),
                        title: String((ev.title ?? "无标题日程").prefix(200)),
                        location: ev.location?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty.map { String($0.prefix(240)) },
                        notes: ev.notes?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty.map { String($0.prefix(600)) },
                        startAt: startMs,
                        endAt: endMs,
                        localDate: ymdFmt.string(from: ev.startDate),
                        isAllDay: ev.isAllDay,
                        availability: Self.mapAvailability(ev.availability)
                    ))
                }
            }
        }

        var reminderPayloads: [ReminderItemPayload] = []
        if isRemindersAuthorized {
            let incomplete = await fetchReminders(
                matching: store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: nil)
            )
            let recentDone = await fetchReminders(
                matching: store.predicateForCompletedReminders(
                    withCompletionDateStarting: now.addingTimeInterval(-7 * 86_400),
                    ending: now,
                    calendars: nil
                )
            )
            var seen = Set<String>()
            let combined = Array(incomplete.prefix(200)) + Array(recentDone.prefix(50))
            for rem in combined {
                let id = String(rem.calendarItemIdentifier.prefix(160))
                guard !id.isEmpty, !seen.contains(id) else { continue }
                seen.insert(id)
                let dueDate = rem.dueDateComponents.flatMap { Calendar.current.date(from: $0) }
                let hasTime = rem.dueDateComponents?.hour != nil
                reminderPayloads.append(ReminderItemPayload(
                    id: id,
                    listTitle: String((rem.calendar?.title ?? "").prefix(120)),
                    title: String((rem.title ?? "未命名待办").prefix(200)),
                    notes: rem.notes?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty.map { String($0.prefix(600)) },
                    dueAt: dueDate.map { Int64($0.timeIntervalSince1970 * 1000) },
                    hasTime: hasTime,
                    priority: min(9, max(0, rem.priority)),
                    isCompleted: rem.isCompleted,
                    completedAt: rem.completionDate.map { Int64($0.timeIntervalSince1970 * 1000) }
                ))
            }
        }

        return ScheduleSyncRequest(
            syncRequestId: syncRequestId,
            windowStartAt: Int64(windowStart.timeIntervalSince1970 * 1000),
            windowEndAt: Int64(windowEnd.timeIntervalSince1970 * 1000),
            events: eventPayloads,
            reminders: reminderPayloads,
            clearAll: nil
        )
    }

    func executeCommand(_ cmd: PendingDeviceCommand) async throws -> (nativeId: String, extra: [String: AnyCodableValue]) {
        refreshAuthorizationStatus()
        guard UIApplication.shared.isProtectedDataAvailable else {
            throw ScheduleAccessError.protectedDataLocked
        }
        let p = cmd.payload

        switch cmd.kind {
        case "calendar_upsert":
            guard isEventsAuthorized else { throw ScheduleAccessError.notAuthorized }
            let event: EKEvent
            if let rawId = p["eventId"]?.stringValue,
               let existing = store.event(withIdentifier: Self.baseEventIdentifier(from: rawId)) {
                event = existing
            } else {
                event = EKEvent(eventStore: store)
                if let calTitle = p["calendarTitle"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !calTitle.isEmpty,
                   let matched = store.calendars(for: .event).first(where: { $0.allowsContentModifications && $0.title == calTitle }) {
                    event.calendar = matched
                } else {
                    event.calendar = store.defaultCalendarForNewEvents
                }
            }
            if let title = p["title"]?.stringValue { event.title = title }
            if let startMs = p["startAt"]?.int64Value {
                event.startDate = Date(timeIntervalSince1970: Double(startMs) / 1000.0)
            }
            if let endMs = p["endAt"]?.int64Value {
                event.endDate = Date(timeIntervalSince1970: Double(endMs) / 1000.0)
            } else if event.endDate == nil || event.endDate < event.startDate {
                event.endDate = event.startDate.addingTimeInterval(3600)
            }
            if let allDay = p["isAllDay"]?.boolValue { event.isAllDay = allDay }
            if let location = p["location"]?.stringValue { event.location = location }
            if let notes = p["notes"]?.stringValue { event.notes = notes }
            // 为新建非全天日程默认添加提前 15 分钟系统提醒，确保走 iOS 通知与 Apple Watch 震动
            if event.alarms?.isEmpty != false && !event.isAllDay {
                event.addAlarm(EKAlarm(relativeOffset: -15 * 60))
            }
            try store.save(event, span: .thisEvent, commit: true)
            let id = event.eventIdentifier ?? cmd.id
            var extra: [String: AnyCodableValue] = [
                "nativeId": .string(id),
                "title": .string(event.title ?? "无标题日程"),
                "calendarTitle": .string(event.calendar?.title ?? ""),
                "startAt": .number(Double(Int64(event.startDate.timeIntervalSince1970 * 1000))),
                "endAt": .number(Double(Int64(event.endDate.timeIntervalSince1970 * 1000))),
                "isAllDay": .bool(event.isAllDay),
            ]
            if let loc = event.location?.trimmingCharacters(in: .whitespacesAndNewlines), !loc.isEmpty {
                extra["location"] = .string(loc)
            }
            if let notes = event.notes?.trimmingCharacters(in: .whitespacesAndNewlines), !notes.isEmpty {
                extra["notes"] = .string(notes)
            }
            return (id, extra)

        case "calendar_delete":
            guard isEventsAuthorized else { throw ScheduleAccessError.notAuthorized }
            guard let rawId = p["eventId"]?.stringValue,
                  let existing = store.event(withIdentifier: Self.baseEventIdentifier(from: rawId)) else {
                throw ScheduleAccessError.itemNotFound("未在系统日历中找到对应的日程")
            }
            try store.remove(existing, span: .thisEvent, commit: true)
            return (rawId, ["nativeId": .string(rawId), "deleted": .bool(true)])

        case "reminder_upsert":
            guard isRemindersAuthorized else { throw ScheduleAccessError.notAuthorized }
            let reminder: EKReminder
            if let remId = p["reminderId"]?.stringValue,
               let existing = store.calendarItem(withIdentifier: remId) as? EKReminder {
                reminder = existing
            } else {
                reminder = EKReminder(eventStore: store)
                if let listTitle = p["listTitle"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !listTitle.isEmpty,
                   let matched = store.calendars(for: .reminder).first(where: { $0.allowsContentModifications && $0.title == listTitle }) {
                    reminder.calendar = matched
                } else {
                    reminder.calendar = store.defaultCalendarForNewReminders()
                }
            }
            if let title = p["title"]?.stringValue { reminder.title = title }
            if let notes = p["notes"]?.stringValue { reminder.notes = notes }
            if let priority = p["priority"]?.intValue { reminder.priority = min(9, max(0, priority)) }
            if let dueMs = p["dueAt"]?.int64Value {
                let dueDate = Date(timeIntervalSince1970: Double(dueMs) / 1000.0)
                let comps: Set<Calendar.Component> = (p["hasTime"]?.boolValue == false)
                    ? [.year, .month, .day]
                    : [.year, .month, .day, .hour, .minute]
                reminder.dueDateComponents = Calendar.current.dateComponents(comps, from: dueDate)
                reminder.alarms = [EKAlarm(absoluteDate: dueDate)]
            }
            try store.save(reminder, commit: true)
            let id = reminder.calendarItemIdentifier
            var extra: [String: AnyCodableValue] = [
                "nativeId": .string(id),
                "title": .string(reminder.title ?? "未命名待办"),
                "listTitle": .string(reminder.calendar?.title ?? ""),
                "priority": .number(Double(min(9, max(0, reminder.priority)))),
                "hasTime": .bool(reminder.dueDateComponents?.hour != nil),
            ]
            if let notes = reminder.notes?.trimmingCharacters(in: .whitespacesAndNewlines), !notes.isEmpty {
                extra["notes"] = .string(notes)
            }
            if let dueDate = reminder.dueDateComponents.flatMap({ Calendar.current.date(from: $0) }) {
                extra["dueAt"] = .number(Double(Int64(dueDate.timeIntervalSince1970 * 1000)))
            }
            return (id, extra)

        case "reminder_complete":
            guard isRemindersAuthorized else { throw ScheduleAccessError.notAuthorized }
            guard let remId = p["reminderId"]?.stringValue,
                  let existing = store.calendarItem(withIdentifier: remId) as? EKReminder else {
                throw ScheduleAccessError.itemNotFound("未在提醒事项中找到对应的待办")
            }
            let completed = p["completed"]?.boolValue ?? true
            existing.isCompleted = completed
            existing.completionDate = completed ? Date() : nil
            try store.save(existing, commit: true)
            return (remId, ["nativeId": .string(remId), "completed": .bool(completed)])

        case "reminder_delete":
            guard isRemindersAuthorized else { throw ScheduleAccessError.notAuthorized }
            guard let remId = p["reminderId"]?.stringValue,
                  let existing = store.calendarItem(withIdentifier: remId) as? EKReminder else {
                throw ScheduleAccessError.itemNotFound("未在提醒事项中找到对应的待办")
            }
            try store.remove(existing, commit: true)
            return (remId, ["nativeId": .string(remId), "deleted": .bool(true)])

        default:
            throw ScheduleAccessError.invalidCommand("不支持的日程操作")
        }
    }

    nonisolated static func baseEventIdentifier(from rawId: String) -> String {
        rawId.components(separatedBy: "#occ:").first ?? rawId
    }

    private func fetchReminders(matching predicate: NSPredicate) async -> [EKReminder] {
        await withCheckedContinuation { continuation in
            store.fetchReminders(matching: predicate) { items in
                continuation.resume(returning: items ?? [])
            }
        }
    }

    private static func mapAvailability(_ availability: EKEventAvailability) -> String {
        switch availability {
        case .free: return "free"
        case .tentative: return "tentative"
        case .unavailable: return "unavailable"
        default: return "busy"
        }
    }
}

private extension String {
    var nonEmpty: String? {
        isEmpty ? nil : self
    }
}
