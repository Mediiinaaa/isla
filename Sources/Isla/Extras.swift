import AppKit
import EventKit
import ImageIO
import IOKit.pwr_mgt

// MARK: - Calendario

struct CalendarEvent: Identifiable, Equatable {
    var id: String
    var title: String
    var start: Date
    var end: Date
    var isAllDay: Bool
    var color: NSColor
    var joinURL: URL?

    var timeLabel: String {
        if isAllDay { return "Todo el día" }
        let time = start.formatted(date: .omitted, time: .shortened)
        return Calendar.current.isDateInToday(start) ? time : "Mañana, \(time)"
    }
}

final class CalendarMonitor {
    var onChange: (([CalendarEvent]) -> Void)?
    var onReminder: ((CalendarEvent, Int) -> Void)?

    private let store = EKEventStore()
    private var observer: Any?
    private var events: [CalendarEvent] = []
    private var reminded = Set<String>()

    private static let meetingLink = try? NSRegularExpression(
        pattern: #"https://[^\s<>"]*(zoom\.us|meet\.google\.com|teams\.microsoft\.com|webex\.com)[^\s<>"]*"#,
        options: .caseInsensitive
    )

    func start() {
        store.requestFullAccessToEvents { [weak self] granted, _ in
            DispatchQueue.main.async {
                guard let self, granted else { return }
                self.observer = NotificationCenter.default.addObserver(
                    forName: .EKEventStoreChanged,
                    object: self.store,
                    queue: .main
                ) { [weak self] _ in
                    self?.refresh()
                }
                self.refresh()
            }
        }
    }

    func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        events = []
    }

    func refresh() {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return }
        let now = Date()
        let calendar = Calendar.current
        let end = calendar.date(byAdding: .day, value: 2, to: calendar.startOfDay(for: now)) ?? now
        let predicate = store.predicateForEvents(withStart: now, end: end, calendars: nil)
        let found = store.events(matching: predicate)
            .filter { $0.endDate > now }
            .sorted { ($0.isAllDay ? 1 : 0, $0.startDate) < ($1.isAllDay ? 1 : 0, $1.startDate) }
            .map { event in
                CalendarEvent(
                    id: (event.calendarItemIdentifier) + "\(event.startDate.timeIntervalSince1970)",
                    title: event.title ?? "Sin título",
                    start: event.startDate,
                    end: event.endDate,
                    isAllDay: event.isAllDay,
                    color: event.calendar.color ?? .systemBlue,
                    joinURL: Self.joinURL(in: event)
                )
            }
        guard found != events else { return }
        events = found
        onChange?(found)
    }

    func fireReminders(minutesBefore: Int) {
        let now = Date()
        for event in events where !event.isAllDay && !reminded.contains(event.id) {
            let remaining = event.start.timeIntervalSince(now)
            if remaining > 0, remaining <= Double(minutesBefore) * 60 {
                reminded.insert(event.id)
                onReminder?(event, max(Int((remaining / 60).rounded(.up)), 1))
            }
        }
    }

    /// Próximo momento en que algo cambia sin que cambie el calendario: cuando toca avisar de un evento
    /// o cuando uno termina y sale de la lista. Así no hace falta mirar cada pocos segundos.
    func nextDeadline(after now: Date, reminderMinutes: Int?) -> Date? {
        var next: Date?
        for event in events {
            if event.end > now { next = min(next ?? event.end, event.end) }
            guard let minutes = reminderMinutes, !event.isAllDay, !reminded.contains(event.id), event.start > now else { continue }
            let reminder = max(event.start.addingTimeInterval(-Double(minutes) * 60), now)
            next = min(next ?? reminder, reminder)
        }
        return next
    }

    private static func joinURL(in event: EKEvent) -> URL? {
        let text = [event.url?.absoluteString, event.location, event.notes].compactMap { $0 }.joined(separator: " ")
        let range = NSRange(text.startIndex..., in: text)
        guard let match = meetingLink?.firstMatch(in: text, range: range),
              let swiftRange = Range(match.range, in: text)
        else { return nil }
        return URL(string: String(text[swiftRange]))
    }
}

// MARK: - Mantener despierto

final class KeepAwake {
    private var assertion: IOPMAssertionID = 0
    private var active = false

    var isEnabled: Bool {
        get { active }
        set {
            guard newValue != active else { return }
            if newValue {
                active = IOPMAssertionCreateWithName(
                    kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                    IOPMAssertionLevel(kIOPMAssertionLevelOn),
                    "Isla: mantener despierto" as CFString,
                    &assertion
                ) == kIOReturnSuccess
            } else {
                IOPMAssertionRelease(assertion)
                active = false
            }
        }
    }
}

// MARK: - Red

enum Network {
    /// Sin caché en disco: carátulas y letras no se escriben en el Mac.
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()
}

// MARK: - Carátula

/// Inmutable una vez creada: se puede pasar del hilo en que se decodifica al principal.
struct Artwork: @unchecked Sendable {
    /// La isla la dibuja a 56 puntos como mucho: 128 píxeles bastan en pantallas Retina.
    private static let maxPixels = 128

    let image: NSImage
    /// Color medio de la imagen, aclarado si hace falta para que se lea sobre negro.
    let color: NSColor?

    /// Se decodifica ya reducida: una carátula de 3000 px ocuparía 36 MB en memoria y esta, 64 KB.
    init?(data: Data) {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceShouldCacheImmediately: true,
                  kCGImageSourceThumbnailMaxPixelSize: Self.maxPixels,
              ] as CFDictionary)
        else { return nil }
        image = NSImage(cgImage: thumbnail, size: .zero)
        color = Self.averageColor(of: thumbnail)
    }

    /// Media en espacio lineal, como la calcularía Core Image, pero sin crear un contexto de Core Image.
    private static func averageColor(of image: CGImage) -> NSColor? {
        let width = image.width, height = image.height
        guard width > 0, height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let data = context.data else { return nil }
        let pixels = data.bindMemory(to: UInt8.self, capacity: width * height * 4)
        var sum: [Double] = [0, 0, 0]
        for index in 0..<(width * height) {
            for channel in 0..<3 { sum[channel] += linear[Int(pixels[index * 4 + channel])] }
        }
        let count = Double(width * height)
        let rgb = sum.map { encoded($0 / count) }
        let color = NSColor(srgbRed: rgb[0], green: rgb[1], blue: rgb[2], alpha: 1)
        var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0, alpha: CGFloat = 0
        color.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)
        return NSColor(hue: hue, saturation: min(saturation * 1.3, 1), brightness: max(brightness, 0.8), alpha: 1)
    }

    /// Curva sRGB de cada valor de 8 bits a luz lineal.
    private static let linear: [Double] = (0...255).map { value in
        let c = Double(value) / 255
        return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }

    private static func encoded(_ l: Double) -> CGFloat {
        CGFloat(l <= 0.0031308 ? l * 12.92 : 1.055 * pow(l, 1 / 2.4) - 0.055)
    }
}
