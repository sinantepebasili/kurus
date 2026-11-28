//
//  ReminderScheduler.swift
//  Kuruş / Cent — Tekrarlayan ödemeler için cihaz üstü yerel hatırlatmalar
//
//  Hedef: App
//

import Foundation
import UserNotifications

enum ReminderScheduler {
    static let identifierPrefix = "krs.reminder."
    static let maxScheduled = 50

    /// Yenileme gününün 09:00'ı eksi `daysBefore` gün. Bu an `now`'dan sonra değilse `nil`.
    static func triggerDate(renewal: Date, daysBefore: Int, now: Date) -> Date? {
        let cal = Ledger.calendar
        guard let nineAM = cal.date(bySettingHour: 9, minute: 0, second: 0, of: renewal),
              let trigger = cal.date(byAdding: .day, value: -max(0, daysBefore), to: nineAM),
              trigger > now else { return nil }
        return trigger
    }

    static func authorizationStatus() async -> UNAuthorizationStatus {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    /// Yalnızca durum "sorulmadı" ise izin ister. Bildirimlerin açık olup olmadığını döner.
    static func requestAuthorization() async -> Bool {
        let center = UNUserNotificationCenter.current()
        let status = await center.notificationSettings().authorizationStatus
        switch status {
        case .notDetermined:
            return (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
        case .authorized, .provisional, .ephemeral:
            return true
        default:
            return false
        }
    }

    /// Bekleyen "krs.reminder." isteklerini siler ve en yakın 50 hatırlatmayı yeniden kurar.
    /// Bildirim metni yalnızca başlık ve vade ifadesi içerir; tutar asla yer almaz.
    static func reschedule(for snapshot: KurusSnapshot, now: Date = .now) async {
        let center = UNUserNotificationCenter.current()

        let pending = await center.pendingNotificationRequests()
        let stale = pending.map(\.identifier).filter { $0.hasPrefix(identifierPrefix) }
        if !stale.isEmpty { center.removePendingNotificationRequests(withIdentifiers: stale) }

        switch await authorizationStatus() {
        case .authorized, .provisional, .ephemeral: break
        default: return
        }

        let byID = Dictionary(snapshot.expenses.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var planned: [(expense: Expense, fire: Date)] = []
        for item in Ledger.upcoming(in: snapshot, now: now, horizonDays: 400) where item.id.hasPrefix("sub-") {
            guard let uuid = UUID(uuidString: String(item.id.dropFirst(4))),
                  let expense = byID[uuid],
                  let days = expense.reminderDaysBefore,
                  let fire = triggerDate(renewal: item.date, daysBefore: days, now: now) else { continue }
            planned.append((expense, fire))
        }
        planned.sort { $0.fire < $1.fire }

        for entry in planned.prefix(maxScheduled) {
            let days = entry.expense.reminderDaysBefore ?? 0
            let content = UNMutableNotificationContent()
            content.title = entry.expense.title
            content.body = days == 0
                ? String(localized: "Payment due today")
                : String(localized: "Payment due in \(days) days")
            content.sound = .default

            let comps = Ledger.calendar.dateComponents([.year, .month, .day, .hour, .minute], from: entry.fire)
            let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
            let request = UNNotificationRequest(
                identifier: identifierPrefix + entry.expense.id.uuidString,
                content: content,
                trigger: trigger
            )
            try? await center.add(request)
        }
    }
}
