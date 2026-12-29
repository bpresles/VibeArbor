# VibeArbor

**VibeArbor** is a 100% native SwiftUI local-first IDE built for **M-series iPads** (`iPadOS 26.0+`, `>= 8 GB RAM`). It combines Git worktree workflows, a customizable split-pane workspace, a bundled JavaScript/TypeScript & Vite dev-server runtime, a pure-Rust shell and Git engine, and the **Oh My Pi (`omp`)** coding agent TUI — all engineered to comply strictly with **Apple App Store Review Guideline 2.5.2**.

- Zero virtual machines, zero containers, zero JIT outside `WKWebView`
- Zero `fork`, `exec`, `posix_spawn`, or `dlopen` calls in app/worker source code
- Zero over-the-air downloads of native binaries or executable plugins
- Zero telemetry, analytics, or developer backend — secrets stay strictly in device-only Apple Keychain (`ThisDeviceOnly`)

<p align="center">
  <img src="docs/app-store-screenshots/ipad-13-01-workspace-dark.png" alt="VibeArbor Dark Mode Workspace on iPad Pro 13-inch" width="48%" />
  <img src="docs/app-store-screenshots/ipad-13-02-changes-light.png" alt="VibeArbor Light Mode Changes & Oh My Pi TUI on iPad Pro 13-inch" width="48%" />
</p>

---

## Key Features

### Workspace & Editor
- **Projects & Worktrees (worktree-first)** — Compact sidebar (`WorkspacesSidebarView`) listing cloned repositories and parallel Git worktrees with search, sorting, status indicators, and a `NewWorktreeSheet` offering conventional branch naming (`feat/…`, `fix/…`, `hotfix/…`) or a filterable local/remote branch picker.
- **Customizable Split-Pane Shell** — Resizable & persistent Left (`240–460 pt`) and Right (`22%–65%`) sidebars, split-right / split-down component chooser menus, icon-only `36×36 pt` touch toolbars (`PaneIconButton`) with iPadOS pointer hover, and keyboard shortcuts (`⌘K`, `⌘,`, `⌘1–⌘3`, `⌘B`, `⌘T`, `⌃⌘S`).
- **Code Editor & Hierarchical File Tree** — Collapsible hierarchical file tree with single-child folder compaction, Git status badges (`M`, `A`, `U`, `D`), inline search, folder/file creation, context menus, and native drag & drop.
- **Git Changes & Diff Viewer** — Unified diff cards (including untracked files), individual and global Expand/Collapse controls, compact single-line file filter `Menu`, left-sidebar `Changes +N −M` summary counter, staging, committing, pushing, and PR creation (GitHub & GitLab).
- **Local Browser Preview & `package.json` Scripts** — Integrated `WKWebView` with Mini-DevTools (Console, Network, responsive viewports), LAN exposure toggle, clickable terminal URLs (open in Right Sidebar or Safari), and a Play (`play.fill`) menu to launch `package.json` scripts in a split terminal.

### Embedded Runtimes & Terminal
- **Pure-Rust POSIX Shell & RTK Compression** — In-process `vibearbor-shell` (custom pure-Rust POSIX shell, zero forks) with built-in `rg`/`grep`/`find`/`jq` utilities, sandbox confinement, and in-process Rust **RTK** output compression (`rtk status`, `rtk gain`, `rtk on`, `rtk off`).
- **Native Git + SSH + HTTPS** — In-process `vibearbor-git` (`libgit2` + statically linked `libssh2` & OpenSSL `no-dso`) with Keychain-stored SSH keys, in-memory auth, and persistent TOFU `known_hosts` verification.
- **Bundled JS/TS/Vite Runtime** — Apple `JavaScriptCore` + `SQLite3` (with `ATTACH`/`load_extension` blocked) paired with `vibearbor-runtime` (`oxc_parser`, `oxc_transformer`, `oxc_resolver`, Tailwind v3/v4 compiler assets, npm tarball extraction with Guideline 2.5.2 binary gating), native **`bun.lock`** compatibility with live progress output, and **`Bun.serve`** support.
- **Concurrent Auto-Port Dev Servers** — Multiple workspaces can run live Vite/Bun dev servers simultaneously (up to 6 LRU-managed servers) with automatic port fallback (`5173` → `5174` → …) and per-port isolated HMR WebSockets.
- **Persistent Terminal Sessions** — `SwiftTerm`-backed terminals (`HackNerdFontMono-Regular.ttf` bundled offline) preserve scrollback and live sessions across project, worktree, and tab switches via `TerminalSessionStore`.

### Oh My Pi (`omp`) Coding Agent (Terminal TUI)
- **Bundled `omp` v19.8.15** — Runs offline-locked inside `WKWebView` (`vibearbor-omp://local`) under strict CSP (`'wasm-unsafe-eval'`), bridged to the active worktree through a confined 3-layer VFS (`OmpVfsBridge`) and native SQLite (`omp_kv`) storage.
- **BYOK Cloud, Local LAN & Tailscale HTTPS** — Configure Cloud API keys, OpenAI/Anthropic-compatible endpoints, or local servers (Ollama, LM Studio, `tailscale serve` `https://*.ts.net`), with optional **Face ID** biometric Keychain gating (`.biometryCurrentSet`) and automatic dynamic model discovery (`ProviderModelCatalogService`).
- **Customization & Portability** — Manage model roles, context window overrides (`128K`/`200K`/`1M`), custom agents (`agents/*.md`), skills (`skills/<slug>/SKILL.md`), prompt templates (`prompts/<slug>.md`), worktree `AGENTS.md`/`CLAUDE.md`, fine-grained approval rules, and secret-scrubbed **`.omp-profile.zip`** import/export (pure Swift + `zlib`).
- **Light & Dark Mode + Pastel Statusline** — Theme-aware ANSI-256 statusline (`P_DARK` / `P_LIGHT`) with optional native Swift OpenRouter budget/usage limits and 4 display presets.
- **Authentic `/stats` Dashboard** — Type `/stats` (or `/stats --port <N>`) in OMP or tap the bar-chart icon (`chart.bar.fill`) between **Changes** and **Browser** to launch the bundled upstream React analytics dashboard served over loopback `127.0.0.1` + SSE (`OmpStatsServer`, strict `Host` DNS-rebinding guard and symlink containment).
- **HTTP/SSE MCP & Controlled Outbound Web** — Supports Streamable HTTP and HTTP+SSE MCP servers (Swift-injected auth headers; `stdio` rejected per Guideline 2.5.2), plus SSRF-guarded `web_fetch`/`curl` and BYOK `web_search` (Brave/Tavily/Exa) with domain-scoped permissions and a redacted `NetworkAuditLog`.

### iPadOS Integration & Monetization
- **Files App & Live Activities** — `VibeArborFileProvider` exposes local workspaces (excluding `*.noindex` internal storage) in the iPadOS Files app; `VibeArborWidgets` displays live agent status via ActivityKit.
- **StoreKit 2 & Graceful Read-Only Mode** — `VibeArbor Pro` Monthly (`9.99 €/mo`) and Yearly (`99.99 €/yr`, dynamic savings badge) subscriptions with 14-day free introductory trials, localized per storefront currency, plus promo-code-only Lifetime access (`.offerCodeRedemption`). When expired, the app degrades cleanly to **Read & Export Only** mode so local code remains browsable, searchable, and exportable as ZIP.

---

## Requirements

- **Runtime hardware:** M-series iPad (`arm64`, `metal`, `ipad-minimum-performance-m1`), `>= 8 GB RAM`, **iPadOS 26.0+**
- **Development machine:** macOS with **Xcode 27.3+**, **Swift 6.2+** (all SwiftPM packages declare `swift-tools-version: 6.2`), **XcodeGen** (`2.38+`), **Rust** (`rustup` with `aarch64-apple-ios` and `aarch64-apple-ios-sim` targets), and **Bun** (`1.2+`)

---

## Repository Layout

```text
.
├── Apps/
│   ├── VibeArborApp/               # Main SwiftUI iPadOS app (app.vibearbor.ios)
│   ├── Shared/BunRuntimeHost/      # Shared dev-server coordinator & RustRuntimeFFIAdapter
│   └── Extensions/
│       ├── BunRuntimeWorker/       # ExtensionKit JS/TS/Vite worker
│       ├── GitCommandWorker/       # ExtensionKit Git/SSH/HTTPS worker
│       ├── AgentRuntimeWorker/     # ExtensionKit agent natives worker
│       ├── VibeArborFileProvider/  # Files.app FileProvider extension
│       └── VibeArborWidgets/       # ActivityKit Live Activity widget extension
├── Packages/
│   ├── VibeArborContracts/         # Shared DTOs, XPC protocols & settings contracts
│   ├── VibeArborCore/              # Runtime, Git/SSH, LLM/MCP, OmpStats (+ StatsWeb/), Security, SQLite
│   └── VibeArborUI/                # SwiftUI IDE panes, Settings, SplitPaneTree, TerminalPaneView
├── Native/
│   ├── crates/                     # Rust crates: vibearbor-shell, vibearbor-git, vibearbor-runtime, omp-natives-ios, vibearbor-ffi-smoke
│   ├── include*/                   # C ABI headers & module maps (`include/`, `include-shell/`, `include-git/`, `include-omp/`)
│   ├── omp-ios/                    # Embedded Oh My Pi JS bundle, shims, StatsWeb builder & tests
│   └── scripts/                    # XCFramework & runtime asset build scripts
├── Config/                         # Base.xcconfig, entitlements & StoreKit config (Local.xcconfig gitignored)
├── scripts/
│   └── audit-release-1.0.sh        # Automated Release 1.0 binary, plist, privacy & symbol audit
├── docs/
│   ├── PLAN_IMPLEMENTATION_MVP.md  # Detailed milestone roadmap (M0–M14, FR)
│   ├── ETUDE_FAISABILITE_IPADOS.md # iPadOS feasibility & App Store compliance study (FR)
│   ├── APP_STORE_REVIEW_NOTES.md   # Submission checklist (FR) & App Review notes (EN)
│   ├── APP_STORE_SUBMISSION_CHECKLIST.md # Human-only App Store Connect checklist (FR)
│   ├── legal/                      # Self-contained HTML5 privacy policy, terms & support pages
│   ├── demo-repo/vibearbor-demo-app/ # Lightweight React + Vite + TS + bun:test demo repo template
│   └── app-store-screenshots/      # Clean 13" (2064×2752) & 11" (1668×2420) iPad Pro captures
└── project.yml                     # XcodeGen project specification
```

---

## Building From Source

1. **Configure local signing overrides** (gitignored):

   Create `Config/Local.xcconfig`:
   ```xcconfig
   DEVELOPMENT_TEAM = YOUR_APPLE_TEAM_ID
   ```

2. **Prepare external/offline build prerequisites:**

   - Clone `oh-my-pi` (`v19.8.15`) into the gitignored `Native/vendor/oh-my-pi` directory and run `(cd Native/vendor/oh-my-pi && bun install)` so `build-omp-ios.sh` and `bun run build:stats` can bundle the upstream runtime and `/stats` React client.
   - Because `build-shell-ios.sh`, `build-git-ios.sh`, and `build-omp-natives-ios.sh` invoke `cargo build --offline`, populate your local Cargo cache first on a clean machine (e.g. `cargo fetch --manifest-path Native/crates/<crate>/Cargo.toml`).

3. **Build native XCFrameworks and bundled runtime assets:**

   ```bash
   ./Native/scripts/build-shell-ios.sh
   ./Native/scripts/build-git-ios.sh
   ./Native/scripts/build-runtime-ios.sh
   ./Native/scripts/build-bun-runtime-assets.sh
   ./Native/scripts/build-omp-natives-ios.sh
   ./Native/scripts/build-omp-ios.sh
   (cd Native/omp-ios && bun run build:stats)
   ```

4. **Generate the Xcode project:**

   ```bash
   xcodegen generate
   ```

5. **Build in Xcode or via `xcodebuild`:**

   Open `VibeArbor.xcodeproj` and select the `VibeArborApp` scheme (configured with `Config/VibeArbor.storekit` for local StoreKit 2 testing), or run an unsigned Release build:

   ```bash
   xcodebuild \
     -project VibeArbor.xcodeproj \
     -scheme VibeArborApp \
     -configuration Release \
     -destination 'generic/platform=iOS' \
     -derivedDataPath build/DerivedData-M14Release \
     -jobs 4 \
     -skipPackagePluginValidation \
     CODE_SIGNING_ALLOWED=NO \
     build
   ```

---

## Testing & Release Audit

```bash
# Rust crates
cargo test --manifest-path Native/crates/vibearbor-shell/Cargo.toml --target-dir Native/target-shell
cargo test --manifest-path Native/crates/vibearbor-git/Cargo.toml --target-dir Native/target-git
cargo test --manifest-path Native/crates/vibearbor-runtime/Cargo.toml --target-dir Native/target-runtime

# Swift packages
swift test --package-path Packages/VibeArborContracts
swift test --package-path Packages/VibeArborCore --no-parallel

# Embedded Oh My Pi runtime bundle & demo repository unit tests
(cd Native/omp-ios && bun test-bundle.ts)
bun test docs/demo-repo/vibearbor-demo-app/src/metrics.test.ts

# Automated Release 1.0 audit (Info.plist, AppIcon, entitlements, 6/6 PrivacyInfo.xcprivacy,
# StatsWeb flat-bundle signing guard, 6/6 nm -u -m Guideline 2.5.2 & 6/6 strings leak checks)
./scripts/audit-release-1.0.sh build/DerivedData-M14Release/Build/Products/Release-iphoneos/VibeArborApp.app
```

---

## Documentation & Release Kit

- [Implementation Roadmap (`PLAN_IMPLEMENTATION_MVP.md`, FR)](docs/PLAN_IMPLEMENTATION_MVP.md)
- [iPadOS Feasibility Study (`ETUDE_FAISABILITE_IPADOS.md`, FR)](docs/ETUDE_FAISABILITE_IPADOS.md)
- Static legal & support pages: [`docs/legal/`](docs/legal/) (`privacy-policy.html`, `terms-of-service.html`, `support.html`)
- Public demo repository template: [`docs/demo-repo/vibearbor-demo-app/`](docs/demo-repo/vibearbor-demo-app/)

---

## Acknowledgments

VibeArbor builds on open-source projects including [Oh My Pi](https://github.com/can1357/oh-my-pi), [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm), `libgit2`, `libssh2`, OpenSSL, `oxc`, Tailwind CSS, and Hack Nerd Font Mono (see `LICENSE-HackNerdFont.txt` bundled in the app).

---

## License

Copyright © 2026 Bertrand Presles. All rights reserved.

An open-source license may be selected if and when this repository is published publicly.
