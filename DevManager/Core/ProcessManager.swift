import Foundation
import Observation
import AppKit

/// 全局大脑：菜单栏和主窗口共享同一个实例，任何一处启停两处同步刷新。
/// 项目定义持久化到 JSON（见 ProjectStore）。
@Observable
@MainActor
final class ProcessManager {
    private(set) var processes: [ManagedProcess] = []
    let stats = UsageStats()

    // 合并日志流:所有运行中项目的输出汇到一起
    struct MergedLine: Identifiable { let id = UUID(); let name: String; let line: String }
    private(set) var mergedLog: [MergedLine] = []
    private let maxMerged = 3000

    var profiles: [Profile] = []
    @ObservationIgnored private var controlServer: ControlServer?

    func startControlServer() {
        if controlServer == nil { controlServer = ControlServer(manager: self) }
        controlServer?.start()
    }

    init() {
        ShellEnvironment.warmUp()   // 后台先把登录 PATH 解析好，避免首次启动卡顿
        let projects = ProjectStore.load() ?? Self.seedProjects()
        processes = projects.map { ManagedProcess(project: $0, stats: stats) }
        processes.forEach { $0.manager = self }
        profiles = ProfileStore.load()
        if ProjectStore.load() == nil { persist() } // 首次落盘种子
        // app 退出：给正在跑的会话记一条统计 + 结束其进程树（避免最长运行丢失 + 孤儿进程残留）
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.stopAllOnQuit() }
        }
    }

    /// app 退出：给正在运行的项目各记一条统计，并结束其进程树（否则本应用启动的 dev 进程会残留）。
    func stopAllOnQuit() {
        for p in processes where p.state == .running {
            p.flushRunningRun()
            p.terminateTreeNow()
        }
    }

    // MARK: - Profiles（启动组合）

    func saveProfile(_ profile: Profile) {
        if let i = profiles.firstIndex(where: { $0.id == profile.id }) {
            profiles[i] = profile
        } else {
            profiles.append(profile)
        }
        ProfileStore.save(profiles)
    }

    func deleteProfile(id: UUID) {
        profiles.removeAll { $0.id == id }
        ProfileStore.save(profiles)
    }

    /// 按 profile 里的顺序错峰启动（先起的先就绪，适配"先后端再前端"）
    /// 按组合里存的顺序「编排」启动:起一个 → 等它真就绪 → 再起下一个。
    /// 就绪判定:声明了端口→等端口通(isReady);没声明→探到监听端口 or 起够 1.5s 放行;
    /// 都带 40s 超时兜底,某个卡住/崩了也不会拖住整组。
    func startProfile(_ profile: Profile) {
        let procs = profile.projectIDs.compactMap { process(for: $0) }
        Task { @MainActor in
            for p in procs where p.state == .stopped {
                p.start()
                _ = await waitUntilReady(p, timeout: 40)
            }
        }
    }

    /// 等待结果。编排启动时四种都照样放行继续起下一个，但调用方(如 MCP 的 wait_ready)
    /// 需要分得清「端口真通了」和「只是还在跑、无从判断」。
    enum ReadyOutcome: String {
        case ready      // 声明的端口已通，或没声明但探到了监听端口
        case running    // 没声明端口、也没探到，grace 之后仍在跑 —— 无从判断是否可用
        case stopped    // 进程已经退了/崩了
        case timeout    // 到点仍没通(慢构建等)
    }

    @discardableResult
    func waitUntilReady(_ p: ManagedProcess, timeout: TimeInterval) async -> ReadyOutcome {
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            if p.state == .stopped { return .stopped }  // 崩了/退了 → 别再等,继续起下一个
            if p.isReady { return .ready }              // 声明端口且端口已通
            if p.project.port == nil {
                if p.detectedPort != nil { return .ready }  // 没声明端口但已探到监听端口
                if p.state == .running, Date().timeIntervalSince(start) >= 1.5 { return .running }
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return .timeout
    }

    func projectsIn(_ profile: Profile) -> [ManagedProcess] {
        profile.projectIDs.compactMap { process(for: $0) }
    }

    func pushMerged(name: String, _ line: String) {
        mergedLog.append(MergedLine(name: name, line: line))
        if mergedLog.count > maxMerged { mergedLog.removeFirst(mergedLog.count - maxMerged) }
    }

    func clearMerged() { mergedLog.removeAll() }

    var runningCount: Int {
        processes.filter { $0.state == .running }.count
    }

    func process(for id: UUID) -> ManagedProcess? {
        processes.first { $0.id == id }
    }

    /// 侧栏按首个 tag 分组（同一 tag 的前后端会归到一组）
    var grouped: [(tag: String, items: [ManagedProcess])] {
        Dictionary(grouping: processes) { $0.project.tags.first ?? "Untagged" }
            .sorted { $0.key < $1.key }
            .map { (tag: $0.key, items: $0.value) }
    }

    // MARK: - 端口冲突

    enum PortConflict: Identifiable {
        case ours(port: Int, occupier: ManagedProcess)
        case external(port: Int, pid: Int32, name: String)

        nonisolated var id: String {
            switch self {
            case .ours(let p, _): "ours-\(p)"
            case .external(let p, let pid, _): "ext-\(p)-\(pid)"
            }
        }
        var port: Int {
            switch self {
            case .ours(let p, _), .external(let p, _, _): p
            }
        }
    }

    /// 启动前检查端口是否被占；被占则判断是"我们自己的项目"还是"外部进程"
    func portConflict(for proc: ManagedProcess) async -> PortConflict? {
        guard let port = proc.project.port else { return nil }
        guard let occ = await Task.detached(priority: .userInitiated, operation: {
            SystemProbe.portOccupier(port)
        }).value else { return nil }

        // 占用者 pid 是否属于我们某个运行中项目的进程树
        for p in processes where p.id != proc.id && p.state != .stopped {
            guard let root = p.rootPID else { continue }
            let tree = await Task.detached(priority: .userInitiated, operation: {
                SystemProbe.descendants(of: root)
            }).value
            if tree.contains(occ.pid) {
                return .ours(port: port, occupier: p)
            }
        }
        return .external(port: port, pid: occ.pid, name: occ.name)
    }

    /// 解决冲突后启动:停掉占用者(我们的→优雅停;外部→SIGTERM),稍候再启目标
    func resolveAndStart(_ conflict: PortConflict, target: ManagedProcess) {
        switch conflict {
        case .ours(_, let occupier):
            occupier.stop()
        case .external(_, let pid, _):
            kill(pid, SIGTERM)
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 800_000_000)
            target.start()
        }
    }

    // MARK: - 整组启停（按 tag）

    func startTag(_ tag: String) {
        for p in processes where (p.project.tags.first ?? "Untagged") == tag && p.state == .stopped {
            p.start()
        }
    }

    func stopTag(_ tag: String) {
        for p in processes where (p.project.tags.first ?? "Untagged") == tag && p.state != .stopped {
            p.stop()
        }
    }

    func runningCount(inTag tag: String) -> Int {
        processes.filter { ($0.project.tags.first ?? "Untagged") == tag && $0.state != .stopped }.count
    }

    // MARK: - 增删

    /// 批量新增（一个文件夹下多条命令 → 多个项目，共享 path + tag）
    @discardableResult
    func addProjects(_ newProjects: [Project]) -> [ManagedProcess] {
        let created = newProjects.map { p -> ManagedProcess in
            let mp = ManagedProcess(project: p, stats: stats)
            mp.manager = self
            return mp
        }
        processes.append(contentsOf: created)
        persist()
        return created
    }

    /// 编辑：用新的定义替换（保持同一 id）
    func update(id: UUID, with edited: Project) {
        guard let proc = process(for: id) else { return }
        var next = edited
        next.id = id
        proc.project = next
        persist()
    }

    /// 给项目追加一个 tag
    func addTag(_ tag: String, to id: UUID) {
        let trimmed = tag.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, let proc = process(for: id),
              !proc.project.tags.contains(trimmed) else { return }
        proc.project.tags.append(trimmed)
        persist()
    }

    /// 移除一个 tag
    func removeTag(_ tag: String, from id: UUID) {
        guard let proc = process(for: id) else { return }
        proc.project.tags.removeAll { $0 == tag }
        persist()
    }

    /// 重命名分组:把该组下所有项目的「首个 tag」换成新名字(其余 tag 保留)。
    /// 侧栏分组就是按 tags.first 分的,所以改首个 tag == 给整组改名。
    func renameTag(from old: String, to new: String) {
        let trimmed = new.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed != old else { return }
        for p in processes where (p.project.tags.first ?? "Untagged") == old {
            if p.project.tags.isEmpty {
                p.project.tags = [trimmed]      // 原本无 tag(Untagged)→ 直接赋上
            } else {
                p.project.tags[0] = trimmed
            }
        }
        persist()
    }

    /// 拖到别的分组:把首个 tag 换成目标分组名(拖到 Untagged = 清空分组)。
    /// 原分组若因此空了会自动从侧栏消失——分组是按 tags.first 动态分出来的,不需要额外清理。
    func moveToTag(_ id: UUID, tag: String) {
        guard let proc = process(for: id) else { return }
        let current = proc.project.tags.first ?? "Untagged"
        guard current != tag else { return }
        if tag == "Untagged" {
            proc.project.tags = []
        } else if proc.project.tags.isEmpty {
            proc.project.tags = [tag]
        } else {
            proc.project.tags[0] = tag
        }
        persist()
    }

    /// 拖拽排序:把 id 移到 targetID 之前
    func move(_ id: UUID, before targetID: UUID) {
        guard id != targetID,
              let from = processes.firstIndex(where: { $0.id == id }) else { return }
        let item = processes.remove(at: from)
        let to = processes.firstIndex(where: { $0.id == targetID }) ?? processes.count
        processes.insert(item, at: to)
        persist()
    }

    func delete(id: UUID) {
        guard let proc = process(for: id) else { return }
        proc.stop()
        proc.deleteLogFile()   // 不删的话磁盘上会留一份再也没人读的日志(实测见过 3MB 的孤儿)
        processes.removeAll { $0.id == id }
        persist()
    }

    // MARK: - 持久化

    private func persist() {
        ProjectStore.save(processes.map(\.project))
    }

    // MARK: - 首次运行的种子数据

    private static func seedProjects() -> [Project] {
        // 首次启动为空 —— 不塞任何示例项目(公开发布,别人装了不该看到我的项目)
        []
    }

    /// 删除整个分组:移除该组下所有项目(会先停掉正在运行的)
    func deleteGroup(tag: String) {
        let ids = processes
            .filter { ($0.project.tags.first ?? "Untagged") == tag }
            .map(\.id)
        for id in ids { delete(id: id) }
    }
}
