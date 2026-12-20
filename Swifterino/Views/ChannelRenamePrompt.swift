import AppKit

/// The "Rename channel" prompt: a native alert with a text field, built
/// afresh every time it opens.
///
/// SwiftUI's own alert text field is not rebuilt between openings, and it only
/// takes the binding's value when that differs from what the field last
/// showed. Opening the prompt for a channel that had just been renamed filled
/// it with the same name again, which changed nothing: the field showed empty
/// while the binding held the old name, and confirming then did nothing, so a
/// channel could not be given its original name back. Here the field is
/// created with the channel's current name every time, and whatever it holds
/// when the user confirms is what is returned.
@MainActor
enum ChannelRenamePrompt {
    private static var isPresented = false

    /// - Parameters:
    ///   - currentName: What the field starts with (the name shown now).
    ///   - originalName: The channel's own name, shown as the field's
    ///     placeholder: what an empty field restores.
    ///   - onConfirm: Called with the field's text when the user confirms.
    ///     Empty text means "use the original name".
    static func present(currentName: String, originalName: String, onConfirm: @escaping (String) -> Void) {
        guard !isPresented else { return }
        isPresented = true

        let alert = NSAlert()
        alert.messageText = "Rename channel"
        alert.informativeText = "Enter a new name for this channel. Leave it empty to use the original name."
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = currentName
        field.placeholderString = originalName
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        let finish: (NSApplication.ModalResponse) -> Void = { response in
            isPresented = false
            if response == .alertFirstButtonReturn {
                onConfirm(field.stringValue)
            }
        }
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            alert.beginSheetModal(for: window, completionHandler: finish)
        } else {
            finish(alert.runModal())
        }
    }
}
