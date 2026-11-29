import Foundation

/// Apple Events enviados directamente al reproductor, iguales a los que mandaría AppleScript.
/// Así no se lanza un proceso `osascript` por cada consulta (unos 60 ms de CPU y 20 MB cada vez)
/// ni se carga el intérprete de AppleScript dentro de la app (unos 15 MB fijos).
enum AppleEvent {
    /// Código de cuatro letras: «pPos», «core»…
    static func code(_ text: String) -> FourCharCode {
        text.utf8.reduce(0) { $0 << 8 | FourCharCode($1) }
    }

    /// Propiedad de un objeto; sin contenedor, de la aplicación.
    static func property(_ name: String, of container: NSAppleEventDescriptor = .null()) -> NSAppleEventDescriptor {
        specifier(class: "prop", form: "prop", selector: NSAppleEventDescriptor(typeCode: code(name)), of: container)
    }

    /// Elemento por posición, empezando en 1: «artwork 1 of current track».
    static func element(_ className: String, at index: Int32, of container: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        specifier(class: className, form: "indx", selector: NSAppleEventDescriptor(int32: index), of: container)
    }

    private static func specifier(
        class className: String,
        form: String,
        selector: NSAppleEventDescriptor,
        of container: NSAppleEventDescriptor
    ) -> NSAppleEventDescriptor {
        let record = NSAppleEventDescriptor.record()
        record.setDescriptor(NSAppleEventDescriptor(typeCode: code(className)), forKeyword: code("want"))
        record.setDescriptor(NSAppleEventDescriptor(enumCode: code(form)), forKeyword: code("form"))
        record.setDescriptor(selector, forKeyword: code("seld"))
        record.setDescriptor(container, forKeyword: code("from"))
        return record.coerce(toDescriptorType: code("obj ")) ?? record
    }

    /// Como los manda AppleScript: «true» o «fals», sin datos.
    static func boolean(_ value: Bool) -> NSAppleEventDescriptor {
        NSAppleEventDescriptor(descriptorType: code(value ? "true" : "fals"), data: nil) ?? NSAppleEventDescriptor(boolean: value)
    }

    static func make(_ suite: String, _ id: String, to bundleID: String) -> NSAppleEventDescriptor {
        NSAppleEventDescriptor.appleEvent(
            withEventClass: code(suite),
            eventID: code(id),
            targetDescriptor: NSAppleEventDescriptor(bundleIdentifier: bundleID),
            returnID: -1, // kAutoGenerateReturnID
            transactionID: 0 // kAnyTransactionID
        )
    }

    /// Bloquea hasta la respuesta: la primera vez macOS pide permiso y espera al usuario.
    /// Si la aplicación no está abierta falla al momento, sin abrirla.
    @discardableResult
    static func send(_ event: NSAppleEventDescriptor) -> NSAppleEventDescriptor? {
        guard let reply = try? event.sendEvent(options: [.waitForReply, .canInteract], timeout: 30),
              reply.paramDescriptor(forKeyword: code("errn")) == nil
        else { return nil }
        // Las órdenes sin resultado responden sin parámetro directo
        return reply.paramDescriptor(forKeyword: code("----")) ?? .null()
    }
}

extension NSAppleEventDescriptor {
    /// nil para «missing value» o cualquier cosa que no sea un número.
    var number: Double? { coerce(toDescriptorType: AppleEvent.code("doub"))?.doubleValue }
    var bool: Bool? { coerce(toDescriptorType: AppleEvent.code("bool"))?.booleanValue }
    var text: String? { descriptorType == AppleEvent.code("type") ? nil : stringValue }
}
