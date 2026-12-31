import Cocoa
import UserNotifications
import ApplicationServices
import Vision

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {

    // MARK: - 参数
    private func envDouble(_ key: String, _ def: Double) -> Double {
        ProcessInfo.processInfo.environment[key].flatMap(Double.init) ?? def
    }

    /// 待执行的工具调用静默这么久，且名字像“授权/确认”，判定为等你授权
    private lazy var stuckAuthGap: TimeInterval = envDouble("DSM_AUTH_GAP", 25)
    /// 其他工具调用静默这么久，提示“可能卡住”
    private lazy var stuckGap: TimeInterval = envDouble("DSM_STUCK_GAP", 120)
    /// 本轮最后一条是 assistant 回复后，再静默这么久就定格为已完成
    private lazy var doneGap: TimeInterval = envDouble("DSM_DONE_GAP", 8)
    /// 完成后再有动静的“合并窗口”：同一任务内的多次来回算一轮连续计时
    private lazy var mergeGap: TimeInterval = envDouble("DSM_MERGE_GAP", 180)
    /// 尾部判断失效时的兜底静默阈值
    private lazy var idleFallbackGap: TimeInterval = envDouble("DSM_IDLE_GAP", 150)
    /// 最后一条是工具结果时的收尾阈值：助手最终回复不会写进轨迹，只能靠“安静多久”判断
    private lazy var busyFallbackGap: TimeInterval = envDouble("DSM_BUSY_GAP", 15)
    /// 发“已完成”通知的静默阈值：比显示 ✓ 更保守，避免通知来早了
    private lazy var notifyGap: TimeInterval = envDouble("DSM_NOTIFY_GAP", 40)
    /// 估算本轮起点时的回溯窗口
    private let burstLookback: TimeInterval = 3600

    private let sessionsRoot: URL = {
        if let p = ProcessInfo.processInfo.environment["DSM_ROOT"] { return URL(fileURLWithPath: p) }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Doubao/Default/.doubao/agent_mode/workspace/.sessions")
    }()

    private enum Phase { case idle, running, waiting, waitingAuth, finished }

    private var statusItem: NSStatusItem!
    private let menu = NSMenu()

    private var phase: Phase = .idle
    private var startDate: Date? {
        didSet {
            let d = UserDefaults.standard
            if let s = startDate { d.set(s, forKey: "roundStart"); d.set(activeSession, forKey: "roundSession") }
            else { d.removeObject(forKey: "roundStart"); d.removeObject(forKey: "roundSession") }
        }
    }
    private var endDate: Date?
    private var lastActivity: Date?
    private var lastPath = ""
    private var activeSession = ""
    private var activeSessionTitle: String { sessionTitle(activeSession) }
    private var activeTool = ""
    private var waitingSince: Date?
    private var cpuPercent: Double = 0

    private var fileSizes: [String: Int64] = [:]
    private var baselineReady = false
    static let logDF: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"; return f
    }()
    private var notifiedDone = false
    private var notifiedWait = false
    /// 上次发“已完成”通知的时间：同一任务里来回几段时避免连环通知
    private var lastNotifyAt: Date?
    /// 已定格 ✓、但还在等静默阈值，通知尚未发出
    private var pendingNotify = false

    private var judgeMode: JudgeMode = JudgeMode(rawValue: UserDefaults.standard.string(forKey: "judgeMode") ?? "auto") ?? .auto

    // MARK: - 辅助功能（读客户端 UI 上的“共用时”标签，判断这一轮真的结束了）
    private var preciseInFlight = false
    private var lastProgress = ""
    private var lastProgressChange = Date.distantPast
    private var axBaseline: Int?
    private var lastSnapActive = false
    private var lastSnapDone = -1
    private var lastSnapTitle = ""
    private var inactiveStreak = 0
    private var lastActiveAt = Date.distantPast
    private var lastCdpRelaunchAt = Date.distantPast
    private var cdpRelaunchTries = 0
    private var autoRelaunchCDP = (UserDefaults.standard.object(forKey: "autoCDP") as? Bool) ?? true
    private var lastCdpProbeAt = Date.distantPast
    private var preciseBackendAvailable: Bool {
        judgeMode == .ax ? AXIsProcessTrusted()
            : judgeMode == .ocr ? CGPreflightScreenCaptureAccess()
            : judgeMode == .cdp ? true
            : (AXIsProcessTrusted() || CGPreflightScreenCaptureAccess())
    }
    private var cdpProbeBusy = false
    private lazy var axEnabled: Bool = ProcessInfo.processInfo.environment["DSM_NO_AX"] == nil

    /// 会话名称缓存：会话ID -> 名称
    private var titleCache: [String: String] = [:]
    /// 上一次完成的信息，供菜单回看
    private var lastDoneDuration: TimeInterval?
    private var lastDoneAt: Date?
    private var lastDoneTitle = ""
    /// 手动/自动清零的时刻：早于它的活动不再复活计时，也作为下一轮计时的起点下限
    private var resetAt: Date? {
        didSet {
            if let d = resetAt { UserDefaults.standard.set(d, forKey: "lastResetAt") }
            else { UserDefaults.standard.removeObject(forKey: "lastResetAt") }
        }
    }

    /// 下一轮计时的起点下限 = 上一轮结束时间与“清零时刻”里更晚的那个
    private var roundFloor: Date {
        max(endDate ?? .distantPast, resetAt ?? .distantPast)
    }
    /// 本轮完成时，豆包客户端窗口的标题快照（用于识别“你切回/切走了会话”）
    private var clientTitleAtFinish: String?

    private var tickTimer: Timer?
    private var cpuTimer: Timer?
    private var didRequestNotificationAuth = false

    // MARK: - 偏好
    private var notifyEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "notify") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "notify") }
    }
    private var soundEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "sound") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "sound") }
    }
    /// 已经完成的那一轮，在你切回豆包客户端时自动清零
    private var resetOnSwitchBack: Bool {
        get { UserDefaults.standard.object(forKey: "resetOnSwitch") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "resetOnSwitch") }
    }
    private var launchAgentPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/com.local.doubaostatus.plist").path
    }

    // MARK: - 生命周期
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        AppUpdater.shared.autoCheckIfDue()

        // 单实例：先把上一次留下的进程干掉（pid 文件 + LaunchServices 双保险），
        // 否则菜单栏会出现两个“豆包”，一个是老版本在跑
        let pidPath = NSTemporaryDirectory() + "com.local.doubaostatus.pid"
        if let txt = try? String(contentsOfFile: pidPath, encoding: .utf8),
           let old = pid_t(txt.trimmingCharacters(in: .whitespacesAndNewlines)),
           old != getpid(), old > 1, kill(old, 0) == 0 {
            kill(old, SIGKILL)
            usleep(300_000)
        }
        if let bid = Bundle.main.bundleIdentifier {
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: bid)
            where app.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                app.forceTerminate()
            }
        }
        try? String(getpid()).write(toFile: pidPath, atomically: true, encoding: .utf8)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        menu.delegate = self
        statusItem.menu = menu

        resetAt = UserDefaults.standard.object(forKey: "lastResetAt") as? Date
        refresh(initial: true)
        render()

        if ProcessInfo.processInfo.environment["DSM_TEST_TIP"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in self?.showTip() }
        }
        if ProcessInfo.processInfo.environment["DSM_TEST_NOTIFY"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                self?.notify(title: "豆包任务已完成", body: "本轮用时 00:42（图标自检）")
            }
        }

        let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in self?.refresh() }
        RunLoop.main.add(t, forMode: .common)
        tickTimer = t

        let c = Timer(timeInterval: 5.0, repeats: true) { [weak self] _ in self?.sampleCPU() }
        RunLoop.main.add(c, forMode: .common)
        cpuTimer = c
        sampleCPU()

        // 切回豆包客户端时，把“已完成”的计时清零
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil, queue: .main
        ) { [weak self] note in
            guard let self else { return }
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier == "com.bot.pc.doubao" else { return }
            self.handleClientActivated()
        }
    }

    private func handleClientActivated() {
        guard phase == .finished, resetOnSwitchBack else { return }
        resetToIdleKeepingHistory()
    }

    /// 把“已完成”收进历史，菜单栏回到空闲
    private func resetToIdleKeepingHistory() {
        lastDoneDuration = roundDuration(Date())
        lastDoneAt = endDate
        lastDoneTitle = sessionTitle(activeSession)
        phase = .idle
        startDate = nil
        endDate = nil
        clientTitleAtFinish = nil
        resetAt = Date()
        render()
    }

    // MARK: - 读豆包客户端窗口标题（需要屏幕录制权限，拿不到就返回空）
    private func currentClientTitle() -> String {
        // 调试用：把窗口标题写进文件即可模拟“切换会话”
        if let f = ProcessInfo.processInfo.environment["DSM_TITLE_FILE"],
           let s = try? String(contentsOfFile: f, encoding: .utf8) {
            return s.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let arr = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else { return "" }
        for w in arr {
            guard (w[kCGWindowLayer as String] as? Int ?? 0) == 0 else { continue }
            let owner = w[kCGWindowOwnerName as String] as? String ?? ""
            guard owner == "豆包" || owner.lowercased().contains("doubao") else { continue }
            if let name = w[kCGWindowName as String] as? String, !name.isEmpty { return name }
        }
        return ""
    }

    private var hasScreenPermission: Bool {
        if #available(macOS 10.15, *) { return CGPreflightScreenCaptureAccess() }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        tickTimer?.invalidate()
        cpuTimer?.invalidate()
    }

    // MARK: - 只看“任务写入”文件
    /// trajectory.jsonl 每走一步都会追加；tool-results / scratch / socket 是执行过程的产物。
    /// memory/MEMORY.md、board.md、assignment.md 会在无关时机被重写，故意排除，避免任务结束后仍被判成“还在跑”。
    private func isTaskFile(_ path: String) -> Bool {
        guard path.contains("/agents/") else { return false }
        return path.hasSuffix("/trajectory.jsonl")
            || path.contains("/tool-results/")
            || path.contains("/scratch/")
            || path.contains("/socket/")
    }

    private struct Entry { let path: String; let size: Int64; let mtime: Date }

    private func scanTask() -> [Entry] {
        var out: [Entry] = []
        guard let en = FileManager.default.enumerator(
            at: sessionsRoot,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey],
            options: [], errorHandler: nil
        ) else { return out }

        let now = Date()
        for case let url as URL in en {
            let p = url.path
            guard isTaskFile(p) else { continue }
            guard let v = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]),
                  v.isRegularFile == true, let d = v.contentModificationDate else { continue }
            if d > now.addingTimeInterval(120) { continue }   // 时钟错乱的历史文件
            out.append(Entry(path: p, size: Int64(v.fileSize ?? 0), mtime: d))
        }
        return out
    }

    private func sessionKey(_ path: String) -> String {
        // 以根目录最后一级名字（真实环境是 .sessions）为锚点取会话 ID，
        // 这样 /tmp 与 /private/tmp 这类符号链接差异也不会影响判断。
        let rootName = sessionsRoot.lastPathComponent
        guard let r = path.range(of: "/" + rootName + "/") else { return "" }
        return String(path[r.upperBound...].split(separator: "/").first ?? "")
    }

    // MARK: - 读轨迹尾部，判断这一步停在什么状态
    private enum Tail {
        case busy               // 工具结果刚回来，模型在继续生成
        case pending([String])  // 已发起工具调用，结果还没回来
        case done               // 最后一条是 assistant 的正式回复，本轮结束
        case unknown
    }

    private func trajectoryPath(_ session: String) -> String? {
        guard !session.isEmpty else { return nil }
        var newest: (Date, String)?
        guard let en = FileManager.default.enumerator(
            at: sessionsRoot.appendingPathComponent(session),
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [], errorHandler: nil
        ) else { return nil }
        for case let url as URL in en where url.lastPathComponent == "trajectory.jsonl" {
            guard let d = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { continue }
            if newest == nil || d > newest!.0 { newest = (d, url.path) }
        }
        return newest?.1
    }

    private func tailLines(_ path: String, maxBytes: UInt64 = 262_144) -> [String] {
        guard let fh = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? fh.close() }
        guard let end = try? fh.seekToEnd() else { return [] }
        let start = end > maxBytes ? end - maxBytes : 0
        do { try fh.seek(toOffset: start) } catch { return [] }
        guard let data = try? fh.readToEnd(), var text = String(data: data, encoding: .utf8) else { return [] }
        if start > 0, let nl = text.firstIndex(of: "\n") { text = String(text[text.index(after: nl)...]) }
        return text.split(separator: "\n").map(String.init)
    }

    private func classify(_ path: String?) -> Tail {
        guard let path else { return .unknown }
        for line in tailLines(path).reversed() {
            guard let d = line.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { continue }
            let role = obj["role"] as? String ?? ""
            if role == "assistant" {
                if let calls = obj["tool_calls"] as? [[String: Any]], !calls.isEmpty {
                    let names = calls.compactMap { ($0["function"] as? [String: Any])?["name"] as? String }
                    return .pending(names)
                }
                return .done
            }
            if role == "tool" { return .busy }
            if role == "user" { return .busy }
        }
        return .unknown
    }

    /// 工具名像“要你去点一下”的，就当成授权/确认类
    private func looksLikeAuth(_ names: [String]) -> Bool {
        let keys = ["auth", "interaction", "permission", "confirm", "login", "authorize", "approve", "grant"]
        return names.contains { n in
            let low = n.lowercased()
            return keys.contains { low.contains($0) }
        }
    }

    // MARK: - 主循环
    private func refresh(initial: Bool = false) {
        let now = Date()
        let files = scanTask()

        var changedPath: String?

        if !baselineReady {
            baselineReady = true
            for f in files { fileSizes[f.path] = f.size }
            if let newest = files.max(by: { $0.mtime < $1.mtime }) {
                lastActivity = newest.mtime
                lastPath = newest.path
                activeSession = sessionKey(newest.path)
                if now.timeIntervalSince(newest.mtime) < idleFallbackGap {
                    startDate = initialStart(now, files)
                    phase = .running
                }
            }
            render()
            return
        }

        for f in files {
            if let known = fileSizes[f.path] {
                if known != f.size { fileSizes[f.path] = f.size; changedPath = f.path }
            } else {
                fileSizes[f.path] = f.size
                changedPath = f.path          // 新文件（例如某一步的 tool-results）也算活动
            }
        }

        if let p = changedPath {
            lastActivity = now
            lastPath = p
            activeSession = sessionKey(p)
            if phase == .finished {
                let gap = endDate.map { now.timeIntervalSince($0) } ?? .greatestFiniteMagnitude
                if gap < mergeGap, startDate != nil {
                    // 同一任务里的下一段：接着算，不重开计时
                    endDate = nil
                    notifiedDone = false
                    pendingNotify = false
                    phase = .running
                } else {
                    enterRunning(now)
                }
            } else if phase != .running {
                enterRunning(now, keepStart: phase == .waiting || phase == .waitingAuth)
            }
        }

        let idle = lastActivity.map { now.timeIntervalSince($0) } ?? .greatestFiniteMagnitude
        let traj = trajectoryPath(activeSession)
        let tail = classify(traj)
        if case let .pending(names) = tail { activeTool = names.first ?? "" } else { activeTool = "" }

        switch phase {
        case .idle:
            if idle < idleFallbackGap, let la = lastActivity, la > (resetAt ?? .distantPast) {
                enterRunning(now)
            }
        case .running:
            if changedPath == nil {
                // 优先用客户端 UI 的“共用时”标签判断结束（精确到 1 秒）
                if !preciseInFlight, idle >= 1.5 {
                    schedulePreciseCheck()
                }
                // 有精确后端时不再靠“安静多少秒”猜：模型思考期间可能几十秒不写文件
                let busyGap = busyFallbackGap
                if idle >= doneGap, case .done = tail {
                    finish(now)
                } else if idle >= stuckAuthGap, case let .pending(names) = tail, looksLikeAuth(names) {
                    enterWaiting(now, auth: true)
                } else if idle >= stuckGap, case .pending = tail {
                    enterWaiting(now, auth: false)
                } else if case .busy = tail, !preciseBackendAvailable, idle >= busyGap,
                          now.timeIntervalSince(lastProgressChange) >= 5 {
                    // 工具早已返回、也没新写入：说明这轮已经说完（最终回复不进轨迹）
                    finish(now)
                } else if idle >= idleFallbackGap {
                    finish(now)
                }
            }
        case .waiting, .waitingAuth:
            if changedPath != nil { enterRunning(now, keepStart: true) }
        case .finished:
            // 已定格状态下也查一眼界面：如果其实还在跑（标签又跳了），立刻恢复计时
            if !preciseInFlight, idle >= 1.5, preciseBackendAvailable {
                schedulePreciseCheck()
            }
            if pendingNotify, idle >= notifyGap {
                pendingNotify = false
                notifiedDone = true
                fireDoneNotification(now)
            }
            if changedPath != nil { enterRunning(now) }
        }

        if let logPath = ProcessInfo.processInfo.environment["DSM_LOG"] {
            let line = String(format: "%@ phase=%@ idle=%.1f start=%@ tail=%@ changed=%@\n",
                              Self.logDF.string(from: now), "\(phase)", idle,
                              startDate.map { Self.logDF.string(from: $0) } ?? "-",
                              "\(tail)", (changedPath as NSString?)?.lastPathComponent ?? "-")
            let axLine = "  mode=\(judgeMode.rawValue) axTrusted=\(AXIsProcessTrusted()) base=\(axBaseline.map(String.init) ?? "-") act=\(lastSnapActive) done=\(lastSnapDone) title=\(lastSnapTitle) sess=\(activeSessionTitle)\n"
            let full = line + axLine
            if let h = FileHandle(forWritingAtPath: logPath) {
                h.seekToEndOfFile(); h.write(full.data(using: .utf8)!); try? h.close()
            } else {
                try? full.write(toFile: logPath, atomically: true, encoding: .utf8)
            }
        }

        // 每 20 秒后台探一次 CDP 是否还活着（豆包自己重启/更新后会丢调试端口）
        if judgeMode == .cdp, !cdpProbeBusy, now.timeIntervalSince(lastCdpProbeAt) > 20 {
            cdpProbeBusy = true
            lastCdpProbeAt = now
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let port = Precise.cdpPort()
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.cdpProbeBusy = false
                    if port != nil { self.cdpRelaunchTries = 0 }
                    else { self.maybeRecoverCDP() }
                }
            }
        }

        // 已完成状态下，客户端窗口标题一变，说明你去切会话了（切走或切回），计时清零
        if phase == .finished, resetOnSwitchBack,
           let snapshot = clientTitleAtFinish, !snapshot.isEmpty {
            let nowTitle = currentClientTitle()
            if !nowTitle.isEmpty, nowTitle != snapshot {
                resetToIdleKeepingHistory()
                return
            }
        }

        render()
    }

    private func sessionMinMtime(_ files: [Entry], lower: Date?) -> Date? {
        let now = Date()
        let cand = files
            .filter { sessionKey($0.path) == activeSession && now.timeIntervalSince($0.mtime) < burstLookback }
            .map { $0.mtime }
            .min()
        guard let cand else { return lower }
        if let lower { return max(cand, lower) }
        return cand
    }

    /// 启动时推断本轮起点：优先用持久化的本轮起点，其次用“连续活动块”的起点
    private func initialStart(_ now: Date, _ files: [Entry]) -> Date {
        let floor = roundFloor
        let stored = UserDefaults.standard.object(forKey: "roundStart") as? Date
        let storedSession = UserDefaults.standard.string(forKey: "roundSession") ?? ""
        if let st = stored, storedSession == activeSession,
           now.timeIntervalSince(st) < 6 * 3600, st > floor {
            return st
        }
        return max(burstStart(files) ?? now, floor)
    }

    /// 连续活动块起点：同一会话的任务文件按时间倒序看，空档超过合并窗口就认为上一轮已经结束
    private func burstStart(_ files: [Entry]) -> Date? {
        let times = files.filter { sessionKey($0.path) == activeSession }.map { $0.mtime }.sorted(by: >)
        guard let first = times.first else { return nil }
        var start = first
        for t in times.dropFirst() {
            if start.timeIntervalSince(t) > mergeGap { break }
            start = t
        }
        return start
    }

    private func enterRunning(_ now: Date, keepStart: Bool = false) {
        let files = scanTask()
        if !keepStart || startDate == nil {
            startDate = sessionMinMtime(files, lower: roundFloor) ?? (roundFloor > .distantPast ? roundFloor : now)
        }
        if !keepStart {
            endDate = nil
            notifiedDone = false
            notifiedWait = false
        }
        waitingSince = nil
        axBaseline = nil
        phase = .running
    }

    private func enterWaiting(_ now: Date, auth: Bool) {
        waitingSince = lastActivity
        phase = auth ? .waitingAuth : .waiting
        if !notifiedWait {
            notifiedWait = true
            notify(
                title: auth ? "豆包在等你的授权/确认" : "豆包这一步卡得有点久",
                body: auth
                    ? "请打开豆包客户端处理授权或确认请求（工具：\(activeTool)）"
                    : "已超过 \(Int(stuckGap)) 秒没有新进展，可能还需要你在客户端操作"
            )
        }
    }

    private func schedulePreciseCheck() {
        preciseInFlight = true
        let mode = judgeMode
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let snap = Precise.snapshot(mode: mode)
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.preciseInFlight = false
                guard let snap = snap else { self.lastSnapActive = false; self.lastSnapDone = -2; return }
                self.lastSnapActive = snap.active
                self.lastSnapDone = snap.done
                self.lastSnapTitle = snap.title
                // 窗口标题与会话不符时（你看的是别的会话），丢弃这次读数
                if snap.progress != self.lastProgress {
                    self.lastProgress = snap.progress
                    self.lastProgressChange = Date()
                }
                let sessionMismatch = !snap.session.isEmpty && !self.activeSession.isEmpty
                    && snap.session != self.activeSession
                if snap.active {
                    // 客户端明确在“已处理 N 秒”状态：就是还在跑
                    self.inactiveStreak = 0
                    self.lastActiveAt = Date()
                    self.lastProgressChange = Date()
                    // 界面正停在另一个会话上并且它在跑：以界面为准（会话 ID 直接来自页面 URL）
                    if !snap.session.isEmpty, snap.session != self.activeSession {
                        self.activeSession = snap.session
                        self.axBaseline = nil
                    }
                    // 运行中先记下“已有几个共用时标签”，这一轮结束时它会 +1
                    if self.axBaseline == nil { self.axBaseline = snap.done }
                    // 用客户端自己算的秒数校准起点，显示的时间就和界面一致
                    if let secs = Self.secondsInLabel(snap.progress) {
                        let target = Date().addingTimeInterval(-Double(secs))
                        if let st = self.startDate, abs(target.timeIntervalSince(st)) > 5 { self.startDate = target }
                    }
                    if self.phase != .running { self.enterRunning(Date()) }
                    return
                }
                if sessionMismatch { return }   // 界面停在别的会话且没在跑：这次读数不算
                if let base = self.axBaseline {
                    if snap.done > base {
                        self.axBaseline = snap.done
                        if self.phase == .running { self.finish(Date()) }
                        return
                    }
                    if snap.done < base { self.axBaseline = snap.done }
                } else {
                    self.axBaseline = snap.done
                }
                // 读不到“已处理”不等于结束：模型思考/等工具时这个标签会暂时消失。
                // 只有“刚还在跳、现在超过 30 秒都没再出现”，才认为这一轮真结束了。
                self.inactiveStreak += 1
                if Date().timeIntervalSince(self.lastActiveAt) > 30,
                   self.phase == .running,
                   self.lastActivity.map({ Date().timeIntervalSince($0) >= 15 }) ?? true {
                    self.inactiveStreak = 0
                    self.finish(Date())
                }
            }
        }
    }

    static func secondsInLabel(_ label: String) -> Int? {
        let last = label.split(separator: "|").last.map(String.init) ?? label
        let nums = last.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        if last.contains("分"), nums.count >= 2 { return nums[0] * 60 + nums[1] }
        if last.contains("秒"), nums.count >= 1 { return nums[0] }
        return nil
    }

    private func fireDoneNotification(_ now: Date) {
        if now.timeIntervalSince(lastNotifyAt ?? .distantPast) < mergeGap { return }
        lastNotifyAt = now
        notify(title: "豆包任务已完成", body: "本轮用时 " + fmt((endDate ?? now).timeIntervalSince(startDate ?? now)))
    }

    private func finish(_ now: Date) {
        endDate = lastActivity ?? now
        phase = .finished
        waitingSince = nil
        lastDoneDuration = roundDuration(now)
        lastDoneAt = endDate
        lastDoneTitle = sessionTitle(activeSession)
        clientTitleAtFinish = currentClientTitle()
        if !notifiedDone {
            let quiet = now.timeIntervalSince(lastActivity ?? now)
            if quiet >= notifyGap {
                notifiedDone = true
                fireDoneNotification(now)
            } else {
                pendingNotify = true   // 显示已定格，通知等真正安静下来再发
            }
        }
    }

    // MARK: - 进程 CPU（仅展示）
    private func sampleCPU() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-Ao", "pcpu,comm"]
        let pipe = Pipe()
        p.standardOutput = pipe
        do { try p.run() } catch { return }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard let out = String(data: data, encoding: .utf8) else { return }
        var sum = 0.0
        for line in out.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            guard parts.count == 2, let v = Double(parts[0]) else { continue }
            let comm = String(parts[1])
            if comm.contains("Doubao") || comm.contains("doubao") { sum += v }
        }
        cpuPercent = sum
    }

    // MARK: - 渲染
    private func fmt(_ interval: TimeInterval) -> String {
        let t = max(0, Int(interval.rounded()))
        let h = t / 3600, m = (t % 3600) / 60, s = t % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }

    private func roundDuration(_ now: Date) -> TimeInterval {
        (endDate ?? now).timeIntervalSince(startDate ?? now)
    }

    private func render() {
        guard let button = statusItem.button else { return }
        let now = Date()
        var text = "豆包 ○"
        var color = NSColor.secondaryLabelColor

        switch phase {
        case .idle:
            text = "豆包 ○"
        case .running:
            text = "豆包 ●" + fmt(roundDuration(now))
            color = NSColor.systemGreen
        case .waiting:
            text = "豆包 ⏳" + fmt(now.timeIntervalSince(waitingSince ?? now))
            color = NSColor.systemOrange
        case .waitingAuth:
            text = "豆包 ⚠要授权"
            color = NSColor.systemOrange
        case .finished:
            text = "豆包 ✓" + fmt(roundDuration(now))
            color = NSColor.labelColor
        }

        button.attributedTitle = NSAttributedString(string: text, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
            .foregroundColor: color
        ])
        button.toolTip = tooltip(now)
    }

    private func tooltip(_ now: Date) -> String {
        var lines: [String] = []
        switch phase {
        case .idle:
            lines.append("豆包本地任务监控：空闲")
        case .running:
            lines.append("运行中 · 已用时 " + fmt(roundDuration(now)))
        case .waiting:
            lines.append("⏳ 这一步已 " + fmt(now.timeIntervalSince(waitingSince ?? now)) + " 没动静，可能卡住")
        case .waitingAuth:
            lines.append("⚠ 在等你的授权 / 确认，点开客户端看一下")
        case .finished:
            lines.append("已完成 · 用时 " + fmt(roundDuration(now)))
        }
        let name = sessionTitle(activeSession)
        if phase != .idle || !name.isEmpty {
            lines.append("会话：" + name)
        }
        if let ld = lastActivity, phase != .idle {
            lines.append("最近活动：" + agoString(ld))
        }
        if phase == .idle, let d = lastDoneDuration {
            lines.append("上次完成：" + fmt(d) + (lastDoneTitle.isEmpty ? "" : "（\(lastDoneTitle)）"))
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - 会话名称
    /// 会话名取该会话第一轮原始需求（豆包会把它写进 assignment.md）
    private func sessionTitle(_ session: String) -> String {
        guard !session.isEmpty else { return "" }
        if let cached = titleCache[session] { return cached }

        var title = ""
        if let p = assignmentPath(session), let text = try? String(contentsOfFile: p, encoding: .utf8) {
            var capturing = false
            for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
                let line = raw.trimmingCharacters(in: .whitespaces)
                if line.hasPrefix("## [") {
                    capturing = line.contains("需求")
                    continue
                }
                if capturing, !line.isEmpty {
                    title = line
                    break
                }
            }
        }
        if title.isEmpty { title = firstUserLine(session) }
        if title.isEmpty { title = Precise.lastTitle }
        let cleaned = cleanTitle(title)
        titleCache[session] = cleaned
        return cleaned
    }

    private func assignmentPath(_ session: String) -> String? {
        var newest: (Date, String)?
        guard let en = FileManager.default.enumerator(
            at: sessionsRoot.appendingPathComponent(session),
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [], errorHandler: nil
        ) else { return nil }
        for case let url as URL in en where url.lastPathComponent == "assignment.md" {
            guard let d = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { continue }
            if newest == nil || d > newest!.0 { newest = (d, url.path) }
        }
        return newest?.1
    }

    /// 兜底：从轨迹开头找第一条 user 消息
    private func firstUserLine(_ session: String) -> String {
        guard let p = trajectoryPath(session),
              let fh = FileHandle(forReadingAtPath: p) else { return "" }
        defer { try? fh.close() }
        guard let data = try? fh.read(upToCount: 65_536),
              let text = String(data: data, encoding: .utf8) else { return "" }
        for line in text.split(separator: "\n") {
            guard let d = line.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
                  obj["role"] as? String == "user" else { continue }
            if let s = obj["content"] as? String { return s }
            if let arr = obj["content"] as? [[String: Any]] {
                let t = arr.compactMap { $0["text"] as? String }.joined(separator: " ")
                if !t.isEmpty { return t }
            }
        }
        return ""
    }

    private func cleanTitle(_ s: String) -> String {
        var t = s
        for ch in ["#", ">", "*", "`"] { t = t.replacingOccurrences(of: ch, with: "") }
        t = t.replacingOccurrences(of: "\n", with: " ")
        t = t.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.count > 30 { t = String(t.prefix(30)) + "…" }
        return t.isEmpty ? "（未命名会话）" : t
    }

    // MARK: - 菜单
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let now = Date()

        let header = NSMenuItem(title: "豆包本地任务监控", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        menu.addItem(disabled("状态：" + phaseText()))
        let title = sessionTitle(activeSession)
        if !title.isEmpty, phase != .idle {
            menu.addItem(disabled("会话：" + title))
        }
        if phase == .idle, let d = lastDoneDuration {
            var t = "上次完成：" + fmt(d)
            if let at = lastDoneAt { t += "（" + timeString(at) + "）" }
            if !lastDoneTitle.isEmpty { t += " " + lastDoneTitle }
            menu.addItem(disabled(t))
        }
        if phase == .waitingAuth {
            menu.addItem(disabled("⚠ 正在等你在豆包客户端确认 / 授权"))
            if !activeTool.isEmpty { menu.addItem(disabled("   挂起的工具：" + activeTool)) }
        }
        if phase == .waiting {
            menu.addItem(disabled("⏳ 超过 \(Int(stuckGap)) 秒没有新进展"))
        }
        if phase != .idle {
            menu.addItem(disabled("本轮用时：" + fmt(roundDuration(now))))
        }
        if let st = startDate {
            menu.addItem(disabled("开始：" + timeString(st)))
        }
        if let ed = endDate, phase == .finished {
            menu.addItem(disabled("完成：" + timeString(ed)))
        }
        if let ld = lastActivity {
            menu.addItem(disabled("最近活动：" + agoString(ld) + "  " + shortPath(lastPath)))
        }
        menu.addItem(disabled(String(format: "客户端 CPU：%.1f%%", cpuPercent)))

        menu.addItem(.separator())

        let open = NSMenuItem(title: phase == .waitingAuth ? "去豆包客户端处理授权…" : "打开豆包客户端",
                              action: #selector(openDoubao), keyEquivalent: "")
        open.target = self
        menu.addItem(open)

        let reset = NSMenuItem(title: "重置计时", action: #selector(resetState), keyEquivalent: "")
        reset.target = self
        menu.addItem(reset)

        menu.addItem(.separator())

        let n = NSMenuItem(title: "完成时通知", action: #selector(toggleNotify), keyEquivalent: "")
        n.target = self; n.state = notifyEnabled ? .on : .off
        menu.addItem(n)

        let s = NSMenuItem(title: "完成时提示音", action: #selector(toggleSound), keyEquivalent: "")
        s.target = self; s.state = soundEnabled ? .on : .off
        menu.addItem(s)

        let l = NSMenuItem(title: "开机自动启动", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        l.target = self
        l.state = FileManager.default.fileExists(atPath: launchAgentPath) ? .on : .off
        menu.addItem(l)

        let r = NSMenuItem(title: "切回豆包时清零完成计时", action: #selector(toggleResetOnSwitch), keyEquivalent: "")
        r.target = self
        r.state = resetOnSwitchBack ? .on : .off
        menu.addItem(r)

        menu.addItem(.separator())

        let judge = NSMenuItem(title: "判定完成的方式（越往下越准）", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        let labels: [(JudgeMode, String)] = [
            (.auto, "自动（优先辅助功能，其次画面识别）"),
            (.ax, "辅助功能 · 读界面标签"),
            (.ocr, "画面识别 · 截图 OCR"),
            (.cdp, "CDP · 客户端调试端口")
        ]
        for (m, title) in labels {
            let it = NSMenuItem(title: title, action: #selector(selectJudgeMode(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = m.rawValue
            it.state = (judgeMode == m) ? .on : .off
            sub.addItem(it)
        }
        judge.submenu = sub
        menu.addItem(judge)

        let st = NSMenuItem(title: judgeStatusText(), action: nil, keyEquivalent: "")
        st.isEnabled = false
        menu.addItem(st)

        if judgeMode == .cdp, Precise.cdpPort() == nil {
            menu.addItem(disabled("⚠ CDP 掉线：豆包被自己重启或更新过，暂时用辅助功能顶上"))
            let r = NSMenuItem(title: "立即以调试端口重启豆包", action: #selector(relaunchCDPNow), keyEquivalent: "")
            r.target = self
            menu.addItem(r)
        }

        let auto = NSMenuItem(title: "CDP 掉线时自动重启豆包（仅在空闲时）", action: #selector(toggleAutoCDP), keyEquivalent: "")
        auto.target = self
        auto.state = autoRelaunchCDP ? .on : .off
        menu.addItem(auto)

        if !hasScreenPermission {
            let p = NSMenuItem(title: "识别会话切换 / 画面识别：需要「屏幕录制」权限…", action: #selector(requestScreenPermission), keyEquivalent: "")
            p.target = self
            menu.addItem(p)
        }

        if !AXIsProcessTrusted() {
            let p = NSMenuItem(title: "精确判定完成：需要「辅助功能」权限…", action: #selector(requestAXPermission), keyEquivalent: "")
            p.target = self
            menu.addItem(p)
        }

        menu.addItem(.separator())

        let help = NSMenuItem(title: "工作原理与已知限制…", action: #selector(showHelp), keyEquivalent: "")
        help.target = self
        menu.addItem(help)

        let checkUpd = NSMenuItem(title: "检查更新…", action: #selector(checkForUpdates), keyEquivalent: "")
        checkUpd.target = self
        menu.addItem(checkUpd)

        let updPrefs = NSMenuItem(title: "更新设置…", action: #selector(showUpdateSettings), keyEquivalent: "")
        updPrefs.target = self
        menu.addItem(updPrefs)

        // 关于：仓库 / 打赏 / 许可
        let aboutItem = NSMenuItem(title: "关于", action: nil, keyEquivalent: "")
        let aboutMenu = NSMenu()
        aboutMenu.addItem(disabled("豆包状态监控 " + appVersion()))
        let repo = NSMenuItem(title: "GitHub 仓库", action: #selector(openRepo), keyEquivalent: "")
        repo.target = self
        aboutMenu.addItem(repo)
        let tip = NSMenuItem(title: "给作者打赏…", action: #selector(showTip), keyEquivalent: "")
        tip.target = self
        aboutMenu.addItem(tip)
        let lic = NSMenuItem(title: "许可证：AGPL-3.0", action: #selector(openLicense), keyEquivalent: "")
        lic.target = self
        aboutMenu.addItem(lic)
        aboutMenu.addItem(.separator())
        aboutMenu.addItem(disabled("与字节跳动 / 豆包官方无关"))
        aboutItem.submenu = aboutMenu
        menu.addItem(aboutItem)

        let quit = NSMenuItem(title: "退出", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    private func appVersion() -> String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "dev"
    }

    @objc private func checkForUpdates() { AppUpdater.shared.checkManual() }

    @objc private func showUpdateSettings() { AppUpdater.shared.showSettings() }

    @objc private func openRepo() {
        NSWorkspace.shared.open(URL(string: "https://github.com/MufuDe/doubao-status-monitor")!)
    }

    @objc private func openLicense() {
        NSWorkspace.shared.open(URL(string: "https://github.com/MufuDe/doubao-status-monitor/blob/main/LICENSE")!)
    }

    /// 打赏窗口：两张收款码并排，图上不含昵称/实名
    @objc private func showTip() {
        NSApp.activate(ignoringOtherApps: true)

        let side: CGFloat = 148
        let gap: CGFloat = 24
        let boxW = side * 2 + gap
        let box = NSView(frame: NSRect(x: 0, y: 0, width: boxW, height: side + 26))

        let pairs: [(String, String, String)] = [
            ("tip-alipay", "jpg", "支付宝"),
            ("tip-wechat", "jpg", "微信")
        ]
        for (i, item) in pairs.enumerated() {
            let x = CGFloat(i) * (side + gap)
            if let img = loadResource(item.0, item.1) {
                let iv = NSImageView(frame: NSRect(x: x, y: 24, width: side, height: side))
                iv.image = img
                iv.imageScaling = .scaleProportionallyUpOrDown
                iv.wantsLayer = true
                iv.layer?.borderWidth = 1
                iv.layer?.borderColor = NSColor.separatorColor.cgColor
                iv.layer?.cornerRadius = 8
                iv.layer?.masksToBounds = true
                box.addSubview(iv)
            }
            let label = NSTextField(labelWithString: item.2)
            label.alignment = .center
            label.font = .systemFont(ofSize: 12)
            label.frame = NSRect(x: x, y: 0, width: side, height: 18)
            box.addSubview(label)
        }

        let alert = NSAlert()
        alert.messageText = "给作者打赏"
        alert.informativeText = """
        如果这个小工具帮你省了点时间，可以扫码请作者喝杯咖啡，金额随意。

        扫码后在手机上确认即可；不打赏也照常使用，功能没有任何差别。
        """
        alert.accessoryView = box
        alert.addButton(withTitle: "关闭")
        alert.addButton(withTitle: "打开 GitHub")
        if alert.runModal() == .alertSecondButtonReturn { openRepo() }
    }

    private func loadResource(_ name: String, _ ext: String) -> NSImage? {
        if let url = Bundle.main.url(forResource: name, withExtension: ext) {
            return NSImage(contentsOf: url)
        }
        // 直接跑源码目录里的可执行文件时（开发调试）
        let dev = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("assets/\(name).\(ext)")
        return NSImage(contentsOf: dev)
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        i.isEnabled = false
        return i
    }

    private func phaseText() -> String {
        switch phase {
        case .idle: return "空闲"
        case .running: return "运行中"
        case .waiting: return "长时间无进展"
        case .waitingAuth: return "等待授权 / 确认"
        case .finished: return "已完成"
        }
    }

    private func timeString(_ d: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
        return f.string(from: d)
    }

    private func agoString(_ d: Date) -> String {
        let s = Int(Date().timeIntervalSince(d).rounded())
        if s < 60 { return "\(s) 秒前" }
        if s < 3600 { return "\(s / 60) 分钟前" }
        return "\(s / 3600) 小时前"
    }

    private func shortPath(_ p: String) -> String {
        let comps = p.split(separator: "/").suffix(2).joined(separator: "/")
        return comps.isEmpty ? "" : "(" + comps + ")"
    }

    // MARK: - 提醒
    private func notify(title: String, body: String) {
        if soundEnabled { NSSound(named: "Glass")?.play() }
        guard notifyEnabled else { return }
        guard Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        let deliver = {
            let c = UNMutableNotificationContent()
            c.title = title
            c.body = body
            center.add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
        }
        if didRequestNotificationAuth { deliver(); return }
        didRequestNotificationAuth = true
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            if granted { DispatchQueue.main.async { deliver() } }
        }
    }

    // MARK: - 动作
    @objc private func openDoubao() {
        let url = URL(fileURLWithPath: "/Applications/Doubao.app")
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
        } else {
            NSWorkspace.shared.open(URL(string: "doubao://")!)
        }
    }

    @objc private func resetState() {
        resetAt = Date()
        phase = .idle
        startDate = nil
        endDate = nil
        waitingSince = nil
        notifiedDone = false
        notifiedWait = false
        render()
    }

    @objc private func toggleNotify() { notifyEnabled.toggle() }
    @objc private func toggleSound() { soundEnabled.toggle() }
    @objc private func toggleResetOnSwitch() { resetOnSwitchBack.toggle() }

    @objc private func selectJudgeMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let m = JudgeMode(rawValue: raw) else { return }
        if m == .cdp, Precise.cdpPort() == nil {
            let alert = NSAlert()
            alert.messageText = "CDP 模式需要重启豆包客户端"
            alert.informativeText = """
            要让 CDP 生效，豆包必须以调试端口重新启动（--remote-debugging-port=9225）。重启会关掉当前的对话窗口，聊天记录不会丢。

            现在重启吗？（也可以稍后从菜单里再点一次）
            """
            alert.addButton(withTitle: "现在重启豆包")
            alert.addButton(withTitle: "先不用")
            guard alert.runModal() == .alertFirstButtonReturn else {
                judgeMode = m
                UserDefaults.standard.set(m.rawValue, forKey: "judgeMode")
                return
            }
            relaunchDoubaoWithCDP()
        }
        judgeMode = m
        UserDefaults.standard.set(m.rawValue, forKey: "judgeMode")
        axBaseline = nil
        lastProgress = ""
    }

    private func doubaoAppURL() -> URL? {
        if let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.bot.pc.doubao") { return u }
        let fallback = URL(fileURLWithPath: "/Applications/Doubao.app")
        return FileManager.default.fileExists(atPath: fallback.path) ? fallback : nil
    }

    private func relaunchDoubaoWithCDP() {
        guard let app = doubaoAppURL() else {
            NSLog("找不到豆包客户端")
            return
        }
        lastCdpRelaunchAt = Date()
        for a in NSRunningApplication.runningApplications(withBundleIdentifier: "com.bot.pc.doubao") { a.terminate() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            p.arguments = ["-a", app.path, "--args", "--remote-debugging-port=9225"]
            try? p.run()
        }
    }

    private func judgeStatusText() -> String {
        var parts: [String] = []
        if let p = Precise.cdpPort() { parts.append("CDP 在线(\(p))") } else { parts.append("CDP 未开启") }
        parts.append(AXIsProcessTrusted() ? "辅助功能 已授权" : "辅助功能 未授权")
        parts.append(hasScreenPermission ? "屏幕录制 已授权" : "屏幕录制 未授权")
        if !Precise.lastBackend.isEmpty { parts.append("正在用：" + Precise.lastBackend) }
        return "状态：" + parts.joined(separator: " · ")
    }

    /// CDP 掉线（豆包被自己重启 / 更新过）时的自动救回
    private func maybeRecoverCDP() {
        guard judgeMode == .cdp, autoRelaunchCDP else { return }
        guard ProcessInfo.processInfo.environment["DSM_FAKE_NOCDP"] == nil else { return }
        // 你正在豆包窗口里打字的话，别抢重启
        if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.bot.pc.doubao" { return }
        guard phase != .running, phase != .waiting, phase != .waitingAuth else { return }  // 不打断正在跑的任务
        guard Precise.cdpPort() == nil else { cdpRelaunchTries = 0; return }
        guard Date().timeIntervalSince(lastCdpRelaunchAt) > 120, cdpRelaunchTries < 3 else { return }
        cdpRelaunchTries += 1
        relaunchDoubaoWithCDP()
    }

    @objc private func toggleAutoCDP() {
        autoRelaunchCDP.toggle()
        UserDefaults.standard.set(autoRelaunchCDP, forKey: "autoCDP")
    }

    @objc private func relaunchCDPNow() {
        cdpRelaunchTries = 0
        relaunchDoubaoWithCDP()
    }

    @objc private func requestAXPermission() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        let alert = NSAlert()
        alert.messageText = "需要「辅助功能」权限"
        alert.informativeText = """
        开了这个权限，工具就能直接读豆包窗口里的“共用时 X 分 Y 秒”标签——它只在一轮回答结束时出现，判断完成能精确到 1 秒，不用再等静默。

        到「系统设置 → 隐私与安全性 → 辅助功能」勾选本工具，然后重新打开它。不授权也能用，只是完成判定退回按安静时长推断（会慢十几秒）。
        """
        alert.addButton(withTitle: "打开系统设置")
        alert.addButton(withTitle: "稍后")
        if alert.runModal() == .alertFirstButtonReturn {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
        }
    }

    @objc private func requestScreenPermission() {
        if #available(macOS 10.15, *) {
            _ = CGRequestScreenCaptureAccess()
        }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "需要「屏幕录制」权限"
        alert.informativeText = """
        要判断你是不是切回了刚才那个会话，只能读豆包客户端的窗口标题（标题就是会话名）。macOS 把窗口标题当作隐私数据，必须开启「屏幕录制」才能读。

        刚点过授权的话，请到「系统设置 → 隐私与安全性 → 屏幕录制」勾选本工具，然后重新打开它。
        不开也能用，只是“切回会话自动清零”这一项不会生效。
        """
        alert.addButton(withTitle: "知道了")
        alert.runModal()
    }

    @objc private func toggleLaunchAtLogin() {
        let fm = FileManager.default
        if fm.fileExists(atPath: launchAgentPath) {
            try? fm.removeItem(atPath: launchAgentPath)
            shell("/bin/launchctl", ["bootout", "gui/\(getuid())/com.local.doubaostatus"])
        } else {
            let exe = Bundle.main.executablePath ?? ""
            let plist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0">
            <dict>
              <key>Label</key><string>com.local.doubaostatus</string>
              <key>ProgramArguments</key><array><string>\(exe)</string></array>
              <key>RunAtLoad</key><true/>
              <key>ProcessType</key><string>Interactive</string>
            </dict>
            </plist>
            """
            fm.createFile(atPath: launchAgentPath, contents: plist.data(using: .utf8))
            shell("/bin/launchctl", ["bootstrap", "gui/\(getuid())", launchAgentPath])
        }
    }

    private func shell(_ path: String, _ args: [String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        try? p.run()
    }

    @objc private func showHelp() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "豆包本地任务监控"
        alert.informativeText = """
        判定规则：
        • 运行中：任务文件（trajectory.jsonl / tool-results / scratch / socket）内容有增长
        • 已完成：本轮最后一条是助手的正式回复，且再无新写入（约 \(Int(doneGap)) 秒内确认）
        • ⚠ 要授权：已发起一个工具调用，超过 \(Int(stuckAuthGap)) 秒没有结果，且工具名像授权/确认类
        • ⏳：其他工具调用超过 \(Int(stuckGap)) 秒没有结果
        • 用时：本轮第一次写入 → 最后一次写入

        不计入活动：memory/MEMORY.md、board.md、assignment.md 等会被无关时机重写的文件，所以任务结束后不会继续计时。

        已知限制：如果某一步是超长且不写文件的命令，会短暂显示 ⏳，命令返回即恢复。
        """
        alert.addButton(withTitle: "知道了")
        alert.runModal()
    }

    @objc private func quit() { NSApp.terminate(nil) }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()

/// 读取豆包客户端窗口里的“共用时 X 分 Y 秒”标签数量。
/// 这些标签只在一轮回答结束后才出现，数量增加即代表本轮结束。
/// 判定一轮是否结束的三种后端
enum JudgeMode: String, CaseIterable { case auto, ax, ocr, cdp }

enum Precise {
    struct Snapshot { var done: Int; var progress: String; var active: Bool; var title: String; var session: String }

    /// 上一次真正生效的后端（菜单展示用）
    static var lastBackend = ""
    /// 从 CDP 读到的页面标题（会话名兜底）
    static var lastTitle = ""

    static func snapshot(mode: JudgeMode) -> Snapshot? {
        if ProcessInfo.processInfo.environment["DSM_FAKE_NOCDP"] != nil, mode == .cdp {
            lastBackend = "ax(降级)"
            return ax()
        }
        switch mode {
        case .ax:
            lastBackend = "辅助功能"
            return ax()
        case .ocr:
            lastBackend = "画面识别"
            return ocr()
        case .cdp:
            if let s = cdp() { lastBackend = "CDP"; return s }
            // 豆包自己重启/更新过，调试端口没了：先降级，监控不能停
            lastBackend = "辅助功能(CDP 掉线降级)"
            return ax()
        case .auto:
            if let s = ax()  { lastBackend = "辅助功能"; return s }
            if let s = ocr() { lastBackend = "画面识别"; return s }
            if let s = cdp() { lastBackend = "CDP"; return s }
            lastBackend = "文件"
            return nil
        }
    }

    // MARK: - 辅助功能（读控件树里的文字）
    static func attr(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
    }

    static func ax() -> Snapshot? {
        guard AXIsProcessTrusted() else { return nil }
        let ids = ["com.bot.pc.doubao", "com.bot.pc.doubao.browser"]
        guard let app = ids.compactMap({ NSRunningApplication.runningApplications(withBundleIdentifier: $0).first }).first
        else { return nil }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 1.2)
        guard let winsRaw = attr(root, kAXWindowsAttribute) else { return nil }
        let wins = winsRaw as! CFArray
        var queue: [AXUIElement] = []
        for i in 0..<CFArrayGetCount(wins) {
            queue.append(unsafeBitCast(CFArrayGetValueAtIndex(wins, i), to: AXUIElement.self))
        }
        var done = 0, visited = 0
        var active = false
        var progress: [String] = []
        var title = ""
        while let el = queue.popLast(), visited < 20000 {
            visited += 1
            if title.isEmpty, let t = attr(el, kAXTitleAttribute) as? String, !t.isEmpty { title = t }
            for a in ["AXValue", "AXTitle", "AXDescription"] {
                guard let t = attr(el, a) as? String, t.count > 2, t.count < 24 else { continue }
                if t.hasPrefix("共用时"), t.contains("分") { done += 1 }
                else if t.hasPrefix("已处理"), t.contains("秒") { active = true; progress.append(t) }
            }
            if let v = attr(el, kAXChildrenAttribute) {
                let arr = v as! CFArray
                for i in 0..<CFArrayGetCount(arr) {
                    queue.append(unsafeBitCast(CFArrayGetValueAtIndex(arr, i), to: AXUIElement.self))
                }
            }
        }
        return Snapshot(done: done, progress: progress.joined(separator: "|"), active: active, title: title, session: "")
    }

    // MARK: - 画面识别（截图 + Vision OCR，只认窗口下半部分）
    static func doubaoWindow() -> (id: CGWindowID, bounds: CGRect)? {
        let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let arr = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else { return nil }
        for w in arr {
            guard (w[kCGWindowLayer as String] as? Int ?? 0) == 0 else { continue }
            let owner = (w[kCGWindowOwnerName as String] as? String ?? "").lowercased()
            guard owner == "豆包" || owner.contains("doubao") else { continue }
            guard let num = w[kCGWindowNumber as String] as? Int else { continue }
            var rect = CGRect.zero
            if let d = w[kCGWindowBounds as String] as? [String: Any] {
                rect = CGRect(x: d["X"] as? CGFloat ?? 0, y: d["Y"] as? CGFloat ?? 0,
                              width: d["Width"] as? CGFloat ?? 0, height: d["Height"] as? CGFloat ?? 0)
            }
            return (CGWindowID(num), rect)
        }
        return nil
    }

    /// 截指定窗口（大 SDK 已移除 CGWindowListCreateImage，改用系统 screencapture）
    static func captureWindow(_ wid: CGWindowID) -> CGImage? {
        let path = NSTemporaryDirectory() + "dsm_ocr_\(wid).png"
        try? FileManager.default.removeItem(atPath: path)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = ["-x", "-o", "-l\(wid)", path]
        try? p.run()
        p.waitUntilExit()
        guard let img = NSImage(contentsOfFile: path) else { return nil }
        try? FileManager.default.removeItem(atPath: path)
        var rect = CGRect(origin: .zero, size: img.size)
        return img.cgImage(forProposedRect: &rect, context: nil, hints: nil)
    }

    static func ocr() -> Snapshot? {
        guard CGPreflightScreenCaptureAccess() else { return nil }
        guard let win = doubaoWindow() else { return nil }
        guard let full = captureWindow(win.id) else { return nil }
        // 只认窗口下半部分：最新的“共用时”标签就在消息流末尾
        let keep = Int(Double(full.height) * 0.5)
        guard keep > 20, let crop = full.cropping(to: CGRect(x: 0, y: full.height - keep, width: full.width, height: keep))
        else { return nil }

        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .fast
        req.usesLanguageCorrection = false
        req.recognitionLanguages = ["zh-Hans", "en-US"]
        let handler = VNImageRequestHandler(cgImage: crop, options: [:])
        try? handler.perform([req])

        var done = 0
        var active = false
        var progress: [String] = []
        for obs in req.results ?? [] {
            guard let raw = obs.topCandidates(1).first?.string else { continue }
            let t = raw.replacingOccurrences(of: " ", with: "")
            guard t.count < 24 else { continue }
            if t.hasPrefix("共用时") || t.hasPrefix("共用时") { done += 1 }
            if t.hasPrefix("已处理") || t.hasPrefix("已处理") { active = true; progress.append(t) }
        }
        return Snapshot(done: done, progress: progress.joined(separator: "|"), active: active, title: "", session: "")
    }

    // MARK: - CDP（客户端以 --remote-debugging-port 启动）
    static func cdpPort() -> Int? {
        for p in [9225, 9226] where cdpHTTP(p, "/json/version") != nil { return p }
        return nil
    }

    static func cdpHTTP(_ port: Int, _ path: String) -> Data? {
        guard let url = URL(string: "http://127.0.0.1:\(port)\(path)") else { return nil }
        var out: Data?
        let sem = DispatchSemaphore(value: 0)
        var req = URLRequest(url: url)
        req.timeoutInterval = 1.2
        URLSession.shared.dataTask(with: req) { d, _, _ in out = d; sem.signal() }.resume()
        _ = sem.wait(timeout: .now() + 2)
        return out
    }

    static func cdp() -> Snapshot? {
        guard let port = cdpPort(),
              let data = cdpHTTP(port, "/json/list"),
              let pages = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
        func url(_ p: [String: Any]) -> String { (p["url"] as? String) ?? "" }
        let page = pages.first { ($0["type"] as? String) == "page" && url($0).contains("doubao-chat/chat") }
            ?? pages.first { ($0["type"] as? String) == "page" && url($0).contains("chat") }
            ?? pages.first { ($0["type"] as? String) == "page" && !url($0).contains("background") }
        var session = ""
        if let u = page?["url"] as? String, let r = u.range(of: "chat/") {
            session = String(u[r.upperBound...].split(separator: "/").first ?? "")
        }
        var pageTitle = (page?["title"] as? String) ?? ""
        if let r = pageTitle.range(of: " - 豆包") { pageTitle = String(pageTitle[..<r.lowerBound]) }
        if !pageTitle.isEmpty { lastTitle = pageTitle }
        guard let ws = page?["webSocketDebuggerUrl"] as? String, let url = URL(string: ws) else { return nil }

        let js = """
        (()=>{var d=0,p=[],a=0;var els=document.querySelectorAll('span,div,p');for(var i=0;i<els.length;i++){var el=els[i];if(el.children.length)continue;var t=(el.textContent||'').trim();if(t.length>23)continue;if(t.indexOf('共用时')===0)d++;else if(t.indexOf('已处理')===0){a=1;p.push(t);}}return JSON.stringify({done:d,active:a,progress:p.join('|')});})()
        """
        let wsSession = URLSession(configuration: .ephemeral)
        let task = wsSession.webSocketTask(with: url)
        task.resume()
        var snap: Snapshot?
        let sem = DispatchSemaphore(value: 0)
        let payload: [String: Any] = ["id": 1, "method": "Runtime.evaluate",
                                     "params": ["expression": js, "returnByValue": true]]
        if let d = try? JSONSerialization.data(withJSONObject: payload),
           let text = String(data: d, encoding: .utf8) {
            task.send(.string(text)) { _ in }
            task.receive { msg in
                defer { sem.signal() }
                guard case .success(.string(let str)) = msg,
                      let dd = str.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: dd) as? [String: Any],
                      let res = obj["result"] as? [String: Any],
                      let r = res["result"] as? [String: Any],
                      let v = r["value"] as? String,
                      let vd = v.data(using: .utf8),
                      let inner = try? JSONSerialization.jsonObject(with: vd) as? [String: Any] else { return }
                snap = Snapshot(done: inner["done"] as? Int ?? 0,
                                progress: inner["progress"] as? String ?? "",
                                active: (inner["active"] as? Int ?? 0) != 0,
                                title: "", session: session)
            }
            _ = sem.wait(timeout: .now() + 3)
        }
        task.cancel(with: .goingAway, reason: nil)
        return snap
    }
}

// MARK: - 统一更新器（内联：多文件编译时顶层代码只能在一个文件）


final class AppUpdater {

    // ============ 本站配置（每个应用只改这四行）============
    static let repo = "MufuDe/doubao-status-monitor"
    static let displayName = "豆包状态监控"          // 提示框里显示的名字
    static let appBundleName = "豆包状态监控"        // /Applications 下的 .app 名（不含扩展名）
    static let cliName: String? = nil                // 有命令行的填名字，如 "malu"；没有填 nil
    // =====================================================

    static let shared = AppUpdater()

    private let lastCheckKey = "appUpdaterLastCheck"
    private let dayInterval: TimeInterval = 24 * 60 * 60
    private var isChecking = false
    private var isInstalling = false

    var currentVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0"
    }

    private struct Release {
        let version: String
        let tag: String
        let pageURL: String
        let assetURL: String?
    }

    // MARK: - 入口

    /// 启动后调用：一天最多静默查一次，失败不打扰。
    func autoCheckIfDue() {
        guard autoUpdateEnabled else { return }
        if let last = UserDefaults.standard.object(forKey: lastCheckKey) as? Date,
           Date().timeIntervalSince(last) < autoUpdateInterval.seconds { return }
        check(silent: true)
    }


    /// 菜单里点「检查更新…」
    func checkManual() { check(silent: false) }

    // MARK: - 自动更新偏好

    /// 自动检查的开关与频率。键名统一 update.*；各应用 UserDefaults 相互独立，同名键不冲突。
    enum AutoInterval: String, CaseIterable {
        case daily, weekly, monthly

        var title: String {
            switch self {
            case .daily: return "每天"
            case .weekly: return "每周"
            case .monthly: return "每月"
            }
        }

        var seconds: TimeInterval {
            switch self {
            case .daily: return 24 * 60 * 60
            case .weekly: return 7 * 24 * 60 * 60
            case .monthly: return 30 * 24 * 60 * 60
            }
        }
    }

    var autoUpdateEnabled: Bool {
        get {
            let d = UserDefaults.standard
            if d.object(forKey: "update.autoEnabled") == nil { return true }
            return d.bool(forKey: "update.autoEnabled")
        }
        set { UserDefaults.standard.set(newValue, forKey: "update.autoEnabled") }
    }

    var autoUpdateInterval: AutoInterval {
        get {
            let raw = UserDefaults.standard.string(forKey: "update.autoInterval") ?? ""
            return AutoInterval(rawValue: raw) ?? .weekly
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "update.autoInterval") }
    }

    /// 点「更新设置…」：自动检查开关 + 频率（每天／每周／每月，默认每周）。
    func showSettings() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "更新设置"
        alert.informativeText = "关掉自动检查后，只在你想更新时点「检查更新…」。"
        alert.addButton(withTitle: "好")
        alert.addButton(withTitle: "取消")

        let check = NSButton(checkboxWithTitle: "自动检查更新", target: nil, action: nil)
        check.state = autoUpdateEnabled ? .on : .off
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 110, height: 26), pullsDown: false)
        popup.addItems(withTitles: AutoInterval.allCases.map(\.title))
        popup.selectItem(at: AutoInterval.allCases.firstIndex(of: autoUpdateInterval) ?? 1)
        let label = NSTextField(labelWithString: "检查频率：")
        let row = NSStackView(views: [label, popup])
        row.orientation = .horizontal
        row.spacing = 8
        let box = NSStackView(views: [check, row])
        box.orientation = .vertical
        box.alignment = .leading
        box.spacing = 10
        box.frame = NSRect(x: 0, y: 0, width: 240, height: 58)
        alert.accessoryView = box

        if alert.runModal() == .alertFirstButtonReturn {
            autoUpdateEnabled = check.state == .on
            let idx = max(0, min(popup.indexOfSelectedItem, AutoInterval.allCases.count - 1))
            autoUpdateInterval = AutoInterval.allCases[idx]
            if autoUpdateEnabled { autoCheckIfDue() }
        }
    }

    // MARK: - 检查

    private func check(silent: Bool) {
        guard !isChecking else { return }
        isChecking = true
        guard let url = URL(string: "https://api.github.com/repos/\(Self.repo)/releases?per_page=10") else {
            isChecking = false; return
        }
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 15

        URLSession.shared.dataTask(with: request) { [weak self] data, _, error in
            guard let self else { return }
            DispatchQueue.main.async {
                self.isChecking = false
                UserDefaults.standard.set(Date(), forKey: self.lastCheckKey)

                if let error {
                    if !silent {
                        self.alert("检查更新没成功",
                                   "连不上 api.github.com：\(error.localizedDescription)\n\n网络恢复后再试一次。")
                    }
                    return
                }
                guard let data else {
                    if !silent { self.alert("检查更新没成功", "没拿到返回内容，稍后再试。") }
                    return
                }
                guard let release = self.bestRelease(from: data) else {
                    if !silent {
                        self.alert("还没有发布过版本",
                                   "GitHub 上这个仓还没有 Release：\ngithub.com/\(Self.repo)/releases\n\n先用源码安装，或发一次版本后就会出现在这里。")
                    }
                    return
                }
                if Self.isNewer(release.version, than: self.currentVersion) {
                    self.presentUpdate(release)
                } else if !silent {
                    self.alert("已是最新版本",
                               "当前 \(self.currentVersion)，GitHub 上最新 \(release.version)。")
                }
            }
        }.resume()
    }

    private func bestRelease(from data: Data) -> Release? {
        guard let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
        var best: Release?
        for item in list {
            if let draft = item["draft"] as? Bool, draft { continue }
            if item["prerelease"] as? Bool ?? false { continue }
            guard let tag = item["tag_name"] as? String else { continue }
            let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
            guard version.first?.isNumber == true else { continue }

            var zip: String?
            var dmg: String?
            for asset in item["assets"] as? [[String: Any]] ?? [] {
                guard let name = (asset["name"] as? String)?.lowercased(),
                      let u = asset["browser_download_url"] as? String else { continue }
                if name.hasSuffix(".zip") { zip = zip ?? u }
                if name.hasSuffix(".dmg") { dmg = dmg ?? u }
            }
            let r = Release(version: version,
                            tag: tag,
                            pageURL: item["html_url"] as? String ?? "https://github.com/\(Self.repo)/releases",
                            assetURL: zip ?? dmg)
            if best == nil || Self.isNewer(version, than: best!.version) { best = r }
        }
        return best
    }

    /// 按段比数字：1.3.0 > 1.2.10
    static func isNewer(_ a: String, than b: String) -> Bool {
        let pa = a.split(separator: ".").map { Int($0.prefix(while: { $0.isNumber })) ?? 0 }
        let pb = b.split(separator: ".").map { Int($0.prefix(while: { $0.isNumber })) ?? 0 }
        for i in 0..<max(pa.count, pb.count) {
            let x = i < pa.count ? pa[i] : 0
            let y = i < pb.count ? pb[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    // MARK: - 提示

    private func alert(_ title: String, _ text: String) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.addButton(withTitle: "好")
        a.runModal()
    }

    private func presentUpdate(_ release: Release) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "\(Self.displayName) 有新版本 \(release.version)"
        a.informativeText = "当前 \(currentVersion)，最新 \(release.version)。\n\n"
            + "安装会弹一次管理员密码，用来替换 /Applications/\(Self.appBundleName).app"
            + (Self.cliName != nil ? " 并同步命令行工具。" : "。")
        a.addButton(withTitle: release.assetURL != nil ? "下载并安装" : "打开下载页")
        a.addButton(withTitle: "稍后")
        if a.runModal() == .alertFirstButtonReturn {
            if let asset = release.assetURL, let url = URL(string: asset) {
                install(from: url, version: release.version)
            } else if let page = URL(string: release.pageURL) {
                NSWorkspace.shared.open(page)
            }
        }
    }

    // MARK: - 下载与安装

    private func install(from url: URL, version: String) {
        guard !isInstalling else { return }
        isInstalling = true
        let panel = AppUpdaterPanel(title: "\(Self.displayName) 更新")

        let task = URLSession.shared.downloadTask(with: url) { [weak self] tmp, _, error in
            guard let self else { return }
            DispatchQueue.main.async {
                if let error {
                    panel.close(); self.isInstalling = false
                    self.alert("下载失败", "\(error.localizedDescription)\n\n可以去 github.com/\(Self.repo)/releases 手动下载。")
                    return
                }
                guard let tmp else {
                    panel.close(); self.isInstalling = false
                    self.alert("下载失败", "文件为空，稍后再试。")
                    return
                }
                let ext = url.pathExtension.isEmpty ? "zip" : url.pathExtension
                let staged = FileManager.default.temporaryDirectory
                    .appendingPathComponent("appupdate-\(UUID().uuidString).\(ext)")
                try? FileManager.default.removeItem(at: staged)
                try? FileManager.default.copyItem(at: tmp, to: staged)

                panel.update("正在安装…")
                DispatchQueue.global(qos: .userInitiated).async {
                    let outcome = Self.replace(from: staged)
                    try? FileManager.default.removeItem(at: staged)
                    DispatchQueue.main.async {
                        panel.close(); self.isInstalling = false
                        switch outcome {
                        case .success:
                            let done = NSAlert()
                            done.messageText = "已安装 \(version)"
                            done.informativeText = "\(Self.displayName) 会重启一次生效。"
                            done.addButton(withTitle: "立即重启")
                            done.addButton(withTitle: "稍后")
                            if done.runModal() == .alertFirstButtonReturn { Self.relaunch() }
                        case .failure(let message):
                            self.alert("安装失败", message + "\n\n也可以手动下载后拖进「应用程序」。")
                        }
                    }
                }
            }
        }
        let timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in
            panel.setProgress(task.progress.fractionCompleted)
        }
        task.resume()
        panel.onClose = { timer.invalidate() }
    }

    private enum InstallResult { case success; case failure(String) }

    private static func replace(from file: URL) -> InstallResult {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("appupdate-\(UUID().uuidString)")
        try? fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }

        var appPath: String?
        var cliPath: String?
        let ext = file.pathExtension.lowercased()

        if ext == "zip" {
            guard shell("/usr/bin/ditto", ["-x", "-k", file.path, work.path]) == 0 else {
                return .failure("解压更新包失败")
            }
            appPath = firstApp(in: work)?.path
            if let cli = cliName {
                let p = work.appendingPathComponent(cli).path
                if fm.fileExists(atPath: p) { cliPath = p }
            }
        } else if ext == "dmg" {
            let mount = work.appendingPathComponent("mnt")
            try? fm.createDirectory(at: mount, withIntermediateDirectories: true)
            guard shell("/usr/bin/hdiutil", ["attach", "-nobrowse", "-readonly", "-noverify",
                                             "-mountpoint", mount.path, file.path]) == 0 else {
                return .failure("挂载 dmg 失败")
            }
            defer { _ = shell("/usr/bin/hdiutil", ["detach", mount.path, "-force"]) }
            appPath = firstApp(in: mount)?.path
        } else {
            return .failure("不认识的更新包格式（\(ext)）")
        }

        guard let newApp = appPath else { return .failure("更新包里没找到 .app") }

        let dest = "/Applications/\(appBundleName).app"
        var script = "/bin/rm -rf '\(dest)'; /usr/bin/ditto '\(newApp)' '\(dest)'; /usr/bin/xattr -cr '\(dest)'"
        if let cli = cliPath, let cliName {
            script += "; /bin/mkdir -p /usr/local/bin; /bin/cp '\(cli)' '/usr/local/bin/\(cliName)'; /bin/chmod 755 '/usr/local/bin/\(cliName)'"
        }
        let (ok, output) = runAsAdmin(script)
        guard ok else {
            let tail = output.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failure(tail.isEmpty ? "替换 \(dest) 失败（授权被取消？）" : tail)
        }
        return .success
    }

    private static func firstApp(in dir: URL) -> URL? {
        guard let en = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil,
                                                     options: [.skipsHiddenFiles]) else { return nil }
        for case let item as URL in en where item.pathExtension == "app" { return item }
        return nil
    }

    private static func shell(_ path: String, _ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardOutput = Pipe()
        p.standardError = Pipe()
        do { try p.run() } catch { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }

    private static func runAsAdmin(_ script: String) -> (Bool, String) {
        let escaped = script
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", "do shell script \"\(escaped)\" with administrator privileges"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return (false, error.localizedDescription) }
        p.waitUntilExit()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return (p.terminationStatus == 0, out)
    }

    static func relaunch() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-n", Bundle.main.bundlePath]
        try? p.run()
        NSApp.terminate(nil)
    }
}

/// 下载时的小浮窗（与码路一致的外观）
final class AppUpdaterPanel {

    private let window: NSWindow
    private let label: NSTextField
    private let bar: NSProgressIndicator
    var onClose: (() -> Void)?

    init(title: String) {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 96),
                         styleMask: [.titled], backing: .buffered, defer: false)
        w.title = title
        w.isReleasedWhenClosed = false
        w.level = .floating
        w.center()

        let spinner = NSProgressIndicator(frame: NSRect(x: 24, y: 44, width: 18, height: 18))
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)
        w.contentView?.addSubview(spinner)

        bar = NSProgressIndicator(frame: NSRect(x: 50, y: 20, width: 226, height: 8))
        bar.style = .bar
        bar.isIndeterminate = true
        bar.controlSize = .small
        bar.startAnimation(nil)
        w.contentView?.addSubview(bar)

        label = NSTextField(labelWithString: "正在下载…")
        label.frame = NSRect(x: 50, y: 42, width: 226, height: 20)
        label.font = .systemFont(ofSize: 13)
        label.lineBreakMode = .byTruncatingMiddle
        w.contentView?.addSubview(label)

        window = w
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    func update(_ text: String) { label.stringValue = text }

    func setProgress(_ fraction: Double) {
        guard fraction > 0 else { return }
        bar.isIndeterminate = false
        bar.doubleValue = fraction * 100
        label.stringValue = String(format: "正在下载… %d%%", Int(fraction * 100))
    }

    func close() {
        onClose?()
        window.close()
    }
}
