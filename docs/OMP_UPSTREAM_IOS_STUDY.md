# Étude Empirique : Embarquement du vrai `can1357/oh-my-pi` (`omp`) sur iPadOS (Option B)

**Date :** 28 décembre 2026  
**Dépôt analysé :** `https://github.com/can1357/oh-my-pi` (clone shallow dans `Native/vendor/oh-my-pi`, ignoré par Git)  
**Commit / Version analysée :** `36265ec531b2fa270c5ca55c7ef0fafc171e0b7f` — **`@oh-my-pi/*` v19.8.15**  
**Taille du clone shallow :** `378 Mo` (`packages/coding-agent`: `75 Mo`, `crates/`: `100 Mo`, `packages/ai`: `15 Mo`, `packages/tui`: `3,1 Mo`, `packages/agent`: `2,2 Mo`)

---

## 1. Résumé Exécutif & Verdict

**Verdict : FAISABLE SANS `libbun-ios` — GO recommandé sur une intégration par couches (Piste B2 : `WKWebView` JIT JS/Wasm + `TerminalDriver` → SwiftTerm), plutôt que d'attendre 7 à 9 semaines de portage complet de `libbun-ios`.**

Bonne surprise empirique : le dépôt upstream `can1357/oh-my-pi` v19.8.15 est **beaucoup plus modulaire et prêt pour un environnement sandboxé** que prévu :
- Il intègre déjà un **chargeur WebAssembly pur ESM sans import `node:*` / `bun` top-level** (`packages/natives/native/browser.js` + `packages/natives/native/wasm.js`) avec shim WASI Preview 1 embarqué (`@emnapi/core` + `@emnapi/runtime`) et cible `bun --cwd=packages/natives run build:wasm` (`wasm32-wasip1`).
- Il intègre déjà des **shims ESM navigateur** (`packages/utils/src/bun/shims/{bun,bundler,ffi,jsc,sqlite}.ts`) et un pattern de repli gracieux (`missingNativeClass` / `missingNativeExport`).
- Son moteur TUI (`@oh-my-pi/pi-tui`) expose un **contrat `TerminalDriver` totalement découplé** (`packages/tui/src/driver/contract.ts`), parfaitement connectable à **SwiftTerm** (`TerminalView.feed` / `TerminalViewDelegate.send`) sans PTY Unix.
- Ses crates Rust (`crates/shell`, `crates/builtins`) contiennent déjà de nombreux `#[cfg(any(target_os = "macos", target_os = "ios"))]`.

En revanche, **embarquer tel quel `packages/coding-agent` (`src/cli.ts`) en mode "drop-in"** n'est **pas** réaliste à court terme : il pèse **871 030 lignes / 2 617 fichiers** avec `475` imports `node:path`, `374` `node:fs`, `259` `@oh-my-pi/pi-natives`, `47` `puppeteer-core`, `37` `bun:sqlite`, `22` `node:worker_threads`, `5` `bun:ffi`, `4` `bun:jsc`, `2` `node:child_process`, et `2` `node:vm` — plus des modules desktop-only (`onnxruntime-node`, `fastembed`, `objc2-app-kit`, audio/WebRTC, Chromium relay).

---

## 2. Mesures Empiriques du Dépôt Upstream (`v19.8.15`)

### 2.1 Volumétrie & Dépendances Critiques par Package

| Package | Fichiers TS/JS | Lignes | Imports `node:*` / `bun:*` / Natifs (occurrences) | Portabilité iPadOS |
| :--- | :---: | :---: | :--- | :--- |
| **`@oh-my-pi/pi-wire`** | 9 | 3 848 | *(aucun)* | **Immédiate** |
| **`@oh-my-pi/omptype`** | 22 | 13 061 | *(aucun)* | **Immédiate** |
| **`@oh-my-pi/pi-agent-core`** | 39 | 23 829 | `node:util` (1), `pi-natives` (1) | **Très facile** |
| **`@oh-my-pi/pi-tui`** | 172 | 38 656 | `pi-natives` (9), `node:fs` (6), `node:path` (3), `node:os` (2), `bun:jsc` (1), `node:perf_hooks` (1), `node:tty` (1) | **Facile** (via `TerminalDriver` → SwiftTerm) |
| **`@oh-my-pi/pi-catalog`** | 113 | 44 035 | `node:fs` (3), `node:path` (2), `bun:sqlite` (1), `node:http2` (1) | **Facile** |
| **`@oh-my-pi/pi-utils`** | 186 | 58 483 | `node:fs` (25), `node:path` (24), `node:os` (11), `node:zlib` (8), `pi-natives` (6), `node:util` (5), `node:timers` (4), `bun:sqlite` (1), `bun:ffi` (1), `node:worker_threads` (1), `node:tls` (1) | **Moyenne** (possède déjà `shims/*`) |
| **`@oh-my-pi/pi-ai`** | 426 | 155 404 | `node:fs` (21), `node:path` (20), `node:os` (12), `node:timers` (8), `node:crypto` (7), `node:zlib` (7), `node:tls` (3), `node:buffer` (3), `bun:sqlite` (2), `pi-natives` (2), `node:http` (2), `node:http2` (1), `bun:ffi` (1) | **Moyenne** (couche HTTP/SSE compatible `fetch`) |
| **`@oh-my-pi/snapcompact`** | 2 | 2 819 | `pi-natives` (1) | **Facile** (hors polices système `fontconfig`) |
| **`@oh-my-pi/pi-mnemopi`** | 52 | 15 165 | `bun:sqlite` (16), `node:fs` (11), `node:path` (10), `node:os` (4), `pi-natives` (2), `fastembed` (2), `onnxruntime-node` (1) | **À exclure/adapter** (`fastembed`/`onnxruntime-node` desktop-only) |
| **`@oh-my-pi/pi-coding-agent`** | 2 617 | 871 030 | `node:path` (475), `node:fs` (374), `pi-natives` (259), `node:os` (113), `puppeteer-core` (47), `bun:sqlite` (37), `node:worker_threads` (22), `node:url` (17), `node:crypto` (16), `node:async_hooks` (13), `node:timers` (10), `node:net` (10), `node:stream` (10), `node:zlib` (10), `node:readline` (9), `node:util` (8), `bun:ffi` (5), `node:module` (5), `bun:jsc` (4), `node:inspector` (3), `node:tty` (2), `node:child_process` (2), `node:vm` (2) | **Élevée** (nécessite un profil de build iOS élagué) |

### 2.2 Sondage `bun build` (sans `node_modules`)

Exécuté avec `bun v1.5.0` :
- `--target=browser` (sans `bun install`) échoue uniquement sur la résolution des paquets workspace (`@oh-my-pi/omptype`, `@oh-my-pi/pi-catalog`, `@oh-my-pi/pi-ai`, `@oh-my-pi/pi-utils`, `@oh-my-pi/pi-wire`, `@oh-my-pi/pi-natives/sqlite-locks`).
- `--target=bun --external='*'` génère les entry points en **5 à 12 ms** (`ai`: `1,90 Ko`, `agent`: `0,62 Ko`, `tui`: `293 octets`, `coding-agent/cli.ts`: `18,68 Ko`).
- Note : l'environnement `wasm32-wasip1` n'est pas encore installé dans `rustup` sur la machine hôte (`rustup target list --installed` ne contient que `aarch64-apple-darwin`, `aarch64-apple-ios`, `aarch64-apple-ios-sim`).

### 2.3 Découverte Clé : `crates/natives` & `build:wasm`

Dans `Native/vendor/oh-my-pi/crates/natives/Cargo.toml`, l'équipe upstream sépare **explicitement** :
- **Dépendances pur Rust partagées avec `wasm32-wasip1`** : `fontdue`, `ttf-parser`, `regex`, `serde_json`, `stencil-diff`, `stencil-encoding`, `stencil-hpatch`, `stencil-pdf`, `stencil-raster`, `stencil-sixel`, `stencil-syntax`, `tiny-skia`, `xutf`, `ruzstd` (décodeur zstd pur Rust sur Wasm), `omp-web`.
- **Dépendances desktop / natives exclues sur `wasm`** : `omp-vcs`, `omp-shell`, `omp-edit`, `omp-ast`, `omp-voice`, `ptts`, `tokio`, `rayon`, `zstd`, `stencil-clipboard`, `objc2-app-kit` (macOS), `ashpd`/`x11rb`/`zbus` (Linux).

Et côté JS :
- `packages/natives/native/browser.js` expose **la même surface API** que `native/index.js`, redirigée vers le module `pi_natives.wasm32-wasip1.wasm` chargé par `wasm.js` (sans aucun import `node:*` top-level).
- **Attention importante pour `AgentRuntimeWorker` (`JavaScriptCore`):** `JavaScriptCore` dans un processus tiers iOS **désactive le JIT JS et le JIT Wasm** (et ne garantit pas `WebAssembly` rapide), alors que **`WKWebView` (déjà intégré via `WASIHost`) dispose du JIT JS + JIT Wasm natifs d'Apple**, tout en restant 100 % conforme à l'App Store !

### 2.4 Interface `TerminalDriver` de `@oh-my-pi/pi-tui`

Dans `packages/tui/src/driver/contract.ts`, le moteur TUI d'Oh My Pi ne dépend pas d'un PTY brut : il parle à une interface TypeScript propre :
- `columns`, `rows`, `capabilities` (`truecolor`, `kittyKeyboard`, `bracketedPaste`, `images`, `synchronizedOutput`, `hyperlinks`)
- `start()` / `stop()`
- `present(frame: FramePlan)` (`history`, `viewport`, `cursor`, `fullscreen`)
- `writeRaw(data: string)`
- `onInput(listener)` / `onResize(listener)`

Cela permet d'écrire un **adaptateur `SwiftTermDriver` (~150 lignes TS + bridge Swift `SwiftTerm.TerminalView.feed` / `TerminalViewDelegate.send`)** pour afficher la vraie TUI `oh-my-pi` directement dans le terminal SwiftTerm 120 Hz !

---

## 3. Comparaison des 3 Pistes Architecturales

| Critère | **Piste B1 — Bundle JS dans `JavaScriptCore` (`AgentRuntimeWorker`)** | **Piste B2 — Bundle JS + Wasm (`pi_natives.wasm`) dans `WKWebView` (`WASIHost`)** ⭐ | **Piste B3 — `libbun-ios` JITless + AOT complet** |
| :--- | :--- | :--- | :--- |
| **Exécution JS / Wasm** | JITless (lent sur 155–871k lignes JS, pas de JIT Wasm) | **JIT JS + JIT Wasm natifs** (Apple WebKit Content Process, 100 % App Store) | JITless C-Loop (WebKit custom à maintenir) |
| **Modules natifs `omp`** | Réutilisation de nos crates Rust FFI (`omp-natives-ios`, `vibearbor-shell`, `vibearbor-git`) | **`pi_natives.wasm32-wasip1.wasm` natif** + bridge Swift vers `vibearbor-shell` / `vibearbor-git` / `omp-natives-ios` | Portage des 12 crates Rust `crates/*` en `staticlib` iOS |
| **True TUI `pi-tui`** | Possible via bridge `TerminalDriver` → SwiftTerm | **Possible et fluide (120 Hz)** via bridge `TerminalDriver` → SwiftTerm | Natif si `TerminalDriver` adapté |
| **Couverture `oh-my-pi`** | `pi-ai` + `pi-agent-core` + `pi-tui` + outils clés | **`pi-ai` + `pi-agent-core` + `pi-tui` + `pi-catalog` + sous-ensemble `coding-agent` (skills, slash commands, SDK)** | Quasi-totalité (hors browser/desktop/ONNX/PTY) |
| **Conformité App Store (2.5.2)** | ✅ Oui (bundle embarqué à la compilation, zéro OTA) | ✅ Oui (bundle statique + `.wasm` signés dans `.app`, **pas** de téléchargement de code exécutable) | ✅ Oui (si `mach_vm.h`, `tinycc`, `tls.rs` et `spawn` sont retirés) |
| **Effort estimé** | **3 à 4 semaines** | **2 à 4 semaines** (MVP `pi-ai`+`agent`+`tui` en ~10 jours ; SDK `coding-agent` élagué en +2 semaines) | **7 à 9 semaines** (+ maintenance continue forks WebKit & Bun) |
| **Risque** | Moyen (perf JSC JITless, manque `WebAssembly`) | **Faible à Moyen** (`WKWebView` déjà en place, séparation clean) | Élevé (maintenance WebKit/Bun) |

---

## 4. Dépendances Incompatibles iOS à Exclure / Remplacer par Shim

1. **Navigateur headless (`puppeteer-core`, `packages/browser-relay`, `chromium*`) :** interdit / inutile sur iOS → rediriger vers `BrowserBridge` (`WKWebView` embarqué de VibeArbor).
2. **ML local (`onnxruntime-node`, `fastembed`, `crates/predict`, `crates/voice`, `ptts`) :** exclure (trop lourd en RAM / incompatible sans modèles locaux) ou remplacer par APIs distantes BYOK.
3. **Intégrations OS desktop (`objc2-app-kit`, `MacOSFrontApp`, `DesktopSession`, `TouchBroker`, `ashpd`, `x11rb`, `zbus`) :** déjà isolées ou remplacées par `missingNativeExport`.
4. **Sous-processus & Threads (`node:child_process`, `node:worker_threads`, `PtySession`, `spawnRaw`, `spawnBreakaway`) :** interdits sur iPadOS (zéro `fork`/`exec`/`posix_spawn`) → **router `executeShell` / `vcs*` vers `vibearbor-shell` et `vibearbor-git` via le bridge Swift/XPC**.
5. **Runtime `bun:*` spécifiques :**
   - `bun:sqlite` → shim vers `SQLite3` natif (déjà présent dans `VibeArborJSRuntime.swift`).
   - `bun:ffi`, `bun:jsc`, `node:inspector`, `node:v8`, `node:vm` → stubs no-op (App Store Guideline 2.5.2 interdit l'exécution de code dynamique natif / `dlopen`).
6. **FS / Path / OS / Crypto (`node:fs`, `node:path`, `node:os`, `node:crypto`, `node:zlib`) :** shim léger en mémoire/async ponté vers `FileManager` (confiné à `layout.repos` / `layout.worktrees`), `CryptoKit`, et `Compression` / `libz`.

---

## 5. Conformité Apple App Store (Guideline 2.5.2)

- **100 % conforme** sous 3 conditions strictes :
  1. Le bundle JS (`omp-ios.bundle.js`) et le binaire Wasm (`pi_natives.wasm32-wasip1.wasm`) sont **compilés et embarqués dans le `.app` au moment de la soumission** (zéro mise à jour OTA de code JS/Wasm modifiant le comportement).
  2. Le `WKWebView` dédié à l'agent est **hors écran (`headless`), sans accès réseau arbitraire non contrôlé**, avec un `WKScriptMessageHandler` strictement limité à une liste blanche d'outils sandboxés (workspace actif uniquement, mêmes règles `ACPPermissionPolicy` et `isReadOnly`).
  3. **Aucune extension JS utilisateur téléchargée dynamiquement avec `eval`/`new Function` ou `bun:ffi` non approuvée** ; les *skills* restent purement déclaratifs (Markdown / prompts).

---

## 6. Feuille de Route Recommandée (Si Go) — Jalon Post-v1.0 « M6 : Upstream `oh-my-pi` »

1. **M6.1 — Proof-of-Concept `pi-ai` + `pi-agent-core` + `pi-tui` (3–5 jours) :**
   - Installer `rustup target add wasm32-wasip1` + `bun install` dans `Native/vendor/oh-my-pi`.
   - Construire `pi_natives.wasm32-wasip1.wasm` (`bun --cwd=packages/natives run build:wasm`).
   - Bundler `pi-ai` + `pi-agent-core` + `pi-tui` + `pi-wire` + `omptype` avec aliases vers des shims `node:fs`/`node:path`/`bun:sqlite` pontant vers nos workers Rust/Swift.
   - Connecter **`SwiftTermDriver` (`TerminalDriver`)** à `TerminalPaneView` et valider la **vraie TUI `oh-my-pi`** en streaming temps réel dans le simulateur.
2. **M6.2 — SDK `coding-agent` élagué & Outils `vibearbor-*` (1–2 semaines) :**
   - Exclure `puppeteer-core`, `onnxruntime-node`, `fastembed`, `desktop`, `voice`, `worker_threads`, `bun:ffi`.
   - Relier les outils `read`, `edit` (hashline), `grep`, `bash` et `git` à `omp-natives-ios`, `vibearbor-shell` et `vibearbor-git` (avec SSH Keychain actif !).
   - Brancher la commande Terminal `omp` et le mode `Terminal TUI` de l'onglet Agent sur ce moteur réel (en gardant l'UI native SwiftUI `ChatPaneView` comme façade tactile au-dessus du même moteur).
3. **M6.3 — Audit Mémoire Jetsam & App Store Release (2–3 jours) :**
   - Mesurer la consommation RAM (cible `< 250 Mo` pour le WebContent process sur iPad M1 8 Go).
   - Vérifier la conformité `WKWebView` / Release Mach-O / `PrivacyInfo.xcprivacy`.

### Décision attendue
- **Recommandation :** Valider **v1.0 dès maintenant** avec l'agent natif ACP/hashline + **vrai Git SSH (`https=yes, ssh=yes`)** + correctifs M5, puis démarrer **M6 (Piste B2 : vrai `can1357/oh-my-pi` via `WKWebView` + `pi_natives.wasm` + `SwiftTermDriver`)** dans une branche dédiée pour ne pas bloquer la soumission v1.0.
