import Foundation
import Observation
import AppKit

enum RunState {
    case stopped
    case starting
    case running
}

/// 子进程输出 → 主线程之间的缓冲，自带锁，可以从任意线程塞数据。
///
/// 以前 readabilityHandler 每收到一块就 `Task { @MainActor in append(str) }`。
/// 子进程刷日志的速度远超主线程的消费速度(主线程要 split、写盘、更新 @Observable
/// 数组、触发 SwiftUI 重绘、再逐行汇入合并日志流)时，Task 会无限堆积，每个还各自
/// 持有一份字符串副本 —— 内存几秒就能涨到几个 G，整个 app 卡死。
/// vite 全量构建、训练脚本刷进度条都足以触发，不是只有 `yes` 这种极端情况。
///
/// 现在后台只管往这里塞，`push` 只在「当前没有 flush 在排队」时返回 true，
/// 保证同时最多一个 Task 在飞；攒超上限就丢最早的，并记下丢了多少。
private final class OutputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [String] = []
    private var bytes = 0
    private var dropped = 0
    private var flushScheduled = false
    private let maxBytes: Int

    init(maxBytes: Int) { self.maxBytes = maxBytes }

    /// 返回 true 表示调用方需要安排一次 flush
    func push(_ chunk: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        chunks.append(chunk)
        bytes += chunk.utf8.count
        // 丢的是最早的那些行 —— 它们本来也会被 maxLogLines 裁掉，
        // 但不能悄无声息地丢，所以记下段数，flush 时写进日志告诉用户。
        while bytes > maxBytes, chunks.count > 1 {
            bytes -= chunks.removeFirst().utf8.count
            dropped += 1
        }
        guard !flushScheduled else { return false }
        flushScheduled = true
        return true
    }

    /// 取走全部内容并复位。主线程调用。
    func drain() -> (text: String, dropped: Int) {
        lock.lock(); defer { lock.unlock() }
        let text = chunks.joined()
        let d = dropped
        chunks.removeAll(keepingCapacity: true)
        bytes = 0
        dropped = 0
        flushScheduled = false
        return (text, d)
    }
}

/// 单个进程的运行时状态：Process + 日志缓冲 + 端口就绪 + 资源采样 + 自动重启。
@Observable
@MainActor
final class ManagedProcess: Identifiable {
    var project: Project
    var id: UUID { project.id }

    var state: RunState = .stopped
    var logs: [String] = []

    var isReady = false              // 端口探测通过
    var detectedURL: String?         // 从日志里解析到的 http://localhost:xxxx
    var cpu: Double?                 // 进程树 CPU% 之和
    var memMB: Double?               // 进程树内存 MB 之和
    private(set) var cpuHistory: [Double] = []   // sparkline 用,环形约 90*1.8s≈2.7min
    private(set) var memHistory: [Double] = []
    @ObservationIgnored private let historyCap = 90
    @ObservationIgnored private var memAlerted = false
    @ObservationIgnored private var cpuAlerted = false
    var detectedPort: Int?           // 从进程树实际探到的监听端口(没声明端口时用)
    var lanReachable = false         // 该端口是否绑到 0.0.0.0/*(=局域网设备可访问)
    @ObservationIgnored private var portTick = 0

    /// 实际用于 URL / 二维码的端口:优先用户声明的，否则从进程树探到的
    var effectivePort: Int? { project.port ?? detectedPort }
    var startDate: Date?             // 用于 uptime

    /// 当前进程的根 pid(用于判断谁在占端口)
    var rootPID: Int32? { process?.processIdentifier }

    @ObservationIgnored private var process: Process?
    @ObservationIgnored private var monitorTask: Task<Void, Never>?
    @ObservationIgnored private var intentionalStop = false
    @ObservationIgnored private var restartPending = false
    @ObservationIgnored private var logHandle: FileHandle?
    @ObservationIgnored private let maxLogLines = 5000
    /// 单个日志文件的上限。以前只有内存里的数组封了顶(maxLogLines),文件是一路追加的,
    /// 只在 start() 时 truncate —— 一次长跑就能涨到几十 MB(实测见过 32MB)。
    @ObservationIgnored private let maxLogBytes = 4 << 20        // 4 MB
    /// 启动时最多从文件尾部读这么多。5000 行撑死 1MB 出头,再多读也会被 suffix 丢掉。
    @ObservationIgnored private let tailLoadBytes = 1 << 20      // 1 MB
    /// 攒够一定字节才去 stat 一次文件大小,不必每行都查
    @ObservationIgnored private var bytesSinceSizeCheck = 0

    /// 管道 → 主线程之间的缓冲(见 OutputBuffer 的说明)
    @ObservationIgnored private let output = OutputBuffer(maxBytes: 512 << 10)
    @ObservationIgnored weak var stats: UsageStats?
    @ObservationIgnored weak var manager: ProcessManager?
    @ObservationIgnored private var wasReady = false

    init(project: Project, stats: UsageStats? = nil) {
        self.project = project
        self.stats = stats
        loadPersistedLogs()
    }

    // MARK: - 就绪 / 展示

    /// 用于状态点的相位：进程活着但声明了端口且端口没起 → starting（黄），否则 running（绿）
    var phase: RunState {
        guard state == .running else { return state }
        if project.port != nil, !isReady { return .starting }
        return .running
    }

    var uptime: String? {
        guard state == .running, let start = startDate else { return nil }
        let s = Int(Date().timeIntervalSince(start))
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m \(s % 60)s" }
        return "\(s / 3600)h \((s % 3600) / 60)m"
    }

    /// 浏览器打开目标：优先日志里解析到的真实地址，否则 localhost:port
    var browserURL: URL? {
        if let s = detectedURL, let u = URL(string: s) { return u }
        if let p = effectivePort { return URL(string: "http://localhost:\(p)") }
        return nil
    }

    func openInBrowser() {
        if let u = browserURL { NSWorkspace.shared.open(u) }
    }

    // MARK: - 启停

    func toggle() { state == .stopped ? start() : stop() }

    func start() {
        guard state == .stopped else { return }
        clearLogs()          // 每次启动都是干净的一屏，不掺上一轮的旧日志
        state = .starting
        isReady = false
        wasReady = false
        startDate = Date()
        intentionalStop = false

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
        proc.arguments = ["-lc", project.command]
        proc.currentDirectoryURL = URL(
            fileURLWithPath: (project.path as NSString).expandingTildeInPath
        )
        // 强制彩色输出：管道不是 TTY，npm/vite 等默认会关掉颜色，这里逼它们照常输出 ANSI
        var env = ProcessInfo.processInfo.environment
        // GUI 启动的 app PATH 极简，而 nvm/fnm/volta 多在 .zshrc 里初始化(zsh -lc 不读)
        // → 用解析好的登录 shell PATH，避免 pnpm/node "command not found"
        env["PATH"] = ShellEnvironment.loginPATH
        env["FORCE_COLOR"] = "1"
        env["CLICOLOR_FORCE"] = "1"
        env["CLICOLOR"] = "1"
        proc.environment = env

        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let self else { return }
            // 截断处可能切开多字节字符,用 decoding: 容错而不是整块丢掉。
            // push 返回 true 才排一个 flush —— 这是不让 Task 堆积的关键。
            if self.output.push(String(decoding: data, as: UTF8.self)) {
                Task { @MainActor [weak self] in self?.flushPendingOutput() }
            }
        }

        proc.terminationHandler = { [weak self] p in
            let status = p.terminationStatus
            let bySignal = p.terminationReason == .uncaughtSignal
            Task { @MainActor [weak self] in
                self?.handleTermination(status: status, bySignal: bySignal)
            }
        }

        do {
            try proc.run()
            process = proc
            state = .running
            append("▶ started: \(project.command)\n")
            startMonitoring()
        } catch {
            append("✗ failed to start: \(error.localizedDescription)\n")
            state = .stopped
            startDate = nil
        }
    }

    func stop() {
        intentionalStop = true
        terminateProcess()
    }

    func restart() {
        guard state != .stopped else { start(); return }
        restartPending = true
        terminateProcess()
    }

    /// app 退出兜底：把当前正在进行的运行落一条统计（否则退出时最长的一段运行会丢）。
    /// 只记录、置空起点，不改变进程本身状态；置空 startDate 可避免之后 handleTermination 重复记一条。
    func flushRunningRun() {
        guard state == .running, let start = startDate else { return }
        stats?.record(name: project.name,
                      tag: project.tags.first ?? "",
                      start: start, end: Date(), crashed: false)
        startDate = nil
    }

    /// app 退出时同步结束整棵进程树（SIGTERM），避免本应用启动的项目变成孤儿进程残留。
    /// 与普通 stop() 不同：不走 3 秒后 SIGKILL 的异步兜底（app 正在退出，来不及），
    /// 而是一次性对 root + 所有后代发 SIGTERM。
    func terminateTreeNow() {
        intentionalStop = true
        guard let root = rootPID else { return }
        for pid in SystemProbe.descendants(of: root) { kill(pid, SIGTERM) }
    }

    private func terminateProcess() {
        guard let proc = process, proc.isRunning else {
            if state != .stopped { handleTermination() }
            return
        }
        proc.terminate() // SIGTERM
        let pid = proc.processIdentifier
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
            if proc.isRunning { kill(pid, SIGKILL) }
        }
    }

    private func handleTermination(status: Int32 = 0, bySignal: Bool = false) {
        stopMonitoring()
        process = nil
        state = .stopped
        isReady = false
        cpu = nil; memMB = nil
        cpuHistory = []; memHistory = []; memAlerted = false; cpuAlerted = false
        detectedPort = nil; lanReachable = false; portTick = 0
        // 崩溃 = 非用户主动停止，且异常退出（被信号杀 / 非零退出码）
        let crashed = !intentionalStop && (bySignal || status != 0)
        // 记录这次运行到统计
        if let start = startDate {
            stats?.record(name: project.name,
                          tag: project.tags.first ?? "",
                          start: start, end: Date(), crashed: crashed)
        }
        startDate = nil
        append(crashed ? "\n■ process crashed (code \(status))\n" : "\n■ process exited\n")
        if status == 127 {
            // 127 = command not found：多半是命令所在目录不在 PATH 里
            append("↳ 命令未找到。若该命令由 nvm / fnm / volta / conda 提供，"
                 + "它们通常只在 ~/.zshrc 里初始化；把对应的 PATH 导出移到 ~/.zprofile 更稳妥。\n"
                 + "↳ 当前使用的 PATH: \(ShellEnvironment.loginPATH)\n")
        }
        if crashed {
            Notifier.notify(title: project.name,
                            zh: "进程崩溃（code \(status)）",
                            en: "crashed (code \(status))")
        }

        if restartPending {
            restartPending = false
            start()
        } else if !intentionalStop && project.autoRestart {
            append("↻ auto-restarting…\n")
            start()
        }
        intentionalStop = false
    }

    // MARK: - 后台采样（端口 + 资源）

    private func startMonitoring() {
        monitorTask?.cancel()
        monitorTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.sample()
                try? await Task.sleep(nanoseconds: 1_800_000_000) // 1.8s
            }
        }
    }

    private func stopMonitoring() {
        monitorTask?.cancel()
        monitorTask = nil
    }

    private func sample() async {
        guard state == .running, let pid = process?.processIdentifier else { return }
        let port = project.port
        let probe = await Task.detached(priority: .utility) { () -> (Double?, Double?, Bool) in
            let tree = SystemProbe.sampleTree(root: pid)
            let open = port.map { SystemProbe.isPortOpen($0) } ?? true
            return (tree?.cpu, tree?.memMB, open)
        }.value
        cpu = probe.0
        memMB = probe.1
        isReady = probe.2

        // 资源历史(环形)+ 阈值告警
        cpuHistory.append(cpu ?? 0); if cpuHistory.count > historyCap { cpuHistory.removeFirst() }
        memHistory.append(memMB ?? 0); if memHistory.count > historyCap { memHistory.removeFirst() }
        checkResourceAlerts()

        // 每 ~5s 探一次实际监听端口 + 是否绑到局域网(二维码用)
        portTick += 1
        if portTick % 3 == 1, let pid = process?.processIdentifier {
            let dets = await Task.detached(priority: .utility) {
                SystemProbe.treeListeningPorts(root: pid)
            }.value
            // 选端口:优先声明端口;否则局域网可达的;否则第一个
            let chosen = dets.first(where: { $0.port == project.port })
                      ?? dets.first(where: { $0.lan })
                      ?? dets.first
            detectedPort = chosen?.port
            lanReachable = chosen?.lan ?? false
        }

        // 端口首次就绪 → 通知
        if isReady && !wasReady {
            wasReady = true
            Notifier.notify(
                title: project.name,
                zh: "已就绪 · \(browserURL?.absoluteString ?? "")",
                en: "ready · \(browserURL?.absoluteString ?? "")"
            )
        }
    }

    /// 资源超阈值告警(阈值来自 AppSettings，0 = 关闭；带 10% 迟滞避免反复提醒)
    private func checkResourceAlerts() {
        let d = UserDefaults.standard
        let memLimit = d.double(forKey: "settings.memAlertMB")
        let cpuLimit = d.double(forKey: "settings.cpuAlertPct")
        if memLimit > 0, let m = memMB {
            if m > memLimit && !memAlerted {
                memAlerted = true
                Notifier.notify(title: project.name,
                                zh: "内存超过 \(Int(memLimit)) MB(当前 \(Int(m)) MB)",
                                en: "memory over \(Int(memLimit)) MB (now \(Int(m)) MB)")
            } else if m < memLimit * 0.9 { memAlerted = false }
        }
        if cpuLimit > 0, let c = cpu {
            if c > cpuLimit && !cpuAlerted {
                cpuAlerted = true
                Notifier.notify(title: project.name,
                                zh: "CPU 超过 \(Int(cpuLimit))%(当前 \(Int(c))%)",
                                en: "CPU over \(Int(cpuLimit))% (now \(Int(c))%)")
            } else if c < cpuLimit * 0.9 { cpuAlerted = false }
        }
    }

    // MARK: - 日志

    func clearLogs() {
        logs.removeAll()
        logHandle?.truncateFile(atOffset: 0)
        try? logHandle?.seek(toOffset: 0)   // 不重置偏移的话，之后的写入会在文件头留一段空洞
    }

    func copyLogs() {
        let text = logs.map(ANSI.strip).joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func flushPendingOutput() {
        let (text, dropped) = output.drain()
        if dropped > 0 {
            append("⚠︎ 输出太快，中间 \(dropped) 段日志已丢弃\n")
        }
        guard !text.isEmpty else { return }
        append(text)
    }

    private func append(_ text: String) {
        detectURL(in: text)
        writeToFile(text)   // 落盘要全量(文件自己有封顶),内存里才做裁剪
        var lines = text
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        // 一次来几万行时,先 append 再 removeFirst 会让数组瞬时涨到几万条;
        // 超过上限的部分注定要被裁掉,不如进数组前就只留尾部
        if lines.count > maxLogLines {
            lines = Array(lines.suffix(maxLogLines))
        }
        logs.append(contentsOf: lines)
        if logs.count > maxLogLines {
            logs.removeFirst(logs.count - maxLogLines)
        }
        // 汇入合并日志流(非空行)
        for l in lines where !l.trimmingCharacters(in: .whitespaces).isEmpty {
            manager?.pushMerged(name: project.name, l)
        }
    }

    private func detectURL(in text: String) {
        guard detectedURL == nil else { return }
        let clean = ANSI.strip(text)
        // 匹配 http(s)://localhost / 127.0.0.1 / 0.0.0.0 (:port)
        // 0.0.0.0 是「绑所有网卡」的写法(flask/docker/vite --host 常打印),不是可访问地址,归一成 localhost
        guard let range = clean.range(
            of: #"https?://(localhost|127\.0\.0\.1|0\.0\.0\.0)(:\d+)?[^\s]*"#,
            options: .regularExpression
        ) else { return }
        detectedURL = String(clean[range]).replacingOccurrences(of: "://0.0.0.0", with: "://localhost")
    }

    // MARK: - 日志落盘（崩溃后可回看）

    private static var logDir: URL {
        let base = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DevManager/logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    private var logFileURL: URL {
        Self.logDir.appendingPathComponent("\(id.uuidString).log")
    }

    private func loadPersistedLogs() {
        let url = logFileURL
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            // 只读尾部:以前是 Data(contentsOf:) 整份读进内存再 suffix(maxLogLines),
            // 32MB 的文件等于每次启动白读 99% 再扔掉
            logs = Self.readTail(of: url, bytes: tailLoadBytes, maxLines: maxLogLines)
            if fileSize(of: url) > maxLogBytes { truncateToTail(url) }  // 历史遗留的大文件顺手收拾
        } else {
            fm.createFile(atPath: url.path, contents: nil)
        }
        openHandle(at: url)
    }

    private func openHandle(at url: URL) {
        logHandle = try? FileHandle(forWritingTo: url)
        logHandle?.seekToEndOfFile()
    }

    private func fileSize(of url: URL) -> Int {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs?[.size] as? Int) ?? 0
    }

    /// 从文件尾部读最多 bytes 字节并切成行。
    /// 从中间截断时开头多半是半行(甚至半个 UTF-8 字符),所以丢掉第一行。
    private static func readTail(of url: URL, bytes: Int, maxLines: Int) -> [String] {
        guard let h = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        let from = size > UInt64(bytes) ? size - UInt64(bytes) : 0
        try? h.seek(toOffset: from)
        guard let data = try? h.readToEnd(), !data.isEmpty else { return [] }
        // 截断处可能切开多字节字符，用 decoding: 容错(坏字节变 U+FFFD)而不是返回 nil
        var str = String(decoding: data, as: UTF8.self)
        if from > 0, let nl = str.firstIndex(of: "\n") {
            str = String(str[str.index(after: nl)...])
        }
        return Array(str.split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init).suffix(maxLines))
    }

    /// 文件超限:只留尾部一半重写回去。日志的用处是回看最近发生了什么,
    /// 留着几十 MB 的开头没有意义。
    ///
    /// 读不出内容就原样不动 —— 曾经写成 `(try? h.readToEnd()) ?? Data()`,
    /// seek 或读取失败时那个 ?? 会把空 Data 写回去,把整份日志抹成 0 字节。
    /// 宁可留着一个超大文件,也不能悄悄清空用户的日志。
    private func truncateToTail(_ url: URL) {
        guard let h = try? FileHandle(forReadingFrom: url) else { return }
        var tail: Data?
        do {
            let size = try h.seekToEnd()
            guard size > UInt64(maxLogBytes) else { try? h.close(); return }
            try h.seek(toOffset: size - UInt64(maxLogBytes / 2))
            tail = try h.readToEnd()
        } catch {
            tail = nil
        }
        try? h.close()
        guard let data = tail, !data.isEmpty else { return }
        try? data.write(to: url, options: .atomic)
    }

    /// 项目被删除时调用:连它的日志文件一起清掉
    func deleteLogFile() {
        try? logHandle?.close()
        logHandle = nil
        try? FileManager.default.removeItem(at: logFileURL)
    }

    private func writeToFile(_ text: String) {
        guard let data = text.data(using: .utf8) else { return }
        logHandle?.write(data)
        bytesSinceSizeCheck += data.count
        guard bytesSinceSizeCheck >= 256 << 10 else { return }
        bytesSinceSizeCheck = 0
        let url = logFileURL
        guard fileSize(of: url) > maxLogBytes else { return }
        // atomic 写会换掉 inode，旧 handle 就指向被删的文件了，必须重开
        try? logHandle?.close()
        truncateToTail(url)
        openHandle(at: url)
    }
}
