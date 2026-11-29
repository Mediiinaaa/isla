import AppKit
import ApplicationServices
import CoreAudio
import Observation
import ServiceManagement

enum Transient: Equatable {
    case volume(Float)
    case brightness(Float)
    case power(level: Int, pluggedIn: Bool)
    case output(AudioOutput)
    case track(title: String, artist: String)
    case lowBattery(level: Int)
    case lowPower
    case event(title: String, minutes: Int)
}

enum CompactContent: Equatable {
    case music
    case transient(Transient)
}

enum IslandMode: Equatable {
    case idle
    case music
    case transient
    case expanded
}

enum Preference {
    static let showMusic = "showMusic"
    static let showVolume = "showVolume"
    static let showPower = "showPower"
    static let showOutput = "showOutput"
    static let replaceSystemHUD = "replaceSystemHUD"
    static let expandOnHover = "expandOnHover"
    static let hoverDuration = "hoverDuration"
    static let tapToExpand = "tapToExpand"
    static let swipeToSkip = "swipeToSkip"
    static let swipeToToggle = "swipeToToggle"
    static let haptics = "haptics"
    static let peekOnChange = "peekOnChange"
    static let peekDuration = "peekDuration"
    static let useArtworkColor = "useArtworkColor"
    static let showPercentage = "showPercentage"
    static let warnLowBattery = "warnLowBattery"
    static let lowBatteryThreshold = "lowBatteryThreshold"
    static let notifyLowPower = "notifyLowPower"
    static let soundLowBattery = "soundLowBattery"
    static let hourlyChime = "hourlyChime"
    static let keepAwake = "keepAwake"
    static let hideInFullscreen = "hideInFullscreen"
    static let hideFromCapture = "hideFromCapture"
    static let forceSimulatedNotch = "forceSimulatedNotch"
    static let notchWidthOffset = "notchWidthOffset"
    static let notchHeightOffset = "notchHeightOffset"
    static let showCalendar = "showCalendar"
    static let eventReminder = "eventReminder"
    static let eventMinutes = "eventMinutes"
    static let soundCalendar = "soundCalendar"
    static let showLyrics = "showLyrics"

    static func registerDefaults() {
        UserDefaults.standard.register(defaults: [
            showMusic: true, showVolume: true, showPower: true, showOutput: true,
            expandOnHover: true, hoverDuration: 0.1, tapToExpand: true,
            swipeToSkip: true, swipeToToggle: true, haptics: true,
            peekOnChange: true, peekDuration: 2.5, useArtworkColor: true,
            warnLowBattery: true, lowBatteryThreshold: 20, notifyLowPower: true, soundLowBattery: true,
            eventReminder: true, eventMinutes: 5, soundCalendar: true,
            showLyrics: true,
        ])
    }
}

/// Con @Observable cada vista se redibuja solo cuando cambia algo de lo que lee,
/// no con cualquier cambio del modelo.
@Observable
final class IslandModel {
    var notch = CGSize(width: 180, height: 32)
    /// La pantalla tiene notch de verdad y no uno simulado.
    var hardwareNotch = true
    var hovering = false {
        didSet {
            guard hovering != oldValue else { return }
            if hovering {
                media.refreshDetails()
                // Se cierra mientras la capa aún es invisible, así no se ve el cambio
                choosingOutput = false
            }
            updateCompact()
            updatePositionSync()
        }
    }
    /// La lista de salidas de audio ocupa el sitio del reproductor en la isla desplegada.
    var choosingOutput = false
    private(set) var transient: Transient? { didSet { updateCompact() } }
    private(set) var track: Track? {
        didSet {
            updateCompact()
            updatePositionSync()
        }
    }
    private(set) var lyrics: Lyrics?
    private(set) var showLyrics = true
    private(set) var outputs: [AudioOutput] = []
    private(set) var currentOutput = AudioObjectID(kAudioObjectUnknown)
    /// Conserva lo último mostrado para que se vea mientras la capa se desvanece.
    private(set) var compact = CompactContent.music
    private(set) var artwork: NSImage?
    private(set) var artworkColor: NSColor?
    private(set) var events: [CalendarEvent] = []
    private(set) var calendarEnabled = false
    private(set) var useArtworkColor = true
    private(set) var showPercentage = false
    private(set) var battery: BatteryState?
    private(set) var showMusic = true { didSet { updateCompact() } }

    @ObservationIgnored private let media = MediaMonitor()
    @ObservationIgnored private let power = PowerMonitor()
    @ObservationIgnored private let volume = VolumeMonitor()
    @ObservationIgnored private let brightness = BrightnessControl()
    @ObservationIgnored private let calendar = CalendarMonitor()
    @ObservationIgnored private let keepAwake = KeepAwake()
    @ObservationIgnored private let lyricsProvider = LyricsProvider()
    @ObservationIgnored private var lyricsKey: String?
    @ObservationIgnored private var lyricsRequested = false
    @ObservationIgnored private var positionSync: Timer?
    @ObservationIgnored private var clock: Timer?
    /// Próxima hora en punto en que sonará el aviso, si está activado.
    @ObservationIgnored private var nextChime: Date?
    @ObservationIgnored private lazy var keyTap = HUDKeyTap { [weak self] key in self?.handle(key) ?? false }
    @ObservationIgnored private var dismissal: DispatchWorkItem?
    @ObservationIgnored private var permissionRetry: Timer?

    var mode: IslandMode {
        if hovering { return .expanded }
        if transient != nil { return .transient }
        if track?.isPlaying == true && showMusic { return .music }
        return .idle
    }

    var size: CGSize {
        switch mode {
        case .idle:
            // Con notch de verdad, la isla se esconde detrás: el negro de la pantalla no es tan negro
            // como el de la cámara y un borde a su alrededor se notaría
            return hardwareNotch ? notch : CGSize(width: notch.width + 10, height: notch.height + 1)
        case .music, .transient:
            return compactSize
        case .expanded:
            return expandedSize
        }
    }

    var compactSize: CGSize {
        switch compact {
        case .transient(.output), .transient(.track), .transient(.event):
            return CGSize(width: notch.width + 360, height: notch.height)
        default:
            return CGSize(width: notch.width + 130, height: notch.height)
        }
    }

    var expandedSize: CGSize {
        let tall = track != nil || calendarEnabled
        return CGSize(
            width: max(notch.width + 240, 460) + (calendarEnabled ? 190 : 0),
            height: notch.height + (tall ? 138 : 96) + (showsLyricLine ? 26 : 0)
        )
    }

    /// La línea de la letra bajo el título, en la isla desplegada.
    var showsLyricLine: Bool { showLyrics && track != nil && lyrics != nil }

    var currentOutputDevice: AudioOutput? { outputs.first { $0.id == currentOutput } }

    /// Color de la carátula para los acentos, o blanco si está desactivado.
    var accent: NSColor { useArtworkColor ? artworkColor ?? .white : .white }

    func start() {
        Preference.registerDefaults()

        media.onChange = { [weak self] new in
            guard let self else { return }
            let changed = new != nil && (new?.title != self.track?.title || new?.artist != self.track?.artist)
            self.track = new
            self.updateLyrics()
            if changed, let new, new.isPlaying, !new.title.isEmpty, self.enabled(Preference.peekOnChange), !self.hovering {
                let duration = UserDefaults.standard.double(forKey: Preference.peekDuration)
                self.show(.track(title: new.title, artist: new.artist), duration: duration)
            }
        }
        media.onArtwork = { [weak self] artwork in
            guard let self else { return }
            if self.artwork !== artwork?.image { self.artwork = artwork?.image }
            if self.artworkColor != artwork?.color { self.artworkColor = artwork?.color }
        }
        media.start()

        // macOS avisa a menudo sin que cambie ni el nivel ni el cargador: entonces no se redibuja nada
        power.onChange = { [weak self] new in
            guard let self, new != self.battery else { return }
            let previous = self.battery
            self.battery = new
            guard let previous, let new else { return }
            if previous.pluggedIn != new.pluggedIn, self.enabled(Preference.showPower) {
                self.show(.power(level: new.level, pluggedIn: new.pluggedIn))
            }
            let threshold = UserDefaults.standard.integer(forKey: Preference.lowBatteryThreshold)
            if !new.pluggedIn, new.level <= threshold, previous.level > threshold, self.enabled(Preference.warnLowBattery) {
                self.show(.lowBattery(level: new.level), duration: 4)
                if self.enabled(Preference.soundLowBattery) { NSSound(named: "Basso")?.play() }
            }
        }
        power.start()

        volume.onChange = { [weak self] in
            guard let self, self.enabled(Preference.showVolume) else { return }
            self.show(.volume($0))
        }
        volume.onOutputChange = { [weak self] output in
            guard let self else { return }
            self.refreshOutputs()
            guard self.enabled(Preference.showOutput) else { return }
            self.show(.output(output))
        }
        volume.onDevicesChange = { [weak self] in self?.refreshOutputs() }
        volume.start()
        refreshOutputs()

        calendar.onChange = { [weak self] in
            self?.events = $0
            self?.scheduleClock()
        }
        calendar.onReminder = { [weak self] event, minutes in
            guard let self else { return }
            self.show(.event(title: event.title, minutes: minutes), duration: 5)
            if self.enabled(Preference.soundCalendar) { NSSound(named: "Glass")?.play() }
        }

        NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, ProcessInfo.processInfo.isLowPowerModeEnabled, self.enabled(Preference.notifyLowPower) else { return }
            self.show(.lowPower)
        }

        // Al despertar o al cambiar de día se revisa todo; si cambia la hora del sistema, también la del aviso
        let center = NotificationCenter.default
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.tick()
        }
        center.addObserver(forName: .NSCalendarDayChanged, object: nil, queue: .main) { [weak self] _ in self?.tick() }
        for name in [Notification.Name.NSSystemClockDidChange, .NSSystemTimeZoneDidChange] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.nextChime = nil
                self?.tick()
            }
        }

        applyPreferences()
        NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.applyPreferences()
        }
    }

    func toggleShuffle() { media.toggleShuffle() }
    func toggleRepeat() { media.toggleRepeat() }
    func togglePlayback() { media.send(.playPause) }
    func nextTrack() { media.send(.next) }
    func previousTrack() { media.send(.previous) }
    func seek(to seconds: Double) { media.seek(to: seconds) }

    func refreshOutputs() {
        let list = AudioOutputs.all()
        if outputs != list { outputs = list }
        let current = AudioOutputs.defaultID
        if currentOutput != current { currentOutput = current }
    }

    func selectOutput(_ output: AudioOutput) {
        guard output.id != currentOutput, AudioOutputs.select(output.id) else { return }
        currentOutput = output.id
    }

    /// Se pide una vez por canción, cuando ya se sabe su duración para no confundir versiones.
    private func updateLyrics() {
        guard showLyrics, let track, !track.title.isEmpty else {
            lyricsProvider.cancel()
            lyricsKey = nil
            lyricsRequested = false
            if lyrics != nil { lyrics = nil }
            return
        }
        let key = track.title + "\n" + track.artist
        if key != lyricsKey {
            lyricsKey = key
            lyricsRequested = false
            lyricsProvider.cancel()
            if lyrics != nil { lyrics = nil }
        }
        guard !lyricsRequested, let duration = track.duration, duration > 0 else { return }
        lyricsRequested = true
        lyricsProvider.load(title: track.title, artist: track.artist, duration: duration) { [weak self] found in
            guard let self, self.lyricsKey == key else { return }
            self.lyrics = found
        }
    }

    /// Mientras la letra o la barra están a la vista se corrige la posición de vez en cuando.
    private func updatePositionSync() {
        let needed = hovering && track?.isPlaying == true
        if needed, positionSync == nil {
            let timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
                self?.media.syncPosition()
            }
            timer.tolerance = 1
            RunLoop.main.add(timer, forMode: .common)
            positionSync = timer
        } else if !needed, let timer = positionSync {
            timer.invalidate()
            positionSync = nil
        }
    }

    private func updateCompact() {
        let next: CompactContent
        switch mode {
        case .music: next = .music
        case .transient:
            guard let transient else { return }
            next = .transient(transient)
        case .idle, .expanded: return
        }
        if compact != next { compact = next }
    }

    private func enabled(_ key: String) -> Bool { UserDefaults.standard.bool(forKey: key) }

    private func applyPreferences() {
        let music = enabled(Preference.showMusic)
        if showMusic != music { showMusic = music }
        let artworkColors = enabled(Preference.useArtworkColor)
        if useArtworkColor != artworkColors { useArtworkColor = artworkColors }
        let percentage = enabled(Preference.showPercentage)
        if showPercentage != percentage { showPercentage = percentage }
        let lyricLine = enabled(Preference.showLyrics)
        if showLyrics != lyricLine { showLyrics = lyricLine }
        updateLyrics()
        let wantsCalendar = enabled(Preference.showCalendar)
        if calendarEnabled != wantsCalendar {
            calendarEnabled = wantsCalendar
            if wantsCalendar {
                calendar.start()
            } else {
                calendar.stop()
                events = []
            }
        }
        keepAwake.isEnabled = enabled(Preference.keepAwake)
        let replace = enabled(Preference.replaceSystemHUD)
        if replace != keyTap.isRunning || (replace && permissionRetry == nil && !keyTap.isRunning) {
            updateKeyTap(replace: replace)
        }
        scheduleClock()
    }

    private func updateKeyTap(replace: Bool) {
        permissionRetry?.invalidate()
        permissionRetry = nil
        guard replace else {
            keyTap.stop()
            return
        }
        let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        if AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary), keyTap.start() { return }
        // El usuario concede el permiso de Accesibilidad en Ajustes del Sistema
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] timer in
            guard let self, AXIsProcessTrusted(), self.keyTap.start() else { return }
            timer.invalidate()
            self.permissionRetry = nil
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        permissionRetry = timer
    }

    /// Devuelve true si la tecla se ha atendido; si no, llega al sistema como siempre.
    private func handle(_ key: HUDKey) -> Bool {
        switch key {
        case .volumeUp: return volume.adjust(by: 1 / 16)
        case .volumeDown: return volume.adjust(by: -1 / 16)
        case .mute: return volume.toggleMute()
        case .brightnessUp, .brightnessDown:
            guard let value = brightness.adjust(by: key == .brightnessUp ? 1 / 16 : -1 / 16) else { return false }
            show(.brightness(value))
            return true
        }
    }

    /// Antes se comprobaba todo cada 30 segundos. Ahora el reloj despierta solo cuando toca algo:
    /// la hora en punto si suena el aviso, un recordatorio o el final de un evento. Sin nada de eso, nunca.
    private func scheduleClock() {
        clock?.invalidate()
        clock = nil
        let now = Date()
        if enabled(Preference.hourlyChime) {
            if nextChime == nil {
                nextChime = Calendar.current.nextDate(after: now, matching: DateComponents(minute: 0, second: 0), matchingPolicy: .nextTime)
            }
        } else {
            nextChime = nil
        }
        var next = nextChime
        if calendarEnabled {
            let minutes = enabled(Preference.eventReminder) ? UserDefaults.standard.integer(forKey: Preference.eventMinutes) : nil
            if let deadline = calendar.nextDeadline(after: now, reminderMinutes: minutes) {
                next = min(next ?? deadline, deadline)
            }
        }
        guard let next else { return }
        let timer = Timer(fire: next, interval: 0, repeats: false) { [weak self] _ in self?.tick() }
        timer.tolerance = 1
        RunLoop.main.add(timer, forMode: .common)
        clock = timer
    }

    private func tick() {
        if let chime = nextChime, Date() >= chime {
            nextChime = nil
            if enabled(Preference.hourlyChime) { NSSound(named: "Tink")?.play() }
        }
        if calendarEnabled {
            calendar.refresh()
            if enabled(Preference.eventReminder) {
                calendar.fireReminders(minutesBefore: UserDefaults.standard.integer(forKey: Preference.eventMinutes))
            }
        }
        scheduleClock()
    }

    private func show(_ value: Transient, duration: Double = 1.8) {
        transient = value
        dismissal?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.transient = nil }
        dismissal = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }
}
