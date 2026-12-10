import SwiftUI

// MARK: - 状态点

struct StatusDot: View {
    let state: RunState

    // 运行=绿、启动中=蓝、停止=淡灰,一眼能分清
    private var color: Color {
        switch state {
        case .running:  Theme.running
        case .starting: Theme.accent
        case .stopped:  Theme.textDim.opacity(0.55)
        }
    }

    var body: some View {
        ZStack {
            // 停止态画成空心圈:状态不只靠颜色区分,色觉障碍和灰度截图里也分得出实心 / 空心
            if state == .stopped {
                Circle().strokeBorder(color, lineWidth: 1.5)
            } else {
                Circle().fill(color)
            }
        }
        .frame(width: 9, height: 9)
        // 跑起来的给一圈微光，远看也认得出
        .overlay {
            if state == .running {
                Circle().stroke(Theme.running.opacity(0.28), lineWidth: 3)
            }
        }
    }
}

// MARK: - 运行中的边缘跑马灯

/// 一段高光沿圆角边框循环流动，用来标记"这张卡正在跑"。
///
/// - 只在深色主题下开：浅色底上这条光带会变成刺眼的彩边，而且白卡片本来就够跳。
/// - 系统开了"减弱动态效果"就退成静态高亮描边，不留无限动画。
/// - 转的是 `AngularGradient` 的起始角而不是形状本身：直接给描边加 `rotationEffect`
///   会把圆角矩形整个转歪，只有渐变的角度可以单独动。
struct RunningMarquee: View {
    var cornerRadius: CGFloat = 12
    var lineWidth: CGFloat = 1.6
    /// 转一圈的秒数
    var period: Double = 2.8

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var angle: Double = 0

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    }

    /// 大半圈是透明的，只有约三分之一圈是光带；首尾都收到 clear，转起来才看不出接缝
    private var sweep: AngularGradient {
        AngularGradient(
            gradient: Gradient(stops: [
                .init(color: .clear,                        location: 0.00),
                .init(color: .clear,                        location: 0.42),
                .init(color: Theme.running.opacity(0.95),   location: 0.55),
                .init(color: Theme.runningGlow,             location: 0.64),
                .init(color: Theme.accent.opacity(0.90),    location: 0.72),
                .init(color: .clear,                        location: 0.86),
                .init(color: .clear,                        location: 1.00),
            ]),
            center: .center,
            angle: .degrees(angle)
        )
    }

    var body: some View {
        if scheme == .dark {
            Group {
                if reduceMotion {
                    shape.strokeBorder(Theme.running.opacity(0.8), lineWidth: lineWidth)
                } else {
                    ZStack {
                        // 外圈辉光：同一条光带放粗再模糊，边缘才像在发光，而不是贴了条彩带
                        sweep
                            .mask { shape.strokeBorder(lineWidth: lineWidth * 2.2) }
                            .blur(radius: 4)
                            .opacity(0.55)
                        sweep
                            .mask { shape.strokeBorder(lineWidth: lineWidth) }
                    }
                    .onAppear {
                        withAnimation(.linear(duration: period).repeatForever(autoreverses: false)) {
                            angle = 360
                        }
                    }
                }
            }
            .allowsHitTesting(false)
        }
    }
}

// MARK: - 标签胶囊

struct TagChip: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(.caption2, design: .monospaced))
            .foregroundStyle(Theme.textDim)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Theme.activeBg)
            .clipShape(Capsule())
    }
}

// MARK: - 无外观按钮(整块可点)

/// 外观等同 `.plain`,但**整个标签区域(含 padding / 透明背景)都可点击**。
/// `.plain` 只有不透明内容(文字/图标本身)参与命中测试,导致按钮padding区域点不动。
struct HitButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.55 : 1)
    }
}

extension ButtonStyle where Self == HitButtonStyle {
    /// 用它替代 `.plain`:同样无外观,但整块可点
    static var hit: HitButtonStyle { HitButtonStyle() }
}

// MARK: - 幽灵按钮

struct GhostButtonStyle: ButtonStyle {
    var tint: Color = Theme.active
    /// 实心反相：tint 作背景，前景反白(自动适配亮/暗)
    var filled: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed
        return configuration.label
            .font(.system(.callout, design: .monospaced))
            .lineLimit(1)
            .fixedSize()
            .foregroundStyle(filled ? Theme.surface : tint)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(filled ? tint.opacity(pressed ? 0.82 : 1.0)
                                 : tint.opacity(pressed ? 0.20 : 0.10))
            )
            .overlay {
                if !filled {
                    RoundedRectangle(cornerRadius: 8).stroke(tint.opacity(0.4))
                }
            }
            .contentShape(Rectangle())   // 整块可点，而不只是文字
    }
}

// MARK: - Tag 彩色图标（按 tag 名确定性生成，同名恒定）

enum TagStyle {
    static let symbols = [
        "cube.box.fill", "hammer.fill", "bolt.fill", "flame.fill", "leaf.fill",
        "globe", "cpu.fill", "server.rack", "chart.bar.fill", "paintbrush.fill",
        "wrench.and.screwdriver.fill", "shippingbox.fill", "square.stack.3d.up.fill",
        "network", "testtube.2", "book.fill", "star.fill", "gearshape.fill",
        "terminal.fill", "sparkles"
    ]
    static let colors: [Color] = [
        Color(hex: 0x3B82F6), Color(hex: 0xF59E0B), Color(hex: 0x22A45D),
        Color(hex: 0xE0524F), Color(hex: 0x8B5CF6), Color(hex: 0x0EA5A5),
        Color(hex: 0xEC4899), Color(hex: 0x6366F1), Color(hex: 0xCA8A04),
        Color(hex: 0x14B8A6)
    ]

    static func hash(_ s: String) -> Int {
        var h = 5381
        for u in s.unicodeScalars { h = ((h << 5) &+ h) &+ Int(u.value) }
        return abs(h)
    }
    static func symbol(for tag: String) -> String { symbols[hash(tag) % symbols.count] }
    static func color(for tag: String) -> Color { colors[(hash(tag) / symbols.count) % colors.count] }
}

struct TagIcon: View {
    let tag: String
    var size: CGFloat = 18

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
            .fill(TagStyle.color(for: tag).gradient)
            .frame(width: size, height: size)
            .overlay(
                Image(systemName: TagStyle.symbol(for: tag))
                    .font(.system(size: size * 0.52, weight: .semibold))
                    .foregroundStyle(.white)
            )
    }
}

// MARK: - 流式换行布局（放不下自动换到下一行）

struct FlowLayout: Layout {
    var spacing: CGFloat = 10
    var lineSpacing: CGFloat = 10

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, maxRow: CGFloat = 0
        for sub in subviews {
            let s = sub.sizeThatFits(.unspecified)
            if x + s.width > maxWidth, x > 0 {
                maxRow = max(maxRow, x - spacing)
                x = 0; y += rowHeight + lineSpacing; rowHeight = 0
            }
            x += s.width + spacing
            rowHeight = max(rowHeight, s.height)
        }
        maxRow = max(maxRow, x - spacing)
        return CGSize(width: min(maxWidth, maxRow), height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for sub in subviews {
            let s = sub.sizeThatFits(.unspecified)
            if x + s.width > bounds.maxX, x > bounds.minX {
                x = bounds.minX; y += rowHeight + lineSpacing; rowHeight = 0
            }
            sub.place(at: CGPoint(x: x, y: y), anchor: .topLeading, proposal: ProposedViewSize(s))
            x += s.width + spacing
            rowHeight = max(rowHeight, s.height)
        }
    }
}

// MARK: - 空态占位

struct ContentPlaceholder: View {
    @Environment(AppSettings.self) private var settings
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "square.dashed")
                .font(.system(size: 34))
                .foregroundStyle(Theme.textDim)
            Text(settings.t("select_project"))
                .font(.system(.body, design: .monospaced))
                .foregroundStyle(Theme.textDim)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
