# Agents

- Layout: `core/` (Rust core, YoIP; tests in `core/tests/`), `apps/ios/`, `apps/android/`, `apps/cli/`, `services/`, `dev/`. The server
  is Oy (github.com/chriopter/Oy), as are the protocol (OyIP) and the client core: change them there. For work across
  both, `dev/oy-local.sh on`; never commit a `[patch]`.
- Wire strings (headers `yo-*`, well-known paths, HKDF labels, type numbers) never change.
- The repository is public: never commit secrets, keys, device ids, addresses or personal names. Machine settings go
  in ignored files (`apps/ios/dev/local.env`). One exception: the app's credit line names Yo's owner and
  operator as justyo.co's imprint does ("Yo by Or Arbel, operated by Christopher Eller").
- No AI attribution in commits.

## iOS (`ios`)

- SwiftUI only, iOS 26, Swift 6. Use the system's own parts wherever iOS has one (NavigationStack, toolbar, its
  Liquid Glass buttons, sheets, search, menus) and keep the Yo look (Flat UI rows, Montserrat Bold, Amethyst) to
  the content. Build your own control only where iOS has none.
- Build on Linux with xtool, install with `apps/ios/dev/push.sh` over Wi-Fi; see README.md, iOS.
