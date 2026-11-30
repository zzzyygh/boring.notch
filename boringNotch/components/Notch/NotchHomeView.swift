//
//  NotchHomeView.swift
//  boringNotch
//
//  Created by Hugo Persson on 2024-08-18.
//  Modified by Harsh Vardhan Goswami & Richard Kunkli & Mustafa Ramadan
//

import Combine
import CoreGraphics
import Defaults
import SwiftUI
import UserNotifications

// MARK: - Music Player Components

struct MusicPlayerView: View {
    @EnvironmentObject var vm: BoringViewModel
    let albumArtNamespace: Namespace.ID

    var body: some View {
        HStack {
            AlbumArtView(vm: vm, albumArtNamespace: albumArtNamespace).padding(.all, 5)
            MusicControlsView().drawingGroup().compositingGroup()
        }
    }
}

struct AlbumArtView: View {
    @ObservedObject var musicManager = MusicManager.shared
    @ObservedObject var vm: BoringViewModel
    let albumArtNamespace: Namespace.ID

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            if Defaults[.lightingEffect] {
                albumArtBackground
            }
            albumArtButton
        }
    }

    private var albumArtBackground: some View {
        Image(nsImage: musicManager.albumArt)
            .resizable()
            .clipped()
            .clipShape(
                RoundedRectangle(
                    cornerRadius: Defaults[.cornerRadiusScaling]
                        ? MusicPlayerImageSizes.cornerRadiusInset.opened
                        : MusicPlayerImageSizes.cornerRadiusInset.closed)
            )
            .aspectRatio(1, contentMode: .fit)
            .scaleEffect(x: 1.3, y: 1.4)
            .rotationEffect(.degrees(92))
            .blur(radius: 40)
            .opacity(musicManager.isPlaying ? 0.5 : 0)
    }

    private var albumArtButton: some View {
        ZStack {
            Button {
                musicManager.openMusicApp()
            } label: {
                ZStack(alignment:.bottomTrailing) {
                    albumArtImage
                    appIconOverlay
                }
            }
            .buttonStyle(PlainButtonStyle())
            .scaleEffect(musicManager.isPlaying ? 1 : 0.85)
            
            albumArtDarkOverlay
        }
    }

    private var albumArtDarkOverlay: some View {
        Rectangle()
            .aspectRatio(1, contentMode: .fit)
            .foregroundColor(Color.black)
            .opacity(musicManager.isPlaying ? 0 : 0.8)
            .blur(radius: 50)
    }
                

    private var albumArtImage: some View {
        Image(nsImage: musicManager.albumArt)
            .resizable()
            .aspectRatio(1, contentMode: .fit)
            .matchedGeometryEffect(id: "albumArt", in: albumArtNamespace)
            .clipped()
            .clipShape(
                RoundedRectangle(
                    cornerRadius: Defaults[.cornerRadiusScaling]
                        ? MusicPlayerImageSizes.cornerRadiusInset.opened
                        : MusicPlayerImageSizes.cornerRadiusInset.closed)
            )
    }

    @ViewBuilder
    private var appIconOverlay: some View {
        if vm.notchState == .open && !musicManager.usingAppIconForArtwork {
            AppIcon(for: musicManager.bundleIdentifier ?? "com.apple.Music")
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: 30, height: 30)
                .offset(x: 10, y: 10)
                .transition(.scale.combined(with: .opacity))
                .zIndex(2)
        }
    }
}

struct MusicControlsView: View {
    @ObservedObject var musicManager = MusicManager.shared
        @EnvironmentObject var vm: BoringViewModel
        @ObservedObject var webcamManager = WebcamManager.shared
    @State private var sliderValue: Double = 0
    @State private var dragging: Bool = false
    @State private var lastDragged: Date = .distantPast
    @Default(.musicControlSlots) private var slotConfig
    @Default(.musicControlSlotLimit) private var slotLimit

    var body: some View {
        VStack(alignment: .leading) {
            songInfoAndSlider
            slotToolbar
        }
        .buttonStyle(PlainButtonStyle())
    }

    private var songInfoAndSlider: some View {
        GeometryReader { geo in
            VStack(alignment: .leading, spacing: 4) {
                songInfo(width: geo.size.width)
                musicSlider
            }
        }
        .padding(.top, 10)
        .padding(.leading, 5)
    }

    private func songInfo(width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            MarqueeText(
                $musicManager.songTitle, font: .headline, nsFont: .headline, textColor: .white,
                frameWidth: width)
            MarqueeText(
                $musicManager.artistName,
                font: .headline,
                nsFont: .headline,
                textColor: Defaults[.playerColorTinting]
                    ? Color(nsColor: musicManager.avgColor)
                        .ensureMinimumBrightness(factor: 0.6) : .gray,
                frameWidth: width
            )
            .fontWeight(.medium)
            if Defaults[.enableLyrics] {
                TimelineView(.animation(minimumInterval: 0.25)) { timeline in
                    let currentElapsed: Double = {
                        guard musicManager.isPlaying else { return musicManager.elapsedTime }
                        let delta = timeline.date.timeIntervalSince(musicManager.timestampDate)
                        let progressed = musicManager.elapsedTime + (delta * musicManager.playbackRate)
                        return min(max(progressed, 0), musicManager.songDuration)
                    }()
                    let line: String = {
                        if musicManager.isFetchingLyrics { return "Loading lyrics…" }
                        if !musicManager.syncedLyrics.isEmpty {
                            return musicManager.lyricLine(at: currentElapsed)
                        }
                        let trimmed = musicManager.currentLyrics.trimmingCharacters(in: .whitespacesAndNewlines)
                        return trimmed.isEmpty ? "No lyrics found" : trimmed.replacingOccurrences(of: "\n", with: " ")
                    }()
                    let isPersian = line.unicodeScalars.contains { scalar in
                        let v = scalar.value
                        return v >= 0x0600 && v <= 0x06FF
                    }
                    MarqueeText(
                        .constant(line),
                        font: .subheadline,
                        nsFont: .subheadline,
                        textColor: musicManager.isFetchingLyrics ? .gray.opacity(0.7) : .gray,
                        frameWidth: width
                    )
                    .font(isPersian ? .custom("Vazirmatn-Regular", size: NSFont.preferredFont(forTextStyle: .subheadline).pointSize) : .subheadline)
                    .lineLimit(1)
                    .opacity(musicManager.isPlaying ? 1 : 0)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
        }
    }

    private var musicSlider: some View {
        TimelineView(.animation(minimumInterval: musicManager.playbackRate > 0 ? 0.1 : nil)) { timeline in
            MusicSliderView(
                sliderValue: $sliderValue,
                duration: $musicManager.songDuration,
                lastDragged: $lastDragged,
                color: musicManager.avgColor,
                dragging: $dragging,
                currentDate: timeline.date,
                timestampDate: musicManager.timestampDate,
                elapsedTime: musicManager.elapsedTime,
                playbackRate: musicManager.playbackRate,
                isPlaying: musicManager.isPlaying
            ) { newValue in
                MusicManager.shared.seek(to: newValue)
            }
            .padding(.top, 5)
            .frame(height: 36)
        }
    }

    private var slotToolbar: some View {
        let slots = activeSlots
        return HStack(spacing: 6) {
            ForEach(Array(slots.enumerated()), id: \.offset) { index, slot in
                slotView(for: slot)
                    .frame(alignment: .center)
            }
        }
        .frame(maxWidth: .infinity, alignment: .center)
    }

    private var activeSlots: [MusicControlButton] {
        let sanitizedLimit = min(
            max(slotLimit, MusicControlButton.minSlotCount),
            MusicControlButton.maxSlotCount
        )
        let padded = slotConfig.padded(to: sanitizedLimit, filler: .none)
        let result = Array(padded.prefix(sanitizedLimit))
        // If calendar and camera are both visible alongside music, hide the edge slots
        let shouldHideEdges = Defaults[.showCalendar] && Defaults[.showMirror] && webcamManager.cameraAvailable && vm.isCameraExpanded
        if shouldHideEdges && result.count >= 5 {
            return Array(result.dropFirst().dropLast())
        }

        return result
    }

    @ViewBuilder
    private func slotView(for slot: MusicControlButton) -> some View {
        switch slot {
        case .shuffle:
            HoverButton(icon: "shuffle", iconColor: musicManager.isShuffled ? .red : .primary, scale: .medium) {
                MusicManager.shared.toggleShuffle()
            }
        case .previous:
            HoverButton(icon: "backward.fill", scale: .medium) {
                MusicManager.shared.previousTrack()
            }
        case .playPause:
            HoverButton(icon: musicManager.isPlaying ? "pause.fill" : "play.fill", scale: .large) {
                MusicManager.shared.togglePlay()
            }
        case .next:
            HoverButton(icon: "forward.fill", scale: .medium) {
                MusicManager.shared.nextTrack()
            }
        case .repeatMode:
            HoverButton(icon: repeatIcon, iconColor: repeatIconColor, scale: .medium) {
                MusicManager.shared.toggleRepeat()
            }
        case .volume:
            VolumeControlView()
        case .favorite:
            FavoriteControlButton()
        case .goBackward:
            HoverButton(icon: "gobackward.15", scale: .medium) {
                MusicManager.shared.skip(seconds: -15)
            }
        case .goForward:
            HoverButton(icon: "goforward.15", scale: .medium) {
                MusicManager.shared.skip(seconds: 15)
            }
        case .none:
            Color.clear.frame(height: 1)
        }
    }

    private var repeatIcon: String {
        switch musicManager.repeatMode {
        case .off:
            return "repeat"
        case .all:
            return "repeat"
        case .one:
            return "repeat.1"
        }
    }

    private var repeatIconColor: Color {
        switch musicManager.repeatMode {
        case .off:
            return .primary
        case .all, .one:
            return .red
        }
    }
}

struct FavoriteControlButton: View {
    @ObservedObject var musicManager = MusicManager.shared

    var body: some View {
        HoverButton(icon: iconName, iconColor: iconColor, scale: .medium) {
            MusicManager.shared.toggleFavoriteTrack()
        }
        .disabled(!musicManager.canFavoriteTrack)
        .opacity(musicManager.canFavoriteTrack ? 1 : 0.35)
    }

    private var iconName: String {
        musicManager.isFavoriteTrack ? "heart.fill" : "heart"
    }

    private var iconColor: Color {
        musicManager.isFavoriteTrack ? .red : .primary
    }
}

private extension Array where Element == MusicControlButton {
    func padded(to length: Int, filler: MusicControlButton) -> [MusicControlButton] {
        if count >= length { return self }
        return self + Array(repeating: filler, count: length - count)
    }
}

// MARK: - Volume Control View

struct VolumeControlView: View {
    @ObservedObject var musicManager = MusicManager.shared
    @State private var volumeSliderValue: Double = 0.5
    @State private var dragging: Bool = false
    @State private var showVolumeSlider: Bool = false
    @State private var lastVolumeUpdateTime: Date = Date.distantPast
    private let volumeUpdateThrottle: TimeInterval = 0.1
    
    var body: some View {
        HStack(spacing: 4) {
            Button(action: {
                if musicManager.volumeControlSupported {
                    withAnimation(.easeInOut(duration: 0.12)) {
                        showVolumeSlider.toggle()
                    }
                }
            }) {
                Image(systemName: volumeIcon)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(musicManager.volumeControlSupported ? .white : .gray)
            }
            .buttonStyle(PlainButtonStyle())
            .disabled(!musicManager.volumeControlSupported)
            .frame(width: 24)

            if showVolumeSlider && musicManager.volumeControlSupported {
                CustomSlider(
                    value: $volumeSliderValue,
                    range: 0.0...1.0,
                    color: .white,
                    dragging: $dragging,
                    lastDragged: .constant(Date.distantPast),
                    onValueChange: { newValue in
                        MusicManager.shared.setVolume(to: newValue)
                    },
                    onDragChange: { newValue in
                        let now = Date()
                        if now.timeIntervalSince(lastVolumeUpdateTime) > volumeUpdateThrottle {
                            MusicManager.shared.setVolume(to: newValue)
                            lastVolumeUpdateTime = now
                        }
                    }
                )
                .frame(width: 48, height: 8)
                .transition(.scale.combined(with: .opacity))
            }
        }
        .clipped()
        .onReceive(musicManager.$volume) { volume in
            if !dragging {
                volumeSliderValue = volume
            }
        }
        .onReceive(musicManager.$volumeControlSupported) { supported in
            if !supported {
                withAnimation(.easeInOut(duration: 0.2)) {
                    showVolumeSlider = false
                }
            }
        }
        .onChange(of: showVolumeSlider) { _, isShowing in
            if isShowing {
                // Sync volume from app when slider appears
                Task {
                    await MusicManager.shared.syncVolumeFromActiveApp()
                }
            }
        }
        .onDisappear {
            // volumeUpdateTask?.cancel() // No longer needed
        }
    }
    
    
    private var volumeIcon: String {
        if !musicManager.volumeControlSupported {
            return "speaker.slash"
        } else if volumeSliderValue == 0 {
            return "speaker.slash.fill"
        } else if volumeSliderValue < 0.33 {
            return "speaker.1.fill"
        } else if volumeSliderValue < 0.66 {
            return "speaker.2.fill"
        } else {
            return "speaker.3.fill"
        }
    }
}

// MARK: - Main View

/// 一个「打卡类小组件」的声明式定义：AI 只填参数，渲染、计数、提醒都由 app 负责。
/// 想加新东西（喝水/伸展/番茄钟）不用改代码，让 AI 发一条 widget 动作即可。
struct CheckinWidget: Codable, Identifiable, Hashable {
    var id: String
    var title: String
    var glyph: String          // emoji 或 SF Symbol 名
    var unit: String
    var goal: Int
    var remindEveryMinutes: Int?   // nil 或 0 = 不提醒
    var remindText: String
    var resetDaily: Bool
    /// 静默时段（小时，24 制；如 23 与 8 表示 23:00–08:00 不提醒）
    var quietStartHour: Int? = nil
    var quietEndHour: Int? = nil
    var count: Int = 0
    var lastAt: Date? = nil
}

/// 一次性定时提醒（「半小时后提醒我喝水」）
struct OneShotReminder: Codable, Identifiable, Hashable {
    var id: String
    var text: String
    var dueAt: Date
}

@MainActor
final class WidgetStore: ObservableObject {
    static let shared = WidgetStore()

    @Published private(set) var widgets: [CheckinWidget] = []
    @Published private(set) var reminders: [OneShotReminder] = []

    private let widgetsKey = "checkinWidgets"
    private let dayKey = "checkinWidgetsDay"
    private let remindersKey = "oneShotReminders"
    private let remindedKey = "widgetLastReminded"
    private let activeKey = "widgetActiveSeconds"
    private var activeSeconds: [String: TimeInterval] = [:]
    private var timer: Timer?
    private var authorized = false

    static let waterDefault = CheckinWidget(
        id: "water", title: "喝水", glyph: "💧", unit: "杯", goal: 8,
        remindEveryMinutes: 60, remindText: "该喝水了", resetDaily: true,
        quietStartHour: 23, quietEndHour: 8)

    private init() {
        if !loadWidgets() { widgets = [Self.waterDefault] }
        loadReminders()
        loadActive()
        rollover()
        requestAuth()
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in
            Task { @MainActor in WidgetStore.shared.tick() }
        }
    }

    // MARK: - 打卡

    func checkIn(_ id: String) {
        guard let i = widgets.firstIndex(where: { $0.id == id }) else { return }
        widgets[i].count += 1
        widgets[i].lastAt = Date()
        activeSeconds[id] = 0
        saveActive()
        saveWidgets()
        dlog("[Widget] 打卡 %@ 今日 %d/%d", id, widgets[i].count, widgets[i].goal)
    }

    /// AI 发来的声明：同 id 覆盖定义但保留当天计数与上次时间
    func upsert(_ spec: CheckinWidget) {
        if let i = widgets.firstIndex(where: { $0.id == spec.id }) {
            var merged = spec
            merged.count = widgets[i].count
            merged.lastAt = widgets[i].lastAt
            widgets[i] = merged
        } else {
            var fresh = spec
            fresh.count = 0
            widgets.append(fresh)
        }
        saveWidgets()
        dlog("[Widget] 注册小组件 %@（间隔 %@ 分钟）", spec.id, spec.remindEveryMinutes.map(String.init) ?? "无")
    }

    // MARK: - 一次性提醒

    func schedule(text: String, inMinutes: Double) {
        let due = Date().addingTimeInterval(max(60, inMinutes * 60))
        reminders.append(OneShotReminder(id: UUID().uuidString, text: text, dueAt: due))
        saveReminders()
        dlog("[Widget] 定时提醒 %@ 于 %@", text, due.description)
    }

    // MARK: - 心跳

    /// 心跳：只累计「屏幕亮着且未锁屏」的时间。
    /// 之前用自然时间算「多久没喝」，睡一觉醒来就变成 8 小时没喝——这才是最草率的地方。
    private func tick() {
        rollover()

        let awake = CGDisplayIsAsleep(CGMainDisplayID()) == 0
        let unlocked = !isScreenLocked()

        for i in widgets.indices {
            let w = widgets[i]
            guard let every = w.remindEveryMinutes, every > 0 else { continue }
            guard w.count < max(1, w.goal) else { continue }        // 今天已经达标，别催
            guard awake, unlocked else { continue }                 // 睡眠/锁屏：不计时也不提醒
            guard !inQuietHours(w) else { continue }                // 静默时段

            activeSeconds[w.id, default: 0] += 30
            guard activeSeconds[w.id, default: 0] >= Double(every) * 60 else { continue }

            activeSeconds[w.id] = 0
            if let last = lastRemindedOn(w.id), Date().timeIntervalSince(last) < 5 * 60 { continue }
            markReminded(w.id)
            dlog("[Widget] 提醒 %@（活跃累计 %d 分钟）", w.id, every)
            notify(title: w.remindText,
                   body: "\(w.title) \(w.count)/\(w.goal)\(w.unit) · 活跃 \(every) 分钟未记",
                   widgetId: w.id)
        }
        saveActive()
        fireDueReminders()
    }

    private func isScreenLocked() -> Bool {
        guard let d = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (d["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }

    private func inQuietHours(_ w: CheckinWidget) -> Bool {
        guard let s = w.quietStartHour, let e = w.quietEndHour, s != e else { return false }
        let hour = Calendar.current.component(.hour, from: Date())
        return s < e ? (hour >= s && hour < e) : (hour >= s || hour < e)
    }

    private func fireDueReminders() {
        let now = Date()
        let due = reminders.filter { $0.dueAt <= now }
        guard !due.isEmpty else { return }
        guard CGDisplayIsAsleep(CGMainDisplayID()) == 0 else { return }   // 屏幕没醒就等醒来再响
        for r in due { notify(title: "提醒", body: r.text) }
        reminders.removeAll { $0.dueAt <= now }
        saveReminders()
    }

    // MARK: - 通知

    private func notify(title: String, body: String, widgetId: String? = nil) {
        dlog("[Widget] 通知：%@ / %@", title, body)
        guard authorized else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        if let widgetId {
            // 通知上直接给一个「我已完成」按钮，点掉就算打卡，不用再去够刘海
            content.categoryIdentifier = Self.checkinCategory
            content.userInfo = ["widgetId": widgetId]
        }
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req) { err in
            if let err { dlog("[Widget] 通知失败：%@", err.localizedDescription) }
        }
    }

    static let checkinCategory = "WIDGET_CHECKIN"

    private func requestAuth() {
        let center = UNUserNotificationCenter.current()
        let action = UNNotificationAction(identifier: "checkin", title: "我已完成", options: [])
        let category = UNNotificationCategory(identifier: Self.checkinCategory,
                                              actions: [action],
                                              intentIdentifiers: [],
                                              options: [])
        center.setNotificationCategories([category])
        center.delegate = NotifDelegate.shared
        center.requestAuthorization(options: [.alert, .sound]) { ok, err in
            Task { @MainActor in
                self.authorized = ok
                dlog("[Widget] 通知授权 %d %@", ok ? 1 : 0, err?.localizedDescription ?? "")
            }
        }
    }

    // MARK: - 冷却与跨天

    private func lastRemindedOn(_ id: String) -> Date? {
        let map = UserDefaults.standard.dictionary(forKey: remindedKey) as? [String: Date]
        return map?[id]
    }

    private func markReminded(_ id: String) {
        var map = (UserDefaults.standard.dictionary(forKey: remindedKey) as? [String: Date]) ?? [:]
        map[id] = Date()
        UserDefaults.standard.set(map, forKey: remindedKey)
    }

    private func rollover() {
        let today = Self.dayString(Date())
        guard UserDefaults.standard.string(forKey: dayKey) != today else { return }
        UserDefaults.standard.set(today, forKey: dayKey)
        for i in widgets.indices where widgets[i].resetDaily {
            widgets[i].count = 0
            widgets[i].lastAt = nil
        }
        saveWidgets()
    }

    private static func dayString(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: d)
    }

    // MARK: - 持久化

    private func loadWidgets() -> Bool {
        guard let data = UserDefaults.standard.data(forKey: widgetsKey),
              let arr = try? JSONDecoder().decode([CheckinWidget].self, from: data),
              !arr.isEmpty else { return false }
        widgets = arr
        return true
    }

    private func saveWidgets() {
        if let data = try? JSONEncoder().encode(widgets) {
            UserDefaults.standard.set(data, forKey: widgetsKey)
        }
    }

    private func saveActive() {
        UserDefaults.standard.set(activeSeconds, forKey: activeKey)
    }

    private func loadActive() {
        activeSeconds = (UserDefaults.standard.dictionary(forKey: activeKey) as? [String: TimeInterval]) ?? [:]
    }

    private func loadReminders() {
        guard let data = UserDefaults.standard.data(forKey: remindersKey),
              let arr = try? JSONDecoder().decode([OneShotReminder].self, from: data) else { return }
        reminders = arr
    }

    private func saveReminders() {
        if let data = try? JSONEncoder().encode(reminders) {
            UserDefaults.standard.set(data, forKey: remindersKey)
        }
    }
}

/// 处理通知上的「我已完成」按钮
final class NotifDelegate: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotifDelegate()

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                               didReceive response: UNNotificationResponse,
                               withCompletionHandler done: @escaping () -> Void) {
        if response.actionIdentifier == "checkin",
           let id = response.notification.request.content.userInfo["widgetId"] as? String {
            Task { @MainActor in WidgetStore.shared.checkIn(id) }
        }
        done()
    }

    /// app 在前台时也把横幅显示出来，否则「提醒」只在通知中心里躺着
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                               willPresent notification: UNNotification,
                               withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .sound])
    }
}

struct NotchHomeView: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject var webcamManager = WebcamManager.shared
    @ObservedObject var batteryModel = BatteryStatusViewModel.shared
    @ObservedObject var coordinator = BoringViewCoordinator.shared
    let albumArtNamespace: Namespace.ID

    // 首页底部快捷输入：回车即跳到 AI 页问答（AI 页保留下来看历史）
    @ObservedObject private var store = WidgetStore.shared
    @ObservedObject private var voice = VoiceInput.shared
    /// 语音写入输入框时不当成打字
    @State private var voiceWriting = false
    @State private var quickText: String = ""
    @State private var hostWindow: NSWindow?
    @FocusState private var quickFocused: Bool


    var body: some View {
        Group {
            if !coordinator.firstLaunch {
                VStack(spacing: 0) {
                    mainContent
                    quickAIInput
                }
            }
        }
        // simplified: use a straightforward opacity transition
        .transition(.opacity)
        .background(WindowProbe { hostWindow = $0 })
        .onAppear {
            // 从 AI 长回答切回来时要收回高度：force=true 是因为切页期间已抑制「离场即关闭」
            if coordinator.currentView == .home && vm.notchState == .open {
                PanelHeightCoordinator.apply(
                    contentHeight: panelBaselineHeight, vm: vm, window: hostWindow, force: true)
            }
            voice.onText = { text in
                voiceWriting = true
                quickText = text
                voiceWriting = false
            }
            focusQuickInput()
            // 面板一展开就听：先让输入框拿到焦点，再开麦，避免首字被吞
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                if vm.notchState == .open, !voice.isListening { voice.start() }
            }
        }
        .onDisappear {
            voice.stop()
            // 关闭时收回窗口高度；切页不缩（缩了会把鼠标裁出面板）
            if vm.notchState == .closed {
                PanelHeightCoordinator.reset(vm: vm, window: hostWindow)
                hostWindow?.resignKey()      // 让键盘焦点还回上一个 app，别让输入丢进已收起的面板
            }
        }
        .onChange(of: vm.notchState) { _, state in
            if state == .closed { PanelHeightCoordinator.reset(vm: vm, window: hostWindow) }
        }
        .onChange(of: hostWindow) { _, w in
            guard coordinator.currentView == .home, vm.notchState == .open else { return }
            focusQuickInput(w)       // WindowProbe 一拿到窗口就补一次聚焦
        }
    }

    /// 面板默认不是 key window，输入框拿不到键盘焦点 —— 进首页就把焦点交给它，直接能打字。
    /// 窗口对象要显式传进来：等 0.12s 的那些闭包里再读 @State 可能还是旧值。
    private func focusQuickInput(_ window: NSWindow? = nil, attempt: Int = 0) {
        guard let w = window ?? hostWindow else {
            if attempt < 6 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { focusQuickInput(nil, attempt: attempt + 1) }
            }
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        NSRunningApplication.current.activate(options: [.activateIgnoringOtherApps, .activateAllWindows])
        w.orderFrontRegardless()
        w.makeKey()
        quickFocused = true
        let responder = w.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        dlog("[Focus] Home 第 %d 次 isKey=%d responder=%@", attempt, w.isKeyWindow ? 1 : 0, responder)
        if !w.isKeyWindow, attempt < 4 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { focusQuickInput(w, attempt: attempt + 1) }
        }
    }

    private func submitQuick() {
        let t = quickText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        dlog("[HomeAI] 快捷提问 %d 字，切到 AI 页", t.count)
        AIQuickSubmit.shared.queue(t)
        quickText = ""
        quickFocused = false
        withAnimation(.smooth(duration: 0.25)) { coordinator.currentView = .ai }
    }

    private var quickAIInput: some View {
        HStack(spacing: 6) {
            // 打卡小组件（AI 也能注册新的，见 widget 动作）
            ForEach(Array(store.widgets.prefix(3))) { w in
                Button {
                    store.checkIn(w.id)
                } label: {
                    HStack(spacing: 2) {
                        Text(w.glyph).font(.system(size: 10))
                        Text("\(w.count)").font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(Color.cyan)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.cyan.opacity(0.16)))
                }
                .buttonStyle(.plain)
                .help("\(w.title)：\(w.count)/\(w.goal)\(w.unit)（点一下记一次）")
            }

            Button {
                VoiceInput.shared.toggle()
            } label: {
                Image(systemName: VoiceInput.shared.isListening ? "mic.fill" : "mic")
                    .font(.system(size: 10))
                    .foregroundStyle(VoiceInput.shared.isListening ? Color.red : Color.secondary)
            }
            .buttonStyle(.plain)
            .help(VoiceInput.shared.isListening ? "正在听…点一下停止" : "语音输入")

            Image(systemName: "sparkles")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            TextField("问 AI，回车发送", text: $quickText)
                .textFieldStyle(.plain)
                .font(.system(size: 11))
                .focused($quickFocused)
                .onSubmit { submitQuick() }
            if quickText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text("AI")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.tertiary)
            } else {
                Button("问") { submitQuick() }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11))
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 26)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.white.opacity(quickFocused ? 0.10 : 0.06))
        )
        .padding(.top, 8)
        .contentShape(Rectangle())
        .onTapGesture {
            // 面板默认不是 key window，点一下才拿得到键盘焦点
            NSApp.activate(ignoringOtherApps: true)
            hostWindow?.makeKey()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { quickFocused = true }
        }
    }

    private var shouldShowCamera: Bool {
        Defaults[.showMirror] && webcamManager.cameraAvailable && vm.isCameraExpanded
    }

    private var mainContent: some View {
        HStack(alignment: .top, spacing: (shouldShowCamera && Defaults[.showCalendar]) ? 10 : 15) {
            MusicPlayerView(albumArtNamespace: albumArtNamespace)

            if Defaults[.showCalendar] {
                CalendarView()
                    .frame(width: shouldShowCamera ? 170 : 215)
                    .onHover { isHovering in
                        vm.isHoveringCalendar = isHovering
                    }
                    .environmentObject(vm)
                    .transition(.opacity)
            }

            if shouldShowCamera {
                CameraPreviewView(webcamManager: webcamManager)
                    .scaledToFit()
                    .opacity(vm.notchState == .closed ? 0 : 1)
                    .blur(radius: vm.notchState == .closed ? 20 : 0)
                    .animation(.interactiveSpring(response: 0.32, dampingFraction: 0.76, blendDuration: 0), value: shouldShowCamera)
            }
        }
        .transition(.asymmetric(insertion: .opacity.combined(with: .move(edge: .top)), removal: .opacity))
        .blur(radius: vm.notchState == .closed ? 30 : 0)
    }
}

struct MusicSliderView: View {
    @Binding var sliderValue: Double
    @Binding var duration: Double
    @Binding var lastDragged: Date
    var color: NSColor
    @Binding var dragging: Bool
    let currentDate: Date
    let timestampDate: Date
    let elapsedTime: Double
    let playbackRate: Double
    let isPlaying: Bool
    var onValueChange: (Double) -> Void


    var body: some View {
        VStack {
            CustomSlider(
                value: $sliderValue,
                range: 0...duration,
                color: Defaults[.sliderColor] == SliderColorEnum.albumArt
                    ? Color(nsColor: color).ensureMinimumBrightness(factor: 0.8)
                    : Defaults[.sliderColor] == SliderColorEnum.accent ? .effectiveAccent : .white,
                dragging: $dragging,
                lastDragged: $lastDragged,
                onValueChange: onValueChange
            )
            .frame(height: 10, alignment: .center)

            HStack {
                Text(timeString(from: sliderValue))
                Spacer()
                Text(timeString(from: duration))
            }
            .fontWeight(.medium)
            .foregroundColor(
                Defaults[.playerColorTinting]
                    ? Color(nsColor: color).ensureMinimumBrightness(factor: 0.6) : .gray
            )
            .font(.caption)
        }
        .onChange(of: currentDate) {
           guard !dragging, timestampDate.timeIntervalSince(lastDragged) > -1 else { return }
            sliderValue = MusicManager.shared.estimatedPlaybackPosition(at: currentDate)
        }
    }

    func timeString(from seconds: Double) -> String {
        let totalMinutes = Int(seconds) / 60
        let remainingSeconds = Int(seconds) % 60
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60

        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, remainingSeconds)
        } else {
            return String(format: "%d:%02d", minutes, remainingSeconds)
        }
    }
}

struct CustomSlider: View {
    @Binding var value: Double
    var range: ClosedRange<Double>
    var color: Color = .white
    @Binding var dragging: Bool
    @Binding var lastDragged: Date
    var onValueChange: ((Double) -> Void)?
    var onDragChange: ((Double) -> Void)?

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let height = CGFloat(dragging ? 9 : 5)
            let rangeSpan = range.upperBound - range.lowerBound

            let progress = rangeSpan == .zero ? 0 : (value - range.lowerBound) / rangeSpan
            let filledTrackWidth = min(max(progress, 0), 1) * width

            ZStack(alignment: .leading) {
                Rectangle()
                    .fill(.gray.opacity(0.3))
                    .frame(height: height)

                Rectangle()
                    .fill(color)
                    .frame(width: filledTrackWidth, height: height)
            }
            .cornerRadius(height / 2)
            .frame(height: 10)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        withAnimation {
                            dragging = true
                        }
                        let newValue = range.lowerBound + Double(gesture.location.x / width) * rangeSpan
                        value = min(max(newValue, range.lowerBound), range.upperBound)
                        onDragChange?(value)
                    }
                    .onEnded { _ in
                        onValueChange?(value)
                        dragging = false
                        lastDragged = Date()
                    }
            )
            .animation(.spring(response: 0.35, dampingFraction: 0.7), value: dragging)
        }
    }
}
