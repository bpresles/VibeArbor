# Actions humaines requises — Soumission App Store VibeArbor 1.0

> [!IMPORTANT]
> Ce document contient **exclusivement les actions que toi seul peux effectuer** (portail Apple Developer, App Store Connect, signature 2FA, hébergement web, clé de test, tests sur iPad physique et validation humaine).
>
> Tous les livrables techniques préparés dans le dépôt (**Jalon M14 — Livré & vérifié** dans [PLAN_IMPLEMENTATION_MVP.md](./PLAN_IMPLEMENTATION_MVP.md#68-jalon-m14--préparation-automatisée-de-la-release-app-store-10), audit **`FINAL_M14_RELEASE_AUDIT_PASS` 29/29 checks** via [audit-release-1.0.sh](../scripts/audit-release-1.0.sh)) sont prêts à être utilisés ci-dessous :
> - Pages légales HTML statiques : [privacy-policy.html](./legal/privacy-policy.html), [terms-of-service.html](./legal/terms-of-service.html), [support.html](./legal/support.html)
> - Gabarit du dépôt public de démo : [vibearbor-demo-app](./demo-repo/vibearbor-demo-app/)
> - Captures d'écran iPad Pro 13" (`2064×2752`) & 11" (`1668×2420`) : [app-store-screenshots](./app-store-screenshots/) (8 PNGs mode sombre & clair sans bannière DEBUG)
> - Notes de review prêtes à copier-coller : [APP_STORE_REVIEW_NOTES.md](./APP_STORE_REVIEW_NOTES.md)

---

## 1. Apple Developer Portal (`5VQE5755TC`) — App IDs, App Group & Capabilities

Dans **Certificates, Identifiers & Profiles → Identifiers** :

- [ ] Vérifier / enregistrer les **6 App IDs** exacts et associer l’**App Group** `group.app.vibearbor.ios` à chacun d’eux :

| Cible | Bundle ID | App Group | `Increased Memory Limit` + `Extended Virtual Addressing` | `In-App Purchase` |
|---|---|---|---|---|
| `VibeArborApp` | `app.vibearbor.ios` | `group.app.vibearbor.ios` | **Oui** *(Additional Capabilities)* | **Oui** |
| `BunRuntimeWorker` | `app.vibearbor.ios.bun-worker` | `group.app.vibearbor.ios` | Non | Non |
| `GitCommandWorker` | `app.vibearbor.ios.git-worker` | `group.app.vibearbor.ios` | Non | Non |
| `AgentRuntimeWorker` | `app.vibearbor.ios.agent-worker` | `group.app.vibearbor.ios` | Non | Non |
| `VibeArborFileProvider` | `app.vibearbor.ios.fileprovider` | `group.app.vibearbor.ios` | Non | Non |
| `VibeArborWidgets` | `app.vibearbor.ios.widgets` | `group.app.vibearbor.ios` | Non | Non |

> [!NOTE]
> Apple restreint les entitlements noyau `com.apple.developer.kernel.increased-memory-limit` et `com.apple.developer.kernel.extended-virtual-addressing` à la cible **application principale** (`VibeArborApp` / `app.vibearbor.ios`, sous **Additional Capabilities**). Ils sont présents uniquement dans [App.entitlements](../Config/App.entitlements) et exclus des `.entitlements` des 5 extensions.

- [ ] Ne **pas** activer inutilement *Push Notifications*, *Network Extensions / VPN* (Tailscale passe par l’app VPN externe iPadOS), ni *Background Modes*.
- [ ] Authentifier ton compte Apple (2FA) dans Xcode (`DEVELOPMENT_TEAM = 5VQE5755TC` dans [Local.xcconfig](../Config/Local.xcconfig), `MARKETING_VERSION = 1.0` et `CURRENT_PROJECT_VERSION` dynamique dans [Base.xcconfig](../Config/Base.xcconfig), actuellement `14` — incrémenter pour Build 15+ avant archivage) pour générer les **6 profils de provisioning Distribution**.

---

## 2. App Store Connect — Contrats, Fiscalité, Conformité UE & StoreKit 2

- [ ] Signer le **Paid Applications Agreement** et compléter tes **coordonnées bancaires et fiscales** dans *App Store Connect → Business* *(indispensable pour que StoreKit 2 renvoie les produits en Sandbox/Production)*.
- [ ] Déclarer ton **statut Trader UE (Digital Services Act — DSA)** *(obligatoire pour distribuer sur l’App Store en France / UE)*.
- [ ] Créer le groupe d’abonnements **`VibeArbor Pro`** et configurer les abonnements (identifiants identiques à [VibeArbor.storekit](../Config/VibeArbor.storekit), tarification StoreKit 2 dynamique sans prix fallback `€` codé en dur, liens footer HTTPS cliquables vers *Terms of Use*, *Privacy Policy* et *Apple Standard EULA*) :
  - `app.vibearbor.pro.monthly` — **9,99 €/mois** (prix de référence EUR, conversion automatique multi-devises Apple selon le storefront) + **essai gratuit 14 jours (`P2W`)**.
  - `app.vibearbor.pro.yearly` — **99,99 €/an** (prix de référence EUR, conversion automatique multi-devises Apple ; le paywall affiche dynamiquement le badge d'économie par rapport à 12 mois mensuels) + **essai gratuit 14 jours (`P2W`)**.
- [ ] Créer séparément dans *Monétisation → Achats intégrés → `+` → Non-consommable* (et **non** dans *Abonnements*) :
  - `app.vibearbor.pro.lifetime` — **299,99 € achat unique non-consommable** (affiché publiquement sur le paywall aux côtés de Mensuel et Annuel ; également compatible *Redeem Offer / Promo Code* via `.offerCodeRedemption`).
- [ ] **Rattacher les 3 produits IAP/Abonnements à la soumission v1.0** dans la fiche de version, avec description et capture d’écran de review.
- [ ] **Débloquer VibeArbor Pro à vie sur ton propre iPad** : une fois l’IAP approuvé, tu peux soit l’acheter directement sur le paywall, soit aller dans *Services → Codes promotionnels* (*Promo Codes*), générer **1 code officiel** pour `app.vibearbor.pro.lifetime`, puis l’activer dans l’app via **« Redeem Offer / Promo Code »** (`.offerCodeRedemption`).

> [!NOTE]
> Les 3 plans (`app.vibearbor.pro.monthly`, `app.vibearbor.pro.yearly` et `app.vibearbor.pro.lifetime`) sont tous exposés publiquement sur le paywall StoreKit 2 avec des prix localisés dynamiquement par StoreKit 2 (zéro fallback `€` codé en dur) et des liens HTTPS cliquables (*Terms of Use*, *Privacy Policy*, *Apple EULA*).

---

## 3. Export Compliance — Chiffrement (US & France / ANSSI)

> [!NOTE]
> L’application embarque statiquement `libssh2` + OpenSSL `no-dso` pour Git SSH (en plus de HTTPS/TLS Apple).

- [x] Déclaration préalable ANSSI acceptée le **31/12/2026** (**dossier n° `36408545`**, attestation archivée dans [Attestation-Declaration-ANSSI-36408545-VibeArbor.pdf](./anssi/Attestation-Declaration-ANSSI-36408545-VibeArbor.pdf)) et téléversée dans App Store Connect.
- [ ] Renseigner `ITSAppUsesNonExemptEncryption = false` dans `Info.plist` (déjà configuré dans [Info.plist](../Apps/VibeArborApp/Info.plist)) et ajouter `ITSEncryptionExportComplianceCode` dès réception du code délivré par Apple suite au traitement du dossier ANSSI `36408545`.

---

## 4. Fiche App Store, URLs publiques & Questionnaires

- [ ] Remplacer les placeholders `[INSERT_SUPPORT_EMAIL]` / `[INSERT_GITHUB_ISSUES_URL]` et **héberger publiquement en HTTPS** (GitHub Pages / Cloudflare Pages) les 3 pages prêtes dans `docs/legal/`, puis renseigner leurs URLs dans App Store Connect :
  - *Privacy Policy URL* → [privacy-policy.html](./legal/privacy-policy.html)
  - *Terms of Use / EULA* (dans la description ou Custom EULA — requis par Guideline 3.1.2c) → [terms-of-service.html](./legal/terms-of-service.html)
  - *Support URL* → [support.html](./legal/support.html)
- [ ] Remplir les **App Privacy Nutrition Labels** : déclarer **« Data Not Collected »** (conforme aux **6/6 `PrivacyInfo.xcprivacy`**) tout en vérifiant la conformité **Guideline 5.1.2(i)** : `CloudAIDataConsentSheet` s'affiche avant toute première transmission cloud pour **Oh My Pi**, **AI Inline Suggestions** (autocomplétion inline BYOK / LAN via `UnifiedLLMClient`) et **BYOK Web Search**, avec révocation possible à tout moment dans *Settings → Oh My Pi → Third-Party AI Data Sharing* (les endpoints LAN locaux ne quittent jamais le réseau local).
- [ ] **P1-5 — Compléter le questionnaire Age Rating** dans App Store Connect — vigilance sur la question **« Unrestricted Web Access »** (le navigateur intégré `BrowserPane` + appels LLM BYOK peuvent conduire à un classement **17+** si coché « Oui »).
- [ ] Valider que le nom, les textes et les visuels de la fiche n’utilisent aucune marque tierce non autorisée.

---

## 5. Éléments de démonstration App Review (Guideline 2.1)

- [ ] Remplacer le placeholder `[key]` (clé OpenRouter gratuite limitée à `$0` pour le modèle `z-ai/glm-5.3-20260816:free`) ainsi que les autres placeholders `[INSERT_...]` de la Section 2 de [APP_STORE_REVIEW_NOTES.md](./APP_STORE_REVIEW_NOTES.md) avant de coller les notes dans *App Review Information → Notes*.
- [ ] Publier en **public** sur GitHub le dépôt Git HTTPS de démonstration prêt dans [docs/demo-repo/vibearbor-demo-app/](./demo-repo/vibearbor-demo-app/) (sans `node_modules/` ni lockfile).
- [ ] Enregistrer et héberger une **vidéo de démonstration de 90 secondes** (lien HTTPS non répertorié) : paywall + *Read & Export Only*, clone `vibearbor-demo-app` + édition, `bun test` / dev server + Mini-DevTools, clé API → découverte des modèles → tour agent Oh My Pi.
- [ ] **Après validation Apple** : révoquer immédiatement la clé API de test.

---

## 6. Archive Xcode, Tests sur iPad physique, TestFlight & Soumission

- [ ] Archiver dans Xcode (*Product → Archive*, signature Distribution `5VQE5755TC`, après incrément `CURRENT_PROJECT_VERSION` dans [Base.xcconfig](../Config/Base.xcconfig), ex. Build 15), lancer `./scripts/audit-release-1.0.sh <chemin_VibeArborApp.app>` sur l'archive exportée pour vérifier `ToolingRuntime/` (4 fichiers JS non exécutables), `OmpRuntime/`, `BunRuntime/`, `VibeArborBiome.xcframework`, `VibeArborRuntimeFull`/`Lite` et rafraîchir les tailles Release exactes, puis envoyer vers App Store Connect.
- [ ] Valider sur **un vrai iPad M-series** via **TestFlight Interne** :
  - [ ] Prompt **Réseau local** + serveur dev `0.0.0.0` + accès Ollama/LM Studio LAN (`http://192.168.x.y`).
  - [ ] **Autocomplétion inline IA BYOK / LAN** (`UnifiedLLMClient`) et prompt de consentement **Guideline 5.1.2(i)** (`CloudAIDataConsentSheet` + révocation dans *Settings → Oh My Pi → Third-Party AI Data Sharing*).
  - [ ] Connexion **Tailscale HTTPS** (`https://<machine>.<tailnet>.ts.net` via `tailscale serve`).
  - [ ] Clé SSH protégée par **Face ID** + `git clone` / `push` SSH + `known_hosts` TOFU.
  - [ ] Extension **Fichiers** (`VibeArborFileProvider`) dans l’app Fichiers d’iPadOS.
  - [ ] **Live Activity** + notifications locales pendant un run agent.
  - [ ] Parcours **StoreKit 2 Sandbox** complet (3 plans publics : Mensuel 9,99 € essai 14j, Annuel 99,99 € essai 14j, Lifetime 299,99 €, liens footer HTTPS, annulation anticipée, expiration → *Read & Export Only*, *Restore Purchases*, *Redeem Offer / Promo Code*).
  - [ ] Test de charge **Jetsam** sur iPad **8 Go** (`footprint`, 2 workers lourds max).
- [ ] Soumettre d’abord à **TestFlight Externe** (déclenche la Beta App Review humaine en amont).
- [ ] Téléverser et valider les **8 captures d'écran** prêtes dans [docs/app-store-screenshots/](./app-store-screenshots/) :
  - **iPad Pro 13" (`2064×2752`)** : `ipad-13-01-workspace-dark.png`, `ipad-13-02-changes-light.png`, `ipad-13-03-settings-omp-dark.png`, `ipad-13-04-paywall-dark.png`
  - **iPad Pro 11" (`1668×2420`)** : `ipad-11-01-workspace-dark.png`, `ipad-11-02-changes-light.png`, `ipad-11-03-settings-omp-dark.png`, `ipad-11-04-paywall-dark.png`
- [ ] Cliquer sur **Soumettre pour examen** (App Store 1.0).
