# VibeArbor — Soumission App Store Connect & Notes de Review

Ce document regroupe :
1. **Section 1 (Français)** : la checklist opérationnelle de soumission pour Bertrand (Team `5VQE5755TC`) et le résumé complet de l'audit **Release 1.0 (`M14`)**.
2. **Section 2 (English)** : le texte prêt à copier-coller dans le champ **App Review Information → Notes** d'App Store Connect.

---

## Section 1 — Checklist de soumission pour Bertrand (Français)

### 1. Capabilities Apple Developer Portal (Team `5VQE5755TC`)

Avant d'archiver en Release pour App Store Connect / TestFlight, vérifier dans **Apple Developer Portal → Certificates, Identifiers & Profiles → Identifiers** :

- **Entitlements mémoire avancés** à activer **uniquement sur l'App ID principal** (`Config/App.entitlements`, sous *Additional Capabilities* dans le portail Apple Developer) :
  - `com.apple.developer.kernel.increased-memory-limit`
  - `com.apple.developer.kernel.extended-virtual-addressing`
  - Identifiant concerné : `app.vibearbor.ios` (`VibeArborApp`) uniquement — Apple restreint ces deux entitlements noyau à l'application principale et les rejette dans les profils de provisioning `.appex` (`Config/WorkerExtension.entitlements`, `Config/FileProvider.entitlements` et `Config/Widgets.entitlements` ne déclarent donc que l'App Group).
- **App Group** `group.app.vibearbor.ios` à associer aux **6 App ID** de l'application :
  - `app.vibearbor.ios` (`Config/App.entitlements`)
  - `app.vibearbor.ios.bun-worker` (`Config/WorkerExtension.entitlements`)
  - `app.vibearbor.ios.git-worker` (`Config/WorkerExtension.entitlements`)
  - `app.vibearbor.ios.agent-worker` (`Config/WorkerExtension.entitlements`)
  - `app.vibearbor.ios.fileprovider` (`Config/FileProvider.entitlements`)
  - `app.vibearbor.ios.widgets` (`Config/Widgets.entitlements`)
- Vérifier `DEVELOPMENT_TEAM = 5VQE5755TC` dans `Config/Local.xcconfig` avant `xcodegen generate` et archivage.

### 2. Parcours de soumission recommandé : TestFlight Externe d'abord

- Soumettre d'abord un build Archive vers **TestFlight → Testeurs externes** afin de déclencher une première **Beta App Review** humaine par Apple.
- Cela permet de valider en amont la conformité des 3 extensions ExtensionKit (`bun-worker`, `git-worker`, `agent-worker`), des entitlements mémoire, de `PrivacyInfo.xcprivacy` et du flux StoreKit 2 avant la soumission App Store finale.

### 3. Débloquer VibeArbor Pro à vie sur ton propre iPad (Promo Code officiel)

1. Dans **App Store Connect → VibeArbor → Achats intégrés (In-App Purchases) → `app.vibearbor.pro.lifetime` → Promo Codes**, générer **1 Promo Code officiel** pour le produit non-consommable `app.vibearbor.pro.lifetime`.
2. Installer le build TestFlight (ou App Store) sur ton iPad.
3. Ouvrir le paywall VibeArbor Pro, appuyer sur le bouton **« Redeem Offer / Promo Code »** (qui présente la feuille native StoreKit `.offerCodeRedemption`), puis saisir le code généré.
4. Aucun mécanisme de déblocage `#if DEBUG` n'existe en Release : l'activation passe exclusivement par StoreKit 2.

### 4. Rappel technique `vibearbor-git` & Export Compliance (Chiffrement)

- **Transport HTTPS** : actif et opérationnel via Apple `SecureTransport` (`https=yes`).
- **Transport SSH in-process (`libssh2` + OpenSSL vendored `no-dso`)** : actif et opérationnel (`ssh=yes`), compilé statiquement dans `VibeArborGit.xcframework` / `GitCommandWorker.appex` sans `dlopen`, `fork`, `exec` ni `posix_spawn`.
- **Clés SSH & `known_hosts`** : génération via `ssh-keygen` (ed25519 / ecdsa) avec stockage strictement local dans le Keychain (`ThisDeviceOnly`), authentification en mémoire (`Cred::ssh_key_from_memory`), et vérification d'empreinte hôte **TOFU** persistée dans `VibeArborInternal.noindex/db/known_hosts` (rejet MITM en cas de changement d'empreinte).
- **Export Compliance (Chiffrement & déclaration ANSSI)** : `ITSAppUsesNonExemptEncryption` est positionné à `false` dans `Apps/VibeArborApp/Info.plist` (chiffrement de transport standard HTTPS/TLS + SSH open-source `libssh2`/OpenSSL `no-dso`, aucun algorithme propriétaire). La déclaration préalable française auprès de l'ANSSI a été acceptée le **31/12/2026** (**dossier n° 36408545**, attestation archivée dans `docs/anssi/Attestation-Declaration-ANSSI-36408545-VibeArbor.pdf` et récépissé de dépôt dans `docs/anssi/Attestation-Depot-ANSSI-36408545-VibeArbor.pdf`). La déclaration d'encryption correspondante a été créée dans App Store Connect et l'attestation ANSSI y a été téléversée (`assetDeliveryState = COMPLETE`).

### 5. Résumé de l'audit binaire Release 1.0 (`M14` — 6 binaires Mach-O & ressources)

Audit automatisé validé par `scripts/audit-release-1.0.sh` sur le build Release `generic/platform=iOS` (`build/DerivedData-M14Release/Build/Products/Release-iphoneos/VibeArborApp.app`) : **`FINAL_M14_RELEASE_AUDIT_PASS` (29/29 vérifications réussies)**.

- **Métadonnées `Info.plist`, icône & manifests de confidentialité** :
  - `CFBundleShortVersionString = 1.0`, `CFBundleVersion = 1`, `UIDeviceFamily = [2]` (iPad uniquement), `UIRequiredDeviceCapabilities = [arm64, metal, ipad-minimum-performance-m1]`.
  - `ITSAppUsesNonExemptEncryption = false`, `NSFaceIDUsageDescription` présent, `NSLocalNetworkUsageDescription` présent, `NSAppTransportSecurity:NSAllowsLocalNetworking = true` (zéro `NSAllowsArbitraryLoads`).
  - `Assets.car` présent (`CFBundleIcons~ipad:CFBundlePrimaryIcon:CFBundleIconName = AppIcon`), icône source `Apps/VibeArborApp/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png` vérifiée (`1024×1024`, opaque, `hasAlpha = no`, format `png`).
  - **6/6 `PrivacyInfo.xcprivacy` OK** (`plutil -lint` valide, `NSPrivacyTracking = false`, `NSPrivacyCollectedDataTypes` vide `0` sur `VibeArborApp` + les 5 `.appex`).
  - **6/6 `strings` CLEAN** : zéro fuite DEBUG ou smoke (`Dev: Unlock Pro`, `M5_SMOKE_ALL_PASS`–`M12_SMOKE_ALL_PASS`, `auto-m1-smoke`–`auto-m12-smoke`, `debug-open-*`, `debug-force-readonly`, `debug-screenshot-mode`, `sk-secret-smoke`, `m9-smoke-probe`) dans aucun des 6 binaires Release.
- **Ressources embarquées intégrales (tailles exactes)** :
  - **`OmpRuntime/`** (strictement **3 fichiers**, `24 641 734` octets au total) : `index.html` (`495` o), `omp-ios.bundle.js` (`11 039 920` o / `10,53 MiB` — `@oh-my-pi/pi-coding-agent` v19.8.15 + `InteractiveMode` + `AppFrame` + `StatusLineHost` + statusline pastel OpenRouter à 4 presets + `MCPManager` + `AgentSession` + `SessionManager` + `web_fetch`/`web_search` + `modelCatalog` dynamique + `omp.configSync`/`modelOverrides`/`CostGate`), et `pi_natives.wasm32-wasip1.wasm` (`13 601 319` o / `12,97 MiB`). Servi exclusivement depuis `Bundle.main` via `OmpSchemeHandler` (`vibearbor-omp://local`) sous CSP stricte `'wasm-unsafe-eval'` avec VFS 3 couches confiné (`/_va_bridge/vfs/*`), persistance SQLite `omp_kv`, MCP HTTP/SSE uniquement (`stdio` rejeté) et client OpenRouter natif Swift.
  - **`BunRuntime/`** (strictement **3 fichiers** dans `VibeArborApp.app/BunRuntime` et `BunRuntimeWorker.appex/BunRuntime`, `850 391` octets au total) : `tailwind-v3-compiler.js` (`399 385` o), `tailwind-v4-compiler.js` (`446 383` o) et `vite-client.js` (`4 623` o), exécutés avec `Apple JavaScriptCore` + `SQLite3` (authorizer bloquant `ATTACH DATABASE` / `load_extension`) et le moteur Rust `oxc` + serveur HTTP/WebSocket HMR (`VibeArborRuntime.xcframework`, patch `oxc-browserslist-ios` zéro-`fork`).
  - **`VibeArborCore_VibeArborCore.bundle/StatsWeb/`** (strictement **4 fichiers**, `1 176 353` octets au total — répertoire renommé depuis `Resources/` pour conformité `codesign` des bundles plats iOS) : `favicon.ico` (`5 421` o), `index.css` (`56 085` o), `index.html` (`840` o) et `index.js` (`1 114 007` o), servis localement par `OmpStatsServer` (`127.0.0.1` + SSE).
  - **Police terminal Nerd Font** : `HackNerdFontMono-Regular.ttf` (`2 778 948` o, déclarée dans `UIAppFonts`, PostScript `HackNFM-Regular`) et notice `LICENSE-HackNerdFont.txt` (`5 270` o).
- **Compression RTK Rust, Réseau contrôlé, Réglages & Personnalisation Oh My Pi (Jalons M9 à M11)** :
  - `NativeRTKOutputFilter` in-process (`VibeArborShell`, plafonds `24 000` / `48 000` car.), `WebFetchService` / `WebSearchService` sur `URLSession` natif avec garde SSRF (`FetchURLSecurityPolicy`), blocage des redirections 3xx, `ACPPermissionPolicy` par domaine/fournisseur et `NetworkAuditLog` borné (200 entrées, zéro fuite de secret).
  - Réglages `NavigationSplitView` 2 colonnes (`⌘,`), `ProviderModelCatalogService` (timeout 20 s, plafond 8 Mio, `x-goog-api-key` Gemini, cache non-secret `provider-model-catalogs.json`), ATS local + Tailscale HTTPS (`https://<host>.ts.net`, rejet de `http://100.64.0.0/10`), Keychain `ThisDeviceOnly` + Face ID (`.biometryCurrentSet`), `OmpConfigurationStore` / `WorkspaceAgentsDocStore` et export/import `.omp-profile.zip` pur Swift + `zlib` (`OmpProfileArchiveService`, expurgé de tout secret).
- **Simplification Paradev, Arborescence M12.3, Polissage Tactile M13 & Tableau de bord `/stats` :**
  - **M12.3** : explorateur de fichiers hiérarchique façon Paradev avec glisser-déposer tactile/trackpad, suppression intégrale du panneau `Pages` et de son code mort, et purge complète de l'ancien code/doc Chat ACP (Oh My Pi s'exécute exclusivement en Terminal TUI dans `SplitPaneTreeView`).
  - **M13** : barres d'outils uniformes icône seule `36×36 pt` (`PaneIconButton`), panneaux latéraux gauche (`240–460 pt`) et droit (`0,22–0,65`) redimensionnables et persistants, menu Play (`play.fill`) pour les scripts `package.json`, et compteur `Changes +N −M` dans le pied de barre latérale gauche.
  - **Tableau de bord OMP `/stats`, serveurs dev concurrents & terminaux persistants** : serveur loopback `127.0.0.1` + SSE `OmpStatsServer` servant l'interface React `StatsWeb/` (garde DNS-rebinding `Host` + confinement strict des symlinks y compris transcriptions enfants), allocation multi-serveurs auto-port (`5173` → `5174`…, max 6 LRU avec HMR isolé par port), et `TerminalSessionStore` préservant les sessions PTY entre changements de worktree/onglet.

| Binaire Mach-O | Taille Release | Statut `nm -u -m` | Symboles détectés (`_fork`/`_exec*`/`_posix_spawn`/`_popen`/`_system`/`_ptrace`/`_dlopen`/`_dlsym`/`MAP_JIT`) |
|---|---|---|---|
| `VibeArborApp` | `45 084 512` o (`43M`) | **CLEAN (source & `.o`)** | Uniquement `_dlopen (from libSystem)`, `_dlsym (from libSystem)` et `_sqlite3_exec (from libsqlite3)`. |
| `BunRuntimeWorker` | `19 333 952` o (`18M`) | **CLEAN (zéro `_fork`/`_exec*`/`_posix_spawn`)** | Uniquement `_dlopen (from libSystem)`, `_dlsym (from libSystem)` et `_sqlite3_exec (from libsqlite3)`. |
| `GitCommandWorker` | `8 459 888` o (`8.1M`) | **CLEAN** | `(none)` — Aucun symbole restreint *(y compris avec `libssh2` + OpenSSL `no-dso` activés)*. |
| `AgentRuntimeWorker` | `3 271 328` o (`3.1M`) | **CLEAN** | `(none)` — Aucun symbole restreint. |
| `VibeArborFileProvider` | `11 955 136` o (`11M`) | **CLEAN (source & `.o`)** | Uniquement `_dlsym (from libSystem)` et `_sqlite3_exec (from libsqlite3)`. |
| `VibeArborWidgets` | `2 744 496` o (`2.6M`) | **CLEAN** | `(none)` — Aucun symbole restreint. |

---

## Section 2 — Ready-to-Paste App Store Connect Review Notes (English)

Copy and paste everything inside the block below into **App Store Connect → App Review Information → Notes**:

```text
VibeArbor — App Review Notes

1. App Overview & Hardware Target
VibeArbor is a local-first software development IDE built specifically for M-series iPads (requiring arm64, metal, and ipad-minimum-performance-m1 in UIRequiredDeviceCapabilities, with UIDeviceFamily = [2] iPad-only, CFBundleShortVersionString = 1.0, CFBundleVersion = 1, and opaque 1024x1024 AppIcon). It features a focused split-pane desktop-inspired layout: a resizable left Projects & Worktrees sidebar (with a live Changes +N -M footer counter), a primary split-pane Oh My Pi Terminal TUI & persistent terminal workspace, and a resizable toggleable Right Sidebar hosting secondary developer panes (hierarchical Code Editor with drag-and-drop, Git Changes, local Web Browser preview with Mini-DevTools and package.json Play script runner, and Terminal) alongside Settings and Orchestration sheets. It lets developers clone and inspect Git repositories across parallel worktrees, edit local source files, run persistent local terminals and bundled JavaScript/TypeScript tooling (including concurrent auto-port dev servers), preview local web output, inspect local /stats metrics, and optionally invoke Bring-Your-Own-Key (BYOK) AI coding workflows.

2. Guideline 2.5.2 Compliance (Bundled Signed Runtimes, Zero OTA Code Download)
- All native frameworks and runtimes embedded in the app bundle (VibeArborShell, VibeArborGit with statically linked libssh2 + OpenSSL no-dso for Git over SSH/HTTPS, VibeArborRuntime with oxc + oxc-browserslist-ios zero-fork patch, VibeArborOmpNatives) are compiled ahead of time, signed with the app bundle, and executed strictly inside sandboxed ExtensionKit workers (BunRuntimeWorker, GitCommandWorker, AgentRuntimeWorker).
- The BunRuntimeWorker extension (and host bundle) embeds immutable JavaScript tooling under `BunRuntime/` (strictly 3 files, 850,391 bytes total: `tailwind-v3-compiler.js` 399,385 B, `tailwind-v4-compiler.js` 446,383 B, and `vite-client.js` 4,623 B) alongside Apple JavaScriptCore + SQLite3 (with an authorizer blocking ATTACH DATABASE / load_extension) and the in-process Rust `oxc` + loopback Vite/Bun HTTP/HMR engine (`VibeArborRuntime.xcframework`, supporting up to 6 concurrent LRU auto-port dev servers 5173 -> 5174... with per-port isolated HMR). Native desktop tools/binaries (`remotion`, `ffmpeg`, `playwright`, `docker`) and native npm addons are explicitly rejected inside the iPadOS sandbox.
- The Oh My Pi v19.8.15 agent runtime (`@oh-my-pi/pi-coding-agent` v19.8.15 — strictly 3 files, 24,641,734 bytes total: `OmpRuntime/index.html` 495 B, `OmpRuntime/omp-ios.bundle.js` 11,039,920 B / 10.53 MiB, and `OmpRuntime/pi_natives.wasm32-wasip1.wasm` 13,601,319 B / 12.97 MiB) is compiled ahead of time, bundled immutably inside VibeArborApp.app, and executed strictly as a Terminal TUI in an offline-locked WKWebView served exclusively via OmpSchemeHandler on vibearbor-omp://local with a strict CSP (script-src 'self' vibearbor-omp: 'wasm-unsafe-eval'; connect-src 'self' vibearbor-omp:). Workspace files are bridged through a confined 3-layer VFS (`/_va_bridge/vfs/*` with a per-launch CSPRNG token and strict worktree/config containment), agent metadata is persisted natively in SQLite (`omp_kv`), and MCP integrations support Streamable HTTP / HTTP+SSE only (`OmpMCPClient` injects Swift Keychain headers and rejects `stdio` subprocesses).
- The integrated `/stats` dashboard is served strictly locally over loopback `127.0.0.1` + SSE (`OmpStatsServer`) using the bundled upstream React assets under `VibeArborCore_VibeArborCore.bundle/StatsWeb/` (strictly 4 files, 1,176,353 bytes total: `favicon.ico` 5,421 B, `index.css` 56,085 B, `index.html` 840 B, `index.js` 1,114,007 B) with a DNS-rebinding Host header guard and strict symlink containment (including child transcripts).
- Optional OpenRouter budget/usage limits shown in the embedded statusline are fetched strictly in native Swift (`OpenRouterKeyInfoClient` -> `GET https://openrouter.ai/api/v1/key`, redirects blocked, strict JSON budget/spend allowlist). Optional dynamic model catalog discovery (`ProviderModelCatalogService`) uses native Swift `URLSession` with strict 3xx redirect blocking, an 8 MiB streaming cap, `x-goog-api-key` header auth for Gemini, and a non-secret disk cache (`provider-model-catalogs.json`). User-authored Oh My Pi customization (`config.yml`, `models.yml`, `vibearbor-profile.json`, `agents/*.md`, `skills/*/SKILL.md`, `prompts/*.md`, and per-worktree `AGENTS.md` / `CLAUDE.md`) is managed strictly secret-free on local storage via `OmpConfigurationStore` and `WorkspaceAgentsDocStore` with symlink rejection and sandbox containment; portable `.omp-profile.zip` export and previewed import use pure Swift + `zlib` (`OmpProfileArchiveService`, zero external archive subprocesses, automatic secret scrubbing, Zip-Slip/symlink/size-limit guards). All LLM HTTP requests, optional BYOK web search keys (Brave/Tavily/Exa), and BYOK API keys stay strictly in native Swift (`UnifiedLLMClient` / `WebSearchService` + Keychain `ThisDeviceOnly`, with `NSFaceIDUsageDescription` declared for optional biometric gating); raw API keys never enter JavaScript memory.
- In-process pure-Rust RTK output filtering (`NativeRTKOutputFilter` inside `VibeArborShell`) compacts verbose CLI outputs with strict per-tool caps (24,000 chars default, 48,000 chars for `read`) without spawning subprocesses or making network requests.
- Outbound agent/terminal HTTP requests (`web_fetch`, sandboxed `curl`, and optional BYOK `web_search`) execute strictly through native Swift `URLSession` (`WebFetchService`, `WebSearchService`) with SSRF protection (`FetchURLSecurityPolicy`), streaming download caps (2 MiB for `web_fetch`/`curl`, 1 MiB for `web_search`), 15s timeouts, strict HTTP redirect blocking on credentialed `web_search` calls, per-domain / per-provider `ACPPermissionPolicy` scoping (`web-search:<provider>` isolated from `web_fetch` domains), and a bounded 200-entry `NetworkAuditLog` that redacts query parameters, userinfo, and API keys.
- The integrated terminal bundles `HackNerdFontMono-Regular.ttf` (2,778,948 bytes, registered via `UIAppFonts`, PostScript name `HackNFM-Regular`) along with `LICENSE-HackNerdFont.txt` (5,270 bytes, MIT / Bitstream Vera / DejaVu / Nerd Fonts MIT license) so developer glyphs and powerline/Nerd symbols render offline without network font downloads.
- VibeArbor does NOT download, patch, or execute any external native binaries, plugins, or executable code over the air.
- Release 1.0 Binary Audit (`build/DerivedData-M14Release`, `FINAL_M14_RELEASE_AUDIT_PASS` 29/29 checks):
  * `VibeArborApp` (45,084,512 B / 43M): only `_dlopen (from libSystem)`, `_dlsym (from libSystem)`, `_sqlite3_exec (from libsqlite3)`.
  * `BunRuntimeWorker` (19,333,952 B / 18M): only `_dlopen (from libSystem)`, `_dlsym (from libSystem)`, `_sqlite3_exec (from libsqlite3)`.
  * `GitCommandWorker` (8,459,888 B / 8.1M): `(none)` — zero restricted symbols.
  * `AgentRuntimeWorker` (3,271,328 B / 3.1M): `(none)` — zero restricted symbols.
  * `VibeArborFileProvider` (11,955,136 B / 11M): only `_dlsym (from libSystem)`, `_sqlite3_exec (from libsqlite3)`.
  * `VibeArborWidgets` (2,744,496 B / 2.6M): `(none)` — zero restricted symbols.
  * All 6 binaries contain zero DEBUG/smoke strings (`strings -a` clean, including `debug-screenshot-mode`).

3. Guideline 3.1.1 & 3.1.2 Compliance (StoreKit 2 Subscriptions & Promo-Code Lifetime)
- Subscriptions and entitlements are handled exclusively via Apple StoreKit 2:
  * VibeArbor Pro Monthly (app.vibearbor.pro.monthly) — 9.99 €/month (localized per App Store storefront currency), includes a 14-day free introductory trial.
  * VibeArbor Pro Yearly (app.vibearbor.pro.yearly) — 99.99 €/year (localized per App Store storefront currency; paywall dynamically displays the savings percentage vs. 12 monthly payments, e.g., 17%), includes a 14-day free introductory trial.
  * VibeArbor Pro Lifetime (app.vibearbor.pro.lifetime) — not sold publicly on the paywall; redeemable exclusively via App Store offer / promo codes (.offerCodeRedemption).
- Cancelling early during the 14-day free trial or an active billing period preserves full Pro access until the expiration date.
- When a trial or subscription expires without renewal, VibeArbor transitions cleanly to "Read & Export Only" mode: users keep full access to browse files, view diffs/transcripts, search, and export their local repositories as ZIP archives, while code mutation and runtime execution remain locked until an active entitlement is restored.
- Includes native StoreKit "Redeem Offer / Promo Code" support (.offerCodeRedemption) and standard Restore Purchases.
- Zero #if DEBUG unlock bypasses exist in Release builds.

4. Guideline 2.4.1 / 2.5.1 / 2.5.4 & Privacy Compliance
- iPad-only experience (TARGETED_DEVICE_FAMILY = 2, ipad-minimum-performance-m1) supporting multi-window scenes, Files app integration via VibeArborFileProvider, and ActivityKit Live Activities via VibeArborWidgets.
- PrivacyInfo.xcprivacy is bundled in the main app and all 5 extensions (6/6 valid), declaring NSPrivacyTracking = false and zero collected user data (NSPrivacyCollectedDataTypes is empty). BYOK API keys, Git tokens, and SSH private keys are stored strictly on-device in Apple Keychain (ThisDeviceOnly) and are never sent to any developer backend. Git SSH uses in-memory Keychain credentials and persistent TOFU known_hosts host-key verification (rejecting mismatches).
- Standard transport encryption only: HTTPS/TLS via Apple SecureTransport and standard open-source SSH via statically linked libssh2 + OpenSSL (no-dso) for user-initiated Git operations; no proprietary or custom cryptography. ITSAppUsesNonExemptEncryption is set to false in Info.plist (subject to final App Store Connect export compliance confirmation). French ANSSI declaration accepted on 2026-12-31 (dossier #36408545; attestation uploaded in App Store Connect).
- No abusive or undeclared UIBackgroundModes are used.

5. DPLA §3.3.1B Compliance (IDE Web Preview)
- The integrated WKWebView + Mini-DevTools preview pane is strictly an IDE developer preview targeting local loopback / user-authored web files (with NSAllowsLocalNetworking = true for opt-in local dev servers, zero NSAllowsArbitraryLoads). All code being previewed is user-owned and editable inside the IDE.

6. Reviewer Demo Instructions & Test Credentials
- Demo Git Repository (`vibearbor-demo-app`, HTTPS): [INSERT_PUBLIC_DEMO_GIT_HTTPS_URL]
- Optional Reviewer BYOK API Key (OpenRouter, free-tier, $0 spend limit): [key]
- Authorized Reviewer Model: `z-ai/glm-5.3-20260816:free`
- 90-Second Demo Walkthrough Video: [INSERT_90S_DEMO_VIDEO_URL]

Suggested Review Walkthrough (using `vibearbor-demo-app`):
1. Launch VibeArbor on an M-series iPad and inspect the StoreKit 2 paywall (Monthly 9.99 €/month or Yearly 99.99 €/year with dynamic savings badge, both with a 14-day free trial, Restore Purchases, Redeem Offer / Promo Code, or "Continue in Read & Export Only Mode").
2. Clone the `vibearbor-demo-app` Git repository using the HTTPS URL above (tap `+` in the left Projects & Worktrees sidebar) and verify its files appear in the hierarchical Code Editor (`⌘1`).
3. Run `bun install` and `bun test` in the integrated terminal (`src/metrics.test.ts` — 3 unit tests), or tap the Play (`▶`) button in the toolbar to launch `bun run dev` and inspect the live "VibeArbor Task & Benchmark Board" local web preview in the Right Sidebar Browser pane (`⌘3`) with Mini-DevTools.
4. Edit a source file (e.g., `src/App.tsx` or `src/metrics.ts`), inspect the live left-sidebar `Changes +N -M` counter and the Right Sidebar Changes diff pane (`⌘2`), and create a parallel worktree via the repository's `+` button.
5. Configure the provided OpenRouter test key to try the Oh My Pi Terminal TUI workflow and `/stats` dashboard (or test "Read & Export Only" ZIP export behavior):
   a. Open Settings (gear icon at the bottom of the left sidebar, or `⌘,`).
   b. Select "Oh My Pi (AI Agent)" in the Settings sidebar, then tap "AI Providers (BYOK / LAN)".
   c. Under "Add Provider", set "Provider Type" to "OpenRouter" ("Display Name": `OpenRouter` and "Endpoint Base URL": `https://openrouter.ai/api/v1` fill automatically).
   d. Paste `[key]` into "API Key (Stored ThisDeviceOnly)" (stored strictly on-device in Apple Keychain).
   e. Expand "Advanced (Optional Default Model)" and enter `z-ai/glm-5.3-20260816:free` (the test key is strictly restricted to this free model).
   f. Tap "Save Provider", then optionally tap "Test" on the saved OpenRouter entry to verify `Connection OK (OpenRouter)`.
   g. Close Settings (`Done`), return to the "Oh My Pi" Terminal TUI tab to send a prompt, and optionally open `/stats` (or tap the bar-chart icon) to inspect the local analytics dashboard.
```
