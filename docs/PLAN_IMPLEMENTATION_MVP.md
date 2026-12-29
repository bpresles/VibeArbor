# Plan d'Architecture, Spécifications & Orchestration — VibeArbor pour iPadOS (MVP)

**Date :** 28 décembre 2026  
**Référence étude de faisabilité :** [ETUDE_FAISABILITE_IPADOS.md](./ETUDE_FAISABILITE_IPADOS.md)  
**Statut :** Spécification finale verrouillée après session `/grill-me` — prête pour exécution et orchestration multi-agents.

---

## 1. Contrat de Design Verrouillé (Toutes Décisions `/grill-me`)

### 1.1 Identité, Namespace & Rétrocompatibilité
- **Nom commercial & applicatif :** **VibeArbor** (attention à la casse CamelCase : `V` et `A` majuscules).
- **Bundle Identifiers & App Group (centralisés dans `Config/Base.xcconfig`) :**
  - App principale : `app.vibearbor.ios`
  - Workers `ExtensionKit` : `app.vibearbor.ios.bun-worker`, `app.vibearbor.ios.agent-worker`, `app.vibearbor.ios.git-worker` (un seul segment après le préfixe parent, requis par `installd` sur iPadOS)
  - Extension Fichiers : `app.vibearbor.ios.fileprovider`
  - Live Activity Widget : `app.vibearbor.ios.widgets`
  - App Group partagé : `group.app.vibearbor.ios`
- **CLI interne & Configuration des dépôts :**
  - Commande principale : **`varbor`** (ex: `varbor panes split`, `varbor browser screenshot`, `varbor workspaces create`, `varbor agents wait`).
  - Dossier de configuration natif : **`.vibearbor/config.toml`** (et `.vibearbor/config.local.toml`, `.vibearbor/setup.sh`).
  - **Double compatibilité transparente :** Si un dépôt cloné ne contient pas `.vibearbor/config.toml`, VibeArbor détecte et exécute automatiquement `.paradev/config.toml` ou `.superset/config.toml`. Dans le shell embarqué, les alias CLI `paradev` et `superset` pointent vers `varbor`, et les variables d'environnement sont injectées sous les deux préfixes (`VIBEARBOR_WORKSPACE_ID` / `SUPERSET_WORKSPACE_ID`, `VIBEARBOR_WORKSPACE_NAME` / `SUPERSET_WORKSPACE_NAME`, `VIBEARBOR_ROOT_PATH` / `SUPERSET_ROOT_PATH`, `VIBEARBOR_TERMINAL_ID` / `SUPERSET_TERMINAL_ID`, `VIBEARBOR_ENV=local` / `SUPERSET_ENV=local`).

### 1.2 Monétisation StoreKit 2 & Mode « Lecture & Export seul »
- **Modèle 100 % BYOK :** L'utilisateur fournit ses propres clés API LLM ; VibeArbor ne facture ni ne proxifie aucun token IA.
- **Écran d'onboarding StoreKit 2 (2 formules publiques + Lifetime via code promo uniquement) :**
  1. **Abonnement Mensuel** (`app.vibearbor.pro.monthly`) — **9,99 €/mois** (adapté automatiquement selon la devise du storefront Apple), inclut une **offre d'introduction gratuite StoreKit 2 de 14 jours** (validation Face ID à 0 €).
  2. **Abonnement Annuel** (`app.vibearbor.pro.yearly`) — **99,99 €/an** (adapté selon la devise, affiche dynamiquement le **% de réduction** par rapport à 12 mois mensuels — soit **-17 %**), inclut une **offre d'introduction gratuite StoreKit 2 de 14 jours** (validation Face ID à 0 €).
  3. **Déblocage Lifetime via code promo uniquement** (`app.vibearbor.pro.lifetime`, Non-Consumable IAP) — **absent du paywall public** ; activable exclusivement via le bouton *Redeem Offer / Promo Code* (`.offerCodeRedemption`).
- **Règles strictes d'`EntitlementGate` (StoreKit 2 `Transaction.currentEntitlements`) :**
  - Tant qu'un entitlement vérifié `.verified(transaction)` est présent dans `Transaction.currentEntitlements` (y compris lorsqu'un utilisateur a **résilié le renouvellement automatique pendant sa fenêtre d'essai de 14 jours** mais que `transaction.expirationDate > Date.now`), **100 % des fonctionnalités restent débloquées jusqu'à l'échéance exacte**.
  - Une fois la date d'expiration dépassée sans abonnement actif ni achat Lifetime, l'application bascule en **mode « Lecture & Export seul »** :
    - *Autorisé :* Ouverture de l'app, navigation dans les worktrees existants, lecture des fichiers dans Runestone (mode `isEditable = false`), consultation de l'historique Git/*Changes*, export ZIP/dossier et lecture via l'extension *Fichiers* (`VibeArborFileProvider`).
    - *Verrouillé (affiche la bannière de réactivation StoreKit 2) :* Exécution de commandes Terminal/Bun, lancement d'`Oh My Pi`, édition de fichiers, création de projets/worktrees et opérations Git d'écriture/push.
  - L'écran Paywall affiche obligatoirement la durée de l'essai (14 jours), le prix récurrent post-essai, le bouton *Restaurer les achats* (`AppStore.sync()`), ainsi que les liens vers l'**EULA** et la **Privacy Policy** (conformité Guideline 3.1.2c).

### 1.3 Cible Matérielle, UI 100 % SwiftUI & Cycle de Vie iPadOS
- **Restriction matérielle M-series :** `IPHONEOS_DEPLOYMENT_TARGET = 26.0`, `TARGETED_DEVICE_FAMILY = 2` (iPad uniquement), `UIRequiredDeviceCapabilities = ["arm64", "metal", "ipad-minimum-performance-m1"]`.
  - *Note cible 26.0 :* Requis pour les APIs natives iOS 26.0+ d'`ExtensionFoundation` (`AppExtensionProcess`, `AppExtensionPoint.Monitor`, `ConnectionHandler`), supportées par tous les iPad M1 à M5.
- **Gouverneur de mémoire adaptatif (`MemoryGovernor`) :**
  - Détection au démarrage via `ProcessInfo.processInfo.physicalMemory` et monitoring continu via `os_proc_available_memory()` dans chaque processus :
    - **Palier 8 Go (iPad Air/Pro M1–M4 standard) :** Plafond par défaut de **2 workers lourds simultanés** (ex. 1 agent `omp` + 1 serveur `bun run dev`, ou 2 agents `omp`).
    - **Palier 12 Go / 16 Go+ (iPad Pro 1 To/2 To & M5+) :** Plafond par défaut de **5 à 6 workers lourds simultanés**.
  - Les agents supplémentaires lancés par l'utilisateur ou par auto-orchestration sont placés en file d'attente (`queued`) et démarrent automatiquement dès qu'un slot mémoire se libère.
- **Multi-fenêtrage `UIScene` & Maintien actif :**
  - Support complet de **`UIApplicationSupportsMultipleScenes = true`** dès le MVP : l'utilisateur en Stage Manager avec écran externe peut ouvrir plusieurs fenêtres VibeArbor (ex: un workspace sur l'iPad et un second workspace ou un panneau *Browser* plein écran sur le moniteur externe).
  - Option activée par défaut (débrayable dans les réglages) : **« Empêcher la mise en veille de l'écran pendant l'exécution d'un agent »** (`UIApplication.shared.isIdleTimerDisabled = hasActiveAgentTurn`).
  - Lors d'un passage en arrière-plan : `beginBackgroundTask` (~30 s) pour terminer proprement le tour réseau en cours + **Live Activity (ActivityKit)** affichant l'avancement des agents actifs + notification locale lorsqu'un agent termine ou attend une permission (`session/request_permission`).

### 1.4 Agent IA `Oh My Pi` (`omp`) : Terminal TUI Exclusif, Permissions, Orchestration & Modèles
- **Harnais exclusif :** `Oh My Pi` (`can1357/oh-my-pi`) embarqué et signé (`WKWebView` + `pi_natives.wasm32-wasip1.wasm` + `SwiftTermDriver`). Aucun support de Claude Code ni d'Antigravity.
- **Mode d'interaction unique par session :**
  - **Mode Terminal TUI (`PaneKind.omp` / `terminalTUI`) :** Exécute `omp` interactif dans l'onglet principal **Oh My Pi** via `SwiftTerm` 120 Hz.
- **Politique de permissions semi-autonome par worktree (médiée par ACP `session/request_permission` et le `ProcessBroker`) :**
  - *Auto-approuvé dans le worktree actif :* Lecture/édition/création de fichiers sources (hors `.env*`), `bun install`, `bun test`, `bun run`, `bun check/lint/fmt`, recherches `rg`/`fd`, commandes `git` locales (`status`, `diff`, `log`, `add`, `commit`, `branch`, `checkout`), pilotage UI local `varbor panes/browser/tasks`.
  - *Confirmation tactile explicite requise :* `git push` (avec alerte renforcée sur `--force`), modification/lecture de fichiers `.env*` ou secrets, requêtes réseau sortantes vers des hôtes arbitraires hors endpoints LLM/npm/Git configurés, création massive de sous-agents au-delà d'un seuil, et tout accès hors du répertoire du worktree actif.
- **Auto-orchestration multi-agents :** Un agent `omp` peut créer des sous-worktrees et dispatcher des agents enfants via `varbor workspaces create --local --name ... --branch ... --agent omp --prompt "..."`, attendre leur complétion (`varbor agents wait`) et lire leur sortie (`varbor terminals read` / `varbor sessions read`), sous contrôle du `MemoryGovernor`.
- **Fournisseurs IA supportés :**
  - Tous les fournisseurs Cloud HTTPS en BYOK (Anthropic, Google Gemini, OpenAI, OpenRouter, Mistral, xAI, DeepSeek, Groq, etc.) ;
  - Les serveurs compatibles OpenAI sur le réseau local LAN ou Tailscale (ex: Ollama, LM Studio, llama.cpp ou vLLM tournant sur un Mac ou serveur personnel).
  - **Exclusion définitive :** **Aucun LLM local ne tourne ni ne tournera jamais sur l'iPad** (zéro dépendance MLX / CoreML / Apple FoundationModels).

### 1.5 Éditeur Autonome, Browser + Mini-DevTools, Bases de Données & Git/Forges
- **Éditeur intégré (*Files* — Runestone + Tree-sitter + LSP) :**
  - Coloration syntaxique incrémentale Tree-sitter (TS, TSX, JS, JSX, JSON, HTML, CSS, TOML, Markdown, YAML, Bash, SQL, et Rust en prévision de la V2), **multi-onglets**, **recherche et remplacement global** (`ripgrep`), numéros de lignes/pliage, et **client LSP léger** connecté à `typescript-language-server` / `bun check` dans `BunRuntimeWorker` (autocomplétion, diagnostics inline, *Go to Definition*).
- **Panneau *Browser* (`WKWebView`) & Réseau Dev Server :**
  - Écoute sur **`127.0.0.1` privé par défaut**, avec bascule explicite par workspace **« Exposer sur le Wi-Fi local (`0.0.0.0` / LAN) »** (déclenchant la permission système `NSLocalNetworkUsageDescription` et affichant l'URL `http://<ipad-ip>:<port>`).
  - **Mini-DevTools SwiftUI intégrés** sous la `WKWebView` :
    1. *Console JS* interactive (capture `console.log/warn/error` + champ d'évaluation JS direct) ;
    2. *Inspecteur Réseau* (interception `fetch`, `XMLHttpRequest` et `WebSocket` via `WKUserScript` injecté au `atDocumentStart` : méthode, URL, statut, durée, aperçu payload) ;
    3. *Viewport Responsive* (sélecteur de largeur simulée : iPhone, iPad Split, Desktop 1440p, Auto).
- **Bases de données & Services sans Docker :**
  - **`bun:sqlite`** natif + **`PGlite` (`@electric-sql/pglite`)** pré-embarqué dans le cache interne de VibeArbor (permettant d'exécuter PostgreSQL localement en WebAssembly sans Docker) + bases Cloud distantes.
  - Les commandes `docker` / `docker compose` rencontrées dans `.vibearbor/config.toml` (ou `.paradev/config.toml`) sont interceptées par un stub shell `docker` qui retourne proprement un avertissement non bloquant dans `[archive]` et un guide explicite dans `[setup]` suggérant `PGlite`, `bun:sqlite` ou une URL distante `.env`.
- **Stockage APFS, `FileProvider`, Secrets `ThisDeviceOnly` & Forges :**
  - **Clone / Import obligatoire dans le conteneur interne APFS `.noindex`** (pas d'ouverture *in-place* de dossiers externes).
  - **`VibeArborFileProvider` (`NSFileProviderReplicatedExtension`) :** Projette de façon asynchrone et *debounced* (2 s après fin d'écriture/commande Git) l'arborescence source des worktrees vers l'app *Fichiers* d'iPadOS, en excluant strictement `node_modules`, `.git/objects`, `.bun` et caches de build.
  - **Secrets strictement locaux à l'iPad (`ThisDeviceOnly`) :** Toutes les entrées Keychain (clés privées SSH avec Secure Enclave / Face ID, tokens GitHub/GitLab, clés API LLM) utilisent `kSecAttrAccessibleWhenUnlockedThisDeviceOnly` et `kSecAttrSynchronizable = false` (**aucune synchronisation iCloud Keychain**).
  - **Authentification Forges & PRs :** **GitHub OAuth 2.0 Device Flow** (`github.com/login/device`, sans backend) + **PAT GitHub**, et **PAT GitLab** (`gitlab.com` + URL d'instance self-hosted configurable). Permet de lister/cloner les dépôts, créer un worktree depuis une PR/MR existante (`varbor workspaces create --pr <num>`) et ouvrir/suivre une PR depuis l'onglet *Changes*.
  - **Fusion de branches :** Aucun outil graphique de merge entre worktrees au MVP (fusion via PR GitHub/GitLab ou via `git merge` / `git rebase` dans le terminal).
- **Socle d'extensibilité Post-MVP pour Rust (WASI) :**
  - Protocole `ToolchainProvider` et hôte `WASIHost` (`WKWebView` headless 1×1 pt disposant du JIT WebAssembly d'Apple) intégrés dès le MVP afin d'accueillir en V2 un bundle `rustc` + `cargo` + `lld` + `rust-analyzer` compilé en `wasm32-wasip1/p2`.

---

## 2. Arborescence Cible du Monorepo (`VibeArbor`)

```text
VibeArbor/
├── VibeArbor.xcodeproj                   # Généré de façon reproductible via XcodeGen (project.yml)
├── project.yml                           # Définition déclarative XcodeGen (évite les conflits merge .pbxproj entre agents !)
├── Config/
│   ├── Base.xcconfig                     # Bundle IDs, Team ID, Version, IPHONEOS_DEPLOYMENT_TARGET = 26.0
│   ├── VibeArbor.storekit                # Configuration StoreKit 2 locale (Mensuel 14j, Annuel 14j, Lifetime)
│   ├── App.entitlements                  # App Group + Keychain + increased-memory-limit
│   ├── WorkerExtension.entitlements      # App Group + increased-memory-limit
│   └── FileProvider.entitlements         # App Group + FileProvider
├── Apps/
│   ├── VibeArborApp/                     # Cible principale iPadOS (SwiftUI multi-scènes UIScene)
│   └── Extensions/
│       ├── BunRuntimeWorker/             # ExtensionKit worker : libbun-ios 1.5 + LSP TypeScript + PGlite
│       ├── AgentRuntimeWorker/           # ExtensionKit worker : Oh My Pi (AOT) TUI & ACP + brush-core
│       ├── GitCommandWorker/             # ExtensionKit worker : Git CLI C complet (NO_FORK, worktrees)
│       ├── VibeArborFileProvider/        # NSFileProviderReplicatedExtension filtrée (sans node_modules/.git)
│       └── VibeArborLiveActivity/        # WidgetKit / ActivityKit : suivi temps réel des agents en arrière-plan
├── Packages/
│   ├── VibeArborContracts/               # Swift Package ZÉRO dépendance : types partagés, RPC XPC, ACP, modèles DB
│   ├── VibeArborCore/                    # Swift Package : logique métier & moteurs systèmes
│   │   ├── EntitlementGate/              # StoreKit 2 (offres 14j, Lifetime, mode Lecture & Export seul)
│   │   ├── ProcessBroker/                # Routage commandes, Virtual PTY, sockets UNIX, pool ExtensionKit
│   │   ├── MemoryGovernor/               # Quotas 8Go vs 12/16Go+, file d'attente d'agents, MetricKit
│   │   ├── ACPClient/                    # Orchestration agent & moteur de permissions semi-autonome
│   │   ├── WorkspaceEngine/              # libgit2 rapide, worktrees, parseur .vibearbor/.paradev/.superset TOML
│   │   ├── ForgeClient/                  # GitHub Device Flow + PAT, GitLab PAT (cloud/self-hosted), PRs/MRs
│   │   ├── SecretsVault/                 # Keychain ThisDeviceOnly + Secure Enclave Face ID + serveur SSH_AUTH_SOCK
│   │   ├── BrowserBridge/                # Contrôleur WKWebView, option LAN 0.0.0.0, capture Console/Network/Screenshot
│   │   ├── LSPBridge/                    # Client JSON-RPC LSP TypeScript pour l'éditeur Runestone
│   │   ├── WASIHost/                     # WKWebView headless WASI Preview 1/2 + registre ToolchainProvider (futur Rust)
│   │   ├── InternalCLI/                  # Serveur RPC exécutant `varbor` (et alias `paradev` / `superset`)
│   │   └── Persistence/                  # Schéma & migrations SQLite WAL via GRDB.swift
│   └── VibeArborUI/                      # Swift Package : vues 100 % SwiftUI
│       ├── OnboardingPaywall/            # Écran StoreKit 2 (Mensuel/Annuel 14j + Lifetime + bannière Lecture seule)
│       ├── SceneShell/                   # Multi-fenêtres UIScene, sidebar Projets/Worktrees, jauge RAM, anti-veille
│       ├── SplitPaneTree/                # Arbre récursif de Split Panes (Main Area + Right Sidebar)
│       ├── TerminalPane/                 # Wrapper SwiftTerm 120Hz + barre clavier tactile iPad & Magic Keyboard
│       ├── EditorPane/                   # Runestone + Tree-sitter + multi-onglets + recherche rg + autocomplétion LSP
│       ├── ChangesPane/                  # Visualiseur de Diff Git natif + commit/push + création/statut de PR
│       ├── BrowserPane/                  # WKWebView + switch LAN + Mini-DevTools SwiftUI (Console, Réseau, Viewports)
│       ├── PagesPane/                    # Visionneuse locale sécurisée de rapports HTML
│       └── Settings/                     # Clés SSH (Face ID), clés API BYOK & endpoints LAN/Tailscale, comptes GitHub/GitLab
├── Native/                               # Workspace Cargo (Rust) + scripts CMake cross-compilés vers aarch64-apple-ios
│   ├── Cargo.toml
│   ├── include/vibearbor_ffi.h           # En-tête C généré par cbindgen (contrat FFI avec Swift)
│   ├── crates/
│   │   ├── vibearbor-shell/              # brush-core + brush-builtins + builtins custom (`varbor`, stub `docker`) + uutils + rg + fd + jq
│   │   └── omp-natives-ios/              # Adaptation iOS de @oh-my-pi/pi-natives (Tree-sitter, AST, UIPasteboard)
│   ├── vendor/
│   │   ├── bun-ios/                      # Fork iOS oven-sh/bun v1.5 (JSC JITless + IPC spawn + WASM shims + cache PGlite)
│   │   └── git-ios/                      # Git C officiel patché NO_FORK + libgit2 + libssh2 / OpenSSH client
│   └── scripts/
│       ├── build-jsc-jitless-ios.sh
│       ├── build-bun-ios.sh
│       ├── build-omp-aot-ios.sh
│       └── build-git-ssh-ios.sh
└── docs/
    ├── ETUDE_FAISABILITE_IPADOS.md
    └── PLAN_IMPLEMENTATION_MVP.md
```

> [!IMPORTANT]
> **Règle d'orchestration multi-agents n°1 — `XcodeGen` (`project.yml`) & `VibeArborContracts` :**  
> Ne jamais commiter un fichier `.pbxproj` édité manuellement par plusieurs agents en parallèle : utiliser **`project.yml` (XcodeGen)** et découper toute la logique dans les Swift Packages locaux (`VibeArborContracts`, `VibeArborCore`, `VibeArborUI`) et le workspace Cargo (`Native/`). En verrouillant d'abord **`VibeArborContracts`** et **`include/vibearbor_ffi.h`**, jusqu'à 4 agents de développement peuvent travailler simultanément sur des worktrees distincts sans aucun conflit de fusion.

---

## 3. Spécifications des Protocoles & Sous-Systèmes Clés

### 3.1 Disposition du Conteneur APFS (`group.app.vibearbor.ios`)
```text
<AppGroup: group.app.vibearbor.ios>/
├── Library/VibeArborInternal.noindex/    # Suffixe .noindex : aucune indexation Spotlight sur node_modules/.git
│   ├── bun/
│   │   ├── install/cache/                # Cache global Bun (Copy-on-Write APFS clonefile)
│   │   └── prebundled-shims/             # Tarballs pré-embarqués : esbuild-wasm, @swc/wasm, @rollup/wasm-node, @electric-sql/pglite
│   ├── repos/<project-id>/               # Dépôt Git racine ($VIBEARBOR_ROOT_PATH / $SUPERSET_ROOT_PATH)
│   ├── worktrees/<project-id>/<ws-slug>/ # Worktrees Git isolés (1 par tâche/agent)
│   ├── db/vibearbor.sqlite               # Base SQLite GRDB en mode WAL (partagée entre UIScenes)
│   └── run/                              # Sockets UNIX : broker.sock, ssh-agent.sock, pty-<id>.sock, acp-<id>.sock
└── Documents/Exports/                    # Exports ZIP/dossiers explicites
```

### 3.2 Routage `VibeArborProcessBroker` & Permissions Semi-Autonomes ACP

1. **Routage des commandes Shell (`vibearbor-shell` → `ProcessBroker`) :**
   - *Builtins Rust in-process (< 2 ms) :* commandes POSIX standard (`uutils`), `rg`, `fd`, `jq`, `curl`, stub informatif `docker` / `docker-compose`, et client RPC `varbor` (avec alias `paradev` et `superset`).
   - *Workers `ExtensionKit` out-of-process :*
     - `git` → `GitCommandWorker` (connecté à `ssh-agent.sock` ou au credential helper HTTPS lisant le PAT/OAuth Keychain) ;
     - `bun`, `node`, `bunx`, `npx` → `BunRuntimeWorker` (avec transmission du flag `allowLANBinding: Bool` contrôlant si `Bun.serve()` est autorisé sur `0.0.0.0` ou contraint à `127.0.0.1`) ;
     - `omp` → `AgentRuntimeWorker` / hôte `OmpWebKitHost` (lancé en Terminal TUI).
   - *Worker WebKit WASI (`WASIHost`) :* exécute les modules `.wasm` lourds avec le JIT WebAssembly d'Apple (et, en V2, les binaires `rustc.wasm` / `cargo.wasm` / `lld.wasm`).

2. **Matrice d'évaluation du moteur de permissions (`ACPPermissionPolicy`) :**
   - **Auto-Approve :** Écriture/lecture dans `<worktree_path>/**` *sauf* `.env*`, `*.pem`, `*.key` ; exécution de `bun install/test/run/check/lint/fmt`, `tsc`, `rg`, `fd`, `jq`, `varbor` ; opérations `git` locales sans accès distant.
   - **Prompt User (Dialogue d'approbation TUI + notification/Live Activity si arrière-plan) :** `git push` (badge rouge critique si `--force` / `--force-with-lease`), accès/modification de `.env*`, `curl`/requêtes vers domaines externes non listés, `varbor workspaces create` au-delà de 3 sous-agents, ou tout chemin résolu par `realpath()` hors de `<worktree_path>`.
   - **Hard Deny :** Tout essai d'accès hors du conteneur `VibeArborInternal.noindex/worktrees/` ou aux sockets d'administration Keychain.

### 3.3 Intercepteur `bun install` iPadOS & Support `PGlite`
Dans `Native/vendor/bun-ios` :
- Désactivation à la compilation de `MAP_JIT` dans JSC (`ENABLE_JIT=OFF`, mode interpréteur LLInt/C-Loop) et remplacement de `posix_spawn` par un appel IPC sur `broker.sock` (passage de descripteurs `SCM_RIGHTS`).
- Table de réécriture intégrée au résolveur `bun install` :
  - `esbuild` → `esbuild-wasm`
  - `@rollup/rollup-*` → `@rollup/wasm-node`
  - `@swc/core` → `@swc/wasm`
  - `lightningcss` → `lightningcss-wasm`
  - `@biomejs/biome` → `@biomejs/wasm-nodejs`
  - `better-sqlite3` → adaptateur JS redirigeant vers `bun:sqlite`
- Pré-cache hors-ligne de **`@electric-sql/pglite`** dans `prebundled-shims/` + modèle `.vibearbor/config.toml` prêt à l'emploi permettant de démarrer une instance PostgreSQL WASM locale persistée dans le worktree.

### 3.4 Modèle de Données SQLite Local (`GRDB.swift` — Mode WAL Multi-Scènes)
- `projects` (`id`, `name`, `root_path`, `forge_kind` [`github`|`gitlab`|`generic`], `forge_base_url`, `remote_url`, `default_branch`, `created_at`)
- `workspaces` (`id`, `project_id`, `parent_workspace_id`, `name`, `branch`, `pr_number`, `worktree_path`, `tags_json`, `allow_lan_server`, `setup_status`, `created_at`)
- `scene_layouts` (`scene_id`, `active_workspace_id`, `main_tabs_json`, `sidebar_open`, `sidebar_fullscreen`, `sidebar_tabs_json`)
- `agent_sessions` (`id`, `workspace_id`, `mode` [`terminal_tui`], `provider_id`, `model_id`, `state` [`queued`|`running`|`waiting_permission`|`idle`|`failed`], `transcript_jsonl_path`, `updated_at`)
- `terminals` (`id`, `workspace_id`, `title`, `cwd`, `worker_uuid`, `listening_ports_json`, `scrollback_path`)
- `tasks` (`id`, `project_id`, `workspace_id`, `title`, `description`, `status`, `dependencies_json`, `updated_at`)
- `forge_accounts` (`id`, `kind` [`github_oauth`|`github_pat`|`gitlab_pat`], `host_url`, `username`, `keychain_ref`)
- `llm_providers` (`id`, `kind`, `display_name`, `base_url`, `is_lan_endpoint`, `keychain_ref`, `enabled_models_json`)
- `ssh_keys_meta` (`id`, `label`, `algorithm`, `public_key`, `fingerprint`, `keychain_ref`, `require_biometrics`)

---

## 4. Plan de Réalisation & Graphe d'Orchestration Multi-Agents (Jalons M0 à M5)

Chaque jalon est structuré pour permettre à un agent **Orchestrateur** de répartir les lots indépendants en parallèle sur des worktrees séparés une fois les contrats (`VibeArborContracts` & `vibearbor_ffi.h`) figés.

### Jalon M0 — Fondations, Contrats & Spike `libbun-ios` sur iPad M-series Physique (Semaines 1 à 3)
- **Étape M0.A (Séquentielle — Socle commun) :**
  - Créer `project.yml` (XcodeGen), `Config/Base.xcconfig`, les fichiers `.entitlements` (`ipad-minimum-performance-m1`, `increased-memory-limit`, App Group `group.app.vibearbor.ios`), le package `VibeArborContracts` et l'en-tête C `Native/include/vibearbor_ffi.h`.
- **Étapes M0.B (Parallélisables en 2 flux) :**
  - *Flux Natif/Bun :* Scripts `build-jsc-jitless-ios.sh` & `build-bun-ios.sh` cross-compilant Bun 1.5 (`ENABLE_JIT=OFF`, IPC `broker.sock` stub) en `BunRuntime.xcframework`, intégré dans `BunRuntimeWorker`.
  - *Flux SwiftCore/UI minimal :* Coque SwiftUI minimale + `ProcessBroker` XPC de base + `WKWebView` de test + sonde `MemoryGovernor` (`os_proc_available_memory()`).
- **Critère Go / No-Go M0 (sur iPad M-series physique) :** Un projet Vite + TypeScript s'installe avec `bun install` (CoW APFS + shims WASM), démarre `bun run dev` sur `127.0.0.1:3000` dans `BunRuntimeWorker` sans crash `MAP_JIT` ni refus AMFI, s'affiche avec HMR dans `WKWebView`, et un `process.exit(1)` du worker laisse l'app hôte intacte.

### Jalon M1 — Shell Rust, Terminal 120 Hz, Git Worktrees, SSH Secure Enclave & Forges (Semaines 4 à 6)
- **Lots parallélisables en 3 worktrees :**
  - *Lot M1-Rust (`Native/crates/vibearbor-shell`) :* Intégration de `brush-core`, `brush-builtins`, `uutils`, `ripgrep`, `fd`, `jq`, stub `docker` et client RPC `varbor` (alias `paradev`/`superset`).
  - *Lot M1-GitSSH (`Native/vendor/git-ios` + `SecretsVault` + `ForgeClient`) :* Compilation Git C (`NO_FORK`, worktrees) dans `GitCommandWorker` + `libgit2` côté UI ; Keychain `ThisDeviceOnly` + Secure Enclave Face ID + démon `SSH_AUTH_SOCK` ; authentification **GitHub Device Flow / PAT** et **GitLab PAT** (cloud & self-hosted).
  - *Lot M1-TermUI (`ProcessBroker` Virtual PTY + `TerminalPane`) :* Multiplexage sockets UNIX `pty-*.sock`, intégration `SwiftTerm` 120 Hz, barre clavier tactile iPad et raccourcis Magic Keyboard.
- **Critères d'acceptation M1 :** Génération de clé SSH protégée par Face ID, connexion GitHub par Device Flow, `git clone` SSH et HTTPS, création de worktrees parallèles (y compris depuis une PR GitHub), exécution de pipes complexes dans le shell Rust et interruption propre par `Ctrl+C`.

### Jalon M2 — Intégration d'Oh My Pi (`omp` : Terminal TUI), Shims WASM & `PGlite` (Semaines 7 à 9)
- **Lots parallélisables en 3 worktrees :**
  - *Lot M2-OMP (`Native/crates/omp-natives-ios` + `AgentRuntimeWorker`) :* Portage iOS de `@oh-my-pi/pi-natives` (`UIPasteboard`, Tree-sitter, sans `lldb`) et exécution Terminal TUI d'`Oh My Pi`.
  - *Lot M2-Agent (`ACPClient` + `Settings/LLM`) :* Moteur de permissions semi-autonome par worktree, orchestration et configuration Keychain `ThisDeviceOnly` des providers Cloud BYOK et endpoints LAN/Tailscale.
  - *Lot M2-RuntimeShims (`WASIHost` + Shims `bun install` + `PGlite`) :* `WKWebView` headless WASI + protocole `ToolchainProvider` (prêt pour Rust V2), table d'auto-redirection WASM dans `libbun-ios` et validation d'un projet Drizzle/Prisma sur **`PGlite`** et `bun:sqlite`.
- **Critères d'acceptation M2 :** L'utilisateur lance `omp` en Terminal TUI avec approbation sur `git push`, connecte un provider Cloud ou un serveur Ollama LAN, et fait développer/tester une application full-stack locale utilisant `PGlite` ou `bun:sqlite`.

### Jalon M3 — Expérience VibeArbor Complète (Éditeur LSP, Mini-DevTools, StoreKit 2, FileProvider) & Revue Apple Anticipée (Semaines 10 à 11)
- **Lots parallélisables en 4 worktrees :**
  - *Lot M3-Editor (`LSPBridge` + `EditorPane` + `ChangesPane`) :* Éditeur **Runestone + Tree-sitter**, multi-onglets, recherche globale `rg`, client LSP TypeScript (`typescript-language-server` / `bun check`), et onglet *Changes* (diff `libgit2`, commit, push, création/statut PR, sans UI de merge inter-worktrees).
  - *Lot M3-Browser (`BrowserBridge` + `BrowserPane` + `PagesPane`) :* Switch d'exposition LAN `0.0.0.0` (`NSLocalNetworkUsageDescription`), **Mini-DevTools SwiftUI** (Console JS, Inspecteur Réseau, Viewports responsive), verbes `varbor browser` et visionneuse locale *Pages*.
  - *Lot M3-StoreKit (`EntitlementGate` + `OnboardingPaywall` + `VibeArbor.storekit`) :* Onboarding StoreKit 2 (Mensuel 14j, Annuel 14j, Lifetime), maintien d'accès jusqu'à `expirationDate` même après résiliation anticipée, et mode **« Lecture & Export seul »**.
  - *Lot M3-Storage (`WorkspaceEngine` TOML + `VibeArborFileProvider`) :* Exécution automatique de `.vibearbor/config.toml` (et fallback `.paradev/` / `.superset/`), et extension `NSFileProviderReplicatedExtension` *debounced* masquant `node_modules` et `.git/objects`.
- **Jalon critique de dé-risquage réglementaire :** Soumission à **TestFlight Externe** en fin de semaine 11 afin de passer la **revue humaine complète App Review** (validation officielle des Guidelines 2.5.2, 2.4.1, 3.1.2 et DPLA §3.3.1B un mois avant le lancement).

### Jalon M4 — Multi-Fenêtrage `UIScene`, Auto-Orchestration `omp`, `MemoryGovernor` & Live Activities (Semaines 12 à 13)
- **Lots parallélisables en 2 worktrees :**
  - *Lot M4-Orchestration (`InternalCLI` orchestration + `MemoryGovernor`) :* Activation de l'auto-orchestration depuis `omp` (`varbor workspaces create --agent omp`, `agents wait`, `sessions/terminals read/send`), file d'attente régulée selon le palier RAM (2 slots sur 8 Go, 5–6 slots sur 12/16 Go+), mise en veille automatique des dev servers inactifs et télémétrie `MetricKit`.
  - *Lot M4-Multitasking (`SceneShell` Multi-Window + `VibeArborLiveActivity`) :* Synchronisation multi-fenêtres `UIScene` sur Stage Manager / écran externe via GRDB WAL, gestion de `isIdleTimerDisabled` pendant les runs actifs, `beginBackgroundTask` et Live Activity + notifications locales d'approbation/complétion.
- **Critères d'acceptation M4 :** Un agent coordinateur `omp` découpe une tâche en 3 sous-worktrees : sur un iPad 8 Go, 2 s'exécutent en parallèle et le 3e démarre automatiquement dès libération mémoire (0 crash Jetsam sur 2 h de charge) ; l'aperçu web tourne en direct dans une seconde fenêtre sur écran externe.

### Jalon M5 — Polissage UX, Audit Sécurité & Lancement App Store 1.0 (Semaine 14)
- Raccourcis globaux Magic Keyboard (`⌘K` palette, `⌘T`, `⌘D`, `⌘⇧D`, `⌘B`, `⌘1..9`), Nerd Fonts embarquées, accessibilité Dynamic Type.
- Audit complet du sandbox (isolation `ThisDeviceOnly`, filtrage `realpath()` des permissions ACP, interdiction de navigation `file://` hors pages locales autorisées, vérification de tous les cas limites StoreKit 2 en Sandbox).
- Production des assets App Store, de la vidéo de démonstration App Review (90 s) et soumission de **VibeArbor 1.0**.

---

## 5. Dossier de Soumission App Review (Notes à Joindre dans App Store Connect)

1. **Nature de l'application :** *« VibeArbor is a native SwiftUI local code editor, Git worktree client, and web development IDE designed exclusively for M-series iPads (`ipad-minimum-performance-m1`). »*
2. **Conformité Guideline 2.5.2 :** Aucun binaire natif, framework dynamique ou code exécutable compilé n'est téléchargé après l'installation. Le moteur JS/TS (Bun 1.5 en mode interprété sans JIT), le client Git, le client SSH et l'assistant de code local (`Oh My Pi`) sont intégralement signés dans le bundle soumis.
3. **Conformité DPLA Section 3.3.1B :** L'application n'offre aucune galerie ou boutique d'applications (*no storefront*). L'utilisateur travaille sur ses propres dépôts Git dont l'intégralité du code source est visible et modifiable dans l'éditeur natif *Files* (Runestone), et le panneau d'aperçu web (`WKWebView`) reste encadré en permanence par les outils de développement et Mini-DevTools de l'IDE.
4. **Conformité Guideline 3.1.2 (StoreKit 2) :** L'application propose un abonnement Mensuel et un abonnement Annuel incluant chacun une offre d'introduction gratuite de 14 jours gérée nativement par StoreKit 2, ainsi qu'un achat unique perpétuel (*Lifetime*). Si un utilisateur ne renouvelle pas à l'issue de l'essai, l'application bascule en mode *Lecture & Export seul* afin qu'il conserve toujours un accès complet à ses fichiers locaux.
5. **Environnement de test Reviewer :** Fournir l'URL d'un dépôt Git public de démonstration (TypeScript + Vite + SQLite) ainsi qu'une clé API LLM de test plafonnée dédiée à l'équipe App Review et une vidéo de parcours de 90 secondes.

---

## 6. Suivi d'avancement M0–M8 & Feuille de route Post-MVP (Jalons M9 à M13)

### 6.1 Récapitulatif M0 → M8 (Livrés & vérifiés localement)

- **Jalons M0 à M5 (MVP complet 100 % SwiftUI) :** Architecture `ExtensionKit` multi-workers (`BunRuntimeWorker`, `GitCommandWorker`, `AgentRuntimeWorker`), extension `VibeArborFileProvider`, Live Activities `VibeArborWidgets`, monétisation StoreKit 2 (essais gratuits 14j, Lifetime, `.offerCodeRedemption`), gouverneur mémoire adaptatif (`MemoryGovernor`), multi-fenêtrage `UIScene`, `Mini-DevTools` intégrés (`WKWebView`), et mode « Lecture & Export seul ».
- **Jalon M6 (Git SSH & confort Shell/IDE) :** Transport Git SSH in-process (`libssh2` + OpenSSL `no-dso` statiques, `known_hosts` TOFU en `VibeArborInternal.noindex/db/known_hosts`), complétion interactive de type `zsh` (`ShellTabCompleter`), persistance des onglets Agent/Terminal, correction de l'approbation session `[S]`.
- **Jalon M7 (`b05b6a4`..`7dfd103` — Vrai Oh My Pi v19.8.15) :** Intégration complète d'`@oh-my-pi/pi-coding-agent` v19.8.15 (`InteractiveMode`, `AppFrame`, `StatusLineHost`, 99 slash commands) servi via `OmpSchemeHandler` (`vibearbor-omp://local`) sous CSP stricte `'wasm-unsafe-eval'`, VFS 3 couches (`OmpVfsBridge`), persistance SQLite `omp_kv`, MCP Streamable HTTP / HTTP+SSE uniquement (rejet `stdio`), police terminal `HackNerdFontMono-Regular.ttf` embarquée, statusline pastel OpenRouter native (`OpenRouterKeyInfoClient` avec allowlist stricte et blocage des redirections), et audit Release 6 binaires **CLEAN** (`RELEASE_DEBUG_MENU_STRIPPED`, 6/6 `PrivacyInfo.xcprivacy` valides).
- **Jalon M8 (`03f3f33`..`cecec2b` — Vrai runtime Bun & Vite dev local) :** Crate Rust `vibearbor-runtime` (`oxc` `0.165.1`, `oxc_resolver` `11.25.1`, `flate2`/`miniz_oxide`, `tar` sécurisé 2.5.2, patch `oxc-browserslist-ios` zéro-fork), `NpmInstaller` (SRI SHA-512 en streaming, `bun.lock` JSONC, `workspaces`, `CLONE_NOFOLLOW`), compilateurs pure-JS **Tailwind CSS v4.3.5 / v3.4.19** + `vite-client.js`, pré-bundler CJS→ESM singleton React 19, serveur HTTP/1.1 keep-alive 64 conn + HMR `/__vibearbor_hmr`, `TypeScriptCheckerRunner` (`JSContext` jetable), `Bun.serve` bout-en-bout. Validé : `cargo test` **41/41**, `VibeArborContracts` **19/19**, `VibeArborCore` **168/168**, `M8_SMOKE_ALL_PASS` **8/8** sur simulateur (`bun run dev` détaché en 0,07 s, `BunRuntimeWorker` 33 Mo), Release 6 binaires **CLEAN** (zéro `_fork`/`_execvp`/`_posix_spawnp`/`MAP_JIT`).

### 6.2 Jalon M8 — Vrai runtime Bun & Vite dev local *(Livré & vérifié — `03f3f33`..`cecec2b`)*

Le moteur JS/TS actuel (`VibeArborJSRuntime.swift`) ne résout pas les vrais tarballs npm et utilise un `TypeScriptStripper` regex mono-fichier. Le jalon M8 remplace cette couche par un runtime complet **zéro-fork, zéro-JIT hors `WKWebView`, zéro binaire natif téléchargé, zéro script `postinstall`**.

**4 projets réels de référence analysés :**

| Projet | Stack principale | Périmètre M8 |
|---|---|---|
| `ComparateurProgrammes2027` | React 19, Vite 8, Tailwind CSS v4 (`@tailwindcss/vite`, `@theme`, `@custom-variant dark`), `lucide-react`, `@fontsource-variable/*`, `bun test`, `api/*.ts` | Cible complète (`bun install`, `bun test`, `bun run dev`, `api/*.ts` GET, `typecheck`) |
| `Simulateur2027` | React 19, Vite 8, Tailwind CSS v4, `@radix-ui/*`, `motion`, `zod`, `zustand`, `public/fonts/*`, `vitest` | Cible complète (`bun install`, `bun run dev`, `bench`, `vitest run` domaine) |
| `balivernologie` | Monorepo `workspaces` (`frontend` + `backend`), React 19, Vite, Tailwind CSS v3 (`postcss.config.js`), alias `@/`, `.svg?react`, TanStack Router/Query, `axios` | Frontend complet (`workspaces`, Tailwind v3, SVGR) ; backend NestJS/TypeORM/Docker hors périmètre (`pg` → `PGlite` / DB distante) |
| `videogenerator` | Scripts TS, `bun test`, `web/server.ts` (`Bun.serve`) | Scripts TS, `bun test` et `Bun.serve` inclus ; rendu vidéo Remotion Chrome/ffmpeg explicitement hors périmètre iPadOS |

**Découpage technique en 4 phases :**

- **M8.1 — Moteur Rust `oxc`, extraction tar/gzip sécurisée & vrai `bun install`/`add`/`remove` :**
  - Nouveau crate autonome `Native/crates/vibearbor-runtime` compilé dans `Native/build/VibeArborRuntime.xcframework` (`aarch64-apple-ios` + `aarch64-apple-ios-sim`), sans `mimalloc`/`jemalloc` ni `rayon` :
    - `oxc` (`oxc_parser`, `oxc_semantic`, `oxc_transformer`, `oxc_codegen`, `oxc_resolver`) pour transpilation TS/TSX/JSX, ESM→CJS, SVGR, `check` et résolution `exports`/`conditions`/`tsconfig.json` `paths` ;
    - `flate2` (`miniz_oxide` pur Rust) + `tar` avec blocage strict traversal/symlinks/zip-bomb et porte binaire App Store 2.5.2 (extensions `.node`/`.dylib`/`.so`/`.so.*`/`.dll`/`.exe` **et** magic bytes Mach-O/ELF/PE) ;
    - scanner rapide de candidats Tailwind (`tailwind_scan.rs`) respectant `.gitignore` et `@source`.
  - `Semver.swift` + `NpmInstaller.swift` (`URLSession` HTTPS + métadonnées abrégées avec cache `ETag`, vérification SRI `CryptoKit.SHA512`, lecture non mutante de `bun.lock` JSONC, hoisting/nesting `workspaces`, cache global APFS CoW `Darwin.clonefile`, skip propre des `optionalDependencies` natives `@tailwindcss/oxide-*`/`@rolldown/binding-*`/`@esbuild/*`/`lightningcss-*`/`fsevents`, zéro exécution de scripts lifecycle, `vibearbor.lock.json` v2 et `.vibearbor-bins.json`).
  - Extensions XPC non bloquantes (`runCommandWithID`, `cancelCommand`, `startDevServer`, `getDevServerStatus`, `notifyFilesChanged`, `setDevServerWatcherPaused` et callbacks `BunWorkerClientXPCProtocol` avec polling de secours).
- **M8.2 — Exécution JS/TS multi-fichiers, APIs Node/Bun, event loop coopératif & `bun:test`/`vitest` :**
  - Retrait complet du `TypeScriptStripper` regex.
  - `JSEventLoop.swift` mono-thread par session (`setTimeout`/`setInterval`, `queueMicrotask`, `fetch` via `URLSession`, `AbortController`, `URL`/`URLSearchParams`, `TextEncoder`/`TextDecoder`, `structuredClone`, `Headers`/`Request`/`Response`, `crypto`, `performance.now()`, `drainUntilIdle(timeout:)` annulable).
  - `JSSession.swift` (`autoreleasepool`) + `ModuleLoader.swift` (ESM→CJS à *live bindings* via `oxc`, cache circulaire, `tsconfig.json` `paths`, `workspaces`).
  - `NodeBuiltins.swift` (`node:fs`, `node:fs/promises`, `node:path`, `node:url`, `node:buffer`, `node:crypto`, `node:process`, `node:os`, `node:events`, `node:util`, `node:assert`, `node:module`, `node:sqlite`) confinés par `SandboxPolicy` (blocage de `VibeArborInternal.noindex/db/`), plus `Bun.{file,write,serve,Glob,sleep,nanoseconds,hash,deepEquals,escapeHTML,resolveSync}` et `bun:sqlite` (transactions + paramètres nommés).
  - `TestRunner.swift` (`bun:test` + shim `vitest` : async, `beforeAll`/`afterAll`, `vi.fn`/`spyOn`/mocks, matchers complets, `--bail`/`--timeout`/`-t`, avertissement clair pour `jsdom`/snapshots).
  - Routage shell étendu dans `ShellSessionManager` : `bun`, `bunx`, `node`, `npx`, `vite`, `vitest`, `tsc`.
- **M8.3 — Serveur dev compatible Vite, pré-bundler CJS→ESM, Tailwind v4/v3, HMR & `BrowserPane` :**
  - `dep_bundler.rs` : pré-bundling multi-entrées CJS→ESM avec *shared chunk splitting* (garantit un **singleton React 19 unique** entre `react`, `react-dom/client`, `react/jsx-runtime`, `lucide-react`, `@radix-ui/*`, `zustand`, `motion`, `@tanstack/*`), pliage mort `process.env.NODE_ENV`, aplatissement des barrels (`lucide-react`), découverte statique des exports nommés CJS et invalidation `_metadata.json`.
  - `http.rs` + `ws.rs` + `vite_server.rs` + `watcher.rs` : HTTP/1.1 keep-alive (64 connexions, toutes méthodes HTTP, self-pipe de réveil sans sleep 10 ms, garde `Host`/sandbox bloquant `.env*`/`.git/`/`VibeArborInternal.noindex/db/`), hub broadcast WebSocket `/__vibearbor_hmr` (en conservant `/hmr` M0), injection `/@vite/client`, `public/`, fallback SPA, `?raw`/`?url`/`.svg?react`, cache LRU 32 Mo, `ETag`/`304`, callback dynamique (`server.proxy`, `api/*.ts`, compilation CSS), et stat-poll APFS borné 500–750 ms pausable en arrière-plan.
  - Assets pure-JS signés dans `BunRuntimeWorker.appex/BunRuntime/` (`tailwind-v4-compiler.js`, `tailwind-v3-compiler.js` lazy, `vite-client.js`), sans `@tailwindcss/oxide` ; `TailwindCompilerHost.swift` résolvant `@theme`, `@custom-variant dark` et réécrivant les URLs `woff2` (`@fontsource-variable/*`) vers `/@fs/...`.
  - `PackageScriptParser.swift` (`.env*`, `--bun`, `--cwd`, `&&`, garde anti-récursion, démarrage détaché non bloquant du terminal), `DevServerCoordinator.swift`, déclencheurs HMR (`CodeEditorPaneView.onSaveFile` + `OmpVfsBridge.onFilesMutated` debouncé 150 ms), commande `varbor dev-server {status|start|stop|logs}`, arrêt lors du changement de workspace, et pastille de statut dans `EnhancedBrowserPaneView` (`● :5173`, switch LAN + IP locale, Reload, Stop).
- **M8.4 — Validation des 4 projets, `tsc`, `Bun.serve`, suite smoke & audit Release :**
  - `TypeScriptCheckerRunner.swift` (`node_modules/typescript/lib/typescript.js` en `JSContext` jetable si `os_proc_available_memory() > 700 Mo`).
  - `Bun.serve` bout-en-bout (`videogenerator/web/server.ts`) + messages explicites hors périmètre (Remotion/ffmpeg).
  - Suite `#if DEBUG && os(iOS)` `M8SmokeRunner.swift` (`--auto-m8-smoke`), vérifications sur le simulateur (dont `ComparateurProgrammes2027`), mise à jour de `APP_STORE_REVIEW_NOTES.md`, et audit Release 6 binaires (`nm -u -m`, `footprint`, `plutil -lint`, absence de chaînes DEBUG).

**Budgets mémoire Jetsam cibles (`phys_footprint`, palier iPad 8 Go) :**

| Phase / État | Cible stable | Plafond pic | Atténuation sous pression mémoire |
|---|---:|---:|---|
| `BunRuntimeWorker` inactif | ≤ 40 Mo | 50 Mo | Chargement paresseux des compilateurs JS |
| `bun install` (200–400 paquets) | ≤ 120 Mo | 180 Mo | Streaming sur disque, max 6 téléchargements, `autoreleasepool` |
| Serveur dev Vite + Tailwind v4 + cache | ≤ 220 Mo | 350 Mo | Cache modules LRU 32 Mo ; compilateur v3 déchargé si inutilisé |
| Aperçu `WKWebView` (`WebContent`) | ≤ 150 Mo | 200 Mo | Cycle de vie WebKit standard |
| `bun test` / `vitest run` | ≤ 100 Mo | 160 Mo | `JSContext` isolé libéré à chaque fichier (`autoreleasepool`) |
| `tsc -b --noEmit` (lazy) | — | 450 Mo | Garde-fou : refus/avertissement si RAM disponible < 700 Mo |

### 6.3 Jalon M9 — RTK in-process, compaction OMP & accès réseau sortant maîtrisé (App Store 2.5.2)

Découpé en **3 phases** :

- **M9.1 — Correctif compaction OMP, plafond anti-explosion & RTK (*Rust Token Killer*) activé par défaut :**
  - Routage de `stream()` / `streamSimple()` / `complete()` / `completeSimple()` (`pi-ai-stream-stub.ts` + `pi-ai-barrel-shim.ts`) vers le `streamFn` du `HostBridge` afin de corriger l'erreur *« Direct provider streaming is disabled on iPadOS; configure HostBridge streamFn »* lors de la compaction / *handoff* / récupération de dépassement de contexte, avec repli propre si `@smol` n'est pas encore configuré.
  - Intégration **in-process pur Rust** (zéro sous-processus, zéro crate externe supplémentaire) de **RTK** dans `Native/crates/vibearbor-shell/src/rtk.rs` (`VibeArborShell.xcframework`) : filtres `git status/diff/log`, `bun test`/`vitest`/`jest`/`cargo test`, `bun/npm install`, `tsc`/`eslint`/`bun check`, `ls`/`find`/`fd`/`rg`/`grep`, déduplication/compaction générique et JSON, plafond dur de sécurité (`24 000` car. shell/git/bun/grep/find, `48 000` car. `read` côté JS et Swift) rendant impossible une explosion à 3 M de tokens.
  - **Activé par défaut** (`UserDefaults` default `true`) sur tous les retours d'outils renvoyés à Oh My Pi, avec commandes builtin terminal `rtk status`, `rtk gain`, `rtk on`, `rtk off`, `rtk reset` et délégation `"curl"` préparée pour M9.2.
- **M9.2 — Outil OMP `web_fetch` & builtin shell `curl` natifs Swift `URLSession` :**
  - `WebFetchService.swift` 100 % natif Swift (`URLSession`, zéro sous-processus) : protection SSRF stricte partagée (`FetchURLSecurityPolicy` bloquant `file://`, `data:`, IPs privées/CGNAT/link-local/metadata/loopback et redirections non sûres avec retrait `Authorization`/`Cookie` cross-origin), timeout 15–30 s, plafond téléchargement 2 Mio, convertisseur **HTML → Markdown**, formatage JSON, extraction RSS/Atom/XML et refus propre des binaires.
  - `curl` natif dans `vibearbor-shell` → `URLSession` (`-s`, `-S`, `-i`, `-I`, `-L`, `-X`, `-H`, `-d`, `-o` confiné par `SandboxPolicy`, `-m`, `-f`, `-w` ; rejet `--config`/`-K`/`file://`/`--unix-socket`).
  - Médiation obligatoire par `ACPPermissionPolicy` **par domaine** (`approveHost`/`denyHost`/`clearNetworkApprovals` par worktree) et journal d'audit `NetworkAuditLog` borné (200 entrées, secrets/query expurgés).
- **M9.3 — Recherche web BYOK (`web_search`), smoke live & audit Release 6 binaires :**
  - `WebSearchService.swift` BYOK (**Brave Search**, **Tavily**, **Exa**) avec clés stockées strictement dans le Keychain `ThisDeviceOnly`, redirections 3xx bloquées (zéro fuite de clé API), outil OMP `web_search` médié par `ACPPermissionPolicy` (`.webSearch`) et réglage temporaire dans `SettingsView.swift` (réorganisé en M10).
  - Suite `#if DEBUG && os(iOS)` `M9SmokeRunner.swift` (`--auto-m9-smoke`), mesure `footprint`, mise à jour de `APP_STORE_REVIEW_NOTES.md` et audit Release 6 binaires (`nm -u -m`, `strings`, `plutil -lint`, intégrité `OmpRuntime/` & `BunRuntime/`).

### 6.4 Jalon M10 — Refonte des Réglages façon « Réglages iPadOS » & Découverte dynamique des modèles

Découpé en **3 phases** :

- **M10.1 *(Livré — `8870811`)* — Contrats & stores Core :** `AppSettingsSnapshot`, `AppPreferencesStore`, `GitIdentityInjector`, `KnownHostsStore`, `MCPServerStore` (miroir `<ompConfigRoot>/agent/mcp.json` sans secret + secret Keychain `ThisDeviceOnly` + fusion automatique dans `OmpMCPClient.resolve`), `LLMProviderStore.reorderProviders`, et `RuntimeMaintenanceService` (mesure/purge cache sûre contre les symlinks + rapport diagnostics anonymisé).
- **M10.2 *(Livré — `33c0f16`)* — Navigation split-view en popover / sheet large (`NavigationSplitView` 2 colonnes, `.presentationSizing(.page)`, raccourci `⌘,`) :** Accessible depuis la barre latérale sans réinitialiser ni masquer l'état du workspace actif, avec 6 catégories à badges SF Symbols colorés style iPadOS séparant nettement Git et Oh My Pi :
  1. **Général & Apparence** — Thème, maintien d'écran actif (`isIdleTimerDisabled`), police/taille du terminal et de l'éditeur.
  2. **Git & Forges** — Identité (`user.name` / `user.email`), clés SSH (Keychain `ThisDeviceOnly` / Face ID) + `known_hosts` TOFU, comptes GitHub (Device Flow / PAT) & GitLab (Cloud / Self-Hosted).
  3. **Oh My Pi (Agent IA)** — Providers BYOK/LAN & ordre de priorité, Web Search BYOK, RTK & statistiques, statusline & apparence TUI, permissions & budgets de session, serveurs MCP HTTP/SSE, et accès vers Agents & Rôles (M11).
  4. **Runtime & Réseau local** — Cache global Bun + purge, exposition LAN du serveur dev, gestion `PGlite`.
  5. **Abonnement VibeArbor Pro** — État StoreKit 2, changement d'offre, *Restaurer les achats*, `.offerCodeRedemption`.
  6. **Diagnostics & Mémoire** — `MemoryGovernor`, télémétrie Jetsam, export de journaux anonymisés, licences open-source.
- **M10.3 *(Livré & vérifié)* — Configuration par clé API uniquement, découverte dynamique des modèles, correctif ATS Tailscale, presets & `NSFaceIDUsageDescription` :**
  - Suppression du champ obligatoire *Default Model* lors de l'ajout/édition d'un provider : l'utilisateur renseigne simplement sa clé API (Keychain `ThisDeviceOnly`) et le type de provider (modèle par défaut optionnel replié dans *Advanced* ; URL des providers prédéfinis en lecture seule avec bouton d'édition `pencil` + réinitialisation).
  - **Presets rapides pré-remplis** dans `LLMProvidersView` (`Ollama LAN`, `LM Studio LAN`, `Tailscale HTTPS (tailscale serve)`, `Alibaba DashScope`, `DeepSeek`, `Z.ai (GLM)`, `MiniMax`, `Groq`, `NanoGPT`, `Synthetic`) en plus des 5 providers majeurs ; dialecte Anthropic couvert via `Anthropic` + édition d'URL.
  - **Correctif ATS Tailscale** (sans `NSAllowsArbitraryLoads`, en s'appuyant sur l'app Tailscale VPN iPadOS existante) : rejet explicite de `http://100.64.0.0/10` dans `LLMProviderStore.validateEndpointURL` avec message actionnable invitant à utiliser **`tailscale serve` en `https://<host>.ts.net`** (certificat TLS reconnu nativement par iOS), et reconnaissance des hôtes `*.ts.net` comme endpoints Tailscale HTTPS.
  - Ajout de **`NSFaceIDUsageDescription`** dans `project.yml` / `Apps/VibeArborApp/Info.plist` (requis pour `.biometryCurrentSet` dans `KeychainStore`).
  - Nouveau `ProviderModelCatalogService` 100 % natif Swift (`URLSession`, blocage des redirections 3xx sur requêtes authentifiées, plafond streaming 8 Mio, timeout 20 s, rédaction des secrets) découvrant dynamiquement **tous les modèles autorisés par la clé API** : OpenRouter (`GET /models/user` avec repli `/models`), Anthropic (`GET /v1/models` paginé), OpenAI (`GET /v1/models` filtré hors embeddings/audio/image), Google Gemini (`GET /v1beta/models` via header `x-goog-api-key`, jamais en query string), Mistral (`GET /v1/models`), et endpoints `Local LAN / OpenAI compatible API` (`GET <baseURL>/models`, avec repli `/api/tags` uniquement si `isLANEndpoint == true`).
  - Cache disque non-secret (`provider-model-catalogs.json`), vérification de connexion via `fetchModels` (zéro token consommé si aucun modèle par défaut n'est défini), navigateur de modèles recherchable dans les Réglages, persistance du dernier modèle choisi via `/model`, et transmission des vrais `contextWindow` (ex. `1M` au lieu du fallback `128K`), `maxTokens`, capacités (`reasoning`, `vision`) et tarifs vers `ModelRegistryShim` afin que `/model` dans le TUI Oh My Pi liste l'ensemble des modèles autorisés.

### 6.5 Jalon M11 — Personnalisation avancée d'Oh My Pi (Agents, Rôles, Modèles & Suggestions) *(Livré & vérifié — M11.1 `62304c5`, M11.2 `ee1ddc3`, M11.3)*

Source de vérité unique sans aucun secret dans `ompConfigRoot` (`<internalRoot>/omp/agent/{config.yml,models.yml,vibearbor-profile.json,agents/*.md,skills/,prompts/}`) lue nativement par `@oh-my-pi/pi-coding-agent` v19.8.15. **S'appuie directement sur le catalogue dynamique découvert en M10.3** (auto-découverte des modèles autorisés et de leurs fenêtres de contexte).

- **M11.1 *(Livré)* — Contrats, stores atomiques & archives portables sans secrets :**
  - Contrats `OmpConfigContracts` (`OmpThinkingLevel`, `OmpBuiltInModelRole`, `OmpModelRoleAssignment`, `OmpModelOverride` avec validation `isValidCompactionThreshold`, `OmpCustomAgentSpec`, `OmpSkillDocument`, `OmpPromptTemplateDocument`, `OmpTUIAppearanceConfig`, `OmpApprovalRule`, `OmpProfileArchivePreview`, `WorkspaceAgentsDocKind`).
  - `OmpConfigurationStore` (codec YAML pur Swift, préservation des sections inconnues de `config.yml`, rejet explicite des noms réservés `main`/`sub`, confinement strict et rejet des symlinks) + `WorkspaceAgentsDocStore` (édition sécurisée `AGENTS.md`/`CLAUDE.md` avec 3 gabarits prêts à l'emploi) + `OmpProfileArchiveService` (export/aperçu/import `.omp-profile.zip` pur Swift + `zlib`, expurgé de toute clé API/token/en-tête secret et protégé contre Zip-Slip / symlinks / bombes ZIP) + évaluation des règles fines `OmpApprovalRule` dans `ACPPermissionPolicy` sans jamais contourner le confinement sandbox, `VibeArborInternal.noindex/db/` ni les fichiers sensibles (`.env`, `.pem`, `.key`).
- **M11.2 *(Livré)* — Runtime JS `oh-my-pi` & Statusline Pastel :**
  - Synchronisation dynamique `omp.configSync` et `runtime.hydrate` (`modelRoles`, `enabledModels`, `modelProviderOrder`, `modelOverrides` dans `ModelRegistryShim`, `compactionModelThresholds`, `agentSoftRequestBudget`, `disabledAgents`, `hideThinkingBlock`, `symbolPreset`, thèmes `titanium`/`light`, garde-fous coût avec `$0 = illimité`, et `reloadDiscovery`), `PastelStatusline` avec 4 presets (`pastelOpenRouter`, `compactIPadSplit`, `minimal`, `hidden`), et inspection via `effectiveOmpConfig()`.
- **M11.3 *(Livré)* — UI Réglages modulaire M11, câblage live `RootIDEView` & suite smoke `M11SmokeRunner` :**
  - 6 vues dédiées dans `VibeArborUI/Settings/` : `OmpModelRolesView` (rôles intégrés/personnalisés, `enabledModels`, `modelProviderOrder`, surcharges `models.yml` avec puces `128K`/`200K`/`1M` et `compactionThreshold`), `OmpAgentsEditorView` (4 exemples clonables en 1 tap : `software-architect`, `senior-dev`, `code-reviewer`, `scout`, validation inline bloquant `main`/`sub`, chaîne de modèles, outils, `spawns`, mémoire, budget, prompt Markdown), `OmpSkillsPromptsView` (`skills/<slug>/SKILL.md` & slash-commands `prompts/<slug>.md`), `WorkspaceAgentsDocView` (`AGENTS.md` / `CLAUDE.md` avec garde `isReadOnly`), `OmpApprovalRulesView` (règles allow/ask/deny + préréglages rapides + bannière des garde-fous inviolables), et `OmpProfileTransferView` (export `.omp-profile.zip` toujours actif même en mode Lecture & Export seul via `ShareLink`, import via `.fileImporter` avec accès security-scoped et aperçu avant remplacement).
  - Mise à jour de `OhMyPiSettingsSectionView` & `SettingsView` (section *Customization*, presets Statusline/TUI live, plafonds OpenRouter hebdo/mensuels optionnels, liens *Fine-Grained Approval Rules* et mots-clés de recherche) et câblage complet dans `RootIDEView` (`ompConfigStore`, `ompHost.ompConfigProvider`, `syncOmpConfigurationToRuntime`, `M11SmokeRunner` `--auto-m11-smoke` **6/6 checks**, `footprint` = **86 Mo**). Vérifié : `VibeArborContracts` **19/19**, `VibeArborCore --no-parallel` **247/247**, `OMP_IOS_BUNDLE_TEST_PASS` `[1/5]`–`[6/6]` (`omp-ios.bundle.js` = `11 036 203 octets` / `10,52 Mio`), `M10_SMOKE_ALL_PASS` **6/6**, `M11_SMOKE_ALL_PASS` **6/6**, et audit Release 6 binaires (`build/DerivedData-M11Release`) **CLEAN** (`6/6 PrivacyInfo.xcprivacy OK`, `NSAllowsLocalNetworking = true` seul, `NSFaceIDUsageDescription` présent, `OmpRuntime/` 3 fichiers, `BunRuntime/` 3 fichiers, `6/6 STRINGS_CLEAN`).

### 6.6 Jalon M12 — Simplification UI façon Paradev Desktop *(Livré & vérifié — M12.1 `818bb8f`, M12.2)*

Objectif : aligner l'ergonomie d'iPadOS sur **Paradev Desktop** tout en restant pensé pour le tactile. Découpé en **2 sous-jalons** :

- **M12.1 *(Livré — `818bb8f`)* — Session Agent Terminal TUI unique par worktree :**
  - Conservation exclusive du mode **Terminal TUI Oh My Pi** (avec les paramètres/modèles/rôles configurés dans les Réglages).
  - À la sélection ou création d'un worktree, ouverture automatique de l'onglet principal **Oh My Pi** (`PaneKind.omp` en mode `AgentInteractionMode.terminalTUI`) dans l'arbre `SplitPaneTree` (`mainAreaPaneKinds = [.omp, .terminal, .browser, .editor, .changes]`, `rightSidebarPaneKinds = [.editor, .changes, .browser, .terminal]`).
  - Conservation des capacités métier indispensables (`ACPPermissionPolicy`, `ApprovalDialog` TUI, `OmpWebKitHost`, orchestration/sessions) sans interface dupliquée.
- **M12.2 *(Livré)* — Barre latérale « Projets & Worktrees » worktree-first, menus de division & Right Sidebar exclusif :**
  - Simplification de la barre latérale gauche (`WorkspacesSidebarView` + pied de barre *Settings* `⌘,` et pilule *Orchestration* `≥ 44×44 pt` modale) : **uniquement les Projets et leurs Worktrees**, avec `shouldIncludeRepositoryDirectory` excluant dossiers cachés et `*.noindex` (`VibeArborInternal.noindex`), recherche inline par projet/branche (sans ligne `"Main"` fantôme), tri déterministe (`Name (A–Z)`, `Most Worktrees`, `Name (Z–A)`), actualisation, clonage, indicateurs d'état `7×7 pt`, bouton `+` tactile (`≥ 44×44 pt`) pré-sélectionnant le dépôt dans `NewWorktreeSheet`, affichage worktree-first (`wt.name` + sous-titre branche) et menus contextuels tactiles au appui long.
  - Création **worktree-first** (`NewWorktreeSheet` + `WorktreeBranchHelpers` + `vibearbor-git` `worktree_add`) : section **Worktree** en premier (`Repository`, `Worktree Name` focalisé), puis section **Branch** avec `Create New Branch` activé par défaut (sélecteur `Branch Type` : `feat`, `fix`, `hotfix`, `chore`, `refactor`, `docs`, `test`, `release`, `Branch Name` auto-rempli en minuscules conventionnelles avec bouton de réinitialisation si modifié à la main) ; désactivé, remplacement par un sélecteur filtrable **`Branch`** (`BranchPickerView`) listant branches locales et distantes (badge `In use`), création/suivi automatique d'une branche locale pour les branches distantes, garde contre les branches déjà checkout et rollback propre en cas d'échec.
  - Zone principale unifiée (`SplitPaneTreeView` + état d'accueil `ContentUnavailableView` avec sélection automatique du premier dépôt cloné au lancement), drag des séparateurs stabilisé via `coordinateSpace: .global`, **menus de division horizontal/vertical** permettant de choisir le composant à ouvrir (`Oh My Pi`, `Terminal`, `Browser`, `Code Editor`, `Changes`, `Pages`) et **masquage contextuel d'« Equalize Splits »** (`equal.square`) tant qu'un seul panneau est ouvert.
  - **Code Editor, Changes, Browser et Terminals secondaires** accessibles en 1 tap depuis le **Right Sidebar** (raccourcis `⌘1`–`⌘4`, `⌘T` nouvel onglet Oh My Pi, `⌘D`/`⌘⇧D` split, `⌘B` toggle Right Sidebar, palette `⌘K` incluant Right Sidebar + Orchestration + Oh My Pi, et suite automatisée `M12SmokeRunner` `--auto-m12-smoke` **6/6 checks** incluant Check 3 live).
  - **Vérifié** : `vibearbor-git` (`cargo test`) **12/12**, `VibeArborGit.xcframework` reconstruit (`ios-arm64` + `ios-arm64-simulator`), `VibeArborContracts` **19/19**, `VibeArborCore --no-parallel` **261/261** (26 suites), `M12_SMOKE_ALL_PASS` **6/6** (`footprint` = **56 Mo** en headless), `M11_SMOKE_ALL_PASS` **6/6**, `M10_SMOKE_ALL_PASS` **6/6**, et audit Release 6 binaires (`build/DerivedData-M12Release`) **`FINAL_M12_RELEASE_AUDIT_PASS`** (`6/6 PrivacyInfo.xcprivacy OK`, `NSAllowsLocalNetworking = true` seul, `NSFaceIDUsageDescription` présent, `OmpRuntime/` 3 fichiers, `BunRuntime/` 3 fichiers, `nm -u -m` CLEAN, `6/6 STRINGS_CLEAN`).
- **M12.3 *(Livré)* — Explorateur de Fichiers Arborescent (Éditeur de Code) & Retrait du panneau « Pages » :**
  - Remplacement de la liste plate du tiroir *Files* de `Code Editor` (`CodeEditorPaneView` + `WorktreeFileTreeSidebarView` + `WorktreeFileTreeEngine`) par une **arborescence hiérarchique style Paradev** : dossiers dépliables/repliables (chevrons + traits verticaux d'indentation), dossiers triés avant les fichiers, compactage des chaînes de dossiers à enfant unique (ex. `Packages / VibeArborCore`), icônes distinctes par type de fichier, badges Git discrets (`M`, `A`, `U`, `D`, `•`) alimentés par `nativeGit.status`, et atténuation visuelle des fichiers ignorés/cachés.
  - **Barre d'en-tête compacte** : champ de recherche/filtrage inline des fichiers + boutons icône seule **Nouveau fichier**, **Nouveau dossier**, **Actualiser** et **Tout replier** (*Collapse All*).
  - **Création de fichiers et dossiers** directement dans le **répertoire sélectionné** (ou à la racine du worktree si aucun répertoire n'est sélectionné), ainsi qu'un menu contextuel tactile (appui long : *New File Here…*, *New Folder Here…*, *Rename…*, *Delete…*), dans le respect strict de `WorktreeFileTreeEngine` / `SandboxPolicy` et du mode *Read & Export Only*.
  - **Drag & drop** natif iPadOS (tactile + trackpad) permettant de déplacer des fichiers et dossiers dans un autre répertoire (ou vers la racine) avec surlignage de la cible de dépôt, garde anti-traversal / anti-déplacement dans soi-même, mise à jour automatique des onglets ouverts dans l'éditeur, et notification `FileProvider` + HMR dev server (`hostBunRuntime` / `bunWorkerHost`) + rafraîchissement VCS `ompHost`.
  - **Suppression intégrale (100 %) du code mort « Pages »** : retrait de `PagesPaneView`, `PaneKind.pages`, `PaneDescriptor.pageSlug`, `LocalPageStore`, `LocalPageRecord`, des méthodes SQLite associées dans `VibeArborDatabase`, du sous-verbe CLI `pages`, des complétions shell et des tests/smoke hérités M3/M6 (zéro code mort conservé).
  - **Vérifié** : `VibeArborContracts` **19/19**, `VibeArborCore --no-parallel` **279/279** (28 suites, dont `M12FileTreeEngineTests` **8/8**), `code-reviewer` **`READY TO COMMIT`** (0 critique, 0 majeur, 0 mineur), build Debug signé iPad Pro OK (`Team 5VQE5755TC`), et audit Release 6 binaires (`build/DerivedData-M12Release`, `VibeArborApp` **40M**) **`M12_3_AUDIT_PASS`** (`6/6 PrivacyInfo.xcprivacy OK`, `NSAllowsLocalNetworking = true` seul, `NSFaceIDUsageDescription` présent, `OmpRuntime=3`, `AppBunRuntime=3`, `WorkerBunRuntime=3`, `ENTITLEMENTS_OK`, `6/6 NM_CLEAN_EXEC`).

### 6.7 Jalon M13 — Polissage Tactile iPadOS & Barres d'Outils Icône Seule *(Livré & vérifié)*

- **Composants partagés icône seule (`PaneIconButton.swift`) :** boutons tactiles uniformes `36×36 pt` (`PaneIconButton`, `PaneIconMenuLabel`, `PaneIconBadgeButton`, `.hoverEffect(.automatic)` iOS, `.accessibilityLabel` + `.help(...)` obligatoires) partagés par tous les panneaux de `VibeArborUI`.
- **Audit complet des barres d'outils aux largeurs étroites :**
  - `CodeEditorPaneView` : boutons `Files`, `Search`, `Save` et fermeture *Diagnostics* passés en icône seule `36×36`/`32×32 pt`, chemin actif tronqué au milieu, badge *Read Only* compact (`lock.fill`).
  - `ChangesPaneView` : `Refresh`, `Expand All`/`Collapse All`, `Stage All`, `Commit`, `Push` et `Create PR` passés en icône seule `36×36 pt`, avec barre de commit adaptative `ViewThatFits` (1 ligne large / 2 lignes étroite), garde `refreshGeneration` sans course ni corruption de `isBusy`.
  - `EnhancedBrowserPaneView` : barre de navigation, *Ports*, *LAN*, *DevTools*, `Go` et `Stop` (dev server) passés en icône seule `36×36 pt`, layout adaptatif `ViewThatFits` 1/2 lignes et puces de filtres console défilables horizontalement.
  - `TerminalPaneView` : `Clear` et `Restart` (TUI terminé) passés en icône seule `36×36 pt` avec titre sur une seule ligne.
  - `SplitPaneTreeView` / `WorktreeFileTreeSidebarView` : actions d'onglets et de division uniformisées à `36×36`/`32×32 pt` avec survol pointeur iPadOS.
- **Redimensionnement persistant des panneaux latéraux gauche et droit :**
  - *Left Sidebar* (remplacement de `NavigationSplitView` par un conteneur split natif) : `SplitPaneTreeEngine.computeLeftSidebarLayout` (`240–460 pt`, défaut `280 pt`, `detailWidth >= 360 pt`, mode tiroir overlay sous `610 pt`), persistance `AppPreferencesStore.leftSidebarWidth`, poignée tactile `LeftSidebarResizeHandle` (`@GestureState`, reset au double-tap, `.onChange(of: isDragging)` anti-annulation), en-tête compact `sidebarHeaderBar` + réouverture `sidebar.left` (`⌃⌘S`).
  - *Right Sidebar* : `SidebarLayoutState.widthFraction` (rétrocompatible `Codable`), `SplitPaneTreeEngine.resizeSidebar` / `computeAreaWidths` (`0.22...0.65`, défaut `0.38`, `minSidebar = 290 pt` dès `600 pt` / `260 pt` dès `541 pt`), persistance `AppPreferencesStore.rightSidebarWidthFraction`, et poignée tactile `RightSidebarResizeHandle` (`@GestureState`, drag + double-tap de réinitialisation).
- **Bouton Play (`play.fill`) pour les scripts `package.json` :** situé immédiatement à droite du bouton *Browser* (et sous-menu `Run Script` en mode compact), alimenté par `PackageScriptItem` / `PackageScriptParser.orderedPackageScripts(at:)` (scripts principaux `dev`, `start`, `build`, `preview`, `test`, `lint`, `typecheck`, `check`, `format` en tête) et `PackageScriptParser.shellCommand(forScriptName:)` (échappement POSIX anti-injection) ; ouvre un terminal scindé horizontalement **en dessous** (`.down`) du panneau central actif avec exécution unique de `bun run <script>` (`initialCommand`).
- **Compteur de changements en bas du panneau latéral gauche (au-dessus de *Settings*) :** `GitDiffSummary` + `GitUntrackedDiffBuilder.summarize(status:diffs:)`, capsule compacte **`Changes +N −M`** affichée pour le worktree actif avec calcul Git hors-main thread (debounce + `diffSummaryGeneration` partagé avec `ChangesPaneView.onRefresh`), ouvrant ou activant un onglet **`Changes`** dans la vue centrale via `SplitPaneTreeEngine.openOrFocusMainTab`.
- **Vérifié** : `VibeArborContracts` **19/19**, `VibeArborCore --no-parallel` **308/308** (30 suites, dont `M13TouchPolishTests` **11/11**), `code-reviewer` **`READY TO COMMIT`** (0 critique, 0 majeur, 0 mineur), et build Debug signé iPad Pro (6/6 binaires, `Team 5VQE5755TC`) **`** BUILD SUCCEEDED **`**. Validation visuelle sur simulateur non exécutée (simulateur laissé éteint pour préserver les ressources Mac) ; déploiement direct sur **`iPad Pro de Bertrand`** (`00008103-00125829018A001E`).

### 6.8 Jalon M14 — Préparation automatisée de la Release App Store 1.0 *(Livré & vérifié)*

Plan dédié regroupant toutes les vérifications et livrables techniques réalisables directement dans le dépôt avant les actions humaines d'App Store Connect (cf. checklist utilisateur [APP_STORE_SUBMISSION_CHECKLIST.md](./APP_STORE_SUBMISSION_CHECKLIST.md)).

- **M14.1 *(Livré)* — Conformité bundle, `Info.plist`, icône, entitlements & `PrivacyInfo.xcprivacy` :**
  - Script automatisé [`scripts/audit-release-1.0.sh`](../scripts/audit-release-1.0.sh) (`chmod +x`, `set -euo pipefail`) vérifiant `Info.plist` (`CFBundleShortVersionString = 1.0`, `CFBundleVersion = 1`, `UIDeviceFamily = [2]` iPad uniquement, `ITSAppUsesNonExemptEncryption = false`, `NSFaceIDUsageDescription`, `NSLocalNetworkUsageDescription`, `UIRequiredDeviceCapabilities` `[arm64, metal, ipad-minimum-performance-m1]`, `NSAppTransportSecurity:NSAllowsLocalNetworking = true` sans `NSAllowsArbitraryLoads`, `UIAppFonts` `HackNerdFontMono-Regular.ttf`, `Assets.car`, `CFBundleIconName = AppIcon`), icône `AppIcon-1024.png` (`1024×1024`, opaque, sans canal alpha), entitlements (`Config/App.entitlements` vs `.appex`), **6/6 `PrivacyInfo.xcprivacy`** (`plutil -lint OK`, `NSPrivacyTracking = false`, `NSPrivacyCollectedDataTypes = 0`), intégrité des ressources embarquées et audit `nm -u -m` / `strings -a` des 6 binaires Mach-O.
  - Correctif `OmpStats/StatsWeb` (`VibeArborCore_VibeArborCore.bundle/StatsWeb/`, `1 176 353` octets / 4 fichiers : `favicon.ico`, `index.css`, `index.html`, `index.js`) remplaçant l'ancien sous-répertoire `Resources/` pour satisfaire `codesign` iOS sur les bundles plats, assorti d'une garde anti-`Resources/` dans le script d'audit.
- **M14.2 *(Livré & vérifié)* — Audit binaire Release 6 binaires, sécurité sans secret & non-régression complète :**
  - Suite `M14ReleaseReadinessTests` (`Packages/VibeArborCore/Tests/VibeArborCoreTests/M14ReleaseReadinessTests.swift`) vérifiant avec des secrets canaris l'absence totale de fuite sur disque/exports (`llm-providers.json`, `web-search-providers.json`, `provider-model-catalogs.json`, `mcp-servers.json`, `mcp.json`, `diagnostics-report.json` alimenté par `NetworkAuditLog`) ainsi que les identifiants `VibeArborProductID` et la séparation entre abonnements et `.lifetime` promo.
  - Non-régression complète validée : `vibearbor-shell` **28/28**, `vibearbor-git` **12/12**, `vibearbor-runtime` **42/42**, `VibeArborContracts` **19/19**, `VibeArborCore --no-parallel` **313/313** (dont `M14ReleaseReadinessTests` **2/2** & `OmpStatsServerTests` **3/3**), `omp-ios` bundle `OMP_IOS_BUNDLE_TEST_PASS`, `demo-repo` `metrics.test.ts` **3/3**, audit Release 1.0 (`build/DerivedData-M14Release`) **`FINAL_M14_RELEASE_AUDIT_PASS` (29/29 checks)** (`VibeArborApp` `45 084 512` o / `43M`, `BunRuntimeWorker` `19 333 952` o / `18M`, `GitCommandWorker` `8 459 888` o / `8.1M`, `AgentRuntimeWorker` `3 271 328` o / `3.1M`, `VibeArborFileProvider` `11 955 136` o / `11M`, `VibeArborWidgets` `2 744 496` o / `2.6M`, `OmpRuntime/` 3 fichiers `24 641 734` o, `BunRuntime/` 3 fichiers `850 391` o, `6/6 nm -u -m CLEAN`, `6/6 strings CLEAN`), et smoke simulateur **`M8_SMOKE_ALL_PASS` 8/8**, **`M9_SMOKE_ALL_PASS` 6/6**, **`M10_SMOKE_ALL_PASS` 6/6**, **`M12_SMOKE_ALL_PASS` 6/6**.
- **M14.3 *(Livré)* — Kit de soumission prêt à publier & polissage mineur :**
  - Pages HTML5 statiques zéro-tracker (`prefers-color-scheme` clair/sombre) prêtes à héberger dans `docs/legal/` : [`privacy-policy.html`](./legal/privacy-policy.html), [`terms-of-service.html`](./legal/terms-of-service.html) et [`support.html`](./legal/support.html).
  - Gabarit de dépôt Git public de démonstration léger (React 19 + Vite 6 + TypeScript 5 + `bun test`, sans `node_modules/` ni lockfile) dans [`docs/demo-repo/vibearbor-demo-app/`](./demo-repo/vibearbor-demo-app/).
  - 8 captures d'écran propres sur simulateur iPad Pro 13" (`2064×2752`) et iPad Pro 11" (`1668×2420`) en mode sombre et clair (avec `--debug-screenshot-mode` masquant le menu `#if DEBUG` dans `RootIDEView.swift`, zéro bannière DEBUG) dans [`docs/app-store-screenshots/`](./app-store-screenshots/).
  - Mise à jour finale de [`docs/APP_STORE_REVIEW_NOTES.md`](./APP_STORE_REVIEW_NOTES.md) (métriques Release 1.0 exactes + parcours pas-à-pas sur `vibearbor-demo-app`) et de [`docs/APP_STORE_SUBMISSION_CHECKLIST.md`](./APP_STORE_SUBMISSION_CHECKLIST.md) ; alignement rédactionnel `"local web previews"` dans `OnboardingPaywallView.swift` et `Config/VibeArbor.storekit`.
