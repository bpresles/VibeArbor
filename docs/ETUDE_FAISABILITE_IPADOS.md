# Étude de Faisabilité & Architecture Cible : VibeArbor pour iPadOS (100 % Conforme Apple App Store)

**Date :** 28 décembre 2026  
**Statut :** Étude de faisabilité validée et consolidée après revue `/grill-me` — voir le plan d'exécution complet dans [PLAN_IMPLEMENTATION_MVP.md](./PLAN_IMPLEMENTATION_MVP.md)  
**Identité retenue :** **VibeArbor** (projet indépendant libre de droits inspiré de l'architecture MIT de Paradev) | CLI interne : `varbor` | Configuration : `.vibearbor/config.toml` (avec rétrocompatibilité transparente `.paradev/` et `.superset/`).  
**Périmètre MVP verrouillé :** Application **100 % SwiftUI native** réservée aux **iPad Apple Silicon M-series (`≥ 8 Go RAM`)**, embarquant nativement **Bun 1.5**, **Git CLI (worktrees) + OpenSSH**, le harnais IA **Oh My Pi (`omp`)** en mode hybride (**Terminal TUI + Chat SwiftUI ACP**), éditeur **Runestone + Tree-sitter + LSP TypeScript**, `bun:sqlite` + **PGlite (WASM)**, WebView locale + Mini-DevTools, `FileProvider` filtré, intégration PRs GitHub/GitLab et monétisation **StoreKit 2** (essai d'introduction 14j sur Mensuel/Annuel + Lifetime). Architecture prête pour **Rust via WebAssembly (WASI)** en post-MVP.

---

## 1. Synthèse Exécutive & Verdict

### Verdict global : **FAISABLE EN CONFORMITÉ STRICTE APP STORE**

La réalisation de **VibeArbor** comme environnement de développement agentique parallèle **100 % autonome dans le conteneur d'une application iPadOS**, sans machine virtuelle (ni QEMU/UTM, ni conteneur Linux émulé) et dans le **respect strict des règles de l'Apple App Store**, est **techniquement et juridiquement réalisable**. Plusieurs applications approuvées sur l'App Store ont déjà validé séparément chacune des briques critiques :
- **Code App** (`thebaselab/codeapp`) : exécution locale d'un runtime JS + gestionnaire de paquets via processus isolés `ExtensionKit`.
- **a-Shell** (`holzschu/a-Shell`) & **Blink Shell** : terminal UNIX in-process, client OpenSSH/clés SSH et compilateur Clang/WASI exécuté via `WKWebView`.
- **Working Copy** : gestion avancée de dépôts Git locaux sur APFS + SSH/Keychain.
- **Ferric** (`getferric.dev`) : IDE Rust complet sur iPad compilant et exécutant du code Rust 100 % hors-ligne via une chaîne `rustc` + `cargo` + `lld` compilée en WebAssembly (`wasm32-wasip1`).

Les arbitrages arrêtés lors de l'étude éliminent les risques majeurs de rejet App Store :

| Dimension étudiée | Verdict Noyau iPadOS & App Store | Décision architecturale retenue pour VibeArbor |
| :--- | :--- | :--- |
| **Bun 1.5, Git CLI, SSH, Shell & Oh My Pi dans le MVP** | **FAISABLE** | Compilés en frameworks natifs `aarch64-apple-ios`, signés par le certificat développeur Apple dans le bundle `.ipa`. Bun tourne en mode **JITless** (`BUN_JSC_useJIT=0`), tandis qu'`Oh My Pi` est pré-compilé en code machine natif AOT au build Xcode via `bun compile` (Bun 1.5). |
| **Mises à jour des runtimes (Bun, Git, SSH, `omp`)** | **PAS D'OTA NATIF** (XNU/AMFI + Guideline 2.5.2) | **Aucun téléchargement OTA de binaires natifs.** Tous les runtimes et binaires système sont embarqués dans l'app et mis à jour exclusivement via les mises à jour App Store de VibeArbor. |
| **`bun install` (installation de dépendances npm)** | **FAISABLE AVEC SHIMS WASM** | Fonctionne nativement pour **100 % des paquets JS/TS purs et `.wasm`**. Pour les paquets reposant sur des binaires natifs précompilés (`esbuild`, `@swc/core`, Rollup natif), `libbun-ios` intègre une **redirection automatique transparente** vers leurs équivalents officiels WebAssembly (`esbuild-wasm`, `@swc/wasm`, `@rollup/wasm-node`) ou modules pré-signés (`bun:sqlite`). |
| **Bases de données locales sans Docker** | **FAISABLE** | Combinaison de **`bun:sqlite`** natif, de **`PGlite`** (`@electric-sql/pglite`, PostgreSQL complet compilé en WASM et pré-caché) et des bases Cloud distantes. Les commandes `docker compose` des fichiers `config.toml` sont ignorées proprement avec un message d'orientation clair. |
| **Harnais IA (MVP & Post-MVP)** | **OH MY PI RETENU / TIERS FERMÉS ÉCARTÉS** | **Oh My Pi (`omp`)** (100 % open-source TS/Bun + Rust `pi-natives`, doté du protocole `omp acp` JSON-RPC 2.0) est retenu comme harnais exclusif. Claude Code et Antigravity (binaires propriétaires fermés non portables en conteneur iOS) sont abandonnés. Aucun LLM local ne tourne sur l'iPad (100 % Cloud BYOK + endpoints LAN/Tailscale). |
| **Rust (`rustup`) en Post-MVP (V2)** | **FAISABLE EN WASI** | Embarquement en V2 de `rustc` + `cargo` + `lld` + `rust-analyzer` compilés en **WASI (`wasm32-wasip1/p2`)** et exécutés avec le JIT WebAssembly officiel de `WKWebView` (`WASIHost` posé dès le MVP). |

---

## 2. Analyse des Contraintes Techniques iPadOS & Règles App Store

### 2.1 Les 4 verrous techniques du noyau XNU sur iPadOS

1. **Signature de code obligatoire au niveau noyau (AMFI — *Apple Mobile File Integrity*) :**
   - Toute page mémoire exécutable (`PROT_EXEC`) issue d'un binaire Mach-O (exécutable, `.dylib`, `.framework`, addon `.node`) doit porter la signature cryptographique délivrée lors de la soumission App Store.
   - **Conséquence :** Il est impossible de télécharger un binaire précompilé (`bun`, `rustc`, addon `.node` `darwin-arm64`), ni de compiler localement un programme C/Rust en ARM64 sur l'iPad pour l'exécuter.
2. **Interdiction du JIT (`W^X` / absence de `MAP_JIT`) dans les processus de l'app :**
   - L'entitlement `com.apple.developer.cs.allow-jit` n'est pas accordé aux applications App Store tierces.
   - **Exception système officielle :** **`WKWebView`** exécute ses pages et WebWorkers dans le processus système Apple `com.apple.WebKit.WebContent`, qui **dispose du JIT JavaScript et du JIT WebAssembly (BBQ/OMG)**. À l'inverse, JavaScriptCore embarqué directement dans un processus natif de l'app ou d'une extension (`libbun-ios`) fonctionne en **mode interprété sans JIT (LLInt / C-Loop)**.
3. **Interdiction de `fork()`, `execve()` et `posix_spawn()` :**
   - Le sandbox iPadOS refuse la création de sous-processus UNIX classiques (`EPERM`).
   - **Solution retenue :** Combinaison d'un pool de processus XPC officiels **`ExtensionKit`** (isolant chaque serveur `bun`, chaque agent `omp` et les exécutions CLI `git`) et d'un shell POSIX réentrant écrit en Rust (**`brush-core`**) exécutant les utilitaires UNIX courants (`uutils`, `ripgrep`, `fd`, `jq`) en mémoire via le courtier `VibeArborProcessBroker`.
4. **Gestion mémoire Jetsam & cycle de vie iPadOS :**
   - Avec la restriction App Store **`ipad-minimum-performance-m1`** et l'entitlement public **`com.apple.developer.kernel.increased-memory-limit`** déclaré sur l'app principale *et* sur chaque cible `ExtensionKit`, le plafond mémoire utilisable atteint ~5 Go sur les iPad M-series 8 Go et ~10–12 Go sur les iPad Pro 12/16 Go+.
   - Hors *Stage Manager* / *Split View*, iPadOS suspend une app passée en arrière-plan après ~30 secondes (`beginBackgroundTask`). VibeArbor combine donc une option **anti-veille écran** pendant qu'un agent travaille, une sauvegarde continue des flux terminaux/ACP et des **Live Activities + notifications locales**.

### 2.2 Conformité Réglementaire App Store (Guidelines 2.5.2, 2.4.1, 3.1.2, 5.2.1 & DPLA §3.3.1B)

1. **Guideline 2.5.2 & DPLA Section 3.3.1B (Environnements de programmation) :**
   - Aucun code natif téléchargé à chaud ;
   - Aucune boutique ou galerie d'applications prêtes à l'emploi (*no storefront*) ;
   - Intégralité du code source **visible et modifiable par l'utilisateur** grâce à l'éditeur natif intégré (**Runestone + Tree-sitter + LSP TypeScript**) ;
   - Panneau de prévisualisation web (`WKWebView`) explicitement encadré par les barres d'outils et les Mini-DevTools de l'IDE.
2. **Guideline 2.4.1 (Compatibilité matérielle M-series) :**
   - Filtrage App Store via `UIRequiredDeviceCapabilities = ["arm64", "metal", "ipad-minimum-performance-m1"]`.
   - Adaptation dynamique de la concurrence par `MemoryGovernor` (2 workers lourds actifs sur modèles 8 Go ; 5 à 6 sur modèles 12/16 Go+) afin que tout iPad M-series éligible fonctionne de manière fluide lors des tests App Review comme en production.
3. **Guideline 3.1.2 (Abonnements StoreKit 2, Essai d'introduction 14 jours & Propriété des données) :**
   - Offre d'introduction StoreKit 2 native (14 jours à 0 € sur les abonnements Mensuel et Annuel) + option d'achat unique **Lifetime** dès l'onboarding, avec affichage clair des conditions, de la Privacy Policy et de l'EULA.
   - Respect intégral de la période d'essai de 14 jours même en cas de résiliation anticipée du renouvellement automatique (`Transaction.currentEntitlements`).
   - En cas d'expiration sans abonnement actif ni Lifetime, bascule en **mode « Lecture & Export seul »** afin que l'utilisateur conserve toujours l'accès en lecture et l'exportation de ses dépôts locaux.
4. **Guideline 5.2.1 (Propriété Intellectuelle & Marques) :**
   - Adoption de la marque originale **VibeArbor** (`varbor` / `.vibearbor/`), évitant toute confusion avec la marque Paradev comme avec des marques tierces déposées en Classe 9 (telles que Rakuten Viber).

---

## 3. Synthèse Technique des Briques Embarquées

### 3.1 Bun 1.5 (`libbun-ios`) & Services Locaux sans Docker
- **Atout du cœur Rust de Bun 1.4/1.5 :** Toute l'infrastructure lourde de Bun 1.5 (`bun install` avec `clonefile()` APFS, bundler, transpileur TS/JSX, `bun check`, `bun lint`, `bun fmt`, `Bun.diff`, `bun:sqlite`, serveur HTTP/2 `Bun.serve()`) est compilée nativement en ARM64 via Rust (`aarch64-apple-ios`) et tourne à pleine vitesse matérielle sans JIT.
- **JSC JITless (`BUN_JSC_useJIT=0`) :** Le code JS/TS dynamique des projets utilisateur s'exécute dans l'interpréteur LLInt/C-Loop de JavaScriptCore.
- **Shims WASM & Bases de données :** Redirection automatique des paquets npm à binaires natifs vers leurs versions WebAssembly (`esbuild-wasm`, `@swc/wasm`, `@rollup/wasm-node`, `lightningcss-wasm`), et pré-cache de **`PGlite`** (`@electric-sql/pglite`) aux côtés de `bun:sqlite`.

### 3.2 Oh My Pi (`omp`) en Mode Hybride (TUI + Chat SwiftUI ACP)
- **Performance native sans JIT :** Compilé Ahead-of-Time au build Xcode via `bun compile` (Bun 1.5 : démarrage instantané et -40 % d'empreinte RAM), avec `@oh-my-pi/pi-natives` compilé en `aarch64-apple-ios` (Tree-sitter, AST/hashline, recherche rapide, pont `UIPasteboard`).
- **Double interface :** Utilisable en mode TUI complet dans **SwiftTerm** (120 Hz) *et* dans une **vue Chat SwiftUI native tactile** pilotant `omp acp` (JSON-RPC 2.0), avec politique de permissions semi-autonome par worktree et capacité d'**auto-orchestration** de sous-worktrees/agents via la CLI interne `varbor`.
- **Modèles IA :** 100 % BYOK Cloud (Anthropic, Gemini, OpenAI, OpenRouter, Mistral...) + endpoints compatibles OpenAI sur LAN/Tailscale (Ollama/LM Studio distants). Zéro LLM local sur l'iPad pour dédier toute la mémoire vive au code.

### 3.3 Git Worktrees, `FileProvider` Filtré, SSH Secure Enclave & Forges
- **Stockage APFS `.noindex` + `NSFileProviderReplicatedExtension` :** Les dépôts et worktrees vivent exclusivement dans `AppGroup/Library/VibeArborInternal.noindex/` (garantissant `git worktree` et `clonefile()` à pleine vitesse sans indexation Spotlight sur `node_modules`). Une extension `FileProvider` projette de façon asynchrone (*debounced*) les fichiers sources vers l'app *Fichiers* en masquant `node_modules` et `.git/objects`.
- **Git & SSH :** Vrai CLI C **Git** (`NO_FORK` + transports HTTPS/SSH en mémoire) dans un worker `ExtensionKit` + `libgit2` côté UI (*Changes*), `ssh-agent` local adossé au Keychain `ThisDeviceOnly` / Secure Enclave (Face ID), et intégration PRs **GitHub (OAuth Device Flow + PAT)** & **GitLab (PAT cloud/self-hosted)**.

---

## 4. Architecture Globale de VibeArbor

```mermaid
flowchart TD
    subgraph Host["Processus Principal : VibeArbor App (100 % SwiftUI — Multi-Scènes UIScene)"]
        Panes["Split Panes & Right Sidebar\n(Terminaux, Chat ACP, Files/Runestone, Changes, Browser, Pages)"]
        Broker["VibeArborProcessBroker & MemoryGovernor\n(Virtual PTY, Routage IPC/XPC, File d'orchestration 8Go/16Go+)"]
        Store["EntitlementGate (StoreKit 2)\nEssai 14j Mensuel/Annuel + Lifetime\nFallback Lecture & Export seul"]
        SSHAgent["SSH & Secrets Vault\n(Keychain ThisDeviceOnly + Secure Enclave Face ID)"]
        Browser["Browser Pane (WKWebView)\n127.0.0.1 / Option LAN + Mini-DevTools SwiftUI"]
        DB[("SQLite WAL (GRDB)\nProjets, Workspaces, Layouts, Tasks")]
    end

    subgraph AppGroup["Conteneur APFS Partagé (group.app.vibearbor.ios)"]
        NoIndex["Library/VibeArborInternal.noindex/\nDépôts Git, Worktrees, Cache Bun CoW, PGlite & Shims WASM"]
        Sockets["Sockets UNIX Internes\n(broker.sock, ssh-agent.sock, pty-*.sock, acp-*.sock)"]
    end

    subgraph Workers["Pool de Workers Isolés ExtensionKit (increased-memory-limit)"]
        W1["AgentRuntimeWorker\nOh My Pi (AOT) : Mode TUI ou Serveur ACP\n+ omp-natives-ios + Shell Rust (brush-core)"]
        W2["BunRuntimeWorker\nlibbun-ios 1.5 (JITless) : bun install/dev/test\n+ TypeScript LSP + bun:sqlite / PGlite"]
        W3["GitCommandWorker\nGit CLI C complet (NO_FORK, worktrees)"]
    end

    subgraph FileProv["Extension Système Fichiers"]
        FP["VibeArborFileProvider\nProjection asynchrone debounced\n(masque node_modules & .git/objects)"]
    end

    subgraph WebKitWASI["Processus Système Apple WebKit (JIT Actif)"]
        WASI["WASIHost Headless\nMVP : Accélération Shims WASM\nPost-MVP : Rust (rustc + cargo + lld WASI)"]
    end

    Panes <--> Broker
    Broker <--> W1 & W2 & W3
    Broker <--> WASI
    Browser <-->|"HTTP / WS Loopback ou LAN"| W2
    W1 & W2 & W3 <--> NoIndex & Sockets
    W3 <--> SSHAgent
    FP <-->|"Lecture / Écriture filtrée"| NoIndex
```

Pour le découpage détaillé des cibles Xcode, des protocoles IPC, des jalons M0 à M5 et des flux de travail parallélisables par l'orchestrateur, consulter [PLAN_IMPLEMENTATION_MVP.md](./PLAN_IMPLEMENTATION_MVP.md).
