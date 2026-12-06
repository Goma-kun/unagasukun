import Foundation
import UserNotifications

/// アプリを開いている間に来た通知も、黙って捨てずに出す。
/// **iOS の既定は「前面のときは出さない」。** 予定の時刻にアプリを見ていた人だけ
/// お知らせを受け取れないのは、この道具の趣旨に合わない
final class ForegroundNotificationPresenter: NSObject, UNUserNotificationCenterDelegate {
    /// 通知を押して開いたときに、どの予定だったかを画面へ伝える合図
    static let tapped = Notification.Name("UKNotificationTapped")

    /// 押された通知の中身。**合図だけだと、アプリが閉じていたときに取りこぼす。**
    /// 冷えた状態から開くと、今日の画面が合図を待ち受ける前に届くことがあり、
    /// 「通知を押してもホームが出るだけで、何の通知か分からない」になっていた（2026-10-25 本人指摘）。
    /// 画面が出たときにここを見に来て、受け取ったら空にする
    struct Tapped: Equatable {
        let itemId: String
        let title: String
    }
    @MainActor static var pending: Tapped? = nil

    ///
    /// **async 版の delegate は使わない（2026-11-09）。** async 版だと iOS へ返す完了の合図が
    /// 裏のスレッド（cooperative pool）から呼ばれ、UIKit の「メインスレッドで呼べ」の検査で
    /// アプリが落ちる。通知を押すたびに落ちて「ホーム画面に戻るだけ」になっていた（クラッシュログで確認）。
    /// 完了ハンドラ版にして、合図はメインスレッドで返す
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        DispatchQueue.main.async { completionHandler([.banner, .sound, .list]) }
    }

    /// **通知を押したら、その予定のカードまで連れていく。**
    /// 本人の指摘（2026-10-04）「iPhone に通知が来たが、何の通知かすぐ分からなかった」。
    /// 開くだけだと、8 件並んだ中から自分で探すことになっていた
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let content = response.notification.request.content
        let id = content.userInfo["itemId"] as? String
        let title = content.title
        // 通知を長押しして選んだ操作。アプリは開かず、裏で受け取る
        if let id, let action = Nudges.Action(rawValue: response.actionIdentifier) {
            let now = Date()
            switch action {
            case .done: Nudges.queueDone(id, on: Logic.dateKey(now))
            case .first: Nudges.setFirst(id, now: now)
            case .later60, .later180:
                let at = now.addingTimeInterval(Double(action == .later60 ? 60 : 180) * 60)
                Nudges.setLater(id, at: at, now: now)
                // アプリが開かれて張り直されるまでのぶんを、ここで 1 件だけ予約しておく
                let again = UNMutableNotificationContent()
                again.title = content.title
                again.body = content.body
                again.sound = content.sound
                again.userInfo = content.userInfo
                again.categoryIdentifier = Nudges.category
                center.add(UNNotificationRequest(identifier: "later:\(id)", content: again,
                                                 trigger: UNTimeIntervalNotificationTrigger(timeInterval: at.timeIntervalSinceNow, repeats: false)))
            }
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: Nudges.changed, object: nil)
                completionHandler()
            }
            return
        }
        DispatchQueue.main.async {
            if let id {
                MainActor.assumeIsolated {
                    Self.pending = Tapped(itemId: id, title: title)
                }
                NotificationCenter.default.post(name: Self.tapped, object: nil, userInfo: ["itemId": id])
            }
            completionHandler()
        }
    }
}

/// 通知を長押しして選ぶ「先にやる」「あとでもう一度」。**この端末の中だけに持つ（同期しない）。**
/// 通知がいくつも同時に来たとき、どれからやるかをその場で決められるように（2026-12-06 本人要望）
enum Nudges {
    static let category = "uk.plan"
    static let changed = Notification.Name("UKNudgesChanged")
    private static let key = "UKNudges"

    enum Action: String {
        case done = "uk.done", first = "uk.first", later60 = "uk.later60", later180 = "uk.later180"
    }

    struct State: Codable, Equatable {
        /// first はその日かぎり
        var day = ""
        /// 先にやるもの。選んだ順＝やる順
        var first: [String] = []
        /// もう一度知らせる時刻（予定の id → ミリ秒）
        var later: [String: Double] = [:]
        /// アプリが動いていないときに「できた」を押したぶん（予定の id → 日付）。次に開いたとき記録に入れる
        var done: [String: String] = [:]
    }

    static func load(now: Date = Date()) -> State {
        var s = UserDefaults.standard.string(forKey: key).flatMap { try? JSONDecoder().decode(State.self, from: Data($0.utf8)) } ?? State()
        let today = Logic.dateKey(now)
        if s.day != today { s.day = today; s.first = [] }
        s.later = s.later.filter { $0.value > Logic.ms(now) }
        return s
    }

    private static func save(_ s: State) {
        // 文字で持つ（確認のとき、起動の引数 -UKNudges '{…}' で差し替えられるように）
        if let d = try? JSONEncoder().encode(s) { UserDefaults.standard.set(String(decoding: d, as: UTF8.self), forKey: key) }
    }

    /// 通知に出す操作を iOS に登録する。起動のたびに呼ぶ
    static func register() {
        func action(_ a: Action, _ title: String, _ symbol: String) -> UNNotificationAction {
            UNNotificationAction(identifier: a.rawValue, title: title, options: [], icon: UNNotificationActionIcon(systemImageName: symbol))
        }
        let actions = [
            action(.done, String(localized: "できた"), "checkmark.circle"),
            action(.first, String(localized: "先にやる"), "arrow.up.to.line"),
            action(.later60, String(localized: "1 時間後にもう一度"), "clock"),
            action(.later180, String(localized: "3 時間後にもう一度"), "clock.arrow.circlepath"),
        ]
        UNUserNotificationCenter.current().setNotificationCategories(
            [UNNotificationCategory(identifier: category, actions: actions, intentIdentifiers: [], options: [])])
    }

    static func setFirst(_ id: String, now: Date = Date()) {
        var s = load(now: now)
        s.later[id] = nil
        if !s.first.contains(id) { s.first.append(id) }
        save(s)
    }

    static func setLater(_ id: String, at: Date, now: Date = Date()) {
        var s = load(now: now)
        s.first.removeAll { $0 == id }
        s.later[id] = Logic.ms(at)
        save(s)
    }

    /// 先にやる・あとでもう一度を外す（記録を付けたとき、自分でやめたとき）
    static func clear(_ id: String, now: Date = Date()) {
        var s = load(now: now)
        guard s.first.contains(id) || s.later[id] != nil else { return }
        s.first.removeAll { $0 == id }
        s.later[id] = nil
        save(s)
    }

    static func queueDone(_ id: String, on key: String, now: Date = Date()) {
        var s = load(now: now)
        s.first.removeAll { $0 == id }
        s.later[id] = nil
        s.done[id] = key
        save(s)
    }

    /// たまっていた「できた」を取り出して空にする
    static func takeDone(now: Date = Date()) -> [String: String] {
        var s = load(now: now)
        let out = s.done
        if !out.isEmpty { s.done = [:]; save(s) }
        return out
    }
}

/// 予約通知の面倒を見る。
///
/// 拡張機能は `chrome.alarms` を「鳴ったら次回を張り直す」で回せるが、
/// **iOS はアプリが動いていないと張り直せない。**
/// だから先の回までまとめて予約し、アプリが開かれるたびに入れ替える。
struct Notifier {

    private let center = UNUserNotificationCenter.current()

    /// 通知の許可を聞く。**断られても機能は止めない**（一覧は使えるため）
    @discardableResult
    func requestPermission() async -> Bool {
        (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
    }

    /// まだ許可を聞いていない／断られている間は**何も予約しない。**
    /// `center.add()` は許可されていないと、そこで勝手にダイアログを出す。
    /// 何のアプリか分からないうちに聞かれると人は断るので、聞く場所はこちらで決める
    func replaceAll(with plan: [PlannedNotification]) async {
        let status = await center.notificationSettings().authorizationStatus
        guard status == .authorized || status == .provisional else { return }

        center.removeAllPendingNotificationRequests()

        for p in plan {
            let content = UNMutableNotificationContent()
            switch p.kind {
            case .main:
                content.title = String(localized: "いまは「\(p.title)」の時間です")
            case .pre:
                content.title = String(localized: "まもなく「\(p.title)」の時間です")
            case .end:
                content.title = String(localized: "「\(p.title)」の時間が終わりました。できましたか？")
            }
            // 詳細メモは本文に（拡張機能の contextMessage と同じく 120 字まで）
            if let d = p.detail, !d.isEmpty { content.body = String(d.prefix(120)) }
            // うながすくん独自の音（App/unagasu.caf・自作）。G・D・F・C の和音を12弦ギター風＋ピアノ風で合成し、
            // 共鳴しない残響を薄くかけたもの。本人が「これがいい」と選んだ（2026-09-23）。
            // 予告も同じ音（短い版は「短かった」とのことで、同じにした）
            content.sound = UNNotificationSound(named: UNNotificationSoundName("unagasu.caf"))
            // どの予定の通知かを持たせる。押したときにそのカードへ連れていくのに使う
            content.userInfo = ["itemId": p.itemId]
            // 長押しで「できた・先にやる・あとでもう一度」を選べるようにする
            content.categoryIdentifier = Nudges.category

            let parts = Calendar.current.dateComponents(
                [.year, .month, .day, .hour, .minute], from: p.fireAt
            )
            let trigger = UNCalendarNotificationTrigger(dateMatching: parts, repeats: false)
            let request = UNNotificationRequest(identifier: p.id, content: content, trigger: trigger)
            try? await center.add(request)
        }
    }

    func authorizationStatus() async -> UNAuthorizationStatus {
        await center.notificationSettings().authorizationStatus
    }

    /// いま何件が予約されているか（確認用）
    func pendingCount() async -> Int {
        await center.pendingNotificationRequests().count
    }
}
