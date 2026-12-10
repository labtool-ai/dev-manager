import Foundation
import Network

/// MCP 接入命令（已发布到 npm，用 npx 拉起）
enum MCPInfo {
    static let pkg = "@labtool/devmanager-mcp@latest"
    static var claude: String { "claude mcp add -s user devmanager -- npx --prefer-offline \(pkg)" }
    static var codex: String  { "codex mcp add devmanager -- npx --prefer-offline \(pkg)" }
    static var raw: String    { "npx --prefer-offline \(pkg)" }
}

/// 本地控制服务：绑 127.0.0.1，给 MCP 桥暴露 JSON 接口，让 AI 工具操作进程。
@MainActor
final class ControlServer {
    static let port: UInt16 = 39125
    private var listener: NWListener?
    unowned let manager: ProcessManager

    init(manager: ProcessManager) { self.manager = manager }

    func start() {
        guard listener == nil else { return }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        guard let port = NWEndpoint.Port(rawValue: Self.port),
              let l = try? NWListener(using: params, on: port) else {
            NSLog("ControlServer: create failed")
            return
        }
        l.stateUpdateHandler = { state in
            if case .failed(let e) = state { NSLog("ControlServer failed: \(e)") }
        }
        l.newConnectionHandler = { [weak self] conn in
            guard Self.isLoopback(conn) else { conn.cancel(); return }   // 只接受本机回环
            conn.start(queue: .global())
            self?.read(conn, buffer: Data())
        }
        l.start(queue: .global())
        listener = l
    }

    nonisolated static func isLoopback(_ conn: NWConnection) -> Bool {
        guard case let .hostPort(host, _) = conn.endpoint else { return false }
        switch host {
        case .ipv4(let a): return a.isLoopback
        case .ipv6(let a): return a.isLoopback
        case .name(let n, _): return n == "localhost"
        @unknown default: return false
        }
    }

    nonisolated private func read(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { data, _, done, err in
            var buf = buffer
            if let data { buf.append(data) }
            if let req = HTTPRequest.parse(buf) {
                Task { @MainActor in
                    let body = await self.route(req)
                    self.respond(conn, json: body)
                }
            } else if err == nil && !done {
                self.read(conn, buffer: buf)
            } else {
                conn.cancel()
            }
        }
    }

    nonisolated private func respond(_ conn: NWConnection, json: String) {
        let body = Data(json.utf8)
        var head = "HTTP/1.1 200 OK\r\n"
        head += "Content-Type: application/json; charset=utf-8\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Connection: close\r\n\r\n"
        var out = Data(head.utf8); out.append(body)
        conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
    }

    // MARK: - 路由

    private func route(_ req: HTTPRequest) async -> String {
        switch (req.method, req.path) {
        case ("GET", "/health"):
            return json(["ok": true, "app": "DevManager", "version": AppInfo.version,
                         "running": manager.processes.filter { $0.state == .running }.count,
                         "total": manager.processes.count])

        case ("GET", "/ports"):
            var ourPids = Set<Int32>()
            for pr in manager.processes where pr.state == .running {
                if let r = pr.rootPID { ourPids.formUnion(SystemProbe.descendants(of: r)) }
            }
            let ports = SystemProbe.listeningPorts().map { lp -> [String: Any] in
                ["port": lp.port, "pid": Int(lp.pid), "command": lp.command,
                 "addr": lp.addr, "managed": ourPids.contains(lp.pid)]
            }
            return jsonArray(ports)

        case ("GET", "/projects"):
            var list = manager.processes
            // 19 个项目全量返回对 AI 是一大段噪音,支持先筛掉
            if let tag = req.query["tag"] {
                list = list.filter { ($0.project.tags.first ?? "Untagged") == tag }
            }
            if let state = req.query["state"] {
                list = list.filter { stateString($0.phase) == state }
            }
            if let q = req.query["q"]?.lowercased(), !q.isEmpty {
                list = list.filter {
                    $0.project.name.lowercased().contains(q) || $0.project.path.lowercased().contains(q)
                }
            }
            return jsonArray(list.map(projectDTO))

        case ("GET", "/tags"):
            return jsonArray(manager.grouped.map { g in
                ["tag": g.tag,
                 "total": g.items.count,
                 "running": g.items.filter { $0.state != .stopped }.count,
                 "projects": g.items.map { $0.project.name }]
            })

        case ("GET", "/profiles"):
            return jsonArray(manager.profiles.map(profileDTO))

        case ("GET", "/merged_logs"):
            // 界面「日志」页看的那条合并流:所有项目的输出按时间交织,每行带项目名
            let all = manager.mergedLog
            let slice: ArraySlice<ProcessManager.MergedLine>
            if let sinceStr = req.query["since"], let since = Int(sinceStr) {
                slice = all[max(0, min(since, all.count))...]
            } else {
                slice = all.suffix(Int(req.query["lines"] ?? "200") ?? 200)
            }
            return json(["lines": slice.map { ["name": $0.name, "line": ANSI.strip($0.line)] },
                         "cursor": all.count])

        case ("POST", "/start"):
            guard let p = target(req) else { return err("project not found") }
            // 端口被占时不闷头启动:默认先报冲突让调用方决定,force=true 才停掉占用者再起。
            // (界面上这一步是弹窗问用户,MCP 这边就是这个 error + conflict)
            if let c = await manager.portConflict(for: p) {
                guard req.jsonBody["force"] as? Bool == true else {
                    return json(["error": "port_in_use",
                                 "message": "端口 \(c.port) 已被占用，重试时传 force=true 可停掉占用者再启动",
                                 "conflict": conflictDTO(c)])
                }
                manager.resolveAndStart(c, target: p)
                return json(projectDTO(p).merging(["resolved_conflict": conflictDTO(c)]) { a, _ in a })
            }
            p.start()
            return okState(p)

        case ("POST", "/stop"):
            if let p = target(req) { p.stop(); return okState(p) }
            return err("project not found")

        case ("POST", "/restart"):
            if let p = target(req) { p.restart(); return okState(p) }
            return err("project not found")

        case ("POST", "/create"):
            return createProject(req)

        case ("POST", "/update"):
            return updateProject(req)

        case ("POST", "/delete"):
            if let p = target(req) { manager.delete(id: p.id); return json(["ok": true, "deleted": p.project.name]) }
            return err("project not found")

        case ("POST", "/start_profile"):
            guard let profile = targetProfile(req) else { return err("profile not found") }
            manager.startProfile(profile)
            return json(["ok": true, "profile": profile.name,
                         "projects": manager.projectsIn(profile).map { $0.project.name }])

        case ("POST", "/stop_profile"):
            guard let profile = targetProfile(req) else { return err("profile not found") }
            let stopped = manager.projectsIn(profile).filter { $0.state != .stopped }
            for p in stopped { p.stop() }
            return json(["ok": true, "profile": profile.name, "stopped": stopped.map { $0.project.name }])

        case ("POST", "/start_tag"), ("POST", "/stop_tag"):
            guard let tag = req.jsonBody["tag"] as? String else { return err("tag 必填") }
            let group = manager.processes.filter { ($0.project.tags.first ?? "Untagged") == tag }
            guard !group.isEmpty else { return err("tag not found: \(tag)") }
            let starting = req.path == "/start_tag"
            let affected = group.filter { starting ? $0.state == .stopped : $0.state != .stopped }
            starting ? manager.startTag(tag) : manager.stopTag(tag)
            return json(["ok": true, "tag": tag,
                         starting ? "started" : "stopped": affected.map { $0.project.name }])

        case ("POST", "/stop_all"):
            let live = manager.processes.filter { $0.state != .stopped }
            for p in live { p.stop() }
            return json(["ok": true, "stopped": live.map { $0.project.name }])

        case ("POST", "/create_profile"):
            let rawName = (req.jsonBody["name"] as? String) ?? ""
            let name = rawName.trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { return err("name 必填") }
            guard !manager.profiles.contains(where: { $0.name == name }) else {
                return err("已有同名组合：\(name)")
            }
            let (ids, missing) = resolveProjects(req.jsonBody["projects"])
            guard missing.isEmpty else {
                return err("找不到这些项目：\(missing.joined(separator: "、"))")
            }
            let profile = Profile(name: name, projectIDs: ids)
            manager.saveProfile(profile)
            return json(profileDTO(profile))

        case ("POST", "/update_profile"):
            guard var profile = targetProfile(req) else { return err("profile not found") }
            if let n = (req.jsonBody["new_name"] as? String)?.trimmingCharacters(in: .whitespaces),
               !n.isEmpty {
                profile.name = n
            }
            // 传了 projects 就整体替换(顺序即启动顺序);没传就不动
            if req.jsonBody["projects"] != nil {
                let (ids, missing) = resolveProjects(req.jsonBody["projects"])
                guard missing.isEmpty else {
                    return err("找不到这些项目：\(missing.joined(separator: "、"))")
                }
                profile.projectIDs = ids
            }
            manager.saveProfile(profile)
            return json(profileDTO(profile))

        case ("POST", "/delete_profile"):
            guard let profile = targetProfile(req) else { return err("profile not found") }
            manager.deleteProfile(id: profile.id)
            return json(["ok": true, "deleted": profile.name])

        case ("POST", "/clear_logs"):
            guard let p = target(req) else { return err("project not found") }
            p.clearLogs()
            return json(["ok": true, "cleared": p.project.name])

        case ("POST", "/kill_port"):
            guard let port = req.jsonBody["port"] as? Int else { return err("port 必填") }
            guard let occ = SystemProbe.portOccupier(port) else {
                return json(["ok": true, "port": port, "note": "端口没有被占用，什么都没做"])
            }
            // 自己管的项目走优雅停止(能跑 cleanup、状态也对得上),外部进程才直接 SIGTERM
            if let mine = managedProcess(withPID: occ.pid) {
                mine.stop()
                return json(["ok": true, "port": port, "kind": "ours",
                             "stopped": mine.project.name])
            }
            kill(occ.pid, SIGTERM)
            return json(["ok": true, "port": port, "kind": "external",
                         "signalled": ["pid": Int(occ.pid), "command": occ.name]])

        case ("POST", "/wait_ready"):
            guard let p = target(req) else { return err("project not found") }
            let timeout = (req.jsonBody["timeout"] as? Double) ?? 60
            let outcome = await manager.waitUntilReady(p, timeout: min(max(timeout, 1), 300))
            return json(projectDTO(p).merging(["outcome": outcome.rawValue]) { a, _ in a })

        case ("GET", "/logs"):
            guard let p = target(req) else { return err("project not found") }
            let all = p.logs
            // since=游标 → 只返回新增的行(流式 tail);否则返回最后 n 行
            if let sinceStr = req.query["since"], let since = Int(sinceStr) {
                let from = max(0, min(since, all.count))
                let lines = all[from...].map(ANSI.strip)
                return json(["name": p.project.name, "logs": Array(lines), "cursor": all.count])
            }
            let n = Int(req.query["lines"] ?? "200") ?? 200
            let lines = all.suffix(n).map(ANSI.strip)
            return json(["name": p.project.name, "logs": Array(lines), "cursor": all.count])

        default:
            return err("unknown route \(req.method) \(req.path)")
        }
    }

    private func createProject(_ req: HTTPRequest) -> String {
        let b = req.jsonBody
        guard let path = b["path"] as? String, !path.trimmingCharacters(in: .whitespaces).isEmpty,
              let command = b["command"] as? String, !command.trimmingCharacters(in: .whitespaces).isEmpty
        else { return err("path 和 command 必填") }

        let folder = ((path as NSString).expandingTildeInPath as NSString).lastPathComponent
        let name: String = {
            if let n = b["name"] as? String, !n.trimmingCharacters(in: .whitespaces).isEmpty { return n }
            return "\(folder)/\(commandSuffix(command))"
        }()
        let port = b["port"] as? Int
        let tags = (b["tags"] as? [String]) ?? []
        let note = (b["note"] as? String) ?? ""

        let project = Project(name: name, path: path, command: command, port: port, tags: tags, note: note)
        let created = manager.addProjects([project])
        guard let mp = created.first else { return err("创建失败") }
        if b["start"] as? Bool == true { mp.start() }
        return json(projectDTO(mp))
    }

    /// 更新已有项目的字段(按 id 或 name 定位;只改传入的字段)
    private func updateProject(_ req: HTTPRequest) -> String {
        guard let p = target(req) else { return err("project not found") }
        let b = req.jsonBody
        var proj = p.project
        if let note = b["note"] as? String { proj.note = note }
        if let name = b["name"] as? String, !name.trimmingCharacters(in: .whitespaces).isEmpty { proj.name = name }
        if let command = b["command"] as? String, !command.trimmingCharacters(in: .whitespaces).isEmpty { proj.command = command }
        if let path = b["path"] as? String, !path.trimmingCharacters(in: .whitespaces).isEmpty { proj.path = path }
        if b.keys.contains("port") { proj.port = b["port"] as? Int }
        if let tags = b["tags"] as? [String] { proj.tags = tags }
        manager.update(id: p.id, with: proj)
        guard let mp = manager.process(for: p.id) else { return err("update failed") }
        return json(projectDTO(mp))
    }

    /// "npm run dev" → "dev"；"uvicorn app" → "uvicorn"
    private func commandSuffix(_ command: String) -> String {
        let words = command.split(separator: " ").map(String.init)
        if let i = words.firstIndex(of: "run"), i + 1 < words.count { return words[i + 1] }
        return words.last ?? "dev"
    }

    /// 按 id 或 name 定位项目。POST 从 body 取、GET 从 query 取 —— /logs 以前只认 id，
    /// 其他工具都认 name，AI 得先 list_projects 换一次 id 才能看日志。
    private func target(_ req: HTTPRequest) -> ManagedProcess? {
        if let idStr = (req.jsonBody["id"] as? String) ?? req.query["id"],
           let id = UUID(uuidString: idStr) {
            return manager.process(for: id)
        }
        if let name = (req.jsonBody["name"] as? String) ?? req.query["name"] {
            return manager.processes.first { $0.project.name == name }
        }
        return nil
    }

    private func targetProfile(_ req: HTTPRequest) -> Profile? {
        if let idStr = (req.jsonBody["id"] as? String) ?? req.query["id"],
           let id = UUID(uuidString: idStr) {
            return manager.profiles.first { $0.id == id }
        }
        if let name = (req.jsonBody["name"] as? String) ?? req.query["name"] {
            return manager.profiles.first { $0.name == name }
        }
        return nil
    }

    /// 这个 pid 是否落在我们某个运行中项目的进程树里
    private func managedProcess(withPID pid: Int32) -> ManagedProcess? {
        for p in manager.processes where p.state != .stopped {
            guard let root = p.rootPID else { continue }
            if SystemProbe.descendants(of: root).contains(pid) { return p }
        }
        return nil
    }

    private func profileDTO(_ p: Profile) -> [String: Any] {
        let procs = manager.projectsIn(p)
        return ["id": p.id.uuidString, "name": p.name,
                "projects": procs.map { $0.project.name },
                "running": procs.filter { $0.state != .stopped }.count]
    }

    /// 把一串「项目名或 id」解析成 id 列表，顺序保持原样(组合里顺序就是启动顺序)。
    /// 认不出的原样返回给调用方报错 —— 悄悄跳过会让人以为组合建全了。
    private func resolveProjects(_ raw: Any?) -> (ids: [UUID], missing: [String]) {
        guard let refs = raw as? [String] else { return ([], []) }
        var ids: [UUID] = [], missing: [String] = []
        for r in refs {
            if let id = UUID(uuidString: r), manager.process(for: id) != nil {
                ids.append(id)
            } else if let p = manager.processes.first(where: { $0.project.name == r }) {
                ids.append(p.id)
            } else {
                missing.append(r)
            }
        }
        return (ids, missing)
    }

    private func conflictDTO(_ c: ProcessManager.PortConflict) -> [String: Any] {
        switch c {
        case .ours(let port, let occupier):
            return ["kind": "ours", "port": port, "occupier": occupier.project.name,
                    "occupier_id": occupier.id.uuidString]
        case .external(let port, let pid, let name):
            return ["kind": "external", "port": port, "pid": Int(pid), "command": name]
        }
    }

    private func projectDTO(_ p: ManagedProcess) -> [String: Any] {
        [ "id": p.id.uuidString,
          "name": p.project.name,
          "path": p.project.path,
          "command": p.project.command,
          "port": p.project.port as Any,
          "tags": p.project.tags,
          "note": p.project.note,
          "state": stateString(p.phase),
          "ready": p.isReady,
          "cpu": p.cpu as Any,
          "mem_mb": p.memMB as Any,
          "uptime_sec": (p.startDate.map { Int(Date().timeIntervalSince($0)) }) as Any ]
    }

    private func stateString(_ s: RunState) -> String {
        switch s { case .running: "running"; case .starting: "starting"; case .stopped: "stopped" }
    }

    private func okState(_ p: ManagedProcess) -> String { json(projectDTO(p)) }
    private func err(_ msg: String) -> String { json(["error": msg]) }

    private func json(_ obj: [String: Any]) -> String {
        (try? String(data: JSONSerialization.data(withJSONObject: obj), encoding: .utf8)) ?? "{}"
    }
    private func jsonArray(_ arr: [[String: Any]]) -> String {
        (try? String(data: JSONSerialization.data(withJSONObject: arr), encoding: .utf8)) ?? "[]"
    }
}

// MARK: - 极简 HTTP 请求解析

struct HTTPRequest {
    let method: String
    let path: String
    let query: [String: String]
    let jsonBody: [String: Any]

    static func parse(_ data: Data) -> HTTPRequest? {
        guard let sep = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let headerData = data[..<sep.lowerBound]
        guard let headerStr = String(data: headerData, encoding: .utf8) else { return nil }
        let lines = headerStr.components(separatedBy: "\r\n")
        guard let first = lines.first else { return nil }
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0])
        let rawPath = String(parts[1])

        // Content-Length → 确认 body 完整
        var contentLength = 0
        for line in lines.dropFirst() where line.lowercased().hasPrefix("content-length:") {
            contentLength = Int(line.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) ?? 0
        }
        let bodyStart = sep.upperBound
        let available = data.distance(from: bodyStart, to: data.endIndex)
        if available < contentLength { return nil } // body 还没收全

        let bodyData = data[bodyStart..<data.index(bodyStart, offsetBy: contentLength)]
        var jsonBody: [String: Any] = [:]
        if !bodyData.isEmpty,
           let obj = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any] {
            jsonBody = obj
        }

        // path + query
        var path = rawPath, query: [String: String] = [:]
        if let q = rawPath.firstIndex(of: "?") {
            path = String(rawPath[..<q])
            for pair in rawPath[rawPath.index(after: q)...].split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1)
                if kv.count == 2 {
                    query[String(kv[0])] = String(kv[1]).removingPercentEncoding ?? String(kv[1])
                }
            }
        }
        return HTTPRequest(method: method, path: path, query: query, jsonBody: jsonBody)
    }
}
