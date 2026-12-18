# Swifterino

A native macOS client for Twitch chat, built to stay smooth with many busy chats open at once.

Written in Swift and SwiftUI, with no third-party dependencies.

## Features

- Split view with several channels side by side
- 7TV, BTTV and FrankerFaceZ emotes, plus 7TV paints and badges
- Mentions feed, whispers, pinned messages and in-chat search
- Replies, user cards, and slash commands for moderation
- Popup overlay, emote picker and customizable hotkeys

## Download

Get the latest `Swifterino.dmg` from the [Releases](../../releases) page.

**Requires macOS 27 or later.**

### Opening the app (it is not notarized)

Swifterino is not signed with a paid Apple Developer ID, so macOS blocks it on first launch. This is expected. To open it:

1. Open the DMG and drag **Swifterino** into **Applications**.
2. Try to open it once. macOS will refuse.
3. Go to **System Settings → Privacy & Security**, scroll down, and click **Open Anyway** next to Swifterino. Confirm with your password.

Or, in Terminal:

```bash
xattr -dr com.apple.quarantine /Applications/Swifterino.app
```

The full source is in this repository, so you can read it or build the app yourself.

## Build from source

1. Clone the repo and open `TwitchChatClient.xcodeproj` in Xcode.
2. Select the **Swifterino** target → **Signing & Capabilities**, choose your own Team, and change the Bundle Identifier to one of your own.
3. (Optional) Register your own app at [dev.twitch.tv/console/apps](https://dev.twitch.tv/console/apps) with the OAuth Redirect URL `http://localhost:3000`, and put its Client ID in `Swifterino/Config/AppConfig.swift`. A Client ID is public, so the included one works too, but your own avoids sharing rate limits.
4. Press **Run**.

## Privacy

Your Twitch login token is stored only in your own macOS Keychain and is never included in the code or sent anywhere except to Twitch.

## Notes

- Swifterino is an unofficial project and is not affiliated with or endorsed by Twitch.
- Pinned messages use an undocumented Twitch endpoint that may change or stop working without notice.

## Credits

- `VariableBlur.swift` is a macOS port of [VariableBlur](https://github.com/nikstar/VariableBlur) by Nikita Starshinov (MIT), itself based on [VariableBlurView](https://github.com/jtrivedi/VariableBlurView).
- Emotes and badges come from [7TV](https://7tv.app), [BetterTTV](https://betterttv.com) and [FrankerFaceZ](https://www.frankerfacez.com). All emotes belong to their respective creators.
