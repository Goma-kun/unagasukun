import Foundation
import SwiftUI

/// 画面が見ている状態のぜんぶ。予定と記録を持ち、変わるたびに保存して通知を張り直す。
@MainActor
final class AppModel: ObservableObject {

    @Published private(set) var snapshot: Snapshot
    /// 通知が実際に届く状態か。**効いていないことを黙っていてはいけない**ので画面に出す
    @Published private(set) var notificationsWorking = true
    @Published var preNoticeOn: Bool {
        didSet { UserDefaults.standard.set(preNoticeOn, forKey: "preNoticeOn"); reschedule() }
    }
    @Published var preNoticeMin: Int {
        didSet { UserDefaults.standard.set(preNoticeMin, forKey: "preNoticeMin"); reschedule() }
    }

    /// iCloud 同期の状態。**うまくいっていないことを黙っていない**
    @Published private(set) var syncState: CloudSync.State = .off
    /// カレンダーで選んでいる日（"YYYY-MM-DD"）。浮かぶ「＋」がこの日で登録フォームを開くために持つ。
    /// 保存はしない（画面の状態）
    @Published var calendarSelectedDay: String? = nil
    /// 通知を押して開いたときに、そのカードへ連れていって光らせる相手。
    /// 数秒で自分から消える（ずっと光っていると、次に開いたときに何の印か分からなくなる）
    @Published var highlightedId: String? = nil
    /// 同期で画像が届くたびに 1 つ進む。小さい絵がこれを見て読み直す
    @Published private(set) var imageTick = 0

    /// カレンダーの選択日で新規登録するときのひな型（その日の「1回だけ」）。選んでいなければ nil
    var presetForCalendarDay: Item? {
        guard let day = calendarSelectedDay else { return nil }
        return Item(id: "preset", date: day)
    }
    @Published var syncEnabled: Bool {
        didSet {
            UserDefaults.standard.set(syncEnabled, forKey: "syncEnabled")
            Task { await syncNow() }
        }
    }

    private let store: SnapshotStore?
    private let notifier: Notifier
    private let cloud = CloudSync()
    private var pushTask: Task<Void, Never>?
    /// 開きっぱなしでも、ほかの端末の記録を取りに行く（2分ごと）
    private var pollTask: Task<Void, Never>?

    init(store: SnapshotStore? = try? SnapshotStore(url: SnapshotStore.defaultURL()),
         notifier: Notifier = Notifier()) {
        self.store = store
        self.notifier = notifier
        self.snapshot = (try? store?.load()) .flatMap { $0 } ?? Snapshot()

        let d = UserDefaults.standard
        // 未設定のときは拡張機能と同じ既定（10分前・オン）
        self.preNoticeOn = d.object(forKey: "preNoticeOn") as? Bool ?? Logic.preNoticeDefault.on
        self.preNoticeMin = d.object(forKey: "preNoticeMin") as? Int ?? Logic.preNoticeDefault.minutes
        // リマインダーやメモと同じで、既定はオン。**自分の iCloud に入るだけ**なので
        // 預かる側の都合で止める理由がない
        self.syncEnabled = d.object(forKey: "syncEnabled") as? Bool ?? true
        startPolling()
        wakeResumed()
        // 通知の長押しで選んだ操作を受け取る
        nudgeObserver = NotificationCenter.default.addObserver(forName: Nudges.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyNudges() }
        }
        applyNudges()
    }

    private var nudgeObserver: NSObjectProtocol?

    /// 通知から届いた「できた」を記録に入れ、並びと通知を新しくする
    func applyNudges(now: Date = Date()) {
        let done = Nudges.takeDone(now: now)
        var changed = false
        for (id, key) in done where snapshot.schedule.contains(where: { $0.id == id }) {
            snapshot.setMark(.done, item: id, on: key)
            changed = true
        }
        if changed { commit() } else { objectWillChange.send(); reschedule(now: now) }
    }

    /// 「先にやる」の順番（1 から）と、「あとでもう一度」の時刻
    func nudge(for item: Item, now: Date = Date()) -> (rank: Int?, later: Date?) {
        let s = Nudges.load(now: now)
        return (s.first.firstIndex(of: item.id).map { $0 + 1 },
                s.later[item.id].map { Date(timeIntervalSince1970: $0 / 1000) })
    }

    func setFirst(_ item: Item, _ on: Bool, now: Date = Date()) {
        if on { Nudges.setFirst(item.id, now: now) } else { Nudges.clear(item.id, now: now) }
        objectWillChange.send()
        reschedule(now: now)
    }

    /// minutes が nil なら、もう一度のお知らせをやめる
    func setLater(_ item: Item, minutes: Int?, now: Date = Date()) {
        if let minutes { Nudges.setLater(item.id, at: now.addingTimeInterval(Double(minutes) * 60), now: now) }
        else { Nudges.clear(item.id, now: now) }
        objectWillChange.send()
        reschedule(now: now)
    }

    /// 再開日が来た休み中の予定を戻す。起動・前面に戻ったとき・時計が進んだとき・同期のあとに呼ぶ
    func wakeResumed(now: Date = Date()) {
        guard let woke = Resume.wake(snapshot.schedule, now: now) else { return }
        snapshot.schedule = woke
        commit()
    }

    // MARK: - iCloud 同期

    /// 同期のきっかけは「起動」「前面に戻る」「自分で記録する」だけだったので、
    /// Mac を開きっぱなしにすると iPhone で付けた記録が何時間も来なかった（2026-09-27 本人報告）。
    /// 2分ごとに見に行く。取ってきて混ぜるだけなので軽い
    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(120))
                guard !Task.isCancelled, let self, self.syncEnabled else { continue }
                await self.syncNow()
            }
        }
    }

    /// iCloud と揃える。**取ってきて混ぜてから上げる**。片方を捨てない
    func syncNow() async {
        if Shot.fakeSync { syncState = .ok(Date()); return }
        guard syncEnabled else { syncState = .off; await syncImages(remote: false); return }
        if let blocked = await cloud.availability() {
            syncState = blocked
            await syncImages(remote: false)
            return
        }

        syncState = .syncing
        do {
            let plan = SyncPlan.decide(local: snapshot, remote: try await cloud.pull())

            if plan.updateLocal {
                // **書き換える前の中身を残す。** 混ぜ方を間違えたときの逃げ道
                try? store?.saveBackup(snapshot)
                snapshot = plan.merged
                try? store?.save(snapshot)
                reschedule()
            }
            if plan.push {
                try await cloud.push(plan.merged)
            }
            syncState = .ok(Date())
            // ほかの端末で休みにした予定の再開日が、もう来ているかもしれない
            wakeResumed()
            await syncImages(remote: true)
        } catch {
            // 圏外などで失敗しても、手元は普通に使える
            syncState = .failed(String(localized: "同期できませんでした。次に開いたときにやり直します"))
        }
    }

    // MARK: - 予定に付けた画像

    private var imageSyncing = false
    private static let imagesOnServerKey = "imagesOnServer"

    /// 画像の置き場をそろえる：ほかの端末で付けた分を取ってくる・こちらで付けた分を上げる・
    /// どの予定も使わなくなった分を消す。予定（snapshot）の同期が済んだあとに呼ぶ。
    /// 失敗した分は覚えておかないので、次の同期でもう一度やる
    /// - Parameter remote: iCloud に触ってよいか。同期オフ・未サインインのときは手元の片づけだけ
    private func syncImages(remote: Bool) async {
        guard !imageSyncing else { return }
        imageSyncing = true
        defer { imageSyncing = false }

        let d = UserDefaults.standard
        // iCloud にあると分かっている名前（この端末が上げた・取ってきた）
        var known = Set(d.stringArray(forKey: Self.imagesOnServerKey) ?? [])
        let plan = Attachments.plan(schedule: snapshot.schedule, local: ImageStore.names(),
                                    uploaded: known, fresh: ImageStore.fresh)
        var arrived = false

        if remote {
            for name in plan.download {
                if let tmp = try? await cloud.downloadImage(name: name), ImageStore.adopt(name, from: tmp) {
                    known.insert(name)
                    arrived = true
                }
            }
            for name in plan.upload {
                guard let file = ImageStore.url(name) else { continue }
                if (try? await cloud.uploadImage(name: name, file: file)) != nil { known.insert(name) }
            }
        }
        for name in plan.remove {
            // 通信を待っているあいだに、また付け直されたかもしれない
            guard !Attachments.referenced(snapshot.schedule).contains(name),
                  !ImageStore.fresh.contains(name) else { continue }
            if known.contains(name) {
                // iCloud から消せたときだけ手元も消す（消せなければ次の同期でやり直す）
                guard remote, (try? await cloud.deleteImage(name: name)) != nil else { continue }
                known.remove(name)
            }
            ImageStore.remove(name)
        }

        d.set(known.sorted(), forKey: Self.imagesOnServerKey)
        if arrived { imageTick += 1 }
    }

    /// 同期で書き換える直前に残した控え（新しい順）
    func backupCount() -> Int { store?.backups().count ?? 0 }

    /// いちばん新しい控えに戻す。**いまの中身も控えに残してから**戻す
    /// （戻すこと自体を取り消せないと、逃げ道が一方通行になる）
    func restoreNewestBackup() {
        guard let store, let newest = store.backups().first,
              let restored = try? store.loadBackup(newest) else { return }
        try? store.saveBackup(snapshot)
        snapshot = restored
        commit()
    }

    // MARK: - 拡張機能からの取り込み

    /// 拡張機能が書き出した JSON を取り込む。戻り値は画面に出す結果の文
    func importExtensionFile(_ url: URL) -> String {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let file = try JSONDecoder().decode(ExportFile.self, from: try Data(contentsOf: url))
            let before = (snapshot.schedule.count, snapshot.records.count)
            try? store?.saveBackup(snapshot)          // 取り込む前の中身も控えに残す
            snapshot = Merge.importing(local: snapshot, imported: file)
            commit()
            let added = snapshot.schedule.count - before.0
            let days = snapshot.records.count - before.1
            return String(localized: "予定を\(added)件、記録を\(days)日ぶん取り込みました。ほかの端末にも数秒で揃います。")
        } catch {
            return String(localized: "読み込めませんでした。うながすくん（拡張機能）の「データを書き出す」で作ったファイルを選んでください。")
        }
    }

    /// 変更のたびに上げる。続けて操作されたときに何度も上げないよう、少し待ってからにする
    private func schedulePush() {
        guard syncEnabled else { return }
        pushTask?.cancel()
        pushTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self else { return }
            await self.syncNow()
        }
    }

    // MARK: - 読むほう

    func today(now: Date = Date()) -> (todo: [TodayEntry], done: [TodayEntry]) {
        let r = Today.entries(schedule: snapshot.schedule, records: snapshot.records, now: now,
                              tagOrder: snapshot.tags.map(\.id))
        // 通知で選んだ「先にやる」を選んだ順に一番上へ、「あとでもう一度」は下へ（この端末だけの並び）
        let n = Nudges.load(now: now)
        guard !n.first.isEmpty || !n.later.isEmpty else { return r }
        let firsts = n.first.compactMap { id in r.todo.first { $0.item.id == id } }
        let laters = r.todo.filter { n.later[$0.item.id] != nil && !n.first.contains($0.item.id) }
            .sorted { (n.later[$0.item.id] ?? 0) < (n.later[$1.item.id] ?? 0) }
        let rest = r.todo.filter { !n.first.contains($0.item.id) && n.later[$0.item.id] == nil }
        return (firsts + rest + laters, r.done)
    }

    func streak(for item: Item, now: Date = Date()) -> Int {
        // 「🔥 に数えない」ラベル（買い物など）は 0 のまま。忘れても続けた日数は切れない
        if tag(for: item)?.countsStreak == false { return 0 }
        return Logic.streakFor(snapshot.records, item.id, now, item.days)
    }

    /// 登録済み一覧に出すもの。**今日の画面に出ているものは重ねて出さない**
    /// （同じものが2か所にあると、どちらを操作すればいいか迷う）
    func registered(now: Date = Date()) -> [Item] {
        let shown = Set((today(now: now).todo + today(now: now).done).map(\.item.id))
        return snapshot.schedule
            .filter { !shown.contains($0.id) && $0.origId == nil && !Logic.isArchived($0)
                      && !isPastOneOff($0, now: now) }
            .sorted { Logic.listSortMs($0, now, snapshot.records)
                        < Logic.listSortMs($1, now, snapshot.records) }
    }

    /// 日付が過ぎた「1回だけ」の予定か。拡張機能はこれを SW で「保管」に回して一覧から外す
    private func isPastOneOff(_ item: Item, now: Date) -> Bool {
        guard Logic.isOneOff(item), let d = item.date else { return false }
        return d < Logic.dateKey(now)
    }

    /// 日付が過ぎた「1回だけ」の予定（直近 `days` 日ぶん・新しい順）。
    /// 登録済みに残り続けると「まだやっていない」に見えるので別の欄に出し、
    /// できたかどうかをその場で付けられるようにする（2026-09-24 本人指摘）。それより前はカレンダーで
    func pastOneOffs(now: Date = Date(), days: Int = 14) -> [Item] {
        let floor = Logic.dateKey(Logic.day(now, plus: -days))
        return snapshot.schedule
            .filter { isPastOneOff($0, now: now) && $0.origId == nil && ($0.date ?? "") >= floor }
            .sorted { ($0.date ?? "") > ($1.date ?? "") }
    }

    // MARK: - ふりかえり

    /// その日にあった予定（1回だけ・保管済みを含む）
    func itemsOn(_ key: String) -> [Item] {
        Logic.itemsOnDay(snapshot.schedule, snapshot.records, key)
    }

    /// カレンダーで日を選んだときの一覧（その日の予定／予定に無いが付けられるもの）
    func dayLists(_ key: String) -> (main: [Item], others: [Item]) {
        LookBack.dayLists(snapshot.schedule, snapshot.records, key)
    }

    /// これから来る日の予定（カレンダーで先の日を押したとき）
    func plannedOn(_ key: String, now: Date = Date()) -> [Item] {
        Logic.plannedOnDay(snapshot.schedule, snapshot.records, key, now: now)
    }

    func mark(_ item: Item, on key: String) -> Mark? {
        snapshot.records[key]?[item.id]
    }

    /// カレンダーから記録を付け直す。同じものをもう一度押したら取り消し
    func toggle(_ item: Item, _ mark: Mark, on key: String) {
        let cleared = snapshot.records[key]?[item.id] == mark
        snapshot.setMark(cleared ? nil : mark, item: item.id, on: key)
        commit()
    }

    /// カレンダーの日の印。いまある予定の記録だけを数える
    func dayMark(_ key: String) -> Mark? {
        Logic.dayMark(snapshot.records, key, snapshot.schedule.map(\.id))
    }

    func doneCount(_ item: Item, weeks: Int, now: Date = Date()) -> Int {
        Logic.doneCountRecent(snapshot.records, item.id, now, weeks * 7)
    }

    func describe(_ item: Item, now: Date = Date()) -> String {
        Describe.schedule(item, records: snapshot.records, now: now)
    }

    /// 「◯日ごと」の次の目安日。それ以外は nil
    func nextDueText(for item: Item, now: Date = Date()) -> String? {
        guard Logic.isInterval(item), let info = Logic.intervalDueInfo(item, snapshot.records, now)
        else { return nil }
        // 「あと2日」だけでは次がいつか分からないので、日付を先に出す（拡張と同じ並び）
        if info.daysUntil > 0 {
            return String(localized: "\(Describe.short(Logic.day(now, plus: info.daysUntil)))・あと\(info.daysUntil)日")
        }
        if info.daysUntil == 0 { return String(localized: "今日が目安") }
        return String(localized: "\(-info.daysUntil)日すぎています")
    }

    // MARK: - 書くほう

    func add(_ item: Item) {
        let isFirst = snapshot.schedule.isEmpty
        snapshot.schedule.append(item)
        commit()
        // まだ聞いていなければ、ここで聞く。
        // 「予定が0件のときだけ」にすると、途中から使い始めた人に一生聞かないことになる
        _ = isFirst
        Task {
            if await notifier.authorizationStatus() == .notDetermined {
                _ = await notifier.requestPermission()
                reschedule()
            }
            await refreshNotificationState()
        }
    }

    /// 通知をオンにする導線。**まだ聞いていなければ聞く。断られていたら設定を開く。**
    /// macOS は一度 requestAuthorization しないと、システム設定の通知一覧にアプリ自体が並ばない。
    /// 「設定を開く」だけだと、行っても何も無い画面に着く
    func enableNotifications() async {
        if await notifier.authorizationStatus() == .notDetermined {
            _ = await notifier.requestPermission()
            reschedule()
        } else {
            Platform.openNotificationSettings()
        }
        await refreshNotificationState()
    }

    /// 通知が届く状態かを見に行く。アプリが前面に戻るたびに呼ぶ
    /// （設定アプリで切られていることがあるため）
    func refreshNotificationState() async {
        if Shot.fakeNotifications { notificationsWorking = true; return }
        let status = await notifier.authorizationStatus()
        notificationsWorking = (status == .authorized || status == .provisional)
    }

    /// 既にある予定を差し替える。ID は変えない（記録が ID で結びついているため）
    func update(_ item: Item) {
        guard let i = snapshot.schedule.firstIndex(where: { $0.id == item.id }) else { return }
        snapshot.schedule[i] = item
        commit()
    }

    func remove(_ item: Item) {
        snapshot.schedule.removeAll { $0.id == item.id }
        commit()
    }

    /// 「終わりにする」／「予定に戻す」。もうやらない予定を、消さずに一覧と通知から外す。
    /// 削除と違って名前と記録がカレンダーに残り、いつでも戻せる（2026-11-26 本人要望：
    /// 登録済みが 18 件に増え、減らす手段が削除しか無かった）
    func setEnded(_ item: Item, _ ended: Bool) {
        guard let i = snapshot.schedule.firstIndex(where: { $0.id == item.id }) else { return }
        snapshot.schedule[i].archived = ended
        commit()
    }

    /// 「終わった予定」の欄に出すもの。日付が過ぎた 1 回だけの予定は「過ぎた予定」とカレンダーの側なので除く
    /// （拡張機能から取り込んだデータは、過ぎた 1 回だけの予定がすべて archived になっている）
    func ended(now: Date = Date()) -> [Item] {
        snapshot.schedule
            .filter { Logic.isArchived($0) && $0.origId == nil && !isPastOneOff($0, now: now) }
            .sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
    }

    func record(_ item: Item, _ mark: Mark, now: Date = Date()) {
        Nudges.clear(item.id, now: now)
        snapshot.setMark(mark, item: item.id, on: Logic.dateKey(now))
        commit()
    }

    /// 「実際は…」の一言（休んだ日・過ぎて未記録の予定に付ける）
    func note(for item: Item, on key: String) -> String? {
        snapshot.notes[key]?[item.origId ?? item.id]
    }

    func setNote(_ text: String?, item: Item, on key: String) {
        snapshot.setNote(text, item: item.origId ?? item.id, on: key)
        commit()
    }

    // MARK: - ラベル

    /// 使うラベル一覧（自分で触るまでは既定の6つ）
    var tags: [Tag] { snapshot.effectiveTags }

    func tag(for item: Item) -> Tag? { snapshot.tag(for: item) }

    /// 予定が1つでも付いているラベルだけ（今日の絞り込みチップに出す）
    func tagsInUse() -> [Tag] {
        let used = Set(snapshot.schedule.filter { $0.origId == nil && !Logic.isArchived($0) }.compactMap(\.tagId))
        return tags.filter { used.contains($0.id) }
    }

    /// ラベル一覧を差し替える。消したラベルが付いていた予定は「ラベルなし」に戻す
    func setTags(_ newTags: [Tag]) {
        let ids = Set(newTags.map(\.id))
        snapshot.tags = newTags
        for i in snapshot.schedule.indices where snapshot.schedule[i].tagId.map({ !ids.contains($0) }) ?? false {
            snapshot.schedule[i].tagId = nil
        }
        commit()
        reschedule()
    }

    /// 「できた」を付けたあとの一言（こっそりお祝い）。記録を付けてから呼ぶ
    func cheerAfterDone(_ item: Item, now: Date = Date()) -> Cheer {
        CheerLogic.afterDone(item, schedule: snapshot.schedule, records: snapshot.records, now: now)
    }

    /// 「◯日ごと」で、済ませたのに付け忘れた日を選べる候補（昨日から新しい順・最大7日）
    func pastDoneCandidates(for item: Item, now: Date = Date()) -> [String] {
        Logic.pastDoneCandidates(item, snapshot.records, now)
    }

    /// 過去の日に「できた」を付ける。◯日ごとは基準日が動くので、次の目安日を言い切って返す
    /// （カードが今日の予定から消えることがあり、黙って消えると「無くなった」に見える）
    @discardableResult
    func recordPastDone(_ item: Item, on key: String, now: Date = Date()) -> String {
        snapshot.setMark(.done, item: item.id, on: key)
        commit()

        let dayText = Logic.parseDateKey(key).map(Describe.short) ?? key
        guard let info = Logic.intervalDueInfo(item, snapshot.records, now) else {
            return String(localized: "\(dayText) にできたと記録しました")
        }
        let due = Describe.short(Logic.day(now, plus: info.daysUntil))
        if info.daysUntil > Logic.intervalNoticeDays(item) {
            return String(localized: "\(dayText) にできたと記録しました。次の目安日は \(due) です")
        } else if info.daysUntil > 0 {
            return String(localized: "\(dayText) にできたと記録しました。次の目安日は \(due) なので、今日の予定に残ります")
        }
        return String(localized: "\(dayText) にできたと記録しました。目安日（\(due)）が来ているので、今日の予定に残ります")
    }

    /// 押し間違いを戻す。**記録を消すのは取り消しのときだけ**
    func undo(_ item: Item, now: Date = Date()) {
        snapshot.setMark(nil, item: item.id, on: Logic.dateKey(now))
        commit()
    }

    private func commit() {
        snapshot.updatedAt = Date().timeIntervalSince1970 * 1000
        try? store?.save(snapshot)
        reschedule()
        schedulePush()
    }

    /// 予定や記録が変わったら通知を丸ごと張り直す。
    /// iOS は予約ぶんを個別に直せないので、消して入れ直すのがいちばん確実
    func reschedule(now: Date = Date()) {
        let plan = NotificationPlan.build(
            schedule: snapshot.schedule, records: snapshot.records, now: now,
            preNoticeOn: preNoticeOn, preNoticeMin: preNoticeMin,
            tagNames: Dictionary(uniqueKeysWithValues: tags.map { ($0.id, $0.name) })
        )
        // 「あとでもう一度」のぶんを足す（張り直しで消えないように）。もう記録が付いた予定には出さない
        let names = Dictionary(uniqueKeysWithValues: tags.map { ($0.id, $0.name) })
        let today = snapshot.records[Logic.dateKey(now)] ?? [:]
        let again: [PlannedNotification] = Nudges.load(now: now).later.compactMap { id, ms in
            guard today[id] == nil, let item = snapshot.schedule.first(where: { $0.id == id }) else { return nil }
            return PlannedNotification(id: "later:\(id)", itemId: id, kind: .main,
                                       fireAt: Date(timeIntervalSince1970: ms / 1000),
                                       title: NotificationPlan.title(of: item, tagNames: names), detail: item.detail)
        }
        let all = (again + plan).sorted { $0.fireAt < $1.fireAt }.prefix(NotificationPlan.iosPendingLimit)
        Task { await notifier.replaceAll(with: Array(all)) }
    }
}
