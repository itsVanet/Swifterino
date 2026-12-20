import AppKit

/// The list's right-click menu for one message. Built at click time, so what
/// it offers always reflects the current selection and moderator role.
enum ChatContextMenu {
    static func make(
        for message: TwitchMessage,
        isMentionsFeed: Bool,
        selectedText: String?,
        store: ChannelStore
    ) -> NSMenu {
        let menu = NSMenu()
        if let selected = selectedText, !selected.isEmpty {
            menu.addItem(ClosureMenuItem(title: "Copy selection", symbol: "text.cursor") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(selected, forType: .string)
            })
            menu.addItem(.separator())
        }
        if isMentionsFeed {
            menu.addItem(ClosureMenuItem(title: "Go to message", symbol: "arrow.right.circle") {
                store.showMessage(message)
            })
        }
        menu.addItem(ClosureMenuItem(title: "Copy message", symbol: "doc.on.doc") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(message.text, forType: .string)
        })
        if !isMentionsFeed, message.acceptsReplies {
            menu.addItem(ClosureMenuItem(title: "Reply to message", symbol: "arrowshape.turn.up.left") {
                store.composeReply(to: message)
            })
        }
        // Moderators and the broadcaster can delete any ordinary message.
        // The menu is built at click time, so when the stored role says we
        // can't, quietly re-check it: it may be out of date (a role changed
        // while the app was open), and the next right-click then shows the
        // item.
        if message.isDeletableChatLine, !message.isDeleted {
            if store.canModerate(in: message.channel) {
                menu.addItem(.separator())
                menu.addItem(ClosureMenuItem(title: "Pin message", symbol: "pin") {
                    store.pinMessage(id: message.id, in: message.channel)
                })
                menu.addItem(ClosureMenuItem(title: "Delete message", symbol: "trash") {
                    store.deleteMessage(id: message.id, in: message.channel)
                })
            } else {
                store.refreshSelfState(for: message.channel, minimumInterval: 30)
            }
        }
        return menu
    }
}

/// A menu item that runs a closure, so the list's right-click menu needs no
/// target object.
final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, symbol: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
    }

    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func fire() { handler() }
}
