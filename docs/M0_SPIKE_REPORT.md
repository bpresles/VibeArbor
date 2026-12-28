# Rapport Technique du Spike M0 (M0.1 & M0.2) — VibeArbor iPadOS

**Date :** 28 décembre 2026  
**Worktree :** `/Users/bpresles/.paradev/worktrees/Paradev_iOS/jaimerais-etudier-la-961376d4`  
**Environnement de test :**
- **Xcode :** `Xcode 27.3` (`Build 27C47`)
- **SDK iOS cible :** `iPhoneOS27.3.sdk` (`IPHONEOS_DEPLOYMENT_TARGET = 26.0`)
- **Simulateur validé (M0.1) :** `iPad Pro 13-inch (M5)` Simulator
- **Appareil physique appairé :** `iPad Pro de Bertrand` (`iPad Pro 11 M1`, `iPadOS 27.3.1`, UDID `00008103-00125829018A001E`)
- **Outils hôtes vérifiés :** `cmake`, `ninja`, `pkg-config`, `go`, `python3`, `ruby`, `perl`, `bun` (`v1.5.0`), `rustup`, `xcodebuild`, `xcrun`
- **Espace disque :** 292 GiB libres au départ → **271 GiB libres** après clones shallow & builds (`WebKit` 8,4 Go, `bun` 2,5 Go, `build/webkit-jsc-jitless-ios` 45 Mo)

---

## 1. Synthèse de Validation Empirique — Wave M0.1 (Socle Apple ExtensionKit + Rust FFI + Browser)

La chaîne native Swift / `ExtensionKit` / Rust FFI / `WKWebView` du socle M0.1 a été validée de bout en bout à **100 %** sur `iPad Pro 13-inch (M5)` Simulator :

| Composant / Test | Résultat mesuré | Détails vérifiés |
| :--- | :--- | :--- |
| **`VibeArborContracts`** (Swift Package) | **5 / 5 PASS** | Contrats XPC, modèles et protocoles |
| **`VibeArborCore`** (Swift Package) | **4 / 4 PASS** | Orchestration cœur, `ProcessBroker`, bridge |
| **`vibearbor-ffi-smoke`** (Rust → `VibeArborRuntime.xcframework`) | **13 / 13 PASS** | `aarch64-apple-ios` + `aarch64-apple-ios-sim`, serveur HTTP/WS loopback |
| **Bundle & ExtensionKit discovery** | **PASS** | `VibeArborApp.app/Extensions/BunRuntimeWorker.appex` + `.appexpt`, identifiant mono-segment `app.vibearbor.ios.bun-worker` reconnu par `installd` |
| **APFS `clonefile()` CoW** | **PASS** | Copie Copy-on-Write validée dans le conteneur |
| **Smoke automatisé `--auto-m0-smoke`** | **PASS (100 %)** | Host PID `69626` → Worker PID `70363` ; `GET http://127.0.0.1:52689/health` → `{"status":"ok","runtime":"vibearbor-smoke-runtime","port":52689}` ; WebSocket `ws://127.0.0.1:52689/hmr` connecté (`hmr-ready`, `ping -> pong` en **2 ms**) ; tiroir Console JS `WKWebView` capturant **4 lignes `console.log` live** |
| **Isolation de crash `--auto-m0-crash`** | **PASS (100 %)** | Host PID `71149` → Worker #1 PID `71168` (warm launch ~0,5 s) → `Darwin.exit(1)` détecté en **11 ms** via `NSXPCConnection.interruptionHandler` avec processus hôte totalement intact → Respawn Worker #2 PID `71251` en **245 ms** (`Ping OK`) |

---

## 2. Spike M0.2 — Cross-compilation `oven-sh/WebKit` (JSCOnly JITless + C-Loop pour iOS)

### 2.1 Référence & Configuration CMake Vérifiée

- **Dépôt / Tag :** `https://github.com/oven-sh/WebKit` à `autobuild-2835cb4ec3883183e65e556c213ca99840a0697c` (clone shallow dans `Native/vendor/WebKit`).  
  *Note :* le tag épinglé dans `bun-v1.5.0` (`scripts/build/deps/webkit.ts`) est `autobuild-98ba5155977261a0fdb17431816ab17b7fff031b`.
- **Script reproductible :** [build-jsc-jitless-ios.sh](file:///Users/bpresles/.paradev/worktrees/Paradev_iOS/jaimerais-etudier-la-961376d4/Native/scripts/build-jsc-jitless-ios.sh)
- **Options vérifiées dans `Source/cmake/OptionsCommon.cmake`, `OptionsJSCOnly.cmake`, `WebKitFeatures.cmake`, `WebKitXcodeSDK.cmake` et `Source/JavaScriptCore/CMakeLists.txt` :**
  - `PORT=JSCOnly`, `CMAKE_SYSTEM_NAME=iOS`, `CMAKE_OSX_SYSROOT=/Applications/Xcode.app/Contents/Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS27.3.sdk`, `CMAKE_OSX_ARCHITECTURES=arm64`, `CMAKE_OSX_DEPLOYMENT_TARGET=26.0`
  - `ENABLE_STATIC_JSC=ON`
  - `ENABLE_JIT=OFF`, `ENABLE_DFG_JIT=OFF`, `ENABLE_FTL_JIT=OFF`
  - `ENABLE_C_LOOP=ON`, `ENABLE_SAMPLING_PROFILER=OFF`, `ENABLE_WEBASSEMBLY=OFF`, `ENABLE_WEBASSEMBLY_BBQJIT=OFF`, `ENABLE_WEBASSEMBLY_OMGJIT=OFF`
    - *Vérification importante :* `ENABLE_WEBASSEMBLY_B3JIT` n'existe plus dans cette révision de WebKit (remplacé par `ENABLE_WEBASSEMBLY_BBQJIT` et `ENABLE_WEBASSEMBLY_OMGJIT`). De plus, `WebKitFeatures.cmake` déclare `WEBKIT_OPTION_CONFLICT(ENABLE_WEBASSEMBLY ENABLE_C_LOOP)` et `WEBKIT_OPTION_CONFLICT(ENABLE_SAMPLING_PROFILER ENABLE_C_LOOP)` : le mode `ENABLE_C_LOOP=ON` impose donc `ENABLE_WEBASSEMBLY=OFF` et `ENABLE_SAMPLING_PROFILER=OFF` (sauf à utiliser LLInt ASM sans JIT plutôt que C-Loop).
  - `USE_SYSTEM_MALLOC=ON`, `USE_BUN_JSC_ADDITIONS=ON`, `USE_BUN_EVENT_LOOP=ON`, `ALLOW_LINE_AND_COLUMN_NUMBER_IN_BUILTINS=ON`, `ENABLE_API_TESTS=OFF`, `ENABLE_JAVASCRIPT_SHELL=OFF`, `ENABLE_REMOTE_INSPECTOR=OFF`.

### 2.2 Résultats Empiriques, Patchs & Bloqueur

- **Statut :** **PARTIEL / BLOQUÉ à l'étape 125/597 de `JavaScriptCore` (WTF `OSAllocatorPOSIX.cpp`)**
- **Configure CMake + Ninja :** **RÉUSSI** en **35,9 s** (reconfigure incrémental **9,7 s**). `WebKitXcodeSDK.cmake` détecte nativement `iphoneos27.3`, `arm64`, et `FindICU` résout `libicucore.tbd` du SDK iPhoneOS.
- **Compilation `bmalloc` + extracteurs LLInt :** **RÉUSSI** en **24,6 s** (étape `[240/881]`) :
  - `Native/build/webkit-jsc-jitless-ios/lib/libbmalloc.a` : **110 Ko**
  - `bin/LLIntSettingsExtractor.app`, `bin/LLIntOffsetsExtractor.app`, et génération de `JavaScriptCore/DerivedSources/LLIntDesiredOffsets.h` : **OK**
- **2 patchs ciblés créés dans `Native/patches/webkit-ios/` :**
  1. [0001-wtf-jsconly-guard-machexceptions.patch](file:///Users/bpresles/.paradev/worktrees/Paradev_iOS/jaimerais-etudier-la-961376d4/Native/patches/webkit-ios/0001-wtf-jsconly-guard-machexceptions.patch) — `PlatformJSCOnly.cmake` exécutait `mig` sans garde sur `MachExceptions.defs` (`fatal error: 'mach/mach_exc.defs' file not found` sur `iPhoneOS27.3.sdk`, alors que `PlatformHave.h` désactive déjà `HAVE_MACH_EXCEPTIONS` quand `<mach/mach_exc.defs>` est absent).
  2. [0002-jsc-fastjitpermissions-macos-only.patch](file:///Users/bpresles/.paradev/worktrees/Paradev_iOS/jaimerais-etudier-la-961376d4/Native/patches/webkit-ios/0002-jsc-fastjitpermissions-macos-only.patch) — `Source/JavaScriptCore/assembler/FastJITPermissions.h` appelait `pthread_jit_write_protect_np` sous `#elif CPU(ARM64)` même avec `ENABLE_JIT=OFF`, provoquant `error: 'pthread_jit_write_protect_np' is unavailable: not available on iOS` dès `LLIntOffsetsExtractor.cpp`. Restreint à `CPU(ARM64) && OS(MAC_OS_X)`.
- **Bloqueur profond observé à l'étape `[125/597]` (build arrêté après `1m15.05s`) :**
  ```text
  In file included from ../../vendor/WebKit/Source/WTF/wtf/posix/OSAllocatorPOSIX.cpp:59:
  .../iPhoneOS27.3.sdk/usr/include/mach/mach_vm.h:1:2: error: mach_vm.h unsupported.
      1 | #error mach_vm.h unsupported.
        |  ^
  ../../vendor/WebKit/Source/WTF/wtf/posix/OSAllocatorPOSIX.cpp:217:28: error: use of undeclared identifier 'mach_vm_map'
  ```
  **Cause racine :** Le fork `oven-sh/WebKit` assimile `OS(DARWIN)` à macOS (`#define BUN_MACOSX 1` dans `OSAllocatorPOSIX.cpp:57-64`) et inclut `<mach/mach_vm.h>` directement dans au moins **6 fichiers** :
  - `Source/WTF/wtf/posix/OSAllocatorPOSIX.cpp:59`
  - `Source/WTF/wtf/SequesteredImmortalHeap.h:34`
  - `Source/JavaScriptCore/aot/image/AOTImageLoading.cpp:39`
  - `Source/JavaScriptCore/aot/runtime/AOTHeapHooks.cpp:46`
  - `Source/JavaScriptCore/ffi/FFIStubs.cpp:36`
  - `Source/JavaScriptCore/corpse/{CorpseThread,CorpseRegion}.cpp`
  Sur le SDK public iPhoneOS, `<mach/mach_vm.h>` échoue explicitement (`#error mach_vm.h unsupported.`), car les APIs `mach_vm_*` sont privées/SPI sur iOS (le port Cocoa d'Apple utilise `MachVMSPI.h` uniquement pour le système/WebKit interne, tandis que le chemin portable pour un embedder App Store doit basculer sur `mmap` / `vm_allocate`). De plus, en activant `ENABLE_C_LOOP=ON`, WebAssembly est totalement désactivé par `WebKitFeatures.cmake`.

---

## 3. Spike M0.2 — Cross-compilation `oven-sh/bun` v1.5.0 (`aarch64-apple-ios`)

### 3.1 Toolchain, Codegen & Références iOS Existantes

- **Tag / Commit :** `bun-v1.5.0` (`9749a871ac9f4fec0bc51eea60116890314e5e37`)
- **Toolchain Rust épinglée :** `nightly-2026-11-14` (`rustc 1.102.0-nightly (5f4effd57 2026-11-13)`), avec composant `rust-src` et targets `aarch64-apple-ios` + `aarch64-apple-ios-sim`.
- **Script créé :** [build-bun-ios.sh](file:///Users/bpresles/.paradev/worktrees/Paradev_iOS/jaimerais-etudier-la-961376d4/Native/scripts/build-bun-ios.sh) (`--check-only` ou build complet).
- **Test `-Zbuild-std` (`nightly-2026-11-14`) :**
  `cargo check -Zbuild-std=core,alloc,std,proc_macro,panic_abort -Zbuild-std-features=panic-unwind,default --target aarch64-apple-ios -p bun_opaque` → **RÉUSSI en 41,91 s** (`compiler_builtins`, `core`, `alloc`, `std`, `proc_macro`, `panic_unwind`, `panic_abort` compilent sans erreur pour `aarch64-apple-ios`).
- **Génération de code Bun :** `BUN_WEBKIT_PATH=... bun scripts/build.ts --profile=debug --webkit=local --target=codegen` → **RÉUSSI (`[63/63] codegen done` en 25 s)** après récupération des deux path-deps Cargo hors-workspace (`vendor/lolhtml` et `vendor/rust-argon2`).
- **Support `target_os = "ios"` déjà présent dans `oven-sh/bun` v1.5.0 :** Seulement **15 occurrences** dans tout le code Rust (exclusivement pour `thread_id`, `errno_ptr`, `PosixStat`, `node_cluster_binding`, `node_fs`, `sys/lib.rs`), **0 occurrence** dans `scripts/build/`.

### 3.2 Patchs M0.2 & Inventaire Empirique des 145 Crates du Workspace

Trois patchs ciblés ont été créés dans `Native/patches/bun-ios/` afin de débloquer l'analyse au-delà des crates feuilles :
1. [0001-bun-malloc-ios.patch](file:///Users/bpresles/.paradev/worktrees/Paradev_iOS/jaimerais-etudier-la-961376d4/Native/patches/bun-ios/0001-bun-malloc-ios.patch) : porte `bun_malloc` vers iOS en remplaçant `__ulock_wait`/`__ulock_wake` (SPI privé) par `os_sync_wait_on_address` / `os_sync_wake_by_address_any` (API publique iOS 17.4+), en neutralisant `proc_pidinfo(PROC_PIDTASKINFO)`, et en activant `pthread_mach_thread_np` / `arc4random_buf` / `MADV_FREE_REUSABLE`.
2. [0002-bun-core-env-ios.patch](file:///Users/bpresles/.paradev/worktrees/Paradev_iOS/jaimerais-etudier-la-961376d4/Native/patches/bun-ios/0002-bun-core-env-ios.patch) : ajoute `target_os = "ios"` à `IS_MAC` / `Global::set_thread_name` / `Global::exit` dans `bun_core`.
3. [0003-bun-errno-analytics-ios.patch](file:///Users/bpresles/.paradev/worktrees/Paradev_iOS/jaimerais-etudier-la-961376d4/Native/patches/bun-ios/0003-bun-errno-analytics-ios.patch) : réexporte `darwin_errno` et `mode_t = u16` pour iOS dans `bun_errno`, et étend `for_mac` / `Bun__doesMacOSVersionSupportSendRecvMsgX` dans `bun_analytics`.

Résultat de l'exécution systématique de `cargo check --target aarch64-apple-ios -p <pkg>` sur les **145 crates** du workspace :

| Catégorie | Nombre | Crates représentatifs / Détails exacts |
| :--- | :---: | :--- |
| **PASS (compilent en `cargo check` iOS)** | **62 / 145** | `bun_core`, `bun_malloc`, `bun_alloc`, `bun_errno`, `bun_paths`, `bun_semver`, `bun_boringssl_sys`, `bun_boringssl`, `bun_base64`, `bun_zlib`, `bun_deflate`, `bun_brotli`, `bun_tar`, `bun_hpack`, `bun_http1`, `bun_http_types`, `bun_url`, `bun_websocket`, `bun_valkey`, `bun_cron`, `bun_csrf`, `bun_s3_signing`, `bun_sha_hmac`, `bun_dns_client`, `bun_node_path`, `bun_png`, `bun_jpeg`, `bun_webp`, `bun_yarr`, `bun_zstd_decoder`, `bun_shell_parser`, `bun_tcc_sys` *(passe `cargo check` seul mais échouera au link sans stub `ios`)*, `bun_highway`, `bun_histogram`, `bun_platform`, `bun_safety`, `bun_output`, `bun_clap`, etc. |
| **FAIL directs (bloquent le graphe)** | **3 / 145** | 1. **`bun_sys` (26 erreurs)** : `libc::ENOTCAPABLE` / `O_RESOLVE_BENEATH` (`beneath.rs`), `dirent::Native`, `SOCK_CLOEXEC` / `SOCK_NONBLOCK` (`sys/lib.rs:7248`), `Elf64_Phdr` / `dl_iterate_phdr` (`sys/lib.rs:7541-7626`), `statfs: Zeroable`, transmutes `sockaddr_in`/`sockaddr_in6`, `fd.rs`<br>2. **`bun_analytics` (1 erreur)** : `src/analytics/Cargo.toml` ne liste pas `ios` pour la dépendance `bun_semver`<br>3. **`bun_uws_sys` (3 erreurs)** : `EventType` non défini dans `Loop.rs` (manque `target_os = "ios"` sur le module `kqueue`) |
| **BLOCKED transitivement** | **80 / 145** | `bun_io`, `bun_watcher`, `bun_spawn_sys`, `bun_spawn`, `bun_crash_handler`, `bun_resolver`, `bun_bundler`, `bun_install`, `bun_jsc`, `bun_runtime`, `bun_executable`, `bun_aot`, `bun_sql`, `bun_lsquic_sys`, `bun_http`, `bun_lint*`, `bun_format`, `bun_css*`, `bun_md`, `bun_icu`, `bun_zip`, etc. |

### 3.3 Inventaire Complet des Bloqueurs Architecturaux & APIs Non-App-Store / macOS-only

Au-delà de `cargo check`, l'audit statique du code Rust, C/C++ et des scripts `scripts/build/` révèle les bloqueurs profonds suivants pour `libbun-ios` :

1. **Absence totale de cible iOS et de sortie `staticlib` dans `scripts/build/` :**
   - `scripts/build/config.ts` ne supporte que `OS = "linux" | "darwin" | "windows" | "freebsd"`.
   - `config.ts:1247` impose `assert(jit || (linux && x64), "jit=false requires os=linux and arch=x64")`.
   - `src/runtime/Cargo.toml` et `scripts/build/bun.ts` produisent un binaire exécutable (`bun`), pas un `libbun-ios.a` doté d'une API C FFI embarquable dans une `ExtensionKit` iOS (`Bun_main` / `Bun_eval` / `Bun_serve`).
2. **Syscalls et sous-processus interdits par le sandbox iOS :**
   - **`bun_spawn_sys` / `bun_spawn` / `src/jsc/bindings/bun-spawn.cpp` :** `posix_spawn`, `posix_spawn_file_actions_addinherit_np`, `fork()`, `execve()`, `NoOrphansTracker` (`p_puniqueid` / `proc_listchildpids`) — renvoient `EPERM` sur iOS et doivent être redirigés vers le `VibeArborProcessBroker` / `ExtensionKit` ou stubbés.
   - **`src/io/ParentDeathWatchdog.rs` :** `EVFILT_PROC` / `NOTE_EXIT` + `libproc::proc_listchildpids()` (absent/interdit sur iOS).
   - **`src/bun_core/util.rs:4260` :** `posix_spawnp` (génère déjà une erreur sur non-macOS, mais le runtime appelle `util::spawn` pour `bun run`, lifecycle scripts, etc.).
3. **Compilateur JIT C (`tinycc`) et `bun:ffi` :**
   - `scripts/build/deps/tinycc.ts` + `src/tcc_sys/tcc.rs` + `scripts/build/buildOptionsRs.ts` (`ENABLE_TINYCC`) ne listent que `android` et `freebsd` dans les exclusions ; iOS interdit `PROT_EXEC` dynamique (AMFI). Il faut exclure `target_os = "ios"` dans `tcc.rs` (stubs existants) et `buildOptionsRs.ts`.
   - `src/runtime/ffi/ffi_body.rs` expose `dlopen()`, qui ne peut charger que des frameworks système déjà signés sur iOS.
4. **`Bun.WebView` (`src/runtime/webview/`) :**
   - `HostProcess.rs`, `WebKitBackend.cpp`, `ChromeBackend.cpp`, `ObjCRuntime.cpp` (plus de 350 références AppKit/NSWorkspace/subprocess dans `src/runtime/webview/`). Doit être entièrement désactivé/stubbé sur iOS.
5. **Gestionnaire de crash & Introspection binaire (`src/crash_handler/` + `src/sys/lib.rs`) :**
   - `program_file.rs`, `compiled_frames.rs`, `alarm`/`SIGALRM`, et lookup ELF (`dl_iterate_phdr`) vs Mach-O.
6. **File Watcher (`src/watcher/Watcher.rs` + `src/runtime/node/path_watcher.rs`) :**
   - Utilise `O_EVTONLY` + `kqueue` `EVFILT_VNODE` (plus FSEvents côté macOS) : `O_EVTONLY` + `kqueue` VNODE fonctionne sur iOS mais avec une limite basse de descripteurs ouverts par processus sandboxé.
7. **SPI Darwin privés dans `bun_malloc` et `BoringSSL` / `lsquic` / `sqlite` :**
   - `src/malloc/os/tls.rs` lit directement le slot TLS privé `96` via `mrs tpidrro_el0` (`private/pthread/tsd_private.h`) — rejet App Store garanti si non basculé vers `#[thread_local]` sur iOS.
   - `src/malloc/os/unix.rs` utilisait `__ulock_wait`/`__ulock_wake` et `proc_pidinfo(PROC_PIDTASKINFO)` (corrigé dans `0001-bun-malloc-ios.patch`).
   - `sqlite.ts` : sur macOS, Bun utilise `LAZY_LOAD_SQLITE=1` (`dlopen` de `libsqlite3.dylib`) ; sur iOS il est préférable d'activer `staticSqlite = true` (`src/jsc/bindings/sqlite/sqlite3.c`) pour disposer de FTS5/JSON1/Session complets.
   - `boringssl.ts` : build direct (`DirectBuild`) C++17 + `.S` ARM64 (`cpu_aarch64_apple.cc`) compatible iOS arm64 (avec garde `LIBC_ALLOCATION_SYMBOLS` via `BORINGSSL_REQUIRE_MEMORY_HOOKS`).

---

## 4. Estimation d'Effort & Recommandation Architecturale (Wave M0.3 / M1)

### 4.1 Estimation réaliste du portage `libbun-ios` complet

| Chantier | Effort estimé | Complexité / Risque |
| :--- | :---: | :--- |
| **1. `oven-sh/WebKit` JSCOnly JITless iOS** (`mach_vm.h` → `mmap` / `MachVMSPI`, désactivation AOT/FFI Mach-VM, choix LLInt ASM vs C-Loop, génération offsets host vs target) | **2 à 3 semaines** (1 ing. senior C++/WebKit) | **Élevée** (maintenance continue des rebases `oven-sh/WebKit`) |
| **2. Portage Rust `bun-v1.5.0` pour `aarch64-apple-ios`** (`bun_sys`, `bun_uws_sys`, `bun_analytics`, `bun_io`, `bun_watcher`, `bun_crash_handler`, `bun_spawn*` → broker/stub, `tcc_sys` off, `webview` off, audit SPI App Store) | **3 à 4 semaines** | **Élevée** (145 crates + couplage C++ `bun-jsc` / `bun-usockets`) |
| **3. Cible `staticlib` + C ABI `libbun-ios` + intégration `BunRuntimeWorker.appex`** (remplacement de `main()` CLI par point d'entrée réentrant/isolé dans ExtensionKit, redirection `stdout`/`stderr`/PTY, shims `clonefile` & `esbuild-wasm`) | **2 semaines** | **Moyenne-Élevée** |
| **Total portage complet `libbun-ios` 1.5.0** | **~7 à 9 semaines** | **Risque planning élevé pour bloquer M1 dessus** |

### 4.2 Recommandation Concrète : **GO avec Architecture Découplée en 2 Voies (M0.3 → M1)**

1. **Ne PAS bloquer M1 sur la compilation complète de `libbun-ios` v1.5.0 mono-bloc :**  
   M0.1 a déjà prouvé que l'architecture `ExtensionKit` + Rust FFI (`vibearbor-ffi-smoke`) + `WKWebView` + `APFS clonefile()` fonctionne à 100 % avec crash-isolation en **11 ms** et respawn en **245 ms**. Or, un portage complet d'`oven-sh/WebKit` + `oven-sh/bun` v1.5.0 représente **7 à 9 semaines** de travail C++/Rust bas niveau avant d'avoir le premier écran utile de l'IDE.
2. **Option retenue recommandée pour M0.3 / M1 — « Scoped Stripping + Cœur Rust Natif Réutilisable » :**
   - **Réutiliser immédiatement les crates Rust de Bun qui compilent déjà en `aarch64-apple-ios` (62/145 PASS)** *ou* les briques pures Rust/WASM pour le MVP M1 (`bun_semver`, `bun_paths`, `bun_tar`, `bun_http1`, `oxc`/SWC WASM, `PGlite` WASM, `brush-core`), exécutées nativement dans `BunRuntimeWorker` / `AgentRuntimeWorker` et `WASIHost` (`WKWebView` avec JIT JS + JIT Wasm actif !).
   - **En parallèle (piste dédiée M0.3 `libbun-ios`), attaquer uniquement le chemin minimal JITless :**
     1. Tester `ENABLE_JIT=OFF` + `ENABLE_C_LOOP=OFF` (ou `ENABLE_C_LOOP=ON`) sur `WebKit` avec un patch `OSAllocatorPOSIX.cpp` basculant `OS(IOS_FAMILY)` sur `mmap()` (et désactivation de `AOT`/`corpse`/`FFIStubs` Mach-VM) afin d'obtenir `libJavaScriptCore.a` + `libWTF.a` + `libbmalloc.a`.
     2. Porter `bun_sys`, `bun_analytics` et `bun_uws_sys` (les **3 seuls bloqueurs directs** des 80 crates restants) afin de mesurer le compilat complet de `bun_runtime` sur `aarch64-apple-ios`.
   - **Pivot de repli validé si JSC C-Loop s'avère trop lent ou trop coûteux à maintenir :** utiliser le moteur **JavaScriptCore système d'Apple** (ou **QuickJS-ng / Hermes JITless** + **WASIHost `WKWebView` avec JIT Wasm** pour les outils JS/TS lourds comme TypeScript, Vite/esbuild-wasm, et `omp` compilé/transpilé). *Rappel crucial :* `JavaScriptCore.framework` est **officiellement présent sur iPadOS** (sans JIT dans les processus tiers) et évite d'embarquer + maintenir un fork CMake complet d'`oven-sh/WebKit` pour la partie JS pure, tandis que le cœur gestionnaire de paquets (`install`, `resolver`, `semver`, `tar`, `clonefile`) de Bun est du **Rust pur compilable en `aarch64-apple-ios`**.

---

## 5. Prérequis pour Tests sur Appareil Physique (`iPad Pro de Bertrand`)

Afin de valider `os_proc_available_memory()`, l'entitlement `com.apple.developer.kernel.increased-memory-limit` et le comportement réel AMFI / Jetsam sur l'appareil physique appairé (`iPad Pro de Bertrand`, UDID `00008103-00125829018A001E`, `iPadOS 27.3.1`), l'utilisateur doit fournir son identifiant d'équipe Apple Developer dans le fichier ignoré par Git `Config/Local.xcconfig` :

```xcconfig
DEVELOPMENT_TEAM = <VOTRE_TEAM_ID_APPLE>
```

*(Voir [Config/Base.xcconfig](file:///Users/bpresles/.paradev/worktrees/Paradev_iOS/jaimerais-etudier-la-961376d4/Config/Base.xcconfig), qui inclut automatiquement `#include? "Local.xcconfig"` sans modifier aucun fichier suivi par Git.)*
