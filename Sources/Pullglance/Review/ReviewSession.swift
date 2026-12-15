import Foundation
import Observation

enum ScrollDirection: String { case next, previous }

/// What the review bar shows and does for the page in the window. Page data comes from the URL and the
/// script; pull request data from the store; viewed/total from GraphQL; actions from the script and the store.
@Observable
@MainActor
final class ReviewSession {
    enum Notice: Equatable {
        case loading
        case marked(count: Int, failed: Int, canUndo: Bool)
        /// `failed`: files the server did not take the unmark for; they are still viewed.
        case undone(count: Int, failed: Int = 0)
        case error(String)
        /// Something worth knowing, not a failure; goes away by itself.
        case info(String)
    }
    struct PageCounts: Equatable {
        var total: Int
        var viewed: Int
        var matching: Int
        /// Files every enabled rule matches, whatever the choice in the menu: its first item's count.
        var enabled: Int = 0
        var partial: Bool
        var perRule: [String: Int]
    }

    /// Settings edits arrive per keystroke; one push after this pause.
    static let settingsPushDelay: Duration = .milliseconds(300)

    let store: PRStore
    @ObservationIgnored private let client: GHRunning
    @ObservationIgnored private let scripting: ReviewScripting
    @ObservationIgnored private let settingsStore: ReviewSettingsStore
    @ObservationIgnored private let defaults: UserDefaults
    /// Bumped whenever the page needs `setSettings` again (new document, edited settings). A push records the
    /// epoch it started in only if no reset happened while it was awaiting, so a late push can't hide a newer reset.
    @ObservationIgnored private var settingsEpoch = 0
    @ObservationIgnored private var pushedEpoch = -1
    private var needsSettingsPush: Bool { pushedEpoch != settingsEpoch }
    @ObservationIgnored private var inFlight: Task<Void, Never>?
    @ObservationIgnored private var pendingSettingsPush: Task<Void, Never>?
    /// Bumped whenever the pull request under the bar may change; a GraphQL answer for an older value is dropped.
    @ObservationIgnored private var generation = 0
    /// Bumped only when the page moves to another pull request. A GraphQL file-count answer is kept while this
    /// holds: reloads of the same document (URL KVO, then didFinish) bump `generation` but not this.
    @ObservationIgnored private var countsEpoch = 0
    /// `repo#number` whose file counts are being fetched; a second report of the same page does not refetch.
    @ObservationIgnored private var countsInFlightFor: String?
    /// `repo#number` of pull requests auto-marked in this app run; auto-mark happens once per pull request.
    /// Pull requests auto-marked already, in order, kept in the defaults: auto-mark is once per pull request
    /// across app runs too. An update restarts the app, and marking again what the user unmarked since would
    /// not be automatic, it would be a fight. Capped; the oldest go first.
    @ObservationIgnored private var autoMarked: [String] = []
    static let autoMarkedKey = "reviewAutoMarked"
    static let autoMarkedCap = 500

    private(set) var page: ReviewPage = .other
    /// The store's pull request for the page, read live: the store is observable, so the bar follows its cycles.
    var pullRequest: PullRequest? { storedPullRequest(for: page) }
    private(set) var fileCounts: FileCounts?
    private(set) var pageCounts: PageCounts?
    private(set) var busy = false
    private(set) var notice: Notice?
    /// How far the running action has got, from the script's `progress` events: a ring in the bar in place of
    /// the spinner. Nil outside an action and until the first event; a quick action never shows one.
    private(set) var progress: Progress?
    struct Progress: Equatable {
        var done: Int
        var total: Int
        /// GitHub asked to slow down and the action is waiting to go again: the ring says so instead of looking stuck.
        var waiting = false
    }
    /// The running action is a Skip: its button says so, and leaves the numbers to the ring.
    private(set) var isSkipping = false
    private(set) var presetChoice: ReviewPresetChoice = .auto
    /// The caret is in a page field (textarea, input, contenteditable): review shortcuts leave the keys to it.
    private(set) var isEditingInPage = false
    /// The file the reader is on, from the script; nil off file pages or before the first scroll report.
    private(set) var currentFile: FileCursor?

    struct FileCursor: Equatable {
        var id: String
        var path: String
        var index: Int
        var total: Int
        var viewed: Bool
        var name: String { path.split(separator: "/").last.map(String.init) ?? path }

        init?(_ payload: Any?) {
            guard let d = payload as? [String: Any], let id = d["id"] as? String, let path = d["path"] as? String,
                  let index = d["index"] as? Int, let total = d["total"] as? Int else { return nil }
            self.id = id; self.path = path; self.index = index; self.total = total; self.viewed = d["viewed"] as? Bool ?? false
        }
    }

    /// The pill shows where there is a file list and a file under the cursor.
    var showsFilePill: Bool {
        guard currentFile != nil, !isBarHidden else { return false }
        switch page {
        case .pullRequest(_, _, let tab): return tab == .files || tab == .range
        case .compare: return true
        case .other: return false
        }
    }
    var isBarHidden: Bool { didSet { defaults.set(isBarHidden, forKey: "reviewBarHidden") } }

    var showsBar: Bool { page.showsBar && !isBarHidden }
    /// A commit or range view of the pull request: marking folds files on the page and saves nothing.
    var isRangeView: Bool {
        if case .pullRequest(_, _, .range) = page { return true }
        return false
    }
    /// Files matching the current choice, from the page; what the Mark button shows.
    var matchCount: Int { pageCounts?.matching ?? 0 }

    init(store: PRStore, client: GHRunning, scripting: ReviewScripting, settings: ReviewSettingsStore, defaults: UserDefaults) {
        self.store = store
        self.client = client
        self.scripting = scripting
        self.settingsStore = settings
        self.defaults = defaults
        isBarHidden = defaults.bool(forKey: "reviewBarHidden")
        autoMarked = defaults.stringArray(forKey: Self.autoMarkedKey) ?? []
        settings.onChange = { [weak self] _ in self?.scheduleSettingsPush() }
    }

    // MARK: page

    func pageChanged(to url: URL?) {
        let newPage = ReviewPage.classify(url)
        let samePR: Bool = {
            if case .pullRequest(let r1, let n1, _) = newPage, case .pullRequest(let r2, let n2, _) = page { return r1 == r2 && n1 == n2 }
            return newPage == page
        }()
        page = newPage
        if let repo = newPage.repo { presetChoice = ReviewPresetChoice.load(defaults, repo: repo) }
        // Another page: the old document's focused field is gone with it (its focusout may never arrive).
        if !samePR { notice = nil; fileCounts = nil; pageCounts = nil; countsEpoch += 1; currentFile = nil }
        // Every load reinstalls the script, and a fresh document only posts `editing` on a change: a reload
        // while typing would otherwise leave the flag stuck and the review shortcuts dead.
        isEditingInPage = false
        // A full load restarts the script, which needs setSettings before anything else; it is idempotent.
        settingsEpoch += 1
        generation += 1
        guard newPage.showsBar else { inFlight?.cancel(); inFlight = nil; return }
        let gen = generation
        // A navigation makes the old chain irrelevant, and possibly dead: a call made to the document that
        // was just replaced may never answer. Start fresh instead of queueing behind it.
        inFlight?.cancel()
        inFlight = Task { [weak self] in
            guard let self, gen == self.generation else { return }
            await self.pushSettingsAndCount()
            if case .pullRequest(let repo, let number, _) = newPage,
               !samePR || (self.fileCounts == nil && self.countsInFlightFor != "\(repo)#\(number)") {
                await self.refreshFileCounts()
            }
            await self.autoMarkIfNeeded(generation: gen)
        }
    }

    func scriptEvent(_ name: String, _ payload: Any?) {
        if name == "current" {
            let none = (payload as? [String: Any])?["none"] as? String
            let d = payload as? [String: Any]
            AppLog.shared.debug("review event current cursor=\(FileCursor(payload) != nil)\(none.map { " (\($0))" } ?? "") index=\(d?["index"] ?? "-") viewed=\(d?["viewed"] ?? "-") via=\(d?["via"] ?? "-")")
        } else if name != "progress" {   // one per file on a long marking; the log has the action's own line
            AppLog.shared.debug("review event \(name)")
        }
        switch name {
        case "progress":
            // Only the counted ones: the wait for the page also posts these, to say it is alive.
            if busy, let d = payload as? [String: Any], let done = d["done"] as? Int, let total = d["total"] as? Int, total > 0 {
                progress = Progress(done: min(done, total), total: total, waiting: d["waiting"] as? String == "github")
            }
        case "context":
            // The page moved under us (Turbo). A new diff means undo no longer applies.
            if let dict = payload as? [String: Any], let base = dict["basePath"] as? String, base != currentBasePath { notice = nil }
            // A fresh document without settings: the URL changed before it existed, so the push made then landed
            // on the document being replaced (a redirect, a reload). The script says so; push again.
            if let dict = payload as? [String: Any], dict["ready"] as? Bool == false {
                settingsEpoch += 1
                track { await $0.pushSettingsAndCount() }
            }
        case "current":
            currentFile = FileCursor(payload)
        case "editing":
            if let dict = payload as? [String: Any], let active = dict["active"] as? Bool { isEditingInPage = active }
        case "listing":
            let gen = generation
            track { await $0.recount(); await $0.autoMarkIfNeeded(generation: gen); await $0.landIfPending() }
        default: break
        }
    }

    /// A pull request opened to be reviewed lands on its first unviewed file once its list is in: set by
    /// the window with the PR's base path, consumed by the first listing of that page.
    var landOnFirstUnviewed: String? = nil

    func landIfPending() async {
        guard let pending = landOnFirstUnviewed, pending == currentBasePath else { return }
        landOnFirstUnviewed = nil
        guard (try? await ensureSettingsPushed()) != nil else { return }
        _ = try? await scripting.call("firstUnviewed", ["args": []])
    }

    private var currentBasePath: String? {
        switch page {
        case .pullRequest(let repo, let number, _): "/\(repo)/pull/\(number)"
        case .compare(let repo, let range): "/\(repo)/compare/\(range)"
        case .other: nil
        }
    }

    private func storedPullRequest(for page: ReviewPage) -> PullRequest? {
        guard case .pullRequest(let repo, let number, _) = page else { return nil }
        return (store.mine.value + store.direct.value + (store.viaTeam?.value ?? [])).first { $0.repo == repo && $0.number == number }
    }

    /// Runs `work` after whatever is in flight, and makes it what `settle()` waits for.
    private func track(_ work: @escaping @MainActor (ReviewSession) async -> Void) {
        let previous = inFlight
        inFlight = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            await work(self)
        }
    }

    /// Settings › Review Desk "Mark automatically": once the Files tab of a pull request has matching files,
    /// mark them, once per pull request, ever (a later visit, in this run or the next, respects what the user
    /// unmarked).
    private func autoMarkIfNeeded(generation gen: Int) async {
        guard gen == generation, settingsStore.settings.autoMark, case .pullRequest(let repo, let number, .files) = page else { return }
        let key = "\(repo)#\(number)"
        guard matchCount > 0, !busy else { AppLog.shared.debug("review auto-mark \(key): waiting, matching=\(matchCount) busy=\(busy)"); return }
        guard !autoMarked.contains(key) else { return }
        AppLog.shared.debug("review auto-mark \(key): matching=\(matchCount), marking")
        autoMarked.append(key)
        if autoMarked.count > Self.autoMarkedCap { autoMarked.removeFirst(autoMarked.count - Self.autoMarkedCap) }
        defaults.set(autoMarked, forKey: Self.autoMarkedKey)
        await mark()
    }

    // MARK: counts

    private func scheduleSettingsPush() {
        settingsEpoch += 1
        pendingSettingsPush?.cancel()
        pendingSettingsPush = Task { [weak self] in
            try? await Task.sleep(for: Self.settingsPushDelay)
            guard !Task.isCancelled, let self else { return }
            self.track { await $0.pushSettingsAndCount() }
        }
    }

    private func pushSettingsAndCount() async {
        guard page.showsBar else { return }
        try? await ensureSettingsPushed()
        await recount()
    }

    /// The page script ignores everything until `setSettings`; every script call goes through here first.
    /// Pushes again if a reset happened while a push was awaiting.
    private func ensureSettingsPushed() async throws {
        while needsSettingsPush {
            let epoch = settingsEpoch
            _ = try await scripting.call("setSettings", ["args": [settingsStore.settings.scriptPayload]])
            if epoch == settingsEpoch { pushedEpoch = epoch }
        }
    }

    /// The script takes `null` for "the rules as configured".
    private func ruleArgument(_ ids: [String]?) -> Any { ids.map { $0 as Any } ?? NSNull() }

    private func recount() async {
        guard page.showsBar, !needsSettingsPush else { return }
        let ids = ruleIDs(for: presetChoice, settings: settingsStore.settings)
        guard let raw = try? await scripting.call("counts", ["args": [ruleArgument(ids)]]) as? [String: Any] else { return }
        pageCounts = PageCounts(total: raw["total"] as? Int ?? 0, viewed: raw["viewed"] as? Int ?? 0, matching: raw["matching"] as? Int ?? 0, enabled: raw["enabled"] as? Int ?? 0,
                                partial: raw["partial"] as? Bool ?? false, perRule: raw["perRule"] as? [String: Int] ?? [:])
    }

    /// The answer is kept unless the page moved to another pull request meanwhile.
    private func refreshFileCounts() async {
        guard case .pullRequest(let repo, let number, _) = page, let ref = PullRequestRef(repo: repo, number: number) else { return }
        let key = "\(repo)#\(number)", epoch = countsEpoch
        countsInFlightFor = key
        let counts = await fetchFileCounts(client, ref: ref)
        if countsInFlightFor == key { countsInFlightFor = nil }
        guard epoch == countsEpoch else { return }
        fileCounts = counts
    }

    func refresh() async {
        let gen = generation
        await pushSettingsAndCount()
        if case .pullRequest = page {
            await refreshFileCounts()
            if let pullRequest, gen == generation { _ = await store.refreshOne(pullRequest, quiet: true) }
        }
    }

    /// Test hook: wait for the work `pageChanged` (and anything chained after it) started.
    func settle() async {
        // A settings edit waits out its debounce before it joins the chain; wait for that first, or a test
        // on a slow machine races the timer (the push lands after the check and the expectation fails).
        if let pending = pendingSettingsPush { await pending.value }
        while let task = inFlight {
            await task.value
            if inFlight == task { break }
        }
    }

    // MARK: actions

    func choose(_ choice: ReviewPresetChoice) {
        presetChoice = choice
        if let repo = page.repo { choice.save(defaults, repo: repo) }
        track { await $0.recount() }
    }

    func mark() async { await marking("mark") }

    /// Goes again for the files the last marking did not save. Not `mark`: a file GitHub refused still shows
    /// as viewed on the page, so nothing matches the rules any more; the script kept the files themselves.
    func retry() async { await marking("retry") }

    private func marking(_ function: String) async {
        await perform { [self] in
            isSkipping = true
            let ids = ruleIDs(for: presetChoice, settings: settingsStore.settings)
            let raw = try await scripting.call(function, ["args": function == "mark" ? [ruleArgument(ids)] : []]) as? [String: Any] ?? [:]
            let failures = (raw["failures"] as? [[String: Any]] ?? []).map { "\($0["path"] ?? "?"): \($0["error"] ?? "?")" }
            AppLog.shared.debug("review \(function): rules=\(ids.map { $0.joined(separator: ",") } ?? "auto") targets=\(raw["targets"] ?? "-") marked=\(raw["marked"] ?? "-") failed=\(raw["failed"] ?? "-") unknown=\(raw["unknown"] ?? "-") listing=\(raw["completeness"] ?? "-") waitedForPage=\(raw["waitedForPage"] ?? "-")ms")
            if !failures.isEmpty { AppLog.shared.info("review \(function) failed for \(failures.count) file(s): \(failures.joined(separator: " | "))") }
            // Not saved is not saved, whether the server refused the file or the batch stopped before reaching it.
            let notSaved = (raw["failed"] as? Int ?? 0) + (raw["skipped"] as? Int ?? 0)
            return .marked(count: raw["marked"] as? Int ?? 0, failed: notSaved, canUndo: raw["canUndo"] as? Bool ?? false)
        }
    }

    func undo() async {
        // Only a marking the page can undo; otherwise the script would throw and the bar blame the page.
        guard case .marked(_, _, canUndo: true) = notice else { return }
        await perform { [self] in
            let raw = try await scripting.call("undo", ["args": []]) as? [String: Any] ?? [:]
            return .undone(count: raw["marked"] as? Int ?? 0, failed: raw["failed"] as? Int ?? 0)
        }
    }

    func unmarkAll() async {
        await perform { [self] in
            let raw = try await scripting.call("unmarkAll", ["args": []]) as? [String: Any] ?? [:]
            return .undone(count: raw["marked"] as? Int ?? 0, failed: raw["failed"] as? Int ?? 0)
        }
    }

    /// The outcome of a pull request action taken from the window (merge, approve, comment): a failure shows in the bar,
    /// success stays quiet; either way the review state is refreshed.
    func report(_ result: ActionResult) async {
        if case .failure(let message) = result { notice = .error(message) }
        await refresh()
    }

    /// Previous (-1) or next (+1) file in page order, whatever its viewed state.
    func stepFile(_ delta: Int) async {
        do {
            try await ensureSettingsPushed()
            let report = try await scripting.call("stepFile", ["args": [delta]]) as? [String: Any] ?? [:]
            AppLog.shared.debug("review step \(delta > 0 ? "next" : "prev"): \(Self.describeStep(report))")
        } catch {
            AppLog.shared.debug("review step \(delta > 0 ? "next" : "prev") failed: \(type(of: error))")
        }
    }

    /// Indices and positions only: nothing from the page's content reaches the log.
    private static func describeStep(_ r: [String: Any]) -> String {
        let f = (r["from"] as? Int).map(String.init) ?? "-", t = (r["to"] as? Int).map(String.init) ?? "-"
        return "from \(f) to \(t) of \(r["total"] ?? 0), via \(r["via"] ?? "none"), target top \(r["top"] ?? "-"), scrollY \(r["scrollY"] ?? "-")"
    }

    /// Marks the file under the cursor as viewed and moves to the next unviewed one. No notice: the
    /// page shows the result; counts follow.
    func markCurrentAndNext() async {
        guard !busy else { return }
        busy = true
        do {
            try await ensureSettingsPushed()
            _ = try await scripting.call("markCurrentAndNext", ["args": []])
        } catch {
            notice = .error(String(localized: "The page did not respond. Reload and try again.", bundle: .app))
            AppLog.shared.info("review markCurrentAndNext failed: \(type(of: error))")
        }
        busy = false
        await recount()
        await refreshFileCounts()
    }

    /// Takes the viewed mark off the file under the cursor. Separate from "Mark viewed" on purpose: the
    /// primary button never toggles, so pressing it repeatedly can only advance.
    func unmarkCurrent() async {
        guard !busy else { return }
        busy = true
        do {
            try await ensureSettingsPushed()
            _ = try await scripting.call("setCurrentViewed", ["args": [false]])
        } catch {
            notice = .error(String(localized: "The page did not respond. Reload and try again.", bundle: .app))
            AppLog.shared.info("review unmarkCurrent failed: \(type(of: error))")
        }
        busy = false
        await recount()
        await refreshFileCounts()
    }

    /// Next (+1) or previous (-1) file with an unresolved review thread, from GitHub's list of threads;
    /// wraps around. Nothing happens when the pull request has none.
    func stepThread(_ delta: Int) async {
        guard let paths = pullRequest?.unresolvedThreadPaths, !paths.isEmpty else { return }
        guard (try? await ensureSettingsPushed()) != nil else { return }
        let report = (try? await scripting.call("stepAmong", ["args": [paths, delta]])) as? [String: Any] ?? [:]
        // The thread sits in a folded (viewed) file: say so, and leave the fold to the reader.
        if report["collapsed"] as? Bool == true {
            let info = Notice.info(String(localized: "The thread is inside a collapsed file. Expand it to read it.", bundle: .app))
            notice = info
            scheduleNoticeClear(after: info)
        }
    }

    func scroll(_ direction: ScrollDirection) async {
        guard (try? await ensureSettingsPushed()) != nil else { return }
        _ = try? await scripting.call("scrollToUnviewed", ["args": [direction.rawValue]])
    }

    /// Files still unviewed: GitHub's own numbers when the bar has them (the classic page renders files
    /// progressively, so the page's count can run short), else the page's. A commit view has only the
    /// page's: its files are the commit's, and what is done there is folded, not viewed on GitHub.
    var unviewedLeft: Int? {
        if let counts = fileCounts, !isRangeView { return max(0, counts.total - counts.viewed) }
        return pageCounts.map { max(0, $0.total - $0.viewed) }
    }

    /// The pill's arrows and ⌘↑/⌘↓, one movement: the previous or next unviewed file while some are left;
    /// once every file is viewed, every file, so a mark can be undone from there.
    func stepUnviewed(_ delta: Int) async {
        if unviewedLeft == 0 { await stepFile(delta) } else { await scroll(delta > 0 ? .next : .previous) }
    }

    /// How long a result stays in the bar before the progress returns. Errors stay until the next action.
    var noticeLifetime: Duration = .seconds(4)
    private var noticeClear: Task<Void, Never>?

    /// Results are transient; an empty result ("0 marked") is not worth showing at all.
    private func scheduleNoticeClear(after result: Notice) {
        noticeClear?.cancel()
        switch result {
        case .marked(0, 0, _), .undone(0, 0):
            notice = nil
        case .marked(_, let failed, _) where failed > 0, .undone(_, let failed) where failed > 0:
            // Something was not saved: that stays said, with its Retry, until the next action or page.
            break
        case .marked, .undone, .info:
            noticeClear = Task { [weak self, lifetime = noticeLifetime] in
                try? await Task.sleep(for: lifetime)
                guard let self, !Task.isCancelled, self.notice == result else { return }
                self.notice = nil
            }
        case .loading, .error:
            break
        }
    }

    private func perform(_ action: @MainActor () async throws -> Notice) async {
        guard !busy else { AppLog.shared.debug("review action skipped: busy"); return }
        busy = true
        notice = .loading
        // A context change clears the notice; a result for the old diff then stays unshown.
        do {
            try await ensureSettingsPushed()
            let result = try await action()
            if notice == .loading { notice = result; scheduleNoticeClear(after: result) }
        } catch {
            if notice == .loading { notice = .error(String(localized: "The page did not respond. Reload and try again.", bundle: .app)) }
            AppLog.shared.info("review action failed: \(type(of: error))")
        }
        busy = false
        progress = nil
        isSkipping = false
        await recount()
        await refreshFileCounts()
    }
}
