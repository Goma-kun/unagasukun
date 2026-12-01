import XCTest
@testable import UnagasukunCore

final class MergeTests: XCTestCase {

    /// 同期でいちばんやってはいけないのが「記録が消える」こと。
    /// 片方にしかない記録は、必ず両方に残らなければならない
    func testRecordsAreUnionedNotOverwritten() {
        let a = Snapshot(records: ["2026-09-20": ["i1": .done]], updatedAt: 200)
        let b = Snapshot(records: ["2026-09-21": ["i1": .done]], updatedAt: 100)

        let m = Merge.snapshots(a, b)
        XCTAssertEqual(m.records["2026-09-20"]?["i1"], .done, "古いほうの記録も残る")
        XCTAssertEqual(m.records["2026-09-21"]?["i1"], .done)
    }

    /// 同じ日の同じ予定に別々の記録が付いたら「できた」を残す
    func testDoneWinsOverSkip() {
        let a = Snapshot(records: ["2026-09-20": ["i1": .done]], updatedAt: 100)
        let b = Snapshot(records: ["2026-09-20": ["i1": .skip]], updatedAt: 999)

        XCTAssertEqual(Merge.snapshots(a, b).records["2026-09-20"]?["i1"], .done)
        XCTAssertEqual(Merge.snapshots(b, a).records["2026-09-20"]?["i1"], .done, "順番を変えても同じ")
    }

    /// 予定のほうは新しいほうを丸ごと採る（消した予定が復活しないように）
    func testScheduleTakesTheNewerSide() {
        let old = Snapshot(schedule: [Item(id: "i1"), Item(id: "i2")], updatedAt: 100)
        let new = Snapshot(schedule: [Item(id: "i1")], updatedAt: 200)

        XCTAssertEqual(Merge.snapshots(old, new).schedule.map(\.id), ["i1"])
        XCTAssertEqual(Merge.snapshots(new, old).schedule.map(\.id), ["i1"], "順番を変えても同じ")
    }

    func testMergeIsOrderIndependentForRecords() {
        let a = Snapshot(records: ["d": ["x": .skip]], updatedAt: 1)
        let b = Snapshot(records: ["d": ["y": .done]], updatedAt: 2)
        XCTAssertEqual(Merge.snapshots(a, b).records, Merge.snapshots(b, a).records)
    }
}

final class NotificationPlanTests: XCTestCase {

    private func now() -> Date {
        var c = DateComponents(); c.year = 2026; c.month = 9; c.day = 21; c.hour = 10
        return Calendar.current.date(from: c)!
    }

    func testDailyPlanIsSortedAndCapped() {
        let items = (0..<10).map { Item(id: "i\($0)", label: "予定\($0)", time: "08:00") }
        let plan = NotificationPlan.build(schedule: items, records: [:], now: now(),
                                          preNoticeOn: false, horizonDays: 30)

        XCTAssertEqual(plan.count, NotificationPlan.iosPendingLimit, "iOSの上限でちょうど切れる")
        XCTAssertEqual(plan, plan.sorted { $0.fireAt == $1.fireAt ? $0.id < $1.id : $0.fireAt < $1.fireAt })
    }

    /// 済ませた予定の通知は出さない（責めない設計）
    func testDoneItemGetsNoNotificationThatDay() {
        let item = Item(id: "i1", label: "薬", time: "20:00")
        let today = Logic.dateKey(now())

        let withoutRecord = NotificationPlan.build(schedule: [item], records: [:], now: now(),
                                                   preNoticeOn: false, horizonDays: 1)
        let withDone = NotificationPlan.build(schedule: [item], records: [today: ["i1": .done]],
                                              now: now(), preNoticeOn: false, horizonDays: 1)
        XCTAssertGreaterThan(withoutRecord.count, withDone.count)
    }

    /// 予定ごとの早めのお知らせ。1時間前なら 09:00 に予告、0 なら設定がオンでも出さない
    func testPerItemPreNotice() {
        let hospital = Item(id: "h", label: "はなちゃん病院", time: "14:00", preNoticeMin: 60)
        let plan = NotificationPlan.build(schedule: [hospital], records: [:], now: now(),
                                          preNoticeOn: true, preNoticeMin: 10, horizonDays: 1)
        XCTAssertEqual(plan.map(\.kind), [.pre, .main])
        let c = Calendar.current.dateComponents([.hour, .minute], from: plan[0].fireAt)
        XCTAssertEqual([c.hour, c.minute], [13, 0])

        let quiet = Item(id: "q", label: "静か", time: "20:00", preNoticeMin: 0)
        XCTAssertEqual(NotificationPlan.build(schedule: [quiet], records: [:], now: now(),
                                              preNoticeOn: true, preNoticeMin: 10, horizonDays: 1).map(\.kind), [.main])

        let usual = Item(id: "u", label: "ふつう", time: "20:00")
        XCTAssertEqual(NotificationPlan.build(schedule: [usual], records: [:], now: now(),
                                              preNoticeOn: true, preNoticeMin: 10, horizonDays: 1).map(\.kind), [.pre, .main])
    }

    /// 時間帯（終了時刻つき）は、始まりと終わりの2回。済ませたら両方消える
    func testBlockGetsStartAndEndNotifications() {
        let item = Item(id: "i1", label: "ヤマト集荷", time: "14:00", endTime: "16:00")
        let plan = NotificationPlan.build(schedule: [item], records: [:], now: now(),
                                          preNoticeOn: false, horizonDays: 1)
        XCTAssertEqual(plan.map(\.kind), [.main, .end])
        let c = Calendar.current.dateComponents([.hour, .minute], from: plan[1].fireAt)
        XCTAssertEqual([c.hour, c.minute], [16, 0])

        let done = NotificationPlan.build(schedule: [item], records: [Logic.dateKey(now()): ["i1": .done]],
                                          now: now(), preNoticeOn: false, horizonDays: 1)
        XCTAssertTrue(done.isEmpty)

        // 終了が開始より前なら時間帯として扱わない（拡張機能と同じ）
        let bad = Item(id: "i2", label: "x", time: "14:00", endTime: "13:00")
        XCTAssertEqual(NotificationPlan.build(schedule: [bad], records: [:], now: now(),
                                              preNoticeOn: false, horizonDays: 1).map(\.kind), [.main])
    }

    /// 「◯日ごと」は済ませた日で目安日が動くので、先の回を決め打たない
    func testIntervalItemPlansOnlyOneOccurrence() {
        let item = Item(id: "i1", label: "点滴", time: "09:00",
                        intervalDays: 3, anchorDate: "2026-09-20")
        let plan = NotificationPlan.build(schedule: [item], records: [:], now: now(),
                                          preNoticeOn: false, horizonDays: 30)
        XCTAssertEqual(plan.filter { $0.kind == .main }.count, 1)
    }

    func testPreNoticeIsAddedWhenOn() {
        let item = Item(id: "i1", label: "散歩", time: "20:00")
        let plan = NotificationPlan.build(schedule: [item], records: [:], now: now(),
                                          preNoticeOn: true, preNoticeMin: 10, horizonDays: 1)
        let main = plan.first { $0.kind == .main }!
        let pre = plan.first { $0.kind == .pre }!
        XCTAssertEqual(main.fireAt.timeIntervalSince(pre.fireAt), 600, "ちょうど10分前")
    }

    func testDisabledAndArchivedAreSkipped() {
        let items = [
            Item(id: "off", time: "08:00", enabled: false),
            Item(id: "arch", time: "08:00", archived: true),
            Item(id: "copy", time: "08:00", origId: "i1"),
        ]
        XCTAssertTrue(NotificationPlan.build(schedule: items, records: [:], now: now(),
                                             preNoticeOn: false, horizonDays: 3).isEmpty)
    }
}

final class SnapshotStoreTests: XCTestCase {
    func testSaveAndLoadRoundTrip() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = SnapshotStore(url: dir.appendingPathComponent("snapshot.json"))
        XCTAssertEqual(try store.load(), Snapshot(), "無い状態でも落ちない")

        let snap = Snapshot(schedule: [Item(id: "i1", label: "薬", time: "20:00")],
                            records: ["2026-09-21": ["i1": .done]], updatedAt: 123)
        try store.save(snap)
        XCTAssertEqual(try store.load(), snap)
    }
}

/// 記録が消えたときに戻せる場所があるか。
/// Merge も SyncPlan もテストしてあるが、それでも間違えたときの逃げ道は別に要る。
final class BackupTests: XCTestCase {

    private func makeStore() -> (SnapshotStore, URL) {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (SnapshotStore(url: dir.appendingPathComponent("snapshot.json")), dir)
    }

    func testBackupRoundTrip() throws {
        let (store, dir) = makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let snap = Snapshot(schedule: [Item(id: "a", label: "薬")],
                            records: ["2026-09-21": ["a": .done]], updatedAt: 1)
        try store.saveBackup(snap)

        let files = store.backups()
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(try store.loadBackup(files[0]), snap)
    }

    /// 古いものから消えて、**新しい順**に並ぶ
    func testKeepsNewestFive() throws {
        let (store, dir) = makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let base = Date(timeIntervalSince1970: 1_700_000_000)
        for i in 0..<8 {
            try store.saveBackup(Snapshot(updatedAt: Double(i)),
                                 at: base.addingTimeInterval(Double(i)))
        }
        let files = store.backups()
        XCTAssertEqual(files.count, SnapshotStore.backupLimit)
        XCTAssertEqual(try store.loadBackup(files[0]).updatedAt, 7, "いちばん新しいものが先頭")
        XCTAssertEqual(try store.loadBackup(files.last!).updatedAt, 3, "古い3件は消えている")
    }

    func testBackupsAreEmptyBeforeAnySave() {
        let (store, dir) = makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertTrue(store.backups().isEmpty, "無い状態でも落ちない")
    }
}

/// 拡張機能からの取り込み。片方が丸ごと消える形になっていないこと
final class ImportTests: XCTestCase {

    /// 拡張の JSON は false のキーを省くことがある。それでも読める
    func testDecodesExtensionJSONWithMissingBools() throws {
        let json = """
        {"schedule":[{"id":"a","label":"薬","time":"08:00","days":[]},
                     {"id":"b","label":"点滴","time":"09:00","intervalDays":4,"anchorDate":"2026-09-21","detail":"左脚"}],
         "records":{"2026-09-22":{"a":"done"}},
         "notes":{"2026-09-22":{"a":"ok"}}}
        """
        let f = try JSONDecoder().decode(ExportFile.self, from: Data(json.utf8))
        XCTAssertEqual(f.schedule.count, 2)
        XCTAssertTrue(f.schedule[0].enabled, "無ければ有効")
        XCTAssertFalse(f.schedule[0].anytime)
        XCTAssertEqual(f.schedule[1].intervalDays, 4)
        XCTAssertEqual(f.schedule[1].detail, "左脚", "詳細メモを捨てない")
    }

    func testImportAddsMissingItemsAndKeepsLocalOnes() {
        let local = Snapshot(schedule: [Item(id: "a", label: "手元で直した名前")],
                             records: ["2026-09-20": ["a": .skip]], updatedAt: 1)
        let imported = ExportFile(schedule: [Item(id: "a", label: "拡張の名前"), Item(id: "b", label: "点滴")],
                                  records: ["2026-09-20": ["a": .done], "2026-09-21": ["b": .done]])
        let m = Merge.importing(local: local, imported: imported)
        XCTAssertEqual(m.schedule.map(\.id), ["a", "b"])
        XCTAssertEqual(m.schedule[0].label, "手元で直した名前", "同じIDは手元を残す")
        XCTAssertEqual(m.records["2026-09-20"]?["a"], .done, "同じ日は「できた」が残る")
        XCTAssertEqual(m.records["2026-09-21"]?["b"], .done)
    }

    /// 拡張機能の「実際は…」（notes）も取り込む。手元にある日は手元を残す
    func testImportBringsNotes() throws {
        let json = #"{"schedule":[],"records":{},"notes":{"2026-09-20":{"a":"休憩"},"2026-09-21":{"a":"別の作業"}}}"#
        let f = try JSONDecoder().decode(ExportFile.self, from: Data(json.utf8))
        var local = Snapshot()
        local.setNote("気分が乗らず", item: "a", on: "2026-09-21", at: 1)
        let m = Merge.importing(local: local, imported: f)
        XCTAssertEqual(m.notes["2026-09-20"]?["a"], "休憩")
        XCTAssertEqual(m.notes["2026-09-21"]?["a"], "気分が乗らず")
    }

    func testImportIntoEmptyTakesEverything() {
        let imported = ExportFile(schedule: [Item(id: "x"), Item(id: "y")], records: ["d": ["x": .done]])
        let m = Merge.importing(local: Snapshot(), imported: imported)
        XCTAssertEqual(m.schedule.count, 2)
        XCTAssertEqual(m.records.count, 1)
    }
}

final class TagTests: XCTestCase {
    /// ラベルを足す前に保存したファイル（tags キー無し）も読める。無ければ既定の6つを使う
    func testSnapshotWithoutTagsDecodesAndUsesDefaults() throws {
        let json = #"{"schedule":[{"id":"a","label":"x"}],"records":{}}"#.data(using: .utf8)!
        let s = try JSONDecoder().decode(Snapshot.self, from: json)
        XCTAssertEqual(s.tags, [])
        XCTAssertEqual(s.effectiveTags, Tag.defaults)
        XCTAssertNil(s.schedule[0].tagId)
    }

    func testItemTagIdRoundTripsAndOldTagIdResolvesToNil() throws {
        var s = Snapshot(schedule: [Item(id: "a", label: "牛乳", tagId: "tag-shopping")])
        let data = try JSONEncoder().encode(s)
        let back = try JSONDecoder().decode(Snapshot.self, from: data)
        XCTAssertEqual(back.schedule[0].tagId, "tag-shopping")
        XCTAssertEqual(back.tag(for: back.schedule[0])?.name, "買い物")
        // ラベルを消したあとに id だけ残っていても nil（落ちない・変な色にならない）
        s.tags = [Tag(id: "t1", name: "猫", color: "teal")]
        XCTAssertNil(s.tag(for: s.schedule[0]))
    }

    /// 同期は schedule と同じく「新しいほうのラベル一覧」を採る
    func testMergeTakesTagsFromTheNewerSide() {
        let old = Snapshot(updatedAt: 1, tags: [Tag(id: "t1", name: "古い", color: "red")])
        let new = Snapshot(updatedAt: 2, tags: [Tag(id: "t1", name: "新しい", color: "blue")])
        XCTAssertEqual(Merge.snapshots(old, new).tags.first?.name, "新しい")
        XCTAssertEqual(Merge.snapshots(new, old).tags.first?.name, "新しい")
    }

    /// 拡張機能から取り込んでも、手元のラベル一覧は消えない（拡張の JSON にはラベルが無い）
    func testImportKeepsLocalTags() throws {
        let local = Snapshot(tags: [Tag(id: "t1", name: "猫", color: "teal")])
        let file = try JSONDecoder().decode(ExportFile.self, from: #"{"schedule":[],"records":{}}"#.data(using: .utf8)!)
        XCTAssertEqual(Merge.importing(local: local, imported: file).tags.count, 1)
    }

    func testNotificationTitleGetsTagName() {
        let item = Item(id: "a", label: "牛乳", tagId: "tag-shopping")
        XCTAssertEqual(NotificationPlan.title(of: item, tagNames: ["tag-shopping": "買い物"]), "買い物：牛乳")
        XCTAssertEqual(NotificationPlan.title(of: item, tagNames: [:]), "牛乳")
    }
}

final class AttachmentsTests: XCTestCase {

    func testFileNameComesFromContent() {
        let a = Attachments.fileName(for: Data("abc".utf8))
        XCTAssertEqual(a, Attachments.fileName(for: Data("abc".utf8)), "同じ中身は同じ名前")
        XCTAssertNotEqual(a, Attachments.fileName(for: Data("abd".utf8)))
        XCTAssertTrue(Attachments.isValidName(a))
    }

    /// 同期で届いた名前をパスに使うので、形の違うものは通さない
    func testRejectsNamesThatCouldLeaveTheFolder() {
        for bad in ["../../snapshot.json", "a.jpg", String(repeating: "g", count: 32) + ".jpg",
                    String(repeating: "a", count: 31) + "/.jpg", String(repeating: "A", count: 32) + ".jpg"] {
            XCTAssertFalse(Attachments.isValidName(bad), bad)
        }
    }

    func testItemKeepsImagesThroughJSONAndDropsBadNames() throws {
        let good = Attachments.fileName(for: Data("x".utf8))
        let json = #"{"id":"i1","label":"読む","images":["\#(good)","../evil.jpg"]}"#
        let item = try JSONDecoder().decode(Item.self, from: Data(json.utf8))
        XCTAssertEqual(item.images, [good])
        let back = try JSONDecoder().decode(Item.self, from: JSONEncoder().encode(item))
        XCTAssertEqual(back.images, [good])
        // 画像の無い予定はこれまでと同じ形（キーごと無い）
        let plain = try JSONDecoder().decode(Item.self, from: Data(#"{"id":"i2"}"#.utf8))
        XCTAssertNil(plain.images)
        XCTAssertFalse(String(data: try JSONEncoder().encode(plain), encoding: .utf8)!.contains("images"))
    }

    func testPlanDownloadsUploadsAndRemoves() {
        let n = (0..<5).map { Attachments.fileName(for: Data("\($0)".utf8)) }
        let schedule = [Item(id: "a", images: [n[0], n[1]]), Item(id: "b", images: [n[2]])]
        let plan = Attachments.plan(schedule: schedule, local: [n[1], n[2], n[3], n[4]],
                                    uploaded: [n[2]], fresh: [n[4]])
        XCTAssertEqual(plan.download, [n[0]], "ほかの端末で付けた分を取ってくる")
        XCTAssertEqual(plan.upload, [n[1]], "まだ上げていない分だけ上げる")
        XCTAssertEqual(plan.remove, [n[3]], "使われていない分を消す。付けたばかりの分は残す")
    }
}
