// Island: Spotify in the MacBook notch, Dynamic-Island style.
// Collapsed = tiny album art beside the notch while music plays (black, so it merges with the notch).
// Hover (or click) = pours out of the notch as a Liquid Glass card (picks up the colours of whatever is behind it).
// Click the card = open Spotify. Two-finger swipe left/right on it = next/previous. Right-click = menu.
// Smoothness rules: AppleScript never runs on the main thread, no animated shadows, EQ bars on Core Animation.
import AppKit
import SwiftUI
import QuartzCore
import notify

let spotifyID = "com.spotify.client"

// MARK: - Spotify

struct Track: Equatable { var id = "", title = "", artist = "", album = "", duration: Double = 0 }

/// All AppleScript runs on this one background queue, so the island never waits on Spotify.
final class SpotifyScript: @unchecked Sendable {
    private let q = DispatchQueue(label: "island.applescript", qos: .userInitiated)
    private var refused = 0, everAllowed = false

    struct Snapshot: Sendable { var state = "", title = "", artist = "", album = "", id = "", artURL = ""; var duration = 0.0, position = 0.0 }

    static var spotifyRunning: Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: spotifyID).isEmpty }

    /// -1743 = Spotify refused us (seen after long uptime) → start a fresh copy of the app.
    private func run(_ body: String) -> NSAppleEventDescriptor? {
        guard Self.spotifyRunning else { return nil }
        var err: NSDictionary?
        let r = NSAppleScript(source: "tell application id \"\(spotifyID)\"\n\(body)\nend tell")?.executeAndReturnError(&err)
        if let err {
            NSLog("Island: AppleScript \(err)")
            if (err[NSAppleScript.errorNumber] as? Int) == -1743 {
                refused += 1
                if refused >= 3 && everAllowed {
                    // launchd (KeepAlive on failure) starts a fresh copy, which Spotify accepts again
                    NSLog("Island: Spotify keeps refusing; restarting"); exit(1)
                }
            }
            return nil
        }
        refused = 0; everAllowed = true
        return r
    }

    func command(_ body: String, then: (@MainActor @Sendable () -> Void)? = nil) {
        q.async {
            _ = self.run(body)
            if let then { DispatchQueue.main.async { MainActor.assumeIsolated { then() } } }
        }
    }

    func snapshot(_ done: @escaping @MainActor @Sendable (Snapshot?) -> Void) {
        q.async {
            let r = self.run("""
                if player state is stopped then return {"stopped"}
                set t to current track
                return {player state as string, name of t, artist of t, album of t, id of t, duration of t, player position, artwork url of t}
                """)
            var s: Snapshot?
            if let r {
                if r.numberOfItems >= 8 {
                    func str(_ i: Int) -> String { r.atIndex(i)?.stringValue ?? "" }
                    s = Snapshot(state: str(1), title: str(2), artist: str(3), album: str(4), id: str(5), artURL: str(8),
                                 duration: Double(r.atIndex(6)?.int32Value ?? 0) / 1000, position: r.atIndex(7)?.doubleValue ?? 0)
                } else { s = Snapshot(state: "stopped") }
            }
            DispatchQueue.main.async { MainActor.assumeIsolated { done(s) } }
        }
    }
}

@MainActor
final class Player: ObservableObject {
    @Published var running = false
    @Published var playing = false
    @Published var track = Track()
    @Published var art: NSImage?
    @Published var tint = Color.white
    var position: Double = 0
    var positionAt = Date()
    var onTrackChange: ((_ first: Bool) -> Void)?
    var onChange: (() -> Void)?
    private var artFor = ""          // fetch in flight for this track id
    @Published var artID = ""        // track id the current `art` belongs to
    var currentArt: NSImage? { artID == track.id ? art : nil }
    var currentTint: Color { artID == track.id ? tint : .white }
    private let spotify = SpotifyScript()

    var hasTrack: Bool { running && !track.title.isEmpty }

    func position(at d: Date) -> Double {
        guard playing else { return position }
        return min(track.duration > 0 ? track.duration : .infinity, position + d.timeIntervalSince(positionAt))
    }

    /// Instant update from Spotify's own broadcast (no AppleScript needed).
    func apply(_ info: [AnyHashable: Any]) {
        running = SpotifyScript.spotifyRunning
        let state = (info["Player State"] as? String ?? "").lowercased()
        if state == "stopped" { set(Track(), playing: false, position: 0); return }
        var t = Track()
        t.id = info["Track ID"] as? String ?? track.id
        t.title = info["Name"] as? String ?? ""
        t.artist = info["Artist"] as? String ?? ""
        t.album = info["Album"] as? String ?? ""
        t.duration = ((info["Duration"] as? NSNumber)?.doubleValue ?? 0) / 1000
        set(t, playing: state == "playing", position: (info["Playback Position"] as? NSNumber)?.doubleValue ?? 0)
    }

    func refresh() {
        let r = SpotifyScript.spotifyRunning
        if r != running { running = r }
        guard r else { set(Track(), playing: false, position: 0); return }
        spotify.snapshot { [weak self] s in
            guard let self else { return }
            guard let s else {
                // AppleScript refused/failed: fall back to Spotify's public oEmbed for the cover
                if !self.track.id.isEmpty { self.loadArt("", id: self.track.id, allowOEmbed: true) }
                return
            }
            if s.state == "stopped" { self.set(Track(), playing: false, position: 0); return }
            self.set(Track(id: s.id, title: s.title, artist: s.artist, album: s.album, duration: s.duration),
                     playing: s.state == "playing", position: s.position, artURL: s.artURL)
        }
    }

    private func set(_ t: Track, playing p: Bool, position pos: Double, artURL: String = "") {
        let changed = t.id != track.id
        let first = track.id.isEmpty
        if t != track { track = t }
        if p != playing { playing = p }
        // only jump the progress bar when Spotify disagrees with our estimate (avoids visible ticks back)
        if abs(position(at: Date()) - pos) > 1.5 || changed || !p { position = pos; positionAt = Date() }
        if changed && !t.id.isEmpty { onTrackChange?(first) }
        if t.id.isEmpty { art = nil; artID = ""; artFor = "" } else { loadArt(artURL, id: t.id) }
        onChange?()
    }

    /// The cover is only shown when it belongs to the current track (artID == track.id), so an old
    /// cover can never sit next to a new song. Spotify's broadcast has no art URL; the AppleScript
    /// refresh that follows it does, so wait for that one. A failed fetch is retried on the next refresh.
    private func loadArt(_ urlString: String, id: String, allowOEmbed: Bool = false) {
        guard artID != id, artFor != id else { return }
        guard !urlString.isEmpty || allowOEmbed else { return }
        artFor = id
        Task.detached(priority: .utility) {
            var url = urlString.isEmpty ? nil : URL(string: urlString)
            if url == nil, let tid = id.split(separator: ":").last,
               let o = URL(string: "https://open.spotify.com/oembed?url=https://open.spotify.com/track/\(tid)"),
               let (d, _) = try? await URLSession.shared.data(from: o),
               let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                url = URL(string: j["thumbnail_url"] as? String ?? "")
            }
            guard let url, let (d, _) = try? await URLSession.shared.data(from: url), let img = NSImage(data: d) else {
                await MainActor.run { if self.artFor == id { self.artFor = "" } }   // let the next refresh retry
                return
            }
            let small = Self.downscale(img, to: 160)
            let accent = Self.accent(of: small)
            await MainActor.run {
                guard self.artFor == id else { return }
                self.artFor = ""
                withAnimation(.easeInOut(duration: 0.3)) {
                    self.artID = id
                    self.art = small
                    self.tint = Color(nsColor: accent)
                }
            }
        }
    }

    /// Spotify art is 640px; drawing that every frame of an animation is wasted work.
    nonisolated static func downscale(_ img: NSImage, to px: Int) -> NSImage {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return img }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current?.imageInterpolation = .high
        img.draw(in: NSRect(x: 0, y: 0, width: px, height: px))
        NSGraphicsContext.restoreGraphicsState()
        let out = NSImage(size: NSSize(width: px / 2, height: px / 2))
        out.addRepresentation(rep)
        return out
    }

    nonisolated static func accent(of img: NSImage) -> NSColor {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1, pixelsHigh: 1, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 4, bitsPerPixel: 32) else { return .white }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        img.draw(in: NSRect(x: 0, y: 0, width: 1, height: 1))
        NSGraphicsContext.restoreGraphicsState()
        guard let c = rep.colorAt(x: 0, y: 0)?.usingColorSpace(.deviceRGB) else { return .white }
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        c.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        if s < 0.12 { return NSColor(white: 0.95, alpha: 1) }
        return NSColor(hue: h, saturation: min(0.85, s * 1.3), brightness: max(0.9, b), alpha: 1)
    }

    func playPause() {
        position = position(at: Date()); positionAt = Date()
        playing.toggle()
        spotify.command("playpause")
    }
    func next() { spotify.command("next track") }
    func previous() { spotify.command("previous track") }
    func seek(_ fraction: Double) {
        guard track.duration > 0 else { return }
        let s = max(0, min(1, fraction)) * track.duration
        position = s; positionAt = Date()
        objectWillChange.send()
        spotify.command("set player position to \(s)")
    }
    func openSpotify() {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: spotifyID) else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }
}

// MARK: - Island state

@MainActor
final class Island: ObservableObject {
    @Published var expanded = false
    @Published var wings = false          // art + bars beside the notch
    @Published var nudge: CGFloat = 0     // swipe feedback
    @Published var notchW: CGFloat = 0
    @Published var notchH: CGFloat = 32
    let wingW: CGFloat = 34

    /// macOS's own island (timer, calls, volume…) in panel coordinates (top-left origin), when it's showing
    @Published var stock: CGRect?
    var panelW: CGFloat = 600
    /// seek bar + prev/play/next, in host-view coordinates (top-left origin); clicks here never count toward the hide triple-click
    var controlRects: [String: CGRect] = [:]

    static let expandedW: CGFloat = 290
    var size: CGSize {
        if let st = stock {
            // share the space like iPhone: ours becomes a round bubble beside it, and opens below it
            if expanded { return CGSize(width: Self.expandedW, height: 80) }
            return wings ? CGSize(width: st.height, height: st.height) : .zero
        }
        if expanded { return CGSize(width: max(notchW + 50, Self.expandedW), height: notchH + 70) }
        if wings { return CGSize(width: notchW + wingW, height: notchH) }   // art on the left only, nothing on the right
        return CGSize(width: notchW, height: notchH)
    }
    var expandedSize: CGSize {
        stock != nil ? CGSize(width: Self.expandedW, height: 80)
                     : CGSize(width: max(notchW + 50, Self.expandedW), height: notchH + 70)
    }
    /// where the island sits inside the panel (top-left origin)
    var frame: CGRect {
        let s = size
        if let st = stock {
            if expanded { return CGRect(x: (panelW - s.width) / 2, y: st.maxY + 6, width: s.width, height: s.height) }
            return CGRect(x: st.maxX + 6, y: st.minY, width: s.width, height: s.height)
        }
        if wings && !expanded {   // right edge flush with the notch's right edge
            return CGRect(x: (panelW + notchW) / 2 - s.width, y: 0, width: s.width, height: s.height)
        }
        // open: hangs 6pt below the screen top with the notch inside it, like macOS's volume HUD
        return CGRect(x: (panelW - s.width) / 2, y: expanded ? 6 : 0, width: s.width, height: s.height)
    }
    /// the bubble's spot beside the system island (kept hoverable while our card is open below it)
    var bubbleFrame: CGRect? {
        guard let st = stock else { return nil }
        return CGRect(x: st.maxX + 6, y: st.minY, width: st.height, height: st.height)
    }
    var topInset: CGFloat { stock == nil ? notchH + 3 : 12 }
    var ear: CGFloat { 0 }
}

/// Notch silhouette: flush with the screen top, small concave "ears" at the top corners, rounded bottom.
struct NotchShape: Shape {
    var ear: CGFloat
    var bottom: CGFloat
    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(ear, bottom) }
        set { ear = newValue.first; bottom = newValue.second }
    }
    func path(in r: CGRect) -> Path {
        let w = r.width, h = r.height, t = ear, b = max(0, min(bottom, (w - 2 * t) / 2, h / 2))
        var p = Path()
        p.move(to: .zero)
        p.addQuadCurve(to: CGPoint(x: t, y: t), control: CGPoint(x: t, y: 0))
        p.addLine(to: CGPoint(x: t, y: h - b))
        p.addQuadCurve(to: CGPoint(x: t + b, y: h), control: CGPoint(x: t, y: h))
        p.addLine(to: CGPoint(x: w - t - b, y: h))
        p.addQuadCurve(to: CGPoint(x: w - t, y: h - b), control: CGPoint(x: w - t, y: h))
        p.addLine(to: CGPoint(x: w - t, y: t))
        p.addQuadCurve(to: CGPoint(x: w, y: 0), control: CGPoint(x: w - t, y: 0))
        p.closeSubpath()
        return p
    }
}

// MARK: - Views

struct IslandView: View {
    @ObservedObject var p: Player
    @ObservedObject var m: Island
    var tap: () -> Void

    var body: some View {
        // rounded like the system's own island HUDs: a capsule around the notch, a big soft rounded card when open
        let f = m.frame
        let shape = RoundedRectangle(cornerRadius: m.expanded ? 26 : f.height / 2, style: .continuous)
        ZStack(alignment: .top) {
            // plain solid black, no rim: reads as part of the notch
            shape.fill(.black)

            // Both layouts always exist and just cross-fade. (Inserting/removing them with SwiftUI
            // transitions could leave a "ghost" card stuck on screen when a hide interrupted the pop-out.)
            ZStack(alignment: .top) {
                expandedView
                    .frame(width: m.expandedSize.width, height: m.expandedSize.height, alignment: .top)
                    // de-blurs as it grows out of the notch, blurs away first when tucking back (macOS HUD style)
                    .scaleEffect(m.expanded ? 1 : 0.85, anchor: .top)
                    .blur(radius: m.expanded ? 0 : 10)
                    .opacity(m.expanded ? 1 : 0)
                    .animation(m.expanded ? .easeOut(duration: 0.2) : .easeIn(duration: 0.12), value: m.expanded)
                    .allowsHitTesting(m.expanded)
                collapsedView
                    .opacity(!m.expanded && m.wings ? 1 : 0)
                    .animation(.easeInOut(duration: 0.2), value: !m.expanded && m.wings)
                    .allowsHitTesting(false)
            }
            .frame(width: f.width, height: f.height, alignment: .top)
            .offset(x: m.nudge * 12)
        }
        .frame(width: f.width, height: f.height)
        .clipShape(shape)
        .contentShape(shape)
        .onTapGesture { tap() }
        .opacity(f.width > 0 ? 1 : 0)
        .offset(x: f.minX, y: f.minY)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .coordinateSpace(name: "island")
    }

    func artwork(_ side: CGFloat, corner: CGFloat) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: corner, style: .continuous).fill(Color.white.opacity(0.12))
            if let a = p.currentArt {
                Image(nsImage: a).resizable().interpolation(.high).aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: "music.note").font(.system(size: side * 0.42, weight: .semibold)).foregroundStyle(.white.opacity(0.5))
            }
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
    }

    @ViewBuilder var collapsedView: some View {
        if m.stock != nil {
            // round bubble next to the system island: just the spinning-record art
            artwork(max(10, m.size.height - 12), corner: m.size.height).frame(width: m.size.width, height: m.size.height)
        } else {
            wingsView
        }
    }

    var wingsView: some View {
        HStack(spacing: 0) {
            artwork(20, corner: 5).frame(width: m.wingW)
            Spacer().frame(width: m.notchW)   // album art only, nothing on the right
        }
        .frame(height: m.notchH)
        .padding(.horizontal, m.ear)
    }

    @ViewBuilder var expandedView: some View {
        if p.hasTrack {
            VStack(spacing: 6) {
                HStack(spacing: 9) {
                    artwork(38, corner: 8)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(p.track.title).font(.system(size: 13, weight: .semibold, design: .rounded)).foregroundStyle(.white)
                        Text(p.track.artist).font(.system(size: 11.5, weight: .medium, design: .rounded)).foregroundStyle(.white.opacity(0.6))
                    }
                    .lineLimit(1)
                    .id(p.track.id)
                    .transition(.opacity)
                    Spacer(minLength: 4)
                    HStack(spacing: 0) {
                        control("backward.fill", 11) { p.previous() }
                        control(p.playing ? "pause.fill" : "play.fill", 15) { p.playPause() }
                        control("forward.fill", 11) { p.next() }
                    }
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("island")) } action: { m.controlRects["buttons"] = $0 }
                }
                progress
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("island")) } action: { m.controlRects["seek"] = $0 }
            }
            .animation(.easeInOut(duration: 0.25), value: p.track.id)
            .padding(.horizontal, 12)
            .padding(.top, m.topInset)
        } else {
            VStack(spacing: 4) {
                Text(p.running ? "Nothing playing" : "Spotify isn't open")
                    .font(.system(size: 13, weight: .semibold, design: .rounded)).foregroundStyle(.white)
                Text("Click to open Spotify").font(.system(size: 11, design: .rounded)).foregroundStyle(.white.opacity(0.6))
            }
            .padding(.top, m.stock == nil ? m.notchH : 0)
            .frame(maxHeight: .infinity)
        }
    }

    var progress: some View {
        TimelineView(.animation(minimumInterval: 1, paused: !m.expanded)) { ctx in   // ticks only while open
            let pos = p.position(at: ctx.date), dur = max(p.track.duration, 1)
            HStack(spacing: 6) {
                Text(fmt(pos)).frame(width: 28, alignment: .trailing)
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.2))
                        Capsule().fill(p.currentTint).frame(width: max(4, g.size.width * min(1, pos / dur)))
                    }
                    .frame(height: 3)
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0).onEnded { v in p.seek(v.location.x / g.size.width) })
                }
                .frame(height: 10)
                Text("-" + fmt(max(0, dur - pos))).frame(width: 28, alignment: .leading)
            }
            .font(.system(size: 9, weight: .medium, design: .rounded).monospacedDigit())
            .foregroundStyle(.white.opacity(0.6))
        }
    }

    func control(_ symbol: String, _ size: CGFloat, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: size, weight: .semibold)).foregroundStyle(.white)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 28, height: 26).contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
    }

    func fmt(_ s: Double) -> String {
        guard s.isFinite else { return "0:00" }
        let i = Int(s); return "\(i / 60):" + String(format: "%02d", i % 60)
    }
}

struct PressStyle: ButtonStyle {
    func makeBody(configuration c: Configuration) -> some View {
        c.label.scaleEffect(c.isPressed ? 0.85 : 1).opacity(c.isPressed ? 0.6 : 1)
            .animation(.spring(response: 0.22, dampingFraction: 0.65), value: c.isPressed)
    }
}

// MARK: - macOS's own island

/// macOS draws its own island (timers, calls, volume…) into one transparent full-screen MenuBarAgent window.
/// Grabbing just that window around the notch a few times a second and finding its opaque pixels gives
/// the system island's exact rect, so ours can step aside. ~1 ms per look; only runs while ours is showing.
/// Needs Screen Recording permission; without it this simply reports nothing and Island acts as before.
@MainActor
final class StockIslandWatcher {
    typealias CreateImage = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
    private let createImage: CreateImage? = {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return nil }
        return unsafeBitCast(sym, to: CreateImage.self)
    }()
    var onChange: ((CGRect?) -> Void)?
    var panelFrame: NSRect = .zero
    var notch: CGSize = .zero   // MenuBarAgent always paints a plain black pill over the notch; that's not an island
    private var timer: Timer?
    private var windowID: CGWindowID = 0
    private var last: CGRect?
    private var fastUntil = Date.distantPast
    private var askedPermission = false
    private var ctx: CGContext?

    func start(panelFrame f: NSRect) {
        panelFrame = f
        guard timer == nil, createImage != nil else { return }
        if !CGPreflightScreenCaptureAccess() {
            if !askedPermission { askedPermission = true; CGRequestScreenCaptureAccess() }
            return
        }
        schedule(0.3)
        tick()
    }

    func stop() {
        timer?.invalidate(); timer = nil
        if last != nil { last = nil; onChange?(nil) }
    }

    private func schedule(_ every: TimeInterval) {
        if let t = timer, abs(t.timeInterval - every) < 0.01 { return }
        timer?.invalidate()
        let t = Timer(timeInterval: every, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        t.tolerance = every * 0.2
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func findWindow() -> CGWindowID {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return 0 }
        for w in list where (w[kCGWindowOwnerName as String] as? String) == "MenuBarAgent"
            && (w[kCGWindowLayer as String] as? Int) == 26 {
            return w[kCGWindowNumber as String] as? CGWindowID ?? 0
        }
        return 0
    }

    private func tick() {
        if windowID == 0 { windowID = findWindow() }
        guard windowID != 0, let createImage else { return }
        // panel rect in CoreGraphics global coordinates (top-left origin of the primary screen)
        let primaryH = NSScreen.screens.first?.frame.height ?? 0
        let r = CGRect(x: panelFrame.minX, y: primaryH - panelFrame.maxY, width: panelFrame.width, height: 110)
        // 8 = optionIncludingWindow, 16 = bestResolution off / nominal resolution (1 px per point)
        guard let img = createImage(r, 8, windowID, 1 << 4)?.takeRetainedValue() else { windowID = 0; return }
        let w = img.width, h = img.height
        if ctx == nil || ctx!.width != w || ctx!.height != h {
            ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        }
        guard let ctx, let data = ctx.data else { return }
        ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        let p = data.assumingMemoryBound(to: UInt8.self)
        var minX = Int.max, maxX = -1, minY = Int.max, maxY = -1
        for y in stride(from: 0, to: h, by: 1) {
            let row = y * w * 4
            for x in stride(from: 0, to: w, by: 2) where p[row + x * 4 + 3] > 90 {
                if x < minX { minX = x }; if x > maxX { maxX = x }
                if y < minY { minY = y }; if y > maxY { maxY = y }
            }
        }
        let sx = panelFrame.width / CGFloat(w)
        var found: CGRect? = nil
        if maxX >= 0, CGFloat(maxX - minX) * sx > notch.width + 16 || CGFloat(maxY - minY) * sx > notch.height + 6 {
            found = CGRect(x: CGFloat(minX) * sx, y: CGFloat(minY) * sx,
                           width: CGFloat(maxX - minX + 2) * sx, height: CGFloat(maxY - minY + 1) * sx)
        }
        let changed: Bool = {
            switch (found, last) {
            case (nil, nil): return false
            case let (a?, b?): return abs(a.minX - b.minX) > 1.5 || abs(a.maxX - b.maxX) > 1.5 || abs(a.maxY - b.maxY) > 1.5
            default: return true
            }
        }()
        if changed {
            last = found
            onChange?(found)
            fastUntil = Date().addingTimeInterval(1.2)   // follow the system island's animation closely
        }
        schedule(Date() < fastUntil ? 0.08 : 0.5)
    }
}

// MARK: - Window

/// Hosting view that also takes trackpad swipes (skip) and right-clicks (menu).
final class IslandHost: NSHostingView<IslandView> {
    var onSwipe: ((Int) -> Void)?
    var menuProvider: (() -> NSMenu)?
    private var acc: CGFloat = 0, fired = false

    var onMultiClick: ((Int) -> Void)?
    var isOnControl: ((CGPoint) -> Bool)?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // Clicks on the controls (seek bar, prev/play/next) always go straight to SwiftUI, however fast,
    // and never count toward the hide triple-click. Clicks anywhere else are counted by us: the 1st
    // reaches SwiftUI (pop out / open Spotify), the 2nd/3rd go to onMultiClick (3 = hide the island).
    private var bgClicks = 0, lastBgClick: TimeInterval = 0, swallowUp = false
    override func mouseDown(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        let pt = CGPoint(x: p.x, y: isFlipped ? p.y : bounds.height - p.y)
        if isOnControl?(pt) == true {
            bgClicks = 0; swallowUp = false
            super.mouseDown(with: e); return
        }
        bgClicks = e.timestamp - lastBgClick <= NSEvent.doubleClickInterval ? bgClicks + 1 : 1
        lastBgClick = e.timestamp
        swallowUp = bgClicks >= 2
        if bgClicks >= 2 { onMultiClick?(bgClicks); if bgClicks >= 3 { bgClicks = 0 }; return }
        super.mouseDown(with: e)
    }
    override func mouseUp(with e: NSEvent) {
        if swallowUp { swallowUp = false; return }
        super.mouseUp(with: e)
    }

    override func scrollWheel(with e: NSEvent) {
        if e.phase == .began || e.phase == .mayBegin { acc = 0; fired = false }
        if !e.momentumPhase.isEmpty { return }
        guard e.hasPreciseScrollingDeltas else { return }
        // positive = fingers moved right, whatever the natural-scrolling setting
        let dx = e.isDirectionInvertedFromDevice ? e.scrollingDeltaX : -e.scrollingDeltaX
        if abs(e.scrollingDeltaX) >= abs(e.scrollingDeltaY) { acc += dx }
        if !fired && abs(acc) > 40 {
            fired = true
            onSwipe?(acc < 0 ? 1 : -1)   // fingers left → next, right → previous
        }
        if e.phase == .ended || e.phase == .cancelled { acc = 0; fired = false }
    }

    override func rightMouseDown(with e: NSEvent) {
        if let m = menuProvider?() { NSMenu.popUpContextMenu(m, with: e, for: self) }
    }
}

final class Panel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class Controller: NSObject, NSApplicationDelegate {
    let player = Player()
    let island = Island()
    var panel: Panel!
    var host: IslandHost!
    var screen: NSScreen?
    let panelSize = CGSize(width: 600, height: 260)
    let watcher = StockIslandWatcher()
    var hovering = false
    var hoverWork: DispatchWorkItem?
    var peekWork: DispatchWorkItem?
    var lingerWork: DispatchWorkItem?
    var popOnChange: Bool {
        get { UserDefaults.standard.object(forKey: "popOnChange") as? Bool ?? false }
        set { UserDefaults.standard.set(newValue, forKey: "popOnChange") }
    }
    var showWhenPaused: Bool {
        get { UserDefaults.standard.bool(forKey: "showWhenPaused") }
        set { UserDefaults.standard.set(newValue, forKey: "showWhenPaused"); updateWings() }
    }
    let open = Animation.spring(response: 0.3, dampingFraction: 0.86)    // measured from macOS 27's volume HUD
    let close = Animation.spring(response: 0.28, dampingFraction: 1)

    var noNap: NSObjectProtocol?

    func applicationDidFinishLaunching(_ n: Notification) {
        // An accessory app is never "active", so App Nap throttles it: timers and animations got
        // coalesced by up to ~1s after switching windows → the pop-out lagged. Opt out (costs nothing at idle).
        noNap = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical],
                                                      reason: "Island reacts to the pointer instantly")
        panel = Panel(contentRect: NSRect(origin: .zero, size: panelSize),
                      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 3)
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.isMovable = false
        panel.ignoresMouseEvents = true
        panel.appearance = NSAppearance(named: .darkAqua)
        island.panelW = panelSize.width
        host = IslandHost(rootView: IslandView(p: player, m: island, tap: { [weak self] in self?.tapped() }))
        host.sizingOptions = []   // never let SwiftUI resize the window mid-animation
        host.onSwipe = { [weak self] dir in self?.swipe(dir) }
        host.onMultiClick = { [weak self] n in self?.multiClick(n) }
        host.isOnControl = { [weak self] pt in
            guard let self, self.island.expanded, self.player.hasTrack else { return false }
            return self.island.controlRects.values.contains { $0.insetBy(dx: -4, dy: -4).contains(pt) }
        }
        // hidden by a triple-click → comes back only when you open / switch to Spotify yourself
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard app?.bundleIdentifier == spotifyID else { return }
            MainActor.assumeIsolated { self?.setHidden(false) }
        }
        host.menuProvider = { [weak self] in self?.menu() ?? NSMenu() }
        panel.contentView = host
        place()
        if !hidden { panel.orderFrontRegardless() }

        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.place() }
        }
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("com.spotify.client.PlaybackStateChanged"),
                                                            object: nil, queue: .main) { [weak self] note in
            let info = note.userInfo ?? [:]
            MainActor.assumeIsolated {
                guard let self else { return }
                self.player.apply(info)
                self.player.refresh()   // artwork + exact position, in the background
            }
        }
        let ws = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                if let id = app?.bundleIdentifier, self?.triggerApps.contains(id) == true {
                    MainActor.assumeIsolated { self?.watchIfNeeded() }
                }
                guard app?.bundleIdentifier == spotifyID else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    MainActor.assumeIsolated { self?.player.refresh() }
                }
            }
        }
        ws.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.fadeIn() }
        }
        player.onChange = { [weak self] in self?.updateWings() }
        player.onTrackChange = { [weak self] first in
            guard let self, !first, self.popOnChange else { return }
            self.peek()
        }
        NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] _ in
            MainActor.assumeIsolated { self?.mouseMoved() }
        }
        NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] e in
            MainActor.assumeIsolated { self?.mouseMoved() }
            return e
        }
        // safety net for missed broadcasts (seeking, sleep)
        Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.player.refresh() }
        }
        player.refresh()
        watcher.onChange = { [weak self] r in
            guard let self, r != self.island.stock else { return }
            withAnimation(.spring(response: 0.38, dampingFraction: 0.85)) { self.island.stock = r }
            self.mouseMoved()
        }
        watchIfNeeded()
        // debug hooks: `notifyutil -p com.sthavir.island.dump` / `.triple`
        for (name, f) in [("com.sthavir.island.dump", { [weak self] in self?.dump() }),
                          ("com.sthavir.island.triple", { [weak self] in self?.multiClick(3) }),
                          ("com.sthavir.island.unhide", { [weak self] in self?.setHidden(false) }),
                          ("com.sthavir.island.expand", { [weak self] in self?.setExpanded(true) })] as [(String, () -> Void)] {
            let token = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
            notify_register_dispatch(name, token, .main) { _ in MainActor.assumeIsolated { f() } }
        }
        if CommandLine.arguments.contains("--expand") {   // test aid: start popped out
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { MainActor.assumeIsolated { self.peekWork = DispatchWorkItem {}; self.setExpanded(true) } }
        }
    }

    func dump() {
        let line = ("Island state: expanded=\(island.expanded) wings=\(island.wings) hidden=\(hidden) stock=\(String(describing: island.stock)) frame=\(island.frame) hovering=\(hovering) alpha=\(panel.alphaValue) ignores=\(panel.ignoresMouseEvents) peek=\(peekWork != nil) controls=\(island.controlRects) flipped=\(host.isFlipped)\n")
        try? line.write(toFile: "/tmp/island-state.txt", atomically: true, encoding: .utf8)
    }

    /// The built-in (notched) screen if there is one, else the main screen.
    func place() {
        let s = NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.main ?? NSScreen.screens.first
        guard let s else { return }
        screen = s
        if let l = s.auxiliaryTopLeftArea, let r = s.auxiliaryTopRightArea, s.safeAreaInsets.top > 0 {
            island.notchW = r.minX - l.maxX
            island.notchH = s.safeAreaInsets.top
        } else {
            island.notchW = 0
            let bar = s.frame.maxY - s.visibleFrame.maxY
            island.notchH = bar > 0 ? bar : 24
        }
        panel.setFrame(NSRect(x: s.frame.midX - panelSize.width / 2, y: s.frame.maxY - panelSize.height,
                              width: panelSize.width, height: panelSize.height), display: true)
        watcher.panelFrame = panel.frame
        watcher.notch = CGSize(width: island.notchW, height: island.notchH)
    }

    /// Screen rect of the island (with a little slack), used to decide when the mouse is "on" it.
    func islandRect() -> NSRect {
        var f = island.frame
        if island.stock == nil {
            // keep the bare notch hoverable even when nothing is drawn
            let w = max(f.width, island.notchW > 0 ? island.notchW : 200)
            f = CGRect(x: (island.panelW - w) / 2, y: 0, width: w, height: f.height)
        } else if island.expanded, let b = island.bubbleFrame {
            f = f.union(b)            // the way from the bubble down to the card
        }
        if f.width <= 0 { return .zero }
        let slack: CGFloat = island.expanded ? 12 : 2
        f = f.insetBy(dx: -slack, dy: -slack)
        if f.minY <= slack { f.origin.y -= 2; f.size.height += 2 }   // reach the very top pixel row
        let pf = panel.frame
        return NSRect(x: pf.minX + f.minX, y: pf.maxY - f.maxY, width: f.width, height: f.height)
    }

    /// Only look for the system island while ours has something on screen.
    func watchIfNeeded() {
        let need = !hidden && (island.wings || island.expanded) && triggerAppRunning
        need ? watcher.start(panelFrame: panel.frame) : watcher.stop()
    }

    // MARK: trigger apps
    // Looking at the screen for macOS's island is limited to while one of these apps is open
    // (the ones that put things in the system island). Otherwise Island never captures anything.
    static let knownTriggers: [(id: String, name: String)] = [
        ("com.apple.clock", "Clock (timers, alarms)"), ("com.apple.FaceTime", "FaceTime (calls)"),
        ("com.apple.VoiceMemos", "Voice Memos"), ("com.apple.iPhoneMirroring", "iPhone Mirroring"),
    ]
    var triggerApps: [String] {
        get { UserDefaults.standard.stringArray(forKey: "triggerApps") ?? ["com.apple.clock", "com.apple.FaceTime"] }
        set { UserDefaults.standard.set(newValue, forKey: "triggerApps"); watchIfNeeded() }
    }
    var triggerAppRunning: Bool {
        let ids = Set(triggerApps)
        return NSWorkspace.shared.runningApplications.contains { ids.contains($0.bundleIdentifier ?? "") }
    }

    /// Switching Spaces / full-screen apps: fade the island in instead of letting it pop in.
    func fadeIn() {
        panel.alphaValue = 0
        NSAnimationContext.runAnimationGroup { c in
            c.duration = 0.35
            c.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
        }
    }

    // MARK: clicks: 1 = pop out / open Spotify (after the double-click window), 3 = hide
    var tapWork: DispatchWorkItem?
    var hidden: Bool {
        get { UserDefaults.standard.bool(forKey: "hidden") }
        set { UserDefaults.standard.set(newValue, forKey: "hidden") }
    }

    func tapped() {
        if !island.expanded { setExpanded(true) }     // popping out is harmless, do it right away
        tapWork?.cancel()
        let wasExpanded = island.expanded
        let w = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { if wasExpanded { self?.player.openSpotify() } }
        }
        tapWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval, execute: w)
    }

    func multiClick(_ n: Int) {
        tapWork?.cancel()
        // run after the click finishes being handled
        if n == 3 { DispatchQueue.main.async { MainActor.assumeIsolated { self.setHidden(true) } } }
    }

    func setHidden(_ h: Bool) {
        guard hidden != h else { return }
        hidden = h
        if h {
            NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
            peekWork?.cancel(); peekWork = nil; hoverWork?.cancel(); lingerWork?.cancel(); lingerWork = nil
            hovering = false
            withAnimation(close) { island.expanded = false; island.wings = false }
            panel.ignoresMouseEvents = true
            watchIfNeeded()
            // after the shrink animation, take the whole window off screen so nothing can linger
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                MainActor.assumeIsolated { if self.hidden { self.panel.orderOut(nil) } }
            }
        } else {
            panel.orderFrontRegardless()
            fadeIn()
            updateWings()
        }
    }

    func mouseMoved() {
        if hidden { if !panel.ignoresMouseEvents { panel.ignoresMouseEvents = true }; return }
        let inside = islandRect().contains(NSEvent.mouseLocation)
        if panel.ignoresMouseEvents == inside { panel.ignoresMouseEvents = !inside }
        guard inside != hovering else { return }
        hovering = inside
        hoverWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if inside { self.peekWork?.cancel(); self.peekWork = nil; self.setExpanded(true) }
                else if self.peekWork == nil { self.setExpanded(false) }
            }
        }
        hoverWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + (inside ? 0.05 : 0.3), execute: w)
    }

    func setExpanded(_ e: Bool) {
        guard island.expanded != e else { return }
        withAnimation(e ? open : close) { island.expanded = e }
        watchIfNeeded()
        // the hit area changed size; it may now contain / exclude the cursor
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { MainActor.assumeIsolated { self.mouseMoved() } }
    }

    /// New song → pop out for a moment.
    func peek() {
        guard !hovering, !hidden else { return }
        peekWork?.cancel()
        setExpanded(true)
        let w = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.peekWork = nil
                if !self.hovering { self.setExpanded(false) }
            }
        }
        peekWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: w)
    }

    func updateWings() {
        let show = !hidden && player.hasTrack && (player.playing || showWhenPaused)
        if show {
            lingerWork?.cancel(); lingerWork = nil
            if !island.wings { withAnimation(open) { island.wings = true }; watchIfNeeded() }
        } else if island.wings, lingerWork == nil {
            // paused: stay a little while, then tuck away
            let w = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.lingerWork = nil
                    withAnimation(self.close) { self.island.wings = false }
                    self.watchIfNeeded()
                }
            }
            lingerWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + (player.hasTrack ? 20 : 0), execute: w)
        }
    }

    func swipe(_ dir: Int) {
        guard player.hasTrack else { return }
        dir > 0 ? player.next() : player.previous()
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        withAnimation(.spring(response: 0.16, dampingFraction: 0.6)) { island.nudge = dir > 0 ? -1 : 1 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
            MainActor.assumeIsolated { withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) { self.island.nudge = 0 } }
        }
    }

    func menu() -> NSMenu {
        let m = NSMenu()
        func item(_ title: String, _ on: Bool? = nil, _ action: @escaping () -> Void) {
            let a = MenuAction(action)
            let i = NSMenuItem(title: title, action: #selector(MenuAction.run), keyEquivalent: "")
            i.target = a; i.representedObject = a
            if let on { i.state = on ? .on : .off }
            m.addItem(i)
        }
        item("Open Spotify") { [weak self] in self?.player.openSpotify() }
        item("Hide until I open Spotify (or triple-click)") { [weak self] in self?.setHidden(true) }
        m.addItem(.separator())
        item("Pop out when the song changes", popOnChange) { [weak self] in self?.popOnChange.toggle() }
        item("Keep showing while paused", showWhenPaused) { [weak self] in self?.showWhenPaused.toggle() }
        m.addItem(.separator())
        let sub = NSMenu()
        let head = NSMenuItem(title: "Only while these apps are open:", action: nil, keyEquivalent: "")
        head.isEnabled = false; sub.addItem(head)
        for t in Self.knownTriggers {
            let a = MenuAction { [weak self] in
                guard let self else { return }
                var l = self.triggerApps
                if let i = l.firstIndex(of: t.id) { l.remove(at: i) } else { l.append(t.id) }
                self.triggerApps = l
            }
            let i = NSMenuItem(title: t.name, action: #selector(MenuAction.run), keyEquivalent: "")
            i.target = a; i.representedObject = a
            i.state = triggerApps.contains(t.id) ? .on : .off
            sub.addItem(i)
        }
        let parent = NSMenuItem(title: "Make room for macOS's island", action: nil, keyEquivalent: "")
        parent.submenu = sub
        m.addItem(parent)
        m.addItem(.separator())
        item("Quit Island") { NSApp.terminate(nil) }
        return m
    }
}

final class MenuAction: NSObject {
    let f: () -> Void
    init(_ f: @escaping () -> Void) { self.f = f }
    @objc func run() { f() }
}

// one copy only (login item + a manual open must not stack two islands)
if NSRunningApplication.runningApplications(withBundleIdentifier: "com.sthavir.island")
    .contains(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }) { exit(0) }

let app = NSApplication.shared
let controller = MainActor.assumeIsolated { Controller() }
app.delegate = controller
app.setActivationPolicy(.accessory)
app.run()
