# VibeArbor — Soumission App Store Connect & Notes de Review

Ce document regroupe :
1. **Section 1 (Français)** : la checklist opérationnelle de soumission pour Bertrand (Team `5VQE5755TC`).
2. **Section 2 (English)** : le texte prêt à copier-coller dans le champ **App Review Information → Notes** d'App Store Connect.

---

## Section 1 — Checklist de soumission pour Bertrand (Français)

### 1. Capabilities Apple Developer Portal (Team `5VQE5755TC`)

Avant d'archiver en Release pour App Store Connect / TestFlight, vérifier dans **Apple Developer Portal → Certificates, Identifiers & Profiles → Identifiers** :

- **Entitlements mémoire avancés** à activer **uniquement sur l'App ID principal** (`Config/App.entitlements`, sous *Additional Capabilities* dans le portail Apple Developer) :
  - `com.apple.developer.kernel.increased-memory-limit`
  - `com.apple.developer.kernel.extended-virtual-addressing`
  - Identifiant concerné : `app.vibearbor.ios` (`VibeArborApp`) uniquement — Apple restreint ces deux entitlements noyau à l'application principale et les rejette dans les profils de provisioning `.appex` (`Config/WorkerExtension.entitlements` ne déclare donc plus que l'App Group).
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
- **Export Compliance (à vérifier lors de la soumission App Store Connect)** : `ITSAppUsesNonExemptEncryption` est positionné à `false` dans `Apps/VibeArborApp/Info.plist` (chiffrement de transport standard HTTPS/TLS + SSH open-source `libssh2`/OpenSSL, aucun algorithme propriétaire). Avant la mise en ligne, vérifier le questionnaire Export Compliance d'App Store Connect ainsi que l'exemption/déclaration française (ANSSI) applicable au chiffrement de transport SSH embarqué (`libssh2` / OpenSSL) — voir la documentation Apple *Complying with Encryption Export Regulations*.

### 5. Résumé de l'audit binaire Release Mach-O (`nm -u -m`) des 6 binaires (Jalons M7 à M11)

Audit validé sur le build Release `generic/platform=iOS` (`build/DerivedData-M11Release/Build/Products/Release-iphoneos/VibeArborApp.app`) après toutes les modifications M11.3 :
- **OmpRuntime embarqué (Jalons M7, M9, M10.3 & M11)** : `OmpRuntime/index.html` (`495 o`), `OmpRuntime/omp-ios.bundle.js` (`10,52 Mio` / `10 777,5 Ko` / `11 036 203 octets` — `@oh-my-pi/pi-coding-agent` complet + `InteractiveMode` + `AppFrame` + `StatusLineHost` + statusline pastel OpenRouter à 4 presets + `MCPManager` + `AgentSession` + `SessionManager` v19.8.15 + outils `web_fetch`/`web_search` + `modelCatalog` dynamique + `omp.configSync`/`modelOverrides`/`CostGate`), et `OmpRuntime/pi_natives.wasm32-wasip1.wasm` (`12,97 Mio` / `13 601 319 octets`). Servi exclusivement depuis `Bundle.main` via `OmpSchemeHandler` (`vibearbor-omp://local`) sous CSP stricte `'wasm-unsafe-eval'` :
  - **VFS 3 couches** (`OmpVfsBridge` + `OmpSchemeHandler` `/_va_bridge/vfs/*` avec jeton CSPRNG + confinement strict worktree/`ompConfigRoot` et exclusion de `VibeArborInternal.noindex/db/`),
  - **Persistance SQLite `omp_kv`** (`AgentStorage`, `HistoryStorage`, `SessionIndex` hydratés et flushés en natif),
  - **MCP HTTP Streamable & HTTP+SSE uniquement** (`OmpMCPClient` avec injection d'en-têtes Keychain côté Swift et rejet explicite de `stdio` — zéro sous-processus, zéro secret Keychain en mémoire JS),
  - **Statusline pastel OpenRouter sécurisée** (`OpenRouterKeyInfoClient` interroge `GET https://openrouter.ai/api/v1/key` côté Swift avec la clé Keychain `ThisDeviceOnly`, blocage strict des redirections HTTP et allowlist stricte des champs de budget/dépense — aucune clé ni métadonnée sensible exposée au JS).
- **Compression RTK Rust in-process & Réseau sortant contrôlé (Jalon M9)** :
  - **RTK in-process (`VibeArborShell`)** : `NativeRTKOutputFilter` (FFI Rust pur `vibearbor_shell_rtk_*` sans sous-processus ni réseau) + commandes intégrées `rtk status` / `rtk gain` / `rtk on` / `rtk off` avec plafonds stricts par outil (`24 000` caractères par défaut, `48 000` pour `read`).
  - **Client réseau natif Swift `URLSession` (`WebFetchService` / `curl` / `WebSearchService`)** : remplace tout `curl` externe par un client `URLSession` éphémère avec protection SSRF (`FetchURLSecurityPolicy` bloquant schémas dangereux, localhost/LAN/CGNAT/link-local/métadonnées cloud et HTTP en clair), plafond streaming (`2 Mio` pour `web_fetch`/`curl`, `1 Mio` pour `web_search`), timeout `15 s`, et blocage strict de toutes les redirections HTTP 3xx pour `WebSearchService` (BYOK Brave/Tavily/Exa avec clés stockées exclusivement en Keychain `ThisDeviceOnly` sans jamais entrer en mémoire JS).
  - **Politique de permissions par domaine & journal d'audit (`ACPPermissionPolicy` + `NetworkAuditLog`)** : approbation `Approve for session` isolée par domaine (`docs.rs` ≠ `other.example.com`) et par fournisseur de recherche (`web-search:<provider>` sans jamais approuver `web_fetch`), et journal borné à 200 entrées (`NetworkAuditLog`) expurgeant paramètres de requête, identifiants et clés API.
- **BunRuntime & `VibeArborRuntime.xcframework` embarqués dans `BunRuntimeWorker.appex` (Jalon M8)** :
  - **Ressources JS `BunRuntime/`** (`850 391 octets` / `~830,5 Kio` au total) : `BunRuntime/tailwind-v4-compiler.js` (`446 383 octets`), `BunRuntime/tailwind-v3-compiler.js` (`399 385 octets`, chargé paresseusement uniquement pour les directives `@tailwind`), et `BunRuntime/vite-client.js` (`4 623 octets`, client HMR `/__vibearbor_hmr` + overlay d'erreurs).
  - **Moteur natif `VibeArborRuntime.xcframework`** : compile statiquement `oxc_parser` / `oxc_transformer` / `oxc_resolver`, le bundler de dépendances (`dep_bundler`), le scanner Tailwind (`tailwind_scan`), l'extracteur d'archives npm (`tar_extract` avec blocage des binaires natifs Guideline 2.5.2), et le serveur HTTP/1.1 Keep-Alive + WebSocket HMR local (`http.rs` / `vite_server.rs` / `ws.rs`), avec le patch **`oxc-browserslist-ios`** (zéro `fork`/`exec`/`posix_spawn` — `_fork`, `_execvp` et `_posix_spawnp` intégralement éliminés en Release).
  - **Exécution JS/TS & `tsc` sécurisée** : `VibeArborJSRuntime` (`Apple JavaScriptCore` + `SQLite3` avec authorizer bloquant `ATTACH DATABASE` / `DETACH` / `load_extension`), `Bun.serve` in-process via `http.rs` (`mode: "bun_serve"`), et `TypeScriptCheckerRunner` exécutant `node_modules/typescript/lib/typescript.js` dans un `JSContext` jetable (`autoreleasepool`, garde mémoire `>= 700 MiB` via `os_proc_available_memory()`).
- **Police terminal Nerd Font embarquée** : `HackNerdFontMono-Regular.ttf` (`~2,65 Mio` / `2 778 948 octets`, déclarée dans `UIAppFonts`, nom PostScript `HackNFM-Regular`) avec sa notice `LICENSE-HackNerdFont.txt` (`5 270 octets`, licences MIT / Bitstream Vera / DejaVu / Nerd Fonts MIT).
- **Refonte Réglages iPadOS, découverte dynamique des modèles & sécurité biométrique (Jalon M10)** :
  - **NavigationSplitView 2 colonnes modale** (`.presentationSizing(.page)`, `⌘,`) séparant clairement *Git & Forges* (`user.name`/`user.email`, clés SSH Keychain `ThisDeviceOnly`, `known_hosts` TOFU, GitHub/GitLab) et *Oh My Pi (AI Agent)* (providers BYOK/LAN & ordre de priorité, `web_search`, RTK, serveurs MCP HTTP/SSE avec miroir `mcp.json` sans secret).
  - **Découverte dynamique des modèles autorisés (`ProviderModelCatalogService`)** via `URLSession` natif Swift (blocage des redirections 3xx, plafond streaming 8 Mio, timeout 20 s, header `x-goog-api-key` exclusif pour Gemini, cache disque non-secret `provider-model-catalogs.json`, propagation de `contextWindow` / `maxTokens` / `reasoning` / `vision` / tarifs vers `ModelRegistryShim`).
  - **ATS Tailscale & Face ID** : `NSAllowsLocalNetworking = true` (zéro `NSAllowsArbitraryLoads`), rejet explicite de `http://100.64.0.0/10` au profit de `tailscale serve` en `https://<host>.ts.net`, et déclaration `NSFaceIDUsageDescription` dans `Info.plist` pour les clés protégées par `.biometryCurrentSet`.
- **Personnalisation Oh My Pi sans secrets & transfert `.omp-profile.zip` pur Swift + `zlib` (Jalon M11)** :
  - `OmpConfigurationStore` et `WorkspaceAgentsDocStore` gèrent `config.yml`, `models.yml`, `vibearbor-profile.json`, `agents/*.md`, `skills/<slug>/SKILL.md`, `prompts/<slug>.md`, ainsi que `AGENTS.md` / `CLAUDE.md` par worktree avec confinement strict, rejet des symlinks et évaluation des règles `OmpApprovalRule` dans `ACPPermissionPolicy` (sans jamais pouvoir contourner les limites sandbox, `VibeArborInternal.noindex/db/` ni les fichiers `.env`/`.pem`/`.key`).
  - `OmpProfileArchiveService` assure l'export/aperçu/import d'archives `.omp-profile.zip` en pur Swift + `zlib` (sans sous-processus `zip`/`unzip`), en expurgeant automatiquement toute clé API/token/en-tête sensible (`scrubSecrets`) et en bloquant Zip-Slip, symlinks, entrées chiffrées et dépassements de taille ; l'export reste disponible en mode *Lecture & Export seul* tandis que l'import et l'édition `AGENTS.md` sont désactivés.
- **Simplification ergonomique façon Paradev Desktop & création worktree-first (Jalon M12)** :
  - Suppression complète de l'ancienne UI *Chat ACP* (`ChatPane`) et des entrées redondantes de la barre latérale gauche : la colonne gauche affiche uniquement **Projects & Worktrees** (`WorkspacesSidebarView`, filtrant `.noindex` et dossiers cachés, avec recherche, tri déterministe, bouton `+` tactile `≥ 44×44 pt`, création **worktree-first** `NewWorktreeSheet` avec pré-remplissage conventionnel `feat/…`, sélecteur filtrable de branches locales/distantes, suivi automatique des branches distantes dans `vibearbor-git`, indicateurs d'état et menus contextuels) ainsi que le pied de barre **Settings** (`⌘,`) et la pilule **Orchestration** (modale `.sheet`, `≥ 44×44 pt`).
  - Zone principale unifiée (`SplitPaneTreeView` ouvrant automatiquement l'onglet TUI **Oh My Pi** sur le worktree actif, menus Split Right / Split Down à choix de composant et masquage contextuel de `Equalize Splits` sur panneau unique) et accès rapide 1 tap aux panneaux secondaires (**Code Editor**, **Changes**, **Browser**, **Pages**, **Terminal**) via le **Right Sidebar** (`⌘1`–`⌘4`, `⌘B`, `⌘T`, `⌘D`/`⌘⇧D`, `⌘K`).
- Les **6 bundles** embarquent chacun un `PrivacyInfo.xcprivacy` valide (`plutil -lint OK`), `Assets.car` est présent (`CFBundleIcons~ipad:CFBundlePrimaryIcon:CFBundleIconName = AppIcon`), et aucune chaîne DEBUG (`Dev: Unlock Pro`, `M5_SMOKE_ALL_PASS`, `auto-m5-smoke`, `M6_SMOKE_ALL_PASS`, `auto-m6-smoke`, `M7_SMOKE_ALL_PASS`, `auto-m7-smoke`, `M8_SMOKE_ALL_PASS`, `auto-m8-smoke`, `M9_SMOKE_ALL_PASS`, `auto-m9-smoke`, `m9-smoke-probe`, `M10_SMOKE_ALL_PASS`, `auto-m10-smoke`, `M11_SMOKE_ALL_PASS`, `auto-m11-smoke`, `M12_SMOKE_ALL_PASS`, `auto-m12-smoke`, `sk-secret-smoke`, `debug-open-settings`, `debug-settings-category`, `debug-open-omp-tui`, `debug-open-right-sidebar`, `debug-open-new-worktree`, `debug-open-paywall`) n'est présente dans aucun des 6 binaires Release (`build/DerivedData-M12Release`, `RELEASE_DEBUG_MENU_STRIPPED`, `FINAL_M12_RELEASE_AUDIT_PASS`).

| Binaire | Statut `nm -u -m` | Symboles détectés (`_fork`/`_exec*`/`_posix_spawn`/`_popen`/`_system`/`_ptrace`/`_dlopen`/`_dlsym`/`MAP_JIT`) |
|---|---|---|
| `VibeArborApp` | **CLEAN (source & `.o`)** | Uniquement `_dlopen (from libSystem)`, `_dlsym (from libSystem)` et `_sqlite3_exec (from libsqlite3)`. |
| `BunRuntimeWorker` | **CLEAN (zéro `_fork`/`_exec*`/`_posix_spawn`)** | Uniquement `_dlopen (from libSystem)`, `_dlsym (from libSystem)` et `_sqlite3_exec (from libsqlite3)`. |
| `GitCommandWorker` | **CLEAN** | `(NONE)` — Aucun symbole restreint *(y compris avec `libssh2` + OpenSSL `no-dso` activés)*. |
| `AgentRuntimeWorker` | **CLEAN** | `(NONE)` — Aucun symbole restreint. |
| `VibeArborFileProvider` | **CLEAN (source & `.o`)** | Uniquement `_dlsym (from libSystem)` et `_sqlite3_exec (from libsqlite3)`. |
| `VibeArborWidgets` | **CLEAN** | `(NONE)` — Aucun symbole restreint. |

---

## Section 2 — Ready-to-Paste App Store Connect Review Notes (English)

Copy and paste everything inside the block below into **App Store Connect → App Review Information → Notes**:

```text
VibeArbor — App Review Notes

1. App Overview & Hardware Target
VibeArbor is a local-first software development IDE built specifically for M-series iPads (requiring arm64, metal, and ipad-minimum-performance-m1 in UIRequiredDeviceCapabilities). It features a focused split-pane desktop-inspired layout: a left Projects & Worktrees sidebar, a primary split-pane Oh My Pi TUI & terminal workspace, and a toggleable Right Sidebar hosting secondary developer panes (Code Editor, Git Changes, local Web Browser preview with DevTools, and Local Pages) alongside Settings and Orchestration sheets. It lets developers clone and inspect Git repositories across parallel worktrees, edit local source files, run a local terminal and bundled JavaScript/TypeScript tooling, preview local web output, and optionally invoke Bring-Your-Own-Key (BYOK) AI coding workflows.

2. Guideline 2.5.2 Compliance (Bundled Signed Runtimes, Zero OTA Code Download)
- All native frameworks and runtimes embedded in the app bundle (VibeArborShell, VibeArborGit with statically linked libssh2 + OpenSSL no-dso for Git over SSH/HTTPS, VibeArborRuntime with oxc + oxc-browserslist-ios zero-fork patch, VibeArborOmpNatives) are compiled ahead of time, signed with the app bundle, and executed strictly inside sandboxed ExtensionKit workers (BunRuntimeWorker, GitCommandWorker, AgentRuntimeWorker).
- The BunRuntimeWorker extension embeds immutable JavaScript tooling under `BunRuntime/` (`tailwind-v4-compiler.js` 446,383 bytes, lazy `tailwind-v3-compiler.js` 399,385 bytes, and `vite-client.js` 4,623 bytes) alongside Apple JavaScriptCore + SQLite3 (with an authorizer blocking ATTACH DATABASE / load_extension) and the in-process Rust `oxc` + loopback Vite/Bun HTTP/HMR engine (`VibeArborRuntime.xcframework`). Native desktop tools/binaries (`remotion`, `ffmpeg`, `playwright`, `docker`) and native npm addons are explicitly rejected inside the iPadOS sandbox.
- The Oh My Pi v19.8.15 agent runtime (`@oh-my-pi/pi-coding-agent` v19.8.15 — `OmpRuntime/index.html` 495 B, `OmpRuntime/omp-ios.bundle.js` 10.52 MiB / 11,036,203 bytes, and `OmpRuntime/pi_natives.wasm32-wasip1.wasm` 12.97 MiB / 13,601,319 bytes) is compiled ahead of time, bundled immutably inside VibeArborApp.app, and executed in an offline-locked WKWebView served exclusively via OmpSchemeHandler on vibearbor-omp://local with a strict CSP (script-src 'self' vibearbor-omp: 'wasm-unsafe-eval'; connect-src 'self' vibearbor-omp:). Workspace files are bridged through a confined 3-layer VFS (`/_va_bridge/vfs/*` with a per-launch CSPRNG token and strict worktree/config containment), agent metadata is persisted natively in SQLite (`omp_kv`), and MCP integrations support Streamable HTTP / HTTP+SSE only (`OmpMCPClient` injects Swift Keychain headers and rejects `stdio` subprocesses). Optional OpenRouter budget/usage limits shown in the embedded statusline are fetched strictly in native Swift (`OpenRouterKeyInfoClient` -> `GET https://openrouter.ai/api/v1/key`, redirects blocked, strict JSON budget/spend allowlist). Optional dynamic model catalog discovery (`ProviderModelCatalogService`) uses native Swift `URLSession` with strict 3xx redirect blocking, an 8 MiB streaming cap, `x-goog-api-key` header auth for Gemini, and a non-secret disk cache (`provider-model-catalogs.json`). User-authored Oh My Pi customization (`config.yml`, `models.yml`, `vibearbor-profile.json`, `agents/*.md`, `skills/*/SKILL.md`, `prompts/*.md`, and per-worktree `AGENTS.md` / `CLAUDE.md`) is managed strictly secret-free on local storage via `OmpConfigurationStore` and `WorkspaceAgentsDocStore` with symlink rejection and sandbox containment; portable `.omp-profile.zip` export and previewed import use pure Swift + `zlib` (`OmpProfileArchiveService`, zero external archive subprocesses, automatic secret scrubbing, Zip-Slip/symlink/size-limit guards). All LLM HTTP requests, optional BYOK web search keys (Brave/Tavily/Exa), and BYOK API keys stay strictly in native Swift (`UnifiedLLMClient` / `WebSearchService` + Keychain `ThisDeviceOnly`, with `NSFaceIDUsageDescription` declared for optional biometric gating); raw API keys never enter JavaScript memory.
- In-process pure-Rust RTK output filtering (`NativeRTKOutputFilter` inside `VibeArborShell`) compacts verbose CLI outputs with strict per-tool caps (24,000 chars default, 48,000 chars for `read`) without spawning subprocesses or making network requests.
- Outbound agent/terminal HTTP requests (`web_fetch`, sandboxed `curl`, and optional BYOK `web_search`) execute strictly through native Swift `URLSession` (`WebFetchService`, `WebSearchService`) with SSRF protection (`FetchURLSecurityPolicy`), streaming download caps (2 MiB for `web_fetch`/`curl`, 1 MiB for `web_search`), 15s timeouts, strict HTTP redirect blocking on credentialed `web_search` calls, per-domain / per-provider `ACPPermissionPolicy` scoping (`web-search:<provider>` isolated from `web_fetch` domains), and a bounded 200-entry `NetworkAuditLog` that redacts query parameters, userinfo, and API keys.
- The integrated terminal bundles `HackNerdFontMono-Regular.ttf` (~2.65 MiB, registered via `UIAppFonts`, PostScript name `HackNFM-Regular`) along with `LICENSE-HackNerdFont.txt` (MIT / Bitstream Vera / DejaVu / Nerd Fonts MIT license) so developer glyphs and powerline/Nerd symbols render offline without network font downloads.
- VibeArbor does NOT download, patch, or execute any external native binaries, plugins, or executable code over the air.
- VibeArbor application and extension source code contains zero calls to fork, exec, posix_spawn, or dlopen (Release `nm -u -m` on `build/DerivedData-M12Release` shows zero restricted symbols in `GitCommandWorker`, `AgentRuntimeWorker`, and `VibeArborWidgets`; only libSystem `_dlopen`/`_dlsym` and libsqlite3 `_sqlite3_exec` appear in `VibeArborApp`, `BunRuntimeWorker`, and `VibeArborFileProvider`). All execution operates strictly on user-owned, user-editable local workspace files.

3. Guideline 3.1.1 & 3.1.2 Compliance (StoreKit 2 Subscriptions & Promo-Code Lifetime)
- Subscriptions and entitlements are handled exclusively via Apple StoreKit 2:
  * VibeArbor Pro Monthly (app.vibearbor.pro.monthly) — 9 €/month (localized per App Store storefront currency), includes a 14-day free introductory trial.
  * VibeArbor Pro Yearly (app.vibearbor.pro.yearly) — 90 €/year (localized per App Store storefront currency; paywall dynamically displays the savings percentage vs. 12 monthly payments, e.g., 17%), includes a 14-day free introductory trial.
  * VibeArbor Pro Lifetime (app.vibearbor.pro.lifetime) — not sold publicly on the paywall; redeemable exclusively via App Store offer / promo codes (.offerCodeRedemption).
- Cancelling early during the 14-day free trial or an active billing period preserves full Pro access until the expiration date.
- When a trial or subscription expires without renewal, VibeArbor transitions cleanly to "Read & Export Only" mode: users keep full access to browse files, view diffs/transcripts, search, and export their local repositories as ZIP archives, while code mutation and runtime execution remain locked until an active entitlement is restored.
- Includes native StoreKit "Redeem Offer / Promo Code" support (.offerCodeRedemption) and standard Restore Purchases.
- Zero #if DEBUG unlock bypasses exist in Release builds.

4. Guideline 2.4.1 / 2.5.1 / 2.5.4 & Privacy Compliance
- iPad-only experience (TARGETED_DEVICE_FAMILY = 2, ipad-minimum-performance-m1) supporting multi-window scenes, Files app integration via VibeArborFileProvider, and ActivityKit Live Activities via VibeArborWidgets.
- PrivacyInfo.xcprivacy is bundled in the main app and all 5 extensions, declaring NSPrivacyTracking = false and zero collected user data (NSPrivacyCollectedDataTypes is empty). BYOK API keys, Git tokens, and SSH private keys are stored strictly on-device in Apple Keychain (ThisDeviceOnly) and are never sent to any developer backend. Git SSH uses in-memory Keychain credentials and persistent TOFU known_hosts host-key verification (rejecting mismatches).
- Standard transport encryption only: HTTPS/TLS via Apple SecureTransport and standard open-source SSH via statically linked libssh2 + OpenSSL (no-dso) for user-initiated Git operations; no proprietary or custom cryptography. ITSAppUsesNonExemptEncryption is set to false in Info.plist (subject to final App Store Connect export compliance confirmation).
- No abusive or undeclared UIBackgroundModes are used.

5. DPLA §3.3.1B Compliance (IDE Web Preview)
- The integrated WKWebView + Mini-DevTools preview pane is strictly an IDE developer preview targeting local loopback / user-authored web files (with NSAllowsLocalNetworking = true for opt-in local dev servers). All code being previewed is user-owned and editable inside the IDE.

6. Reviewer Demo Instructions & Test Credentials
- Demo Git Repository (HTTPS): [INSERT_PUBLIC_DEMO_GIT_HTTPS_URL]
- Optional Reviewer BYOK API Key (usage-capped for review): [INSERT_CAPPED_REVIEWER_API_KEY_OR_PROVIDER]
- 90-Second Demo Walkthrough Video: [INSERT_90S_DEMO_VIDEO_URL]

Suggested Review Walkthrough:
1. Launch VibeArbor on an M-series iPad and inspect the StoreKit 2 paywall (Monthly 9 €/month or Yearly 90 €/year with dynamic savings badge, both with a 14-day free trial, Restore Purchases, Redeem Offer / Promo Code, or "Continue in Read & Export Only Mode").
2. Open or clone the demo Git repository using the URL above (or create a local workspace from the onboarding screen).
3. Browse files, edit a source file, view Git status/diff in the Changes pane or Code Editor via the Right Sidebar (⌘1 / ⌘2), and run a command in the integrated terminal / Bun runtime pane.
4. Optionally paste the reviewer BYOK API key in Settings (stored strictly in on-device Keychain) to test the Oh My Pi agent workflow, or test "Read & Export Only" ZIP export behavior.
```
