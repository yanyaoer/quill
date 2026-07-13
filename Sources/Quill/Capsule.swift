import AppKit
import QuartzCore

// MARK: - Capsule UI

/// 无边框、不抢焦点的悬浮胶囊面板。`.nonactivatingPanel` 保证显示不激活 app，
/// 叠 `canBecomeKey/canBecomeMain = false` 双保险——即便 orderFront 也绝不偷 key window，
/// 不会破坏粘贴目标的焦点。
final class CapsulePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// 5 根竖条波形：由 B1 的实时 RMS 电平（`updateLevel` 写入 `latestLevel`）驱动。
/// ~60fps 定时器每帧把平滑包络往最新电平推进（attack 快、release 慢），再加 ±4% 抖动重绘。
final class WaveformView: NSView {
    // 中间高两侧低的自然形状
    private let weights: [CGFloat] = [0.5, 0.8, 1.0, 0.75, 0.55]
    private let barWidth: CGFloat = 5
    private let minBarHeight: CGFloat = 4
    private var smoothed: Float = 0
    private var displayTimer: Timer?
    /// onLevel 回调写入的最新电平（0...1），定时器读取。两者都在主线程。
    var latestLevel: Float = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) unused") }

    func startAnimating() {
        stopAnimating()
        // 30–60Hz 定时器挂主 run loop common modes，app.run() 下照常 fire，tracking 期间不停。
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(timer, forMode: .common)
        displayTimer = timer
    }

    func stopAnimating() {
        displayTimer?.invalidate()
        displayTimer = nil
        smoothed = 0
        latestLevel = 0
        needsDisplay = true
    }

    private func tick() {
        let target = latestLevel
        // 上升用 attack 0.4（快跟随），下降用 release 0.15（慢回落）。
        let coeff: Float = target > smoothed ? 0.4 : 0.15
        smoothed += (target - smoothed) * coeff
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let count = weights.count
        let gap = (bounds.width - barWidth * CGFloat(count)) / CGFloat(count - 1)
        let maxHeight = bounds.height
        NSColor.white.setFill()
        for i in 0..<count {
            // 每根条加 ±4% 随机抖动增加有机感
            let jitter = Float(1) + Float.random(in: -0.04...0.04)
            var height = CGFloat(smoothed * Float(weights[i]) * jitter) * maxHeight
            height = max(minBarHeight, min(maxHeight, height))
            let x = CGFloat(i) * (barWidth + gap)
            let y = (bounds.height - height) / 2
            let rect = NSRect(x: x, y: y, width: barWidth, height: height)
            NSBezierPath(roundedRect: rect, xRadius: barWidth / 2, yRadius: barWidth / 2).fill()
        }
    }
}

/// 持有胶囊 panel + 波形 view + 文字 label，提供 show/updateLevel/updateText/hide。
/// 全部 @MainActor —— DictationDaemon 在主线程外通过 `Task { @MainActor in ... }` 调用。
@MainActor
final class CapsuleController {
    private let capsuleHeight: CGFloat = 56
    private let cornerRadius: CGFloat = 28          // = 高度一半，纯胶囊
    private let bottomMargin: CGFloat = 100         // 离屏幕底部约 80–120px
    private let hPadding: CGFloat = 20
    private let spacing: CGFloat = 12
    private let waveformWidth: CGFloat = 44
    private let waveformHeight: CGFloat = 32
    private let minTextWidth: CGFloat = 160
    private let maxTextWidth: CGFloat = 560
    private let labelFont = NSFont.systemFont(ofSize: 15, weight: .medium)

    private let panel: CapsulePanel
    private let effectView: NSVisualEffectView
    private let waveform: WaveformView
    private let label: NSTextField
    private var visible = false
    private var generation: UInt64 = 0

    init() {
        let initialWidth = hPadding + waveformWidth + spacing + minTextWidth + hPadding
        let contentRect = NSRect(x: 0, y: 0, width: initialWidth, height: capsuleHeight)

        panel = CapsulePanel(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.hidesOnDeactivate = false             // accessory app 永远不在前台，否则胶囊会消失
        panel.isMovableByWindowBackground = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.ignoresMouseEvents = true             // 纯视觉浮层，绝不交互，杜绝抢焦点

        // NSVisualEffectView 作为 contentView：behind-window 模糊由 window server 合成，
        // 仅靠 layer.cornerRadius 裁不掉方角，必须给 maskImage（且必须是 contentView）。
        let effect = NSVisualEffectView(frame: contentRect)
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active                       // nonactivating panel 不是 key，强制保持 vibrancy
        effect.wantsLayer = true
        effect.layer?.cornerRadius = cornerRadius
        effect.layer?.masksToBounds = true
        effect.autoresizingMask = [.width, .height]
        effectView = effect

        let wave = WaveformView(frame: NSRect(
            x: hPadding,
            y: (capsuleHeight - waveformHeight) / 2,
            width: waveformWidth,
            height: waveformHeight
        ))
        wave.autoresizingMask = []                   // 固定在左侧
        waveform = wave

        let labelHeight: CGFloat = 20
        let labelX = hPadding + waveformWidth + spacing
        let textField = NSTextField(labelWithString: "")
        textField.frame = NSRect(
            x: labelX,
            y: (capsuleHeight - labelHeight) / 2,
            width: initialWidth - labelX - hPadding,
            height: labelHeight
        )
        textField.isBezeled = false
        textField.drawsBackground = false
        textField.isEditable = false
        textField.isSelectable = false
        textField.font = labelFont
        textField.textColor = .white
        textField.lineBreakMode = .byTruncatingTail  // 单行省略号截断
        textField.maximumNumberOfLines = 1
        textField.cell?.usesSingleLineMode = true
        textField.autoresizingMask = [.width]        // 宽度随 panel 弹性，左右内边距固定
        label = textField

        effect.maskImage = capsuleMask(radius: cornerRadius)
        effect.addSubview(wave)
        effect.addSubview(textField)
        panel.contentView = effect
    }

    func beginSession() -> UInt64 {
        generation &+= 1
        return generation
    }

    func show(session token: UInt64) {
        guard token == generation else { return }
        label.stringValue = ""
        waveform.latestLevel = 0
        let width = panelWidth(for: "")
        panel.setFrame(panelFrame(width: width), display: false)
        // 打断进行中的 hide：清掉 fillMode=forwards 的退场动画，否则它结束后会把缩放钉在 0.92。
        effectView.layer?.removeAnimation(forKey: "out.scale")
        panel.alphaValue = 0
        panel.orderFront(nil)                         // 不 makeKey / 不 activate，绝不抢焦点
        waveform.startAnimating()
        visible = true

        // 入场弹簧动画 0.35s：scale 0.92→1.0（绕中心）+ alpha 0→1。
        centerLayerAnchor()
        if let layer = effectView.layer {
            let scale = CASpringAnimation(keyPath: "transform.scale")
            scale.mass = 1
            scale.stiffness = 300
            scale.damping = 22
            scale.initialVelocity = 0
            scale.fromValue = 0.92
            scale.toValue = 1.0
            scale.duration = scale.settlingDuration   // 跑完整个弹簧，避免被默认 duration 截断
            scale.fillMode = .backwards
            layer.transform = CATransform3DIdentity
            layer.add(scale, forKey: "in.scale")
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.35
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
        }
    }

    func updateLevel(_ level: Float, session token: UInt64) {
        guard token == generation else { return }
        waveform.latestLevel = level
    }

    func updateText(_ text: String, session token: UInt64) {
        guard token == generation else { return }
        label.stringValue = text
        guard visible else { return }
        let width = panelWidth(for: text)
        let target = panelFrame(width: width)
        guard abs(target.width - panel.frame.width) >= 1 else { return }
        // 文字宽度平滑过渡 0.25s：动画 panel frame，保持底部居中（label 靠 autoresizing 跟随）。
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.25
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().setFrame(target, display: true)
        }
    }

    func hide(session token: UInt64) {
        guard token == generation else { return }
        hide()
    }

    private func hide() {
        guard visible else { return }
        visible = false
        waveform.stopAnimating()

        // 退场缩放动画 0.22s：scale 1.0→0.92（绕中心）+ alpha→0，完成后 orderOut。
        centerLayerAnchor()
        if let layer = effectView.layer {
            let scale = CABasicAnimation(keyPath: "transform.scale")
            scale.fromValue = 1.0
            scale.toValue = 0.92
            scale.duration = 0.22
            scale.timingFunction = CAMediaTimingFunction(name: .easeIn)
            scale.fillMode = .forwards
            scale.isRemovedOnCompletion = false
            layer.add(scale, forKey: "out.scale")
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            // NSAnimationContext 的 completion 在主线程回调，但闭包签名是 @Sendable。
            MainActor.assumeIsolated {
                // 0.22s 窗口内可能已被下一轮 show() 重新点亮（连续口述时常见）——
                // 此时不许 orderOut 正在录音的胶囊。
                guard let self, !self.visible else { return }
                self.panel.orderOut(nil)
                self.panel.alphaValue = 1
                self.effectView.layer?.removeAnimation(forKey: "out.scale")
                self.effectView.layer?.transform = CATransform3DIdentity
            }
        })
    }

    // MARK: helpers

    private func panelWidth(for text: String) -> CGFloat {
        let measured = (text as NSString).size(withAttributes: [.font: labelFont]).width
        let textWidth = min(maxTextWidth, max(minTextWidth, ceil(measured) + 4))
        return hPadding + waveformWidth + spacing + textWidth + hPadding
    }

    private func panelFrame(width: CGFloat) -> NSRect {
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let x = screen.midX - width / 2
        let y = screen.minY + bottomMargin
        return NSRect(x: x, y: y, width: width, height: capsuleHeight)
    }

    /// 把 contentView 的 layer 锚点设到中心并同步 position，使 scale 动画绕中心缩放。
    /// 仅在入场/退场前一次性设置（此时无并发 layout，AppKit 不会覆盖）。
    private func centerLayerAnchor() {
        guard let layer = effectView.layer else { return }
        layer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        layer.position = CGPoint(x: effectView.bounds.midX, y: effectView.bounds.midY)
    }

    /// 胶囊形遮罩：capInsets + .stretch 让面板变宽时两端圆角不被拉伸。
    private func capsuleMask(radius: CGFloat) -> NSImage {
        let diameter = radius * 2 + 1
        let image = NSImage(size: NSSize(width: diameter, height: diameter), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        image.resizingMode = .stretch
        return image
    }
}
