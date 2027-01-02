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

### 3. Débloquer VibeArbor Pro à vie sur ton propre iPad (Achat public ou Promo Code officiel)

1. Le plan **VibeArbor Pro Lifetime** (`app.vibearbor.pro.lifetime`, **299,99 €**, achat unique non-consommable) est désormais affiché publiquement sur le paywall StoreKit 2 aux côtés des abonnements Mensuel (`9,99 €/mois`) et Annuel (`99,99 €/an`), avec tarification StoreKit 2 dynamique (zéro prix fallback `€` codé en dur) et liens HTTPS cliquables en pied de page (`Terms of Use`, `Privacy Policy`, `Apple EULA`).
2. Pour débloquer sur ton propre iPad via Promo Code : dans **App Store Connect → VibeArbor → Achats intégrés (In-App Purchases) → `app.vibearbor.pro.lifetime` → Promo Codes**, générer **1 Promo Code officiel** pour le produit non-consommable `app.vibearbor.pro.lifetime`.
3. Installer le build TestFlight (ou App Store) sur ton iPad, ouvrir le paywall VibeArbor Pro, appuyer sur **« Redeem Offer / Promo Code »** (`.offerCodeRedemption`), puis saisir le code généré.
4. Aucun mécanisme de déblocage `#if DEBUG` n'existe en Release : l'activation passe exclusivement par StoreKit 2.

### 4. Rappel technique `vibearbor-git` & Export Compliance (Chiffrement)

- **Transport HTTPS** : actif et opérationnel via Apple `SecureTransport` (`https=yes`).
- **Transport SSH in-process (`libssh2` + OpenSSL vendored `no-dso`)** : actif et opérationnel (`ssh=yes`), compilé statiquement dans `VibeArborGit.xcframework` / `GitCommandWorker.appex` sans `dlopen`, `fork`, `exec` ni `posix_spawn`.
- **Clés SSH & `known_hosts`** : génération via `ssh-keygen` (ed25519 / ecdsa) avec stockage strictement local dans le Keychain (`ThisDeviceOnly`), authentification en mémoire (`Cred::ssh_key_from_memory`), et vérification d'empreinte hôte **TOFU** persistée dans `VibeArborInternal.noindex/db/known_hosts` (rejet MITM en cas de changement d'empreinte).
- **Export Compliance (Chiffrement & déclaration ANSSI)** : `ITSAppUsesNonExemptEncryption` est positionné à `false` dans `Apps/VibeArborApp/Info.plist` (chiffrement de transport standard HTTPS/TLS + SSH open-source `libssh2`/OpenSSL `no-dso`, aucun algorithme propriétaire), **en attente de l'attribution du `ITSEncryptionExportComplianceCode` par Apple**. La déclaration préalable française auprès de l'ANSSI a été acceptée le **31/12/2026** (**dossier n° 36408545**, attestation archivée dans `docs/anssi/Attestation-Declaration-ANSSI-36408545-VibeArbor.pdf` et récépissé de dépôt dans `docs/anssi/Attestation-Depot-ANSSI-36408545-VibeArbor.pdf`). La déclaration d'encryption correspondante a été créée dans App Store Connect et l'attestation ANSSI y a été téléversée (`assetDeliveryState = COMPLETE`). Penser également à vérifier le questionnaire **Age Rating** dans App Store Connect (P1-5).

### 5. Résumé de l'audit binaire Release 1.0 (Build 19 — `45/45 FINAL_M14_RELEASE_AUDIT_PASS`)

Audit automatisé validé par `scripts/audit-release-1.0.sh` sur l'archive Release `generic/platform=iOS` (`build/VibeArbor-1.0-build19.xcarchive/Products/Applications/VibeArborApp.app`). Taille totale du bundle `VibeArborApp.app` : **`160,00 MiB`** (`163 836 KiB` ≤ 260 MiB), `BunRuntimeWorker` Mach-O : **`14,90 MiB`** (`15 622 544` o ≤ 25 MiB).

- **Métadonnées `Info.plist`, icône & manifests de confidentialité** :
  - `CFBundleShortVersionString = 1.0`, `CFBundleVersion` lu dynamiquement depuis `CURRENT_PROJECT_VERSION` dans `Config/Base.xcconfig` (actuellement `19`), `UIDeviceFamily = [2]` (iPad uniquement), `UIRequiredDeviceCapabilities = [arm64, metal, ipad-minimum-performance-m1]`.
  - `ITSAppUsesNonExemptEncryption = false` (en attente de `ITSEncryptionExportComplianceCode` Apple — dossier ANSSI `36408545`), `NSFaceIDUsageDescription` présent, `NSLocalNetworkUsageDescription` présent, `NSAppTransportSecurity:NSAllowsLocalNetworking = true` (zéro `NSAllowsArbitraryLoads`).
  - `Assets.car` présent (`CFBundleIcons~ipad:CFBundlePrimaryIcon:CFBundleIconName = AppIcon`), icône source `Apps/VibeArborApp/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png` vérifiée (`1024×1024`, opaque, `hasAlpha = no`, format `png`).
  - **6/6 `PrivacyInfo.xcprivacy` OK** (`plutil -lint` valide, `NSPrivacyTracking = false`, `NSPrivacyCollectedDataTypes` vide `0` sur `VibeArborApp` + les 5 `.appex`, `NSPrivacyAccessedAPITypes` renseigné sur `VibeArborApp`).
  - **6/6 `strings` CLEAN** : zéro fuite DEBUG, smoke ou proxy tiers non autorisé dans aucun des 6 binaires Release ; `otool -L` exempt de `/System/Library/PrivateFrameworks/`.
- **Ressources embarquées & moteurs natifs** :
  - **`OmpRuntime/`** (strictement **3 fichiers** non exécutables : `index.html`, `omp-ios.bundle.js`, `pi_natives.wasm32-wasip1.wasm` — Build 19 / OMP `19.9.2` : `24 719 812` octets au total, zéro chaîne `omp pass` / `Stencil Cloud` / `/v1/media/`). Servi exclusivement depuis `Bundle.main` via `OmpSchemeHandler` (`vibearbor-omp://local`) sous CSP stricte `'wasm-unsafe-eval'` avec VFS 3 couches confiné (`/_va_bridge/vfs/*`), persistance SQLite `omp_kv`, MCP HTTP/SSE uniquement (`stdio` rejeté) et client OpenRouter natif Swift.
  - **`BunRuntime/`** (strictement **3 fichiers** non exécutables dans `VibeArborApp.app/BunRuntime` et `BunRuntimeWorker.appex/BunRuntime` : `tailwind-v3-compiler.js`, `tailwind-v4-compiler.js`, `vite-client.js` — baseline M14 : `850 391` octets au total), exécutés avec `Apple JavaScriptCore` + `SQLite3` (authorizer bloquant `ATTACH DATABASE` / `load_extension`) et les moteurs natifs **`VibeArborRuntimeFull.xcframework`** (app hôte), **`VibeArborRuntimeLite.xcframework`** (`BunRuntimeWorker`) et **`VibeArborBiome.xcframework`** (app hôte).
  - **`ToolingRuntime/`** (strictement **4 fichiers JS non exécutables** dans `VibeArborApp.app/ToolingRuntime` uniquement, absents de `BunRuntimeWorker.appex`) : `eslint-standalone.js`, `node26-polyfills.js`, `prettier-standalone.js`, `test-runtime.js`.
  - **`VibeArborCore_VibeArborCore.bundle/StatsWeb/`** (strictement **4 fichiers** — baseline M14 : `1 176 353` octets au total, répertoire renommé depuis `Resources/` pour conformité `codesign` des bundles plats iOS) : `favicon.ico`, `index.css`, `index.html` et `index.js`, servis localement par `OmpStatsServer` (`127.0.0.1` + SSE).
  - **Police terminal Nerd Font** : `HackNerdFontMono-Regular.ttf` (déclarée dans `UIAppFonts`, PostScript `HackNFM-Regular`) et notice `LICENSE-HackNerdFont.txt`.
- **Autocomplétion IA BYOK/LAN & Consentement explicite 5.1.2(i)** :
  - **Autocomplétion inline IA BYOK / LAN** via `UnifiedLLMClient` (utilise exclusivement les clés API de l'utilisateur ou ses serveurs LAN locaux, en remplacement de tout flux OAuth/proxy tiers).
  - **Consentement explicite partage de données IA cloud (Guideline 5.1.2(i))** : `CloudAIDataConsentSheet` affiché avant la première transmission cloud pour **Oh My Pi**, **AI Inline Suggestions** et **BYOK Web Search**, révocable à tout moment dans **Settings → Oh My Pi → Third-Party AI Data Sharing** ; les endpoints LAN locaux ne quittent jamais le réseau local.
- **Compression RTK Rust, Réseau contrôlé, Réglages & Personnalisation Oh My Pi (Jalons M9 à M11)** :
  - `NativeRTKOutputFilter` in-process (`VibeArborShell`, plafonds `24 000` / `48 000` car.), `WebFetchService` / `WebSearchService` sur `URLSession` natif avec garde SSRF (`FetchURLSecurityPolicy`), blocage des redirections 3xx, `ACPPermissionPolicy` par domaine/fournisseur et `NetworkAuditLog` borné (200 entrées, zéro fuite de secret).
  - Réglages `NavigationSplitView` 2 colonnes (`⌘,`), `ProviderModelCatalogService` (timeout 20 s, plafond 8 Mio, `x-goog-api-key` Gemini, cache non-secret `provider-model-catalogs.json`), ATS local + Tailscale HTTPS (`https://<host>.ts.net`, rejet de `http://100.64.0.0/10`), Keychain `ThisDeviceOnly` + Face ID (`.biometryCurrentSet`), `OmpConfigurationStore` / `WorkspaceAgentsDocStore` et export/import `.omp-profile.zip` pur Swift + `zlib` (`OmpProfileArchiveService`, expurgé de tout secret).
- **Simplification Paradev, Arborescence M12.3, Polissage Tactile M13 & Tableau de bord `/stats` :**
  - **M12.3** : explorateur de fichiers hiérarchique façon Paradev avec glisser-déposer tactile/trackpad, suppression intégrale du panneau `Pages` et de son code mort, et purge complète de l'ancien code/doc Chat ACP (Oh My Pi s'exécute exclusivement en Terminal TUI dans `SplitPaneTreeView`).
  - **M13** : barres d'outils uniformes icône seule `36×36 pt` (`PaneIconButton`), panneaux latéraux gauche (`240–460 pt`) et droit (`0,22–0,65`) redimensionnables et persistants, menu Play (`play.fill`) pour les scripts `package.json`, et compteur `Changes +N −M` dans le pied de barre latérale gauche.
  - **Tableau de bord OMP `/stats`, serveurs dev concurrents & terminaux persistants** : serveur loopback `127.0.0.1` + SSE `OmpStatsServer` servant l'interface React `StatsWeb/` (garde DNS-rebinding `Host` + confinement strict des symlinks y compris transcriptions enfants), allocation multi-serveurs auto-port (`5173` → `5174`…, max 6 LRU avec HMR isolé par port), et `TerminalSessionStore` préservant les sessions PTY entre changements de worktree/onglet.
- **Durcissements App Store Review & Conformité Build 18 :**
  - **Anti-Jetsam & shell borné (`vibearbor-shell`)** : streaming borné anti-Jetsam et plafonds stricts de sortie shell afin d'éviter toute saturation mémoire dans les workers et l'app hôte.
  - **Confinement écritures `.git/`, `git config` & `curl -o`** : blocage complet des écritures sous `.git/`, liste d'exclusion des clés `git config` dangereuses, et confinement strict de `curl -o` (`resolveWritePath` + `ACPPermissionPolicy`).
  - **StoreKit 2 `isEligibleForIntroOffer`** : vérification dynamique d'éligibilité à l'offre d'introduction sur le paywall (`OnboardingPaywallView`) — les comptes non éligibles affichent directement le tarif récurrent sans mention trompeuse d'essai gratuit.
  - **`FileMaterializer` `E174.1` (`statfs`)** : contrôle préalable d'espace disque libre via `statfs` (`availableDiskSpaceBytes(at:)`) levant `ENOSPC` si l'espace disponible est insuffisant avant matérialisation.
  - **Guideline 5.1.2(i) — Consentement explicite MCP distant HTTP/SSE** : `OmpMCPClient` exige un consentement explicite (`CloudAIDataConsentSheet`) avant toute connexion ou requête vers un serveur MCP distant non-LAN / non-loopback.
  - **Durcissement CSP `WASIHost`** : politique `<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline' 'wasm-unsafe-eval'; connect-src 'none';">` intégrée au runtime WASI WebKit.

| Binaire Mach-O | Taille Release | Statut `nm -u -m` | Symboles détectés (`_fork`/`_exec*`/`_posix_spawn`/`_popen`/`_system`/`_ptrace`/`_dlopen`/`_dlsym`/`MAP_JIT`) |
|---|---|---|---|
| `VibeArborApp` | `96 290 672` o (`92M`) | **CLEAN (source & `.o`)** | Uniquement `_dlopen (from libSystem)`, `_dlsym (from libSystem)` et `_sqlite3_exec (from libsqlite3)`. |
| `BunRuntimeWorker` | `15 622 544` o (`15M`) | **CLEAN (zéro `_fork`/`_exec*`/`_posix_spawn`)** | Uniquement `_dlopen (from libSystem)`, `_dlsym (from libSystem)` et `_sqlite3_exec (from libsqlite3)`. |
| `GitCommandWorker` | `6 878 576` o (`6.6M`) | **CLEAN** | `(none)` — Aucun symbole restreint *(y compris avec `libssh2` + OpenSSL `no-dso` activés)*. |
| `AgentRuntimeWorker` | `1 623 872` o (`1.6M`) | **CLEAN** | `(none)` — Aucun symbole restreint. |
| `VibeArborFileProvider` | `8 624 960` o (`8.2M`) | **CLEAN (source & `.o`)** | Uniquement `_dlsym (from libSystem)` et `_sqlite3_exec (from libsqlite3)`. |
| `VibeArborWidgets` | `1 146 320` o (`1.1M`) | **CLEAN** | `(none)` — Aucun symbole restreint. |

---

## Section 2 — Ready-to-Paste App Store Connect Review Notes (English)

Copy and paste everything inside the block below into **App Store Connect → App Review Information → Notes**:

```text
VibeArbor — App Review Notes

1. App Overview & Hardware Target
VibeArbor is a local-first software development IDE built specifically for M-series iPads (requiring arm64, metal, and ipad-minimum-performance-m1 in UIRequiredDeviceCapabilities, with UIDeviceFamily = [2] iPad-only, CFBundleShortVersionString = 1.0, CFBundleVersion dynamically read from Config/Base.xcconfig CURRENT_PROJECT_VERSION, and opaque 1024x1024 AppIcon). It features a focused split-pane desktop-inspired layout: a resizable left Projects & Worktrees sidebar (with a live Changes +N -M footer counter), a primary split-pane Oh My Pi Terminal TUI & persistent terminal workspace, and a resizable toggleable Right Sidebar hosting secondary developer panes (hierarchical Code Editor with drag-and-drop and BYOK/LAN AI inline code suggestions, Git Changes, local Web Browser preview with Mini-DevTools and package.json Play script runner, and Terminal) alongside Settings and Orchestration sheets. It lets developers clone and inspect Git repositories across parallel worktrees, edit local source files, run persistent local terminals and bundled JavaScript/TypeScript tooling (including concurrent auto-port dev servers), preview local web output, inspect local /stats metrics, and optionally invoke Bring-Your-Own-Key (BYOK) or local LAN AI coding workflows.

2. Guideline 2.5.2 Compliance (Bundled Signed Runtimes, Zero OTA Code Download)
- All native frameworks and runtimes embedded in the app bundle (VibeArborShell, VibeArborGit with statically linked libssh2 + OpenSSL no-dso for Git over SSH/HTTPS, VibeArborRuntimeFull / VibeArborRuntimeLite with oxc + oxc-browserslist-ios zero-fork patch, VibeArborBiome.xcframework, VibeArborOmpNatives) are compiled ahead of time, signed with the app bundle, and executed strictly inside the host or sandboxed ExtensionKit workers (BunRuntimeWorker, GitCommandWorker, AgentRuntimeWorker).
- The BunRuntimeWorker extension (and host bundle) embeds immutable, non-executable JavaScript tooling under `BunRuntime/` (strictly 3 files: `tailwind-v3-compiler.js`, `tailwind-v4-compiler.js`, and `vite-client.js`) alongside Apple JavaScriptCore + SQLite3 (with an authorizer blocking ATTACH DATABASE / load_extension) and the in-process Rust `oxc` + loopback Vite/Bun HTTP/HMR engine (`VibeArborRuntimeLite.xcframework` in BunRuntimeWorker, `VibeArborRuntimeFull.xcframework` + `VibeArborBiome.xcframework` in VibeArborApp, supporting up to 6 concurrent LRU auto-port dev servers 5173 -> 5174... with per-port isolated HMR). Additionally, `ToolingRuntime/` inside `VibeArborApp.app` embeds strictly 4 non-executable JS assets (`eslint-standalone.js`, `node26-polyfills.js`, `prettier-standalone.js`, `test-runtime.js`), strictly excluded from `BunRuntimeWorker.appex`. Native desktop tools/binaries (`remotion`, `ffmpeg`, `playwright`, `docker`) and native npm addons are explicitly rejected inside the iPadOS sandbox.
- The Oh My Pi v19.9.2 agent runtime (`@oh-my-pi/pi-coding-agent` v19.9.2 — strictly 3 non-executable files: `OmpRuntime/index.html`, `OmpRuntime/omp-ios.bundle.js`, and `OmpRuntime/pi_natives.wasm32-wasip1.wasm`) is compiled ahead of time, bundled immutably inside VibeArborApp.app, and executed strictly as a Terminal TUI in an offline-locked WKWebView served exclusively via OmpSchemeHandler on vibearbor-omp://local with a strict CSP (script-src 'self' vibearbor-omp: 'wasm-unsafe-eval'; connect-src 'self' vibearbor-omp:). Workspace files are bridged through a confined 3-layer VFS (`/_va_bridge/vfs/*` with a per-launch CSPRNG token and strict worktree/config containment), agent metadata is persisted natively in SQLite (`omp_kv`), and MCP integrations support Streamable HTTP / HTTP+SSE only (`OmpMCPClient` injects Swift Keychain headers and rejects `stdio` subprocesses).
- The integrated `/stats` dashboard is served strictly locally over loopback `127.0.0.1` + SSE (`OmpStatsServer`) using the bundled upstream React assets under `VibeArborCore_VibeArborCore.bundle/StatsWeb/` (strictly 4 files: `favicon.ico`, `index.css`, `index.html`, `index.js`) with a DNS-rebinding Host header guard and strict symlink containment (including child transcripts).
- Optional OpenRouter budget/usage limits shown in the embedded statusline are fetched strictly in native Swift (`OpenRouterKeyInfoClient` -> `GET https://openrouter.ai/api/v1/key`, redirects blocked, strict JSON budget/spend allowlist). Optional dynamic model catalog discovery (`ProviderModelCatalogService`) uses native Swift `URLSession` with strict 3xx redirect blocking, an 8 MiB streaming cap, `x-goog-api-key` header auth for Gemini, and a non-secret disk cache (`provider-model-catalogs.json`). User-authored Oh My Pi customization (`config.yml`, `models.yml`, `vibearbor-profile.json`, `agents/*.md`, `skills/*/SKILL.md`, `prompts/*.md`, and per-worktree `AGENTS.md` / `CLAUDE.md`) is managed strictly secret-free on local storage via `OmpConfigurationStore` and `WorkspaceAgentsDocStore` with symlink rejection and sandbox containment; portable `.omp-profile.zip` export and previewed import use pure Swift + `zlib` (`OmpProfileArchiveService`, zero external archive subprocesses, automatic secret scrubbing, Zip-Slip/symlink/size-limit guards). All LLM HTTP requests (including BYOK / LAN AI inline code autocomplete via `UnifiedLLMClient`), optional BYOK web search keys (Brave/Tavily/Exa), and BYOK API keys stay strictly in native Swift (`UnifiedLLMClient` / `WebSearchService` + Keychain `ThisDeviceOnly`, with `NSFaceIDUsageDescription` declared for optional biometric gating); raw API keys never enter JavaScript memory.
- In-process pure-Rust RTK output filtering (`NativeRTKOutputFilter` inside `VibeArborShell`) compacts verbose CLI outputs with strict per-tool caps (24,000 chars default, 48,000 chars for `read`) without spawning subprocesses or making network requests.
- Outbound agent/terminal HTTP requests (`web_fetch`, sandboxed `curl`, and optional BYOK `web_search`) execute strictly through native Swift `URLSession` (`WebFetchService`, `WebSearchService`) with SSRF protection (`FetchURLSecurityPolicy`), streaming download caps (2 MiB for `web_fetch`/`curl`, 1 MiB for `web_search`), 15s timeouts, strict HTTP redirect blocking on credentialed `web_search` calls, per-domain / per-provider `ACPPermissionPolicy` scoping (`web-search:<provider>` isolated from `web_fetch` domains), and a bounded 200-entry `NetworkAuditLog` that redacts query parameters, userinfo, and API keys.
- The integrated terminal bundles `HackNerdFontMono-Regular.ttf` (2,778,948 bytes, registered via `UIAppFonts`, PostScript name `HackNFM-Regular`) along with `LICENSE-HackNerdFont.txt` (5,270 bytes, MIT / Bitstream Vera / DejaVu / Nerd Fonts MIT license) so developer glyphs and powerline/Nerd symbols render offline without network font downloads.
- VibeArbor does NOT download, patch, or execute any external native binaries, plugins, or executable code over the air.
- Release 1.0 Build 19 Binary Audit (verified via `scripts/audit-release-1.0.sh` — 45/45 checks passed, `VibeArborApp.app = 160.00 MiB` / `163,836 KiB`, `BunRuntimeWorker = 14.90 MiB`, `omp-ios.bundle.js` verified zero `omp pass` / `Stencil Cloud` / `/v1/media/` strings — across all 6 Mach-O binaries for `nm -u -m` Guideline 2.5.2 symbol compliance, `otool -L` zero PrivateFrameworks linkage, `strings -a` zero DEBUG/smoke/unauthorized-proxy leaks, and non-executable/non-symlink asset integrity across `OmpRuntime/`, `BunRuntime/`, and `ToolingRuntime/`):
  * `VibeArborApp` (`96,290,672 B / 92M`): only `_dlopen (from libSystem)`, `_dlsym (from libSystem)`, `_sqlite3_exec (from libsqlite3)`.
  * `BunRuntimeWorker` (`15,622,544 B / 15M`): only `_dlopen (from libSystem)`, `_dlsym (from libSystem)`, `_sqlite3_exec (from libsqlite3)`.
  * `GitCommandWorker` (`6,878,576 B / 6.6M`): `(none)` — zero restricted symbols.
  * `AgentRuntimeWorker` (`1,623,872 B / 1.6M`): `(none)` — zero restricted symbols.
  * `VibeArborFileProvider` (`8,624,960 B / 8.2M`): only `_dlsym (from libSystem)`, `_sqlite3_exec (from libsqlite3)`.
  * `VibeArborWidgets` (`1,146,320 B / 1.1M`): `(none)` — zero restricted symbols.
  * All 6 binaries contain zero DEBUG/smoke strings (`strings -a` clean).

3. Guideline 3.1.1 & 3.1.2 Compliance (StoreKit 2 Subscriptions & Public Lifetime Purchase)
- Subscriptions and entitlements are handled exclusively via Apple StoreKit 2 with dynamic localized pricing fetched from StoreKit 2 (zero hardcoded fallback currency prices):
  * VibeArbor Pro Monthly (app.vibearbor.pro.monthly) — 9.99 €/month reference price (localized per App Store storefront currency), includes a 14-day free introductory trial.
  * VibeArbor Pro Yearly (app.vibearbor.pro.yearly) — 99.99 €/year reference price (localized per App Store storefront currency; paywall dynamically displays the savings badge vs. 12 monthly payments), includes a 14-day free introductory trial.
  * VibeArbor Pro Lifetime (app.vibearbor.pro.lifetime) — 299.99 € one-time non-consumable purchase reference price (localized per App Store storefront currency), displayed publicly on the paywall alongside Monthly and Yearly plans.
- The paywall includes clickable HTTPS footer links to Terms of Use, Privacy Policy, and Apple Standard EULA (`Apple EULA`), plus native StoreKit "Redeem Offer / Promo Code" support (.offerCodeRedemption) and standard Restore Purchases.
- Cancelling early during the 14-day free trial or an active billing period preserves full Pro access until the expiration date.
- When a trial or subscription expires without renewal, VibeArbor transitions cleanly to "Read & Export Only" mode: users keep full access to browse files, view diffs/transcripts, search, and export their local repositories as ZIP archives, while code mutation and runtime execution remain locked until an active entitlement is restored.
- Zero #if DEBUG unlock bypasses exist in Release builds.

4. Guideline 2.4.1 / 2.5.1 / 2.5.4 & Privacy / Guideline 5.1.2(i) Compliance
- iPad-only experience (TARGETED_DEVICE_FAMILY = 2, ipad-minimum-performance-m1) supporting multi-window scenes, Files app integration via VibeArborFileProvider, and ActivityKit Live Activities via VibeArborWidgets.
- PrivacyInfo.xcprivacy is bundled in the main app and all 5 extensions (6/6 valid), declaring NSPrivacyTracking = false and zero collected user data (NSPrivacyCollectedDataTypes is empty). BYOK API keys, Git tokens, and SSH private keys are stored strictly on-device in Apple Keychain (ThisDeviceOnly) and are never sent to any developer backend. Git SSH uses in-memory Keychain credentials and persistent TOFU known_hosts host-key verification (rejecting mismatches).
- Guideline 5.1.2(i) Explicit Cloud AI Data-Sharing Consent: Before the first cloud transmission for Oh My Pi, AI Inline Suggestions, or BYOK Web Search, VibeArbor presents `CloudAIDataConsentSheet` disclosing exactly what data is sent and the third-party recipient host. Users can grant or cancel per host and revoke permission anytime in Settings -> Oh My Pi -> Third-Party AI Data Sharing. Requests to local LAN endpoints never leave the local network.
- Standard transport encryption only: HTTPS/TLS via Apple SecureTransport and standard open-source SSH via statically linked libssh2 + OpenSSL (no-dso) for user-initiated Git operations; no proprietary or custom cryptography. ITSAppUsesNonExemptEncryption is set to false in Info.plist pending Apple's issued ITSEncryptionExportComplianceCode. French ANSSI declaration accepted on 2026-12-31 (dossier #36408545; attestation uploaded in App Store Connect).
- No abusive or undeclared UIBackgroundModes are used.

5. DPLA §3.3.1B Compliance (IDE Web Preview)
- The integrated WKWebView + Mini-DevTools preview pane is strictly an IDE developer preview targeting local loopback / user-authored web files (with NSAllowsLocalNetworking = true for opt-in local dev servers, zero NSAllowsArbitraryLoads). All code being previewed is user-owned and editable inside the IDE.

6. Reviewer Demo Instructions & Test Credentials
- Demo Git Repository (`vibearbor-demo-app`, HTTPS): [INSERT_PUBLIC_DEMO_GIT_HTTPS_URL]
- Optional Reviewer BYOK API Key (OpenRouter, free-tier, $0 spend limit): [key]
- Authorized Reviewer Model: `z-ai/glm-5.3-20260816:free`
- 90-Second Demo Walkthrough Video: [INSERT_90S_DEMO_VIDEO_URL]

Suggested Review Walkthrough (using `vibearbor-demo-app`):
1. Launch VibeArbor on an M-series iPad and inspect the StoreKit 2 paywall displaying all 3 public plans with dynamic StoreKit 2 pricing (Monthly 9.99 €/month and Yearly 99.99 €/year with dynamic savings badge, both with a 14-day free trial, plus Lifetime 299.99 € one-time non-consumable purchase), clickable HTTPS footer links (Terms of Use, Privacy Policy, Apple EULA), Restore Purchases, Redeem Offer / Promo Code, and "Continue in Read & Export Only Mode".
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
   g. Close Settings (`Done`), return to the "Oh My Pi" Terminal TUI tab to send a prompt, review and allow the `CloudAIDataConsentSheet` prompt (Guideline 5.1.2(i) — revocable anytime in Settings -> Oh My Pi -> Third-Party AI Data Sharing), and optionally open `/stats` (or tap the bar-chart icon) to inspect the local analytics dashboard.
```
