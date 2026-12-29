# Actions humaines requises — Soumission App Store VibeArbor 1.0

> [!IMPORTANT]
> Ce document contient **exclusivement les actions que toi seul peux effectuer** (portail Apple Developer, App Store Connect, signature 2FA, hébergement web, clé de test, tests sur iPad physique et validation humaine).
>
> Toutes les tâches techniques réalisables directement dans le dépôt (`NSFaceIDUsageDescription`, audit Release 6 binaires, pages légales HTML statiques prêtes à héberger, gabarit de dépôt de démo, captures simulateur 13" / 11", `APP_STORE_REVIEW_NOTES.md`, etc.) sont planifiées dans le **Jalon M14** de [PLAN_IMPLEMENTATION_MVP.md](./PLAN_IMPLEMENTATION_MVP.md).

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
> Apple restreint les entitlements noyau `com.apple.developer.kernel.increased-memory-limit` et `com.apple.developer.kernel.extended-virtual-addressing` à la cible **application principale** (`VibeArborApp` / `app.vibearbor.ios`, sous **Additional Capabilities**). Ils ont été retirés de `Config/WorkerExtension.entitlements` car les profils de provisioning `.appex` les rejettent.

- [ ] Ne **pas** activer inutilement *Push Notifications*, *Network Extensions / VPN* (Tailscale passe par l’app VPN externe iPadOS), ni *Background Modes*.
- [ ] Authentifier ton compte Apple (2FA) dans Xcode (`Team 5VQE5755TC`) pour générer les **6 profils de provisioning Distribution**.

---

## 2. App Store Connect — Contrats, Fiscalité, Conformité UE & StoreKit 2

- [ ] Signer le **Paid Applications Agreement** et compléter tes **coordonnées bancaires et fiscales** dans *App Store Connect → Business* *(indispensable pour que StoreKit 2 renvoie les produits en Sandbox/Production)*.
- [ ] Déclarer ton **statut Trader UE (Digital Services Act — DSA)** *(obligatoire pour distribuer sur l’App Store en France / UE)*.
- [ ] Créer le groupe d’abonnements **`VibeArbor Pro`** et configurer les produits (identifiants identiques à [VibeArbor.storekit](../Config/VibeArbor.storekit)) :
  - `app.vibearbor.pro.monthly` — **9,00 €/mois** (prix de référence EUR, conversion automatique multi-devises Apple selon le storefront) + **essai gratuit 14 jours (`P2W`)**.
  - `app.vibearbor.pro.yearly` — **90,00 €/an** (prix de référence EUR, conversion automatique multi-devises Apple ; le paywall affiche dynamiquement **-17 %** par rapport à 12 mois mensuels) + **essai gratuit 14 jours (`P2W`)**.
  - `app.vibearbor.pro.lifetime` — **non-consommable réservé aux Promo Codes** (**absent du paywall public**, déblocable via *Redeem Offer / Promo Code*).
- [ ] **Rattacher les produits IAP/Abonnements à la soumission v1.0** dans la fiche de version, avec description et capture d’écran de review.
- [ ] **Débloquer VibeArbor Pro à vie sur ton propre iPad** : dans *`app.vibearbor.pro.lifetime` → Promo Codes*, générer **1 Promo Code officiel** puis l’activer dans l’app via **« Redeem Offer / Promo Code »** (`.offerCodeRedemption`).

> [!WARNING]
> **Point d’attention App Review sur un produit Lifetime caché** : Apple exige qu’un IAP non-consommable soit approuvé pour générer des Promo Codes, et un reviewer peut refuser (Guideline 2.1 / 3.1.1) un IAP rattaché à la soumission qui n’apparaît pas comme achetable dans l’interface. Si App Review bloque `app.vibearbor.pro.lifetime` pour cette raison, l’alternative immédiate sans friction consiste à utiliser des **Subscription Offer Codes** gratuits (1 an renouvelable) rattachés à `app.vibearbor.pro.yearly` — ou à exposer temporairement/officiellement un bouton d’achat Lifetime sur le paywall.

---

## 3. Export Compliance — Chiffrement (US & France / ANSSI)

> [!WARNING]
> L’application embarque statiquement `libssh2` + OpenSSL `no-dso` pour Git SSH (en plus de HTTPS/TLS Apple).

- [ ] Répondre au questionnaire **Export Compliance** d’App Store Connect lors de l’upload du build (chiffrement de transport standard open-source uniquement, aucun algorithme propriétaire).
- [ ] Vérifier auprès d’App Store Connect (et de la réglementation **ANSSI** si distribuée en France) si une déclaration/dispense cryptographie France doit être jointe pour `libssh2` / OpenSSL embarqués.

---

## 4. Fiche App Store, URLs publiques & Questionnaires

- [ ] **Héberger publiquement en HTTPS** les 3 pages (générées en HTML statique par le **Jalon M14.3**) et renseigner leurs URLs dans App Store Connect :
  - *Privacy Policy URL*
  - *Terms of Use / EULA* (dans la description ou Custom EULA — requis par Guideline 3.1.2c)
  - *Support URL*
- [ ] Remplir les **App Privacy Nutrition Labels** : déclarer **« Data Not Collected »**.
- [ ] Compléter le questionnaire **Age Rating** — vigilance sur la question **« Unrestricted Web Access »** (le navigateur intégré `BrowserPane` + appels LLM BYOK peuvent conduire à un classement **17+** si coché « Oui »).
- [ ] Valider que le nom, les textes et les visuels de la fiche n’utilisent aucune marque tierce non autorisée.

---

## 5. Éléments de démonstration App Review (Guideline 2.1)

- [ ] Créer une **clé API de test dédiée et plafonnée** (ex. OpenRouter plafonnée à **5 $** ou quota strict Gemini/Anthropic) et la coller dans *App Review Information → Notes* *(remplacer les placeholders `[INSERT_...]` de [APP_STORE_REVIEW_NOTES.md](./APP_STORE_REVIEW_NOTES.md))*.
- [ ] Publier en **public** sur GitHub le dépôt Git HTTPS de démonstration préparé en **M14.3**.
- [ ] Enregistrer et héberger une **vidéo de démonstration de 90 secondes** (lien HTTPS non répertorié) : paywall + *Read & Export Only*, clone + édition, `bun test` / dev server + Mini-DevTools, clé API → découverte des modèles → tour agent Oh My Pi.
- [ ] **Après validation Apple** : révoquer immédiatement la clé API de test.

---

## 6. Archive Xcode, Tests sur iPad physique, TestFlight & Soumission

- [ ] Archiver dans Xcode (*Product → Archive*, signature Distribution `5VQE5755TC`) et envoyer vers App Store Connect.
- [ ] Valider sur **un vrai iPad M-series** via **TestFlight Interne** :
  - [ ] Prompt **Réseau local** + serveur dev `0.0.0.0` + accès Ollama/LM Studio LAN (`http://192.168.x.y`).
  - [ ] Connexion **Tailscale HTTPS** (`https://<machine>.<tailnet>.ts.net` via `tailscale serve`).
  - [ ] Clé SSH protégée par **Face ID** + `git clone` / `push` SSH + `known_hosts` TOFU.
  - [ ] Extension **Fichiers** (`VibeArborFileProvider`) dans l’app Fichiers d’iPadOS.
  - [ ] **Live Activity** + notifications locales pendant un run agent.
  - [ ] Parcours **StoreKit 2 Sandbox** complet (essai 14j, annulation anticipée, expiration → *Read & Export Only*, *Restore Purchases*, Lifetime).
  - [ ] Test de charge **Jetsam** sur iPad **8 Go** (`footprint`, 2 workers lourds max).
- [ ] Soumettre d’abord à **TestFlight Externe** (déclenche la Beta App Review humaine en amont).
- [ ] Valider les captures iPad Pro 13" / 11" et cliquer sur **Soumettre pour examen** (App Store 1.0).
