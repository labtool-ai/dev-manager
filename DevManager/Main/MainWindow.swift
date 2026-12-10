import SwiftUI
import AppKit

/// 详情区的四种视图。概览是默认页，选中某个项目时概览位置换成该项目的详情。
enum MainTab: String, CaseIterable, Identifiable {
    case overview, logs, ports, stats

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .overview: "square.grid.2x2"
        case .logs:     "square.stack.3d.up"
        case .ports:    "network"
        case .stats:    "chart.bar"
        }
    }

    var titleKey: String {
        switch self {
        case .overview: "tab_overview"
        case .logs:     "tab_logs"
        case .ports:    "tab_ports"
        case .stats:    "tab_stats"
        }
    }
}

struct MainWindow: View {
    @Environment(ProcessManager.self) private var manager
    @Environment(AppSettings.self) private var settings
    @State private var selection: UUID?
    @State private var showingAdd = false
    @State private var hotKey: GlobalHotKey?
    @State private var tab: MainTab = .overview

    var body: some View {
        Group {
            if settings.showSettings {
                SettingsView(onBack: { settings.showSettings = false })
            } else {
                projectsView
            }
        }
        .overlay {
            if settings.showPalette {
                ZStack {
                    Color.black.opacity(0.18).ignoresSafeArea()
                        .onTapGesture { settings.showPalette = false }
                    CommandPalette(selection: $selection)
                        .padding(.bottom, 80)
                }
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.12), value: settings.showPalette)
        .onChange(of: selection) { _, v in
            // 选中项目就回到概览位置 —— 详情页在那儿显示
            if v != nil { tab = .overview }
        }
        .onAppear {
            Notifier.requestAuthIfNeeded()
            manager.startControlServer()
            guard hotKey == nil else { return }
            let hk = GlobalHotKey()               // 默认 ⌘⌥K 全局唤起
            hk.onFire = {
                NSApp.activate(ignoringOtherApps: true)
                settings.showPalette = true
            }
            hotKey = hk
        }
    }

    private var projectsView: some View {
        NavigationSplitView {
            SidebarView(selection: $selection)
                .navigationSplitViewColumnWidth(280)
        } detail: {
            VStack(spacing: 0) {
                // 切换器自己画一行，不放 toolbar:macOS 26 会给 toolbar 居中项套一层玻璃胶囊，关不掉
                topBar
                Divider()
                detail
            }
            .background(Theme.bg)
                .toolbar {
                    ToolbarItemGroup(placement: .primaryAction) {
                        Button { showingAdd = true } label: {
                            Image(systemName: "plus")
                        }
                        .help(settings.t("new_process"))
                        Button { settings.showSettings = true } label: {
                            Image(systemName: "gearshape")
                        }
                        .help(settings.t("settings"))
                    }
                }
        }
        .sheet(isPresented: $showingAdd) {
            AddProjectSheet()
                .environment(manager)
                .environment(settings)
        }
    }

    /// 内容区顶栏：左边视图切换，右边全局计数
    private var topBar: some View {
        HStack(spacing: 0) {
            MainTabSwitcher(tab: $tab, selection: $selection)
            Spacer(minLength: 16)
            GlobalCounters()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private var detail: some View {
        switch tab {
        case .overview:
            if let id = selection, let proc = manager.process(for: id) {
                DetailView(proc: proc, selection: $selection)
            } else {
                OverviewGrid(selection: $selection)
            }
        case .logs:
            MergedLogView()
        case .ports:
            centeredPage { PortsTab() }
        case .stats:
            centeredPage { StatsTab() }
        }
    }

    /// 端口 / 统计原本挂在设置页里，沿用那边的一列居中布局，搬出来也不用改它们自己
    private func centeredPage<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) { content() }
                .frame(maxWidth: 720)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 24)
                .padding(.horizontal, 24)
        }
        .scrollContentBackground(.hidden)
    }
}

// MARK: - 窗口毛玻璃

/// 接了鼠标(非触控板)时，系统的“自动”滚动条会退回 legacy 样式:一条常驻的粗条，还占掉内容宽度。
/// 这里把本 app 的滚动视图钉成 overlay —— 细条、悬浮、滚动时才淡入，和系统应用一致。
/// 系统切换滚动条样式时会重置，所以监听通知再设一次。
struct OverlayScrollers: NSViewRepresentable {
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        context.coordinator.attach(to: view)
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.attach(to: view)
    }

    final class Coordinator {
        private var observer: NSObjectProtocol?
        private weak var scrollView: NSScrollView?

        deinit {
            if let observer { NotificationCenter.default.removeObserver(observer) }
        }

        func attach(to view: NSView) {
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self, let sv = view?.enclosingScrollView else { return }
                if self.scrollView !== sv {
                    self.scrollView = sv
                    self.observe()
                }
                Self.apply(sv)
            }
        }

        private func observe() {
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = NotificationCenter.default.addObserver(
                forName: NSScroller.preferredScrollerStyleDidChangeNotification,
                object: nil, queue: .main
            ) { [weak self] _ in
                guard let sv = self?.scrollView else { return }
                Self.apply(sv)
            }
        }

        private static func apply(_ sv: NSScrollView) {
            sv.scrollerStyle = .overlay
            sv.autohidesScrollers = true
            sv.verticalScroller?.controlSize = .small
            sv.horizontalScroller?.controlSize = .small
        }
    }
}

// MARK: - 顶部视图切换器

private struct MainTabSwitcher: View {
    @Environment(AppSettings.self) private var settings
    @Binding var tab: MainTab
    @Binding var selection: UUID?

    var body: some View {
        HStack(spacing: 2) {
            ForEach(MainTab.allCases) { t in
                let isOn = tab == t && !(t == .overview && selection != nil)
                Button {
                    tab = t
                    // 点“概览”就回到网格，而不是停在当前项目的详情页
                    if t == .overview { selection = nil }
                } label: {
                    Label(settings.t(t.titleKey), systemImage: t.icon)
                        .labelStyle(.titleAndIcon)
                        .font(.system(size: 13, weight: isOn ? .medium : .regular))
                        .foregroundStyle(isOn ? Theme.text : Theme.textDim)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background {
                            if isOn {
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(Theme.activeBg)
                            }
                        }
                }
                .buttonStyle(.hit)
            }
        }
    }
}

// MARK: - 顶栏右侧的全局计数

private struct GlobalCounters: View {
    @Environment(ProcessManager.self) private var manager
    @Environment(AppSettings.self) private var settings

    private var totalCPU: Double { manager.processes.compactMap(\.cpu).reduce(0, +) }
    private var totalMemMB: Double { manager.processes.compactMap(\.memMB).reduce(0, +) }

    var body: some View {
        HStack(spacing: 18) {
            stat(settings.t("overview_all"), "\(manager.processes.count)")
            stat(settings.t("running"), "\(manager.runningCount)",
                 tint: manager.runningCount > 0 ? Theme.running : Theme.textDim)
            if manager.runningCount > 0 {
                stat("CPU", "\(Int(totalCPU.rounded()))%")
                stat(settings.t("mem"), OverviewGrid.memText(totalMemMB))
            }
        }
    }

    private func stat(_ label: String, _ value: String, tint: Color = Theme.text) -> some View {
        HStack(spacing: 5) {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(Theme.textDim)
            Text(verbatim: value)
                .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                .foregroundStyle(tint)
        }
    }
}

// MARK: - 概览网格

/// 没选中项目时的主视图:按分组平铺所有项目,每张卡片直接能启停,运行中的显示 CPU / 内存。
struct OverviewGrid: View {
    @Environment(ProcessManager.self) private var manager
    @Environment(AppSettings.self) private var settings
    @Binding var selection: UUID?

    private let columns = [GridItem(.adaptive(minimum: 186, maximum: 240), spacing: 12)]

    var body: some View {
        ScrollView {
            if manager.processes.isEmpty {
                ContentPlaceholder()
                    .frame(minHeight: 320)
            } else {
                LazyVStack(alignment: .leading, spacing: 28, pinnedViews: []) {
                    // 启动组合排在最前：要开工时第一下点的就是它，而不是一张张找项目
                    if !manager.profiles.isEmpty { profileSection }
                    ForEach(manager.grouped, id: \.tag) { group in
                        section(tag: group.tag, items: group.items)
                    }
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 24)
                .background { OverlayScrollers().frame(width: 0, height: 0) }
            }
        }
        .scrollContentBackground(.hidden)
    }

    static func memText(_ mb: Double) -> String {
        mb >= 1024 ? String(format: "%.1fG", mb / 1024) : "\(Int(mb.rounded()))M"
    }

    // MARK: 启动组合

    /// 组合卡比项目卡矮一截、也更宽：它是「一下开一整套」的入口，不该跟单个项目长一样
    private var profileSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(settings.t("profiles"))
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Theme.text)
                Spacer()
            }
            .padding(.horizontal, 2)

            // 跟项目卡用同一组列定义，两片网格的列宽才对得上
            LazyVGrid(columns: columns, spacing: 12) {
                ForEach(manager.profiles) { profile in
                    ProfileCard(profile: profile)
                }
            }
        }
    }

    // MARK: 分组

    private func section(tag: String, items: [ManagedProcess]) -> some View {
        let running = items.filter { $0.phase != .stopped }.count
        return VStack(alignment: .leading, spacing: 10) {
            GroupTitleRow(tag: tag, running: running, total: items.count) {
                if running > 0 { manager.stopTag(tag) } else { manager.startTag(tag) }
            }
            LazyVGrid(columns: columns, spacing: 12) {
                ForEach(items) { proc in
                    ProjectCard(proc: proc, isSelected: selection == proc.id)
                        .onTapGesture { selection = proc.id }
                }
            }
        }
    }
}

// MARK: - 启动组合卡片

/// 整张卡可点：组里全停着就按组合存的顺序依次启动(起一个 → 等它真就绪 → 再起下一个)，
/// 已经有在跑的就变成全部停止。比项目卡矮一截也更宽 —— 它是「一下开一整套」的入口。
private struct ProfileCard: View {
    @Environment(ProcessManager.self) private var manager
    @Environment(AppSettings.self) private var settings
    let profile: Profile

    @State private var hovered = false

    private var procs: [ManagedProcess] { manager.projectsIn(profile) }
    private var running: Int { procs.filter { $0.state != .stopped }.count }
    private var isActive: Bool { running > 0 }

    /// 组内有谁在启动中就显示启动中，有在跑的就是运行中，全停才是停止
    private var phase: RunState {
        if procs.contains(where: { $0.phase == .starting }) { return .starting }
        return isActive ? .running : .stopped
    }

    var body: some View {
        // 结构照着 ProjectCard 排：同样的 4:3、同样的 padding 和字号，两片网格才像一套东西
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "square.stack.3d.up.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(isActive ? Theme.running : Theme.textDim)
                    .frame(width: 28, height: 28)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(isActive ? Theme.running.opacity(0.16) : Theme.textDim.opacity(0.12))
                    )
                Spacer(minLength: 2)
                StatusDot(state: phase)
                    .padding(.top, 4)
            }

            Spacer(minLength: 8)

            Text(verbatim: profile.name)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Theme.text)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: "\(procs.count) \(settings.t("projects"))")
                .font(.system(size: 13).monospacedDigit())
                .foregroundStyle(Theme.textDim)
                .padding(.top, 2)

            Spacer(minLength: 8)

            HStack(spacing: 8) {
                Text(isActive
                     ? "\(running)/\(procs.count) \(settings.t("state_running"))"
                     : settings.t("start_in_order"))
                    .font(.system(size: 13).monospacedDigit())
                    .foregroundStyle(isActive ? Theme.running : Theme.textDim)
                    .lineLimit(1)
                Spacer(minLength: 4)
                PlayStopButton(running: isActive, hovered: hovered) { toggle() }
                    .help(isActive ? settings.t("stop_all") : settings.t("start_in_order"))
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity)
        .aspectRatio(4.0 / 3.0, contentMode: .fit)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(hovered ? Theme.textDim.opacity(0.32) : Theme.border, lineWidth: 1)
        )
        .overlay {
            if isActive { RunningMarquee(cornerRadius: 12) }
        }
        .shadow(color: .black.opacity(hovered ? 0.11 : 0),
                radius: hovered ? 7 : 0, y: hovered ? 3 : 0)
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onTapGesture { toggle() }
        .onHover { hovered = $0 }
        .animation(.easeOut(duration: 0.14), value: hovered)
        .opacity(procs.isEmpty ? 0.5 : 1)
        .allowsHitTesting(!procs.isEmpty)   // 空组合点了也没事可做，别给假反馈
    }

    private func toggle() {
        guard !procs.isEmpty else { return }
        if isActive {
            for p in procs where p.state != .stopped { p.stop() }
        } else {
            manager.startProfile(profile)
        }
    }
}

// MARK: - 分组标题行

private struct GroupTitleRow: View {
    @Environment(AppSettings.self) private var settings
    let tag: String
    let running: Int
    let total: Int
    let toggleGroup: () -> Void

    @State private var hovered = false

    var body: some View {
        // 分组标题要明显大过卡片名字(15pt),否则层级是倒的
        HStack(spacing: 8) {
            Text(verbatim: tag)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Theme.text)

            Text(verbatim: running > 0 ? "\(running)/\(total)" : "\(total)")
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundStyle(running > 0 ? Theme.running : Theme.textDim)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    Capsule().fill(running > 0
                                   ? Theme.running.opacity(0.14)
                                   : Theme.textDim.opacity(0.12))
                )

            // 整组启停只在鼠标移到这一行时出现，平时不抢视线
            Button(action: toggleGroup) {
                Label(running > 0 ? settings.t("stop") : settings.t("start"),
                      systemImage: running > 0 ? "stop.fill" : "play.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textDim)
            }
            .buttonStyle(.hit)
            .opacity(hovered ? 1 : 0)

            Spacer()
        }
        .padding(.horizontal, 2)
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .animation(.easeOut(duration: 0.12), value: hovered)
    }
}

// MARK: - 项目卡片

private struct ProjectCard: View {
    @Environment(AppSettings.self) private var settings
    let proc: ManagedProcess
    let isSelected: Bool
    @State private var hovered = false

    private var running: Bool { proc.phase != .stopped }

    private var metrics: String {
        var parts: [String] = []
        if let c = proc.cpu { parts.append("\(Int(c.rounded()))%") }
        if let m = proc.memMB { parts.append(OverviewGrid.memText(m)) }
        return parts.joined(separator: " · ")
    }

    private var borderColor: Color {
        if isSelected { return Theme.accent.opacity(0.85) }
        return hovered ? Theme.textDim.opacity(0.32) : Theme.border
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 顶行：分组色图标，右上角状态点
            HStack(alignment: .top, spacing: 8) {
                TagIcon(tag: proc.project.tags.first ?? "Untagged", size: 28)
                Spacer(minLength: 2)
                StatusDot(state: proc.phase)
                    .padding(.top, 4)
            }

            Spacer(minLength: 8)

            // 名字 + 端口：卡片的重心,也是整张卡最大的字
            Text(verbatim: proc.project.name)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Theme.text)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            if let port = proc.effectivePort {
                Text(verbatim: ":\(port)")
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(proc.isReady ? Theme.running : Theme.textDim)
                    .padding(.top, 2)
            }

            Spacer(minLength: 8)

            // 跑起来才有 CPU 面积图，停着就空着 —— 停止的卡片不该有东西在动
            if running {
                CardSparkline(data: proc.cpuHistory)
                    .frame(height: 32)
                    .padding(.bottom, 8)
            }

            // 底行：状态 / 指标 + 启停
            HStack(spacing: 8) {
                if running {
                    Text(verbatim: metrics.isEmpty ? settings.t("state_starting") : metrics)
                        .font(.system(size: 13).monospacedDigit())
                        .foregroundStyle(Theme.textDim)
                        .lineLimit(1)
                } else {
                    // 不打透明度:textDim 实色在白底是 5.07:1,乘 0.75 只剩 3.10:1,低于正文 4.5:1
                    Text(settings.t("state_stopped"))
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.textDim)
                }
                Spacer(minLength: 4)
                PlayStopButton(running: running, hovered: hovered) { proc.toggle() }
                    .help(running ? settings.t("stop") : settings.t("start"))
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity)
        .aspectRatio(4.0 / 3.0, contentMode: .fit)
        .help(proc.project.command)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(borderColor, lineWidth: isSelected ? 1.5 : 1)
        )
        // 跑起来的卡片边缘走一圈流光(只有深色主题有),静态截图里也能一眼看出哪些在跑
        .overlay {
            if running { RunningMarquee(cornerRadius: 12) }
        }
        // 19 张卡片挂常驻阴影会把整页压灰;底色拉开一档后描边已经够,阴影只留给 hover
        .shadow(color: .black.opacity(hovered ? 0.11 : 0),
                radius: hovered ? 7 : 0, y: hovered ? 3 : 0)
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onHover { hovered = $0 }
        .animation(.easeOut(duration: 0.14), value: hovered)
    }
}

/// 卡片中部的 CPU 面积图：折线 + 渐变填充，比细折线更撑得住 4:3 的留白。
private struct CardSparkline: View {
    let data: [Double]

    var body: some View {
        GeometryReader { geo in
            let pts = data
            let maxV = max(pts.max() ?? 1, 1)
            let stepX = pts.count > 1 ? geo.size.width / CGFloat(pts.count - 1) : 0
            let y: (Double) -> CGFloat = { v in
                geo.size.height * (1 - CGFloat(min(v / maxV, 1)))
            }
            ZStack {
                if pts.count >= 2 {
                    // 填充：折线下方闭合到底边
                    Path { p in
                        p.move(to: CGPoint(x: 0, y: geo.size.height))
                        for (i, v) in pts.enumerated() {
                            p.addLine(to: CGPoint(x: CGFloat(i) * stepX, y: y(v)))
                        }
                        p.addLine(to: CGPoint(x: geo.size.width, y: geo.size.height))
                        p.closeSubpath()
                    }
                    .fill(
                        LinearGradient(colors: [Theme.running.opacity(0.28),
                                                Theme.running.opacity(0.02)],
                                       startPoint: .top, endPoint: .bottom)
                    )
                    Path { p in
                        for (i, v) in pts.enumerated() {
                            let pt = CGPoint(x: CGFloat(i) * stepX, y: y(v))
                            if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
                        }
                    }
                    .stroke(Theme.running,
                            style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// 圆形启停按钮：停止时是描边的播放键，运行中是实心的停止键。
private struct PlayStopButton: View {
    let running: Bool
    let hovered: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(running ? Theme.running : Theme.textDim.opacity(hovered ? 0.18 : 0.12))
                Image(systemName: running ? "stop.fill" : "play.fill")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(running ? Color.white : Theme.text)
                    // play 的三角形重心偏左，往右挪半点才看着居中
                    .offset(x: running ? 0 : 0.5)
            }
            // 28pt:卡片上的主操作,比 22 更容易点中
            .frame(width: 28, height: 28)
        }
        .buttonStyle(.hit)
    }
}
