import SwiftUI

/// 予定の登録と編集。繰り返しは**4択のタブ**（1回だけ／毎日／曜日で／◯日ごと）。
/// 「毎日」は「毎週」の中に入れない。毎日にしたい人が「毎週」を押すとは思いつかないため（2026-11-24 本人指摘）。
/// 選んだ結果は**必ずプレビュー帯に日本語で言い切る**（「3日ごとって何日空くの？」を日付で潰す）。
struct PlanFormView: View {
    /// 編集するとき。新規なら nil
    var editing: Item? = nil
    /// 新規のフォームに最初から入れておく中身（撮影用。`editing` と違い「予定を追加」のまま）
    var preset: Item? = nil

    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var confirmingDelete = false

    enum Repeat: CaseIterable {
        case once, daily, weekly, interval
        var title: String {
            switch self {
            case .once: return String(localized: "1回だけ")
            case .daily: return String(localized: "毎日")
            case .weekly: return String(localized: "曜日で")
            case .interval: return String(localized: "◯日ごと")
            }
        }
    }

    @State private var label = ""
    /// 詳細メモ（任意）。拡張機能と同じ項目で、今日のカードと通知の本文に出す
    @State private var detail = ""
    /// 添付した画像の名前（スクリーンショットなど）。今日のカードに小さく出る
    @State private var images: [String] = []
    @State private var mode: Repeat = .once
    @State private var time = Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: Date())!
    @State private var noTime = false
    /// 新しく作るときの「いつでも大丈夫」の初期値は、前回の選択に合わせる（いつでもの予定が多い人は毎回オンから始まる）
    @AppStorage("lastNoTime") private var lastNoTime = false
    /// Mac でシートがウィンドウより大きいと「やめる」「保存」が外に隠れて閉じられなくなる（2026-10-11 本人報告）。
    /// 呼び出し元のウィンドウの大きさを受け取り、それに収める
    var maxSize: CGSize? = nil
    /// 親ウィンドウの実際の大きさ（Mac）。**作られる時点（シートが開く前）に取る。**
    /// 開いたあとに縮めると、最初に大きく開いた分だけ中身が上にスクロールして題名が隠れる（2026-10-11 本人報告）
    @State private var hostSize: CGSize? = nil

    init(editing: Item? = nil, preset: Item? = nil, maxSize: CGSize? = nil) {
        self.editing = editing
        self.preset = preset
        self.maxSize = maxSize
        #if os(macOS)
        let host = NSApp.keyWindow ?? NSApp.mainWindow
            ?? NSApp.windows.first { $0.isVisible && $0.sheetParent == nil && !($0 is NSPanel) }
        _hostSize = State(initialValue: host?.frame.size)
        #endif
    }
    /// Mac: 開いた瞬間に「やること」へ自動で焦点が当たると、題名の下まで中身がスクロールして上が隠れる
    /// （2026-10-11 本人報告）。描画が落ち着いてから焦点を当てる
    @FocusState private var labelFocused: Bool
    /// 終了時刻も決める（「14〜16時の集荷」のような時間帯。2026-09-24 本人要望）
    @State private var hasEnd = false
    /// この予定だけの早めのお知らせ（分）。nil は設定どおり、0 は出さない
    @State private var preNotice: Int? = nil
    @State private var endTime = Calendar.current.date(bySettingHour: 10, minute: 0, second: 0, of: Date())!
    @State private var date = Date()
    /// 新しく登録するときの「1回だけ」で選んだ日（複数可）。選んだ日の数だけ予定を作る
    @State private var dateKeys: Set<String> = [Logic.dateKey(Date())]
    @State private var days: Set<Int> = []
    @State private var intervalDays = 3
    @State private var enabled = true
    /// 「しばらく休む」の再開日を決めるか・その日。決めなければ自分で戻すまで休み
    @State private var hasResume = false
    @State private var resumeDay = Logic.day(Date(), plus: 7)
    /// ラベル（`Tag.id`）。無ければ nil
    @State private var tagId: String? = nil
    @State private var editingTags = false

    private var weekdayNames: [String] { Describe.weekdayNames }
    private let intervalChoices = [1, 2, 3, 4, 6, 7, 14, 30]

    var body: some View {
        #if os(macOS)
        // Mac はシートの中に自前の題名と下のボタン列を置く。NavigationStack の題名バーを使うと、
        // 高さを絞ったときに中身が題名バーの下に潜って上が隠れた（2026-10-11 本人報告）
        VStack(spacing: 0) {
            HStack {
                Text(editing == nil ? String(localized: "予定を追加") : String(localized: "予定を編集"))
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
            ScrollViewReader { proxy in
                formBody
                    .formStyle(.grouped)
                    .onAppear {
                        // 開いた直後に中身が少し上へスクロールして「やること」が隠れることがあるので、先頭へ戻す
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                            proxy.scrollTo("form-top", anchor: .top)
                        }
                    }
            }
            Divider()
            HStack {
                Spacer()
                Button("やめる") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(editing == nil ? String(localized: "追加") : String(localized: "保存")) { save() }
                    .disabled(!canSave)
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
        }
        .planFormMaxSize(hostSize ?? maxSize)
            .onAppear {
                load(); if Shot.tagEditor { editingTags = true }
                #if os(macOS)
                // init で取れていなければここで（シート自身は sheetParent を持つので除く）
                if hostSize == nil {
                    hostSize = NSApp.windows.first { $0.isVisible && $0.sheetParent == nil && !($0 is NSPanel) }?.frame.size
                }
                // 焦点は描画が落ち着いてから（新しく作るときだけ。編集は名前を打ち直すことが少ない）
                if editing == nil {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { labelFocused = true }
                }
                #endif
            }
            .sheet(isPresented: $editingTags) { TagEditorView() }
            .confirmationDialog("この予定を削除しますか？", isPresented: $confirmingDelete,
                                titleVisibility: .visible) {
                Button("削除する", role: .destructive) {
                    if let editing { model.remove(editing) }
                    dismiss()
                }
                Button("やめる", role: .cancel) {}
            } message: {
                Text("これまでの記録は残ります。")
            }
        #else
        NavigationStack {
            ScrollViewReader { proxy in
                formBody
                    .onAppear {
                        // 撮影用（DEBUG のみ）: 繰り返しの欄まで下げた状態で始める
                        if Shot.formPreset != nil {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                                proxy.scrollTo("form-repeat", anchor: .center)
                            }
                        }
                        if Shot.editLabel != nil && !Shot.viewer {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                                proxy.scrollTo("form-end", anchor: .bottom)
                            }
                        }
                    }
            }

            // macOS のシートは中身の幅で決まり、既定の「列」スタイルだと左右のラベルが枠からはみ出す。
            // 設定画面と同じ grouped にして幅を決める（2026-09-26 Mac App Store 用の撮影で発覚）
            #if os(macOS)
            .formStyle(.grouped)
            .frame(minWidth: 540, idealWidth: 540, minHeight: 620)
            #endif
            .navigationTitle(editing == nil ? String(localized: "予定を追加") : String(localized: "予定を編集"))
            .compactNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("やめる") { dismiss() }
                        .keyboardShortcut(.cancelAction)   // Esc で閉じられる（ボタンが見えなくても逃げられる）
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(editing == nil ? String(localized: "追加") : String(localized: "保存")) { save() }
                        .disabled(!canSave)
                        .keyboardShortcut(.return, modifiers: .command)   // ⌘↩ で保存
                }
            }
            .onAppear {
                load(); if Shot.tagEditor { editingTags = true }
                #if os(macOS)
                // init で取れていなければここで（シート自身は sheetParent を持つので除く）
                if hostSize == nil {
                    hostSize = NSApp.windows.first { $0.isVisible && $0.sheetParent == nil && !($0 is NSPanel) }?.frame.size
                }
                // 焦点は描画が落ち着いてから（新しく作るときだけ。編集は名前を打ち直すことが少ない）
                if editing == nil {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { labelFocused = true }
                }
                #endif
            }
            .sheet(isPresented: $editingTags) { TagEditorView() }
            .confirmationDialog("この予定を削除しますか？", isPresented: $confirmingDelete,
                                titleVisibility: .visible) {
                Button("削除する", role: .destructive) {
                    if let editing { model.remove(editing) }
                    dismiss()
                }
                Button("やめる", role: .cancel) {}
            } message: {
                Text("これまでの記録は残ります。")
            }
        }
        #endif
    }

    /// 入力欄の本体（Mac と iPhone で共通）
    private var formBody: some View {
            Form {
                // 並びは「やること → 詳細 → ラベル → 時刻 → 繰り返し → プレビュー」（詳細は名前のすぐ下が便利・2026-10-11 本人）。
                // ラベルは開いた最初の画面で選べるよう上に置く。下にあるとスクロールしないと見えず、
                // 買い物などをさっと付けられない（2026-10-31 本人要望）。
                // 「いつでも大丈夫」と日付も上のほうで決めて、さっと作れるように（2026-10-11 本人要望）
                Section {
                    TextField("やること", text: $label)
                        .font(.system(size: 16))
                        .focused($labelFocused)
                }
                .id("form-top")

                Section {
                    TextField("詳細", text: $detail,
                              prompt: Text("詳細（任意）メモや手順など。今日の予定と通知に出ます"),
                              axis: .vertical)
                        .font(.system(size: 14))
                        .lineLimit(2...5)
                        .onChange(of: detail) { _, v in
                            // 拡張機能と同じ上限（300字）。通知の本文に載せるので長すぎないように
                            if v.count > 300 { detail = String(v.prefix(300)) }
                        }
                } header: {
                    Text("詳細")
                }

                Section {
                    AttachmentField(names: $images)
                } header: {
                    Text("画像")
                } footer: {
                    Text("スクリーンショットなどを \(Attachments.maxPerItem) 枚まで付けられます。今日の予定に小さく出て、押すと大きく読めます。")
                }

                Section {
                    TagPickerRow(tags: model.tags, selected: $tagId)
                    Button("ラベルを整える…") { editingTags = true }
                        .font(.system(size: 13))
                } header: {
                    Text("ラベル")
                } footer: {
                    Text("色の目印です。今日の画面で絞り込めます。")
                }

                Section {
                    Toggle("いつでも大丈夫（時刻は決めない）", isOn: $noTime)
                    if !noTime {
                        TimeField(title: hasEnd ? String(localized: "開始") : String(localized: "時刻"), date: $time)
                        Toggle("終了時刻も決める", isOn: $hasEnd)
                            // チェックを入れた瞬間から意味のある値に。初期値のままだと開始より前で
                            // 赤字が出る（2026-09-24 本人指摘）
                            .onChange(of: hasEnd) { _, on in if on { ensureEndAfterStart() } }
                            .onChange(of: time) { _, _ in if hasEnd { ensureEndAfterStart() } }
                        if hasEnd {
                            TimeField(title: String(localized: "終了"), date: $endTime)
                            if !endValid {
                                Text("終了は開始より後の時刻にしてください。")
                                    .font(.system(size: 13))
                                    .foregroundStyle(Theme.danger)
                            }
                        }
                        preNoticeChips
                    }
                } header: {
                    Text("時刻")
                } footer: {
                    if !noTime && hasEnd {
                        Text("時間帯のあいだは「進行中」と出ます。終わりに「できましたか？」とお知らせします。")
                    }
                }

                Section("繰り返し") {
                    Picker("", selection: $mode) {
                        ForEach(Repeat.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    switch mode {
                    case .once:
                        if editing == nil {
                            // 新しく作るときは複数の日を選べる（今日と明日だけ、など）
                            MultiDateField(title: String(localized: "日付"), keys: $dateKeys)
                            Text("日をいくつか選ぶと、選んだ日の数だけ同じ予定を作ります。")
                                .font(.system(size: 12))
                                .foregroundStyle(Theme.muted)
                        } else {
                            DateField(title: String(localized: "日付"), date: $date)
                        }
                    case .daily:
                        EmptyView()
                    case .weekly:
                        weekdayChips
                    case .interval:
                        intervalChips
                    }
                }
                .id("form-repeat")

                Section {
                    Text(preview)
                        .font(.system(size: 14))
                        .foregroundStyle(Theme.tint)
                }

                if let editing {
                    if editing.archived {
                        // 終わった予定を開いたとき。戻すとまた今日の予定と通知に出る
                        Section {
                            Button("予定に戻す") {
                                model.setEnded(editing, false)
                                dismiss()
                            }
                        } footer: {
                            Text("終わりにした予定です。戻すと、また今日の予定と通知に出ます。")
                        }
                    } else {
                        Section {
                            Toggle("しばらく休む", isOn: Binding(get: { !enabled },
                                                           set: { enabled = !$0 }))
                            if !enabled {
                                Toggle("再開する日を決める", isOn: $hasResume)
                                if hasResume {
                                    DateField(title: String(localized: "再開する日"), date: $resumeDay)
                                    if !resumeValid {
                                        Text("再開する日は明日より先の日にしてください。")
                                            .font(.system(size: 13))
                                            .foregroundStyle(Theme.danger)
                                    }
                                }
                            }
                        } footer: {
                            Text(!enabled && hasResume && resumeValid
                                 ? String(localized: "\(Describe.short(resumeDay)) になると自動で戻り、今日の予定と通知に出ます。記録はそのまま残ります。")
                                 : String(localized: "一覧と通知から外れます。記録はそのまま残ります。"))
                        }

                        // 削除の手前に置く。戻せるので確認は挟まない（消さずに片づける道・2026-11-26）
                        Section {
                            Button("終わりにする") {
                                model.setEnded(editing, true)
                                dismiss()
                            }
                        } footer: {
                            Text("もうやらない予定を片づけます。記録は残り、「終わった予定」からいつでも戻せます。")
                        }
                    }

                    Section {
                        Button("この予定を削除する", role: .destructive) { confirmingDelete = true }
                    }
                    .id("form-end")
                }
            }
    }

    /// 編集のとき、いまの内容をフォームに写す
    private func load() {
        // 新しく作るときは、前回「いつでも大丈夫」にしたかどうかを引き継ぐ
        if editing == nil && preset == nil { noTime = lastNoTime }
        guard let item = editing ?? preset else { return }
        label = item.label
        detail = item.detail ?? ""
        images = item.images ?? []
        tagId = item.tagId
        enabled = item.enabled
        hasResume = false
        resumeDay = Logic.day(Date(), plus: 7)
        if !item.enabled, let d = Logic.parseDateKey(item.resumeDate) {
            hasResume = true
            resumeDay = d
        }
        noTime = Logic.isAnytime(item)
        // 前に開いた予定の状態を引きずらないよう、毎回すべて入れ直す
        hasEnd = false
        days = []
        preNotice = item.preNoticeMin
        if let t = item.time, let d = Logic.parseTime(t) {
            time = Logic.at(Date(), hour: d.0, minute: d.1)
        }
        if let e = item.endTime, let d = Logic.parseTime(e) {
            hasEnd = true
            endTime = Logic.at(Date(), hour: d.0, minute: d.1)
        }
        if Logic.isInterval(item) {
            mode = .interval
            intervalDays = item.intervalDays ?? 3
        } else if let days = item.days, !days.isEmpty, Set(days).count < 7 {
            mode = .weekly
            self.days = Set(days)
        } else if Logic.isOneOff(item) {
            mode = .once
            if let d = Logic.parseDateKey(item.date) { date = d }
        } else {
            // 曜日が 7 つ全部、または旧来の「曜日なし＝毎日」は、どちらも「毎日」のタブで見せる
            mode = .daily
        }
    }

    // MARK: - 部品

    /// よくある型を名前で先に見せる（Apple のリマインダーの「平日／週末」と同じ）。
    /// 曜日の丸だけだと「土日だけ繰り返せる」ことに気づけない（2026-10-03 本人指摘）。
    /// 「毎日」はここでなく上のタブにある（2026-11-24）
    private let weekdayPresets: [(name: String, days: Set<Int>)] = [
        (String(localized: "平日"), Set(1...5)), (String(localized: "週末"), [0, 6]),
    ]

    private var weekdayChips: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                ForEach(weekdayPresets, id: \.name) { p in
                    let on = days == p.days
                    Button { days = p.days } label: {
                        Text(p.name)
                            .font(.system(size: 13, weight: .medium))
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(on ? Theme.navy : Theme.bg, in: Capsule())
                            .foregroundStyle(on ? .white : Theme.muted)
                    }
                    .buttonStyle(.plain)
                }
                Spacer(minLength: 0)
            }
            weekdayCircles
        }
    }

    private var weekdayCircles: some View {
        HStack(spacing: 6) {
            ForEach(0..<7, id: \.self) { d in
                Button {
                    if days.contains(d) { days.remove(d) } else { days.insert(d) }
                } label: {
                    Text(weekdayNames[d])
                        .font(.system(size: 14, weight: .medium))
                        .frame(width: 36, height: 36)
                        .background(days.contains(d) ? Theme.navy : Theme.bg, in: Circle())
                        .foregroundStyle(days.contains(d) ? .white : Theme.muted)
                }
                .buttonStyle(.plain)
            }
        }
    }

    /// 早めのお知らせ。病院の予約のように「1時間前に知りたい」予定のため（2026-10-03 本人要望）。
    /// 「設定どおり」が既定で、設定画面の分数（既定10分前）に従う
    private let preNoticeChoices: [(name: String, min: Int?)] = [
        (String(localized: "設定どおり"), nil), (String(localized: "なし"), 0), (String(localized: "15分前"), 15), (String(localized: "30分前"), 30),
        (String(localized: "1時間前"), 60), (String(localized: "2時間前"), 120), (String(localized: "3時間前"), 180),
    ]

    /// 「設定どおり」が何分前なのかをその場で見せる（2026-10-03 本人指摘）
    private var defaultPreNoticeName: String {
        guard model.preNoticeOn else { return String(localized: "設定どおり（なし）") }
        let m = model.preNoticeMin
        return String(localized: "設定どおり（\(beforeText(m))）")
    }

    /// 「15分前」「1時間前」
    private func beforeText(_ m: Int) -> String {
        m % 60 == 0 ? String(localized: "\(m / 60)時間前") : String(localized: "\(m)分前")
    }

    private var preNoticeChips: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("早めのお知らせ")
                .font(.system(size: 13))
                .foregroundStyle(Theme.muted)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 4), spacing: 8) {
                ForEach(preNoticeChoices, id: \.name) { c in
                    let on = c.min == preNotice
                    Button { preNotice = c.min } label: {
                        Text(c.min == nil ? defaultPreNoticeName : c.name)
                            .font(.system(size: 13, weight: .medium))
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)   // 「設定どおり（10分前）」が2行に折れないように
                            .padding(.horizontal, 4)
                            .frame(maxWidth: .infinity).frame(height: 32)
                            .background(on ? Theme.navy : Theme.bg, in: RoundedRectangle(cornerRadius: 8))
                            .foregroundStyle(on ? .white : Theme.muted)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var intervalChips: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 4), spacing: 8) {
            ForEach(intervalChoices, id: \.self) { n in
                Button { intervalDays = n } label: {
                    Text("\(n)日")
                        .font(.system(size: 14, weight: .medium))
                        .frame(maxWidth: .infinity).frame(height: 34)
                        .background(intervalDays == n ? Theme.navy : Theme.bg,
                                    in: RoundedRectangle(cornerRadius: 8))
                        .foregroundStyle(intervalDays == n ? .white : Theme.muted)
                }
                .buttonStyle(.plain)
            }
        }
    }

    /// **選んだ結果を日本語で言い切る。** 読み違えはここで潰す
    private var preview: String {
        switch mode {
        case .once:
            guard editing == nil else { return String(localized: "→ \(dateText(date)) に1回だけ。") + timeSentence }
            let ds = dateKeys.sorted().compactMap { Logic.parseDateKey($0) }
            if ds.isEmpty { return String(localized: "→ 日付を選んでください。") }
            if ds.count == 1 { return String(localized: "→ \(dateText(ds[0])) に1回だけ。") + timeSentence }
            let list = ds.prefix(4).map(dateText).joined(separator: Describe.sep) + (ds.count > 4 ? String(localized: " ほか") : "")
            return String(localized: "→ \(list) の\(ds.count)日に、1回ずつ。") + timeSentence
        case .daily:
            return String(localized: "→ \(String(localized: "毎日")) に繰り返します。") + timeSentence
        case .weekly:
            guard !days.isEmpty else { return String(localized: "→ 曜日を選んでください。") }
            let names = days.sorted().map { weekdayNames[$0] }.joined(separator: Describe.sep)
            let how = days.count == 7 ? String(localized: "毎日") : String(localized: "毎週 \(names)")
            return String(localized: "→ \(how) に繰り返します。") + timeSentence
        case .interval:
            // 「3日ごと」は、間の日数で数える人（「3日空けて」）には1日ずれて伝わる。
            // 「3日に1回」＋「間は2日空きます」＋実際の日付3つ、で読み違えの余地を消す
            let base = editing?.anchorDate.flatMap(Logic.parseDateKey) ?? Date()
            let dates = (1...3).map { dateText(Logic.day(base, plus: intervalDays * $0)) }
            return String(localized: "→ \(Describe.rhythm(intervalDays))。\(dates.joined(separator: " → ")) と続きます。「できた」を押した日から数え直します。")
                + timeSentence
        }
    }

    private var timeSentence: String {
        if noTime { return String(localized: "いつでも大丈夫。済ませるまで今日の予定に残ります。") }
        let base = hasEnd
            ? String(localized: "\(hhmm)〜\(endHHMM) の時間帯。始まりと終わりにお知らせします。")
            : String(localized: "\(hhmm) にお知らせします。")
        return base + preNoticeSentence
    }

    private var preNoticeSentence: String {
        guard let m = preNotice else {
            guard model.preNoticeOn else { return "" }
            let g = model.preNoticeMin
            return String(localized: "\(beforeText(g))にもお知らせします（設定どおり）。")
        }
        if m == 0 { return String(localized: "早めのお知らせは出しません。") }
        return String(localized: "\(beforeText(m))にもお知らせします。")
    }

    private var hhmm: String { Self.hhmm(time) }
    private var endHHMM: String { Self.hhmm(endTime) }
    private var endValid: Bool { !hasEnd || Logic.isValidEndTime(hhmm, endHHMM) }

    /// 終了が開始以前なら「開始の1時間後」にする。日をまたぐなら 23:59 で止める
    private func ensureEndAfterStart() {
        guard !endValid || endHHMM <= hhmm else { return }
        let c = Calendar.current.dateComponents([.hour, .minute], from: time)
        let h = c.hour ?? 0, m = c.minute ?? 0
        endTime = h < 23 ? Logic.at(Date(), hour: h + 1, minute: m) : Logic.at(Date(), hour: 23, minute: 59)
    }

    private static func hhmm(_ d: Date) -> String {
        let c = Calendar.current.dateComponents([.hour, .minute], from: d)
        return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
    }

    private func dateText(_ d: Date) -> String { Describe.short(d) }

    private var canSave: Bool {
        guard !label.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        if mode == .weekly && days.isEmpty { return false }
        if mode == .once && editing == nil && dateKeys.isEmpty { return false }
        if !noTime && !endValid { return false }
        if !enabled && hasResume && !resumeValid { return false }
        return true
    }

    /// 再開日は明日より先。今日以前だと、保存したとたんに戻ってしまう
    private var resumeValid: Bool { Logic.dateKey(resumeDay) > Logic.dateKey(Date()) }

    private func save() {
        var item = Item(id: editing?.id ?? UUID().uuidString,
                        label: label.trimmingCharacters(in: .whitespaces))
        item.enabled = enabled
        item.resumeDate = (!enabled && hasResume) ? Logic.dateKey(resumeDay) : nil
        item.origId = editing?.origId
        item.archived = editing?.archived ?? false
        item.targetMin = editing?.targetMin
        let memo = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        item.detail = memo.isEmpty ? nil : memo
        item.images = images.isEmpty ? nil : images
        item.tagId = tagId
        if noTime {
            item.anytime = true
        } else {
            item.time = hhmm
            item.endTime = hasEnd ? endHHMM : nil
            item.preNoticeMin = preNotice
        }
        switch mode {
        case .once:
            item.date = editing == nil ? (dateKeys.sorted().first ?? Logic.dateKey(Date())) : Logic.dateKey(date)
        case .daily:
            // 「毎日」は曜日を 7 つ全部持たせる（これまで「毎週」で全部押したときと同じ形。拡張・Android とも読める）
            item.days = Array(0...6)
        case .weekly:
            item.days = days.sorted()
        case .interval:
            item.intervalDays = intervalDays
            // **編集のときは基準日を作り直さない。** やり直すと数え直しが起きて、
            // 「名前を直しただけなのに目安日が飛んだ」ことになる
            item.anchorDate = editing?.anchorDate ?? Logic.dateKey(Date())
            // 今日の予定には目安日の当日から出す（前日から出すと紛らわしい。2026-09-24 本人指摘）。
            // アプリの表示はこの値を見ないが、拡張機能へ持っていったときも同じ振る舞いになるよう 0 にする
            item.noticeDays = 0
        }
        if editing == nil {
            lastNoTime = noTime
            model.add(item)
            // 「1回だけ」で複数の日を選んだら、残りの日にも同じ予定を作る（予定ごとに別の ID）
            if mode == .once {
                for key in dateKeys.sorted().dropFirst() {
                    var copy = item
                    copy.id = UUID().uuidString
                    copy.date = key
                    model.add(copy)
                }
            }
        } else {
            model.update(item)
        }
        dismiss()
    }
}

private extension View {
    /// Mac だけ: シートを呼び出し元のウィンドウに収める（はみ出すと「やめる」「保存」が隠れて閉じられない）。
    /// 中の Form はスクロールするので、小さくても操作できる
    @ViewBuilder
    func planFormMaxSize(_ size: CGSize?) -> some View {
        #if os(macOS)
        // 高さだけウィンドウに収める（はみ出すと下の「やめる」「保存」が隠れて閉じられない）。ツールバーのぶんを引く。
        // 幅は 540 のまま。狭くすると中身が左右に切れる。横は窓からはみ出しても見えるので困らない
        self.frame(width: 540, height: min(760, max(360, (size?.height ?? 780) - 100)))
        #else
        self
        #endif
    }
}
