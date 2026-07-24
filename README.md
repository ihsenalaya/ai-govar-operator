# AI GOV-AR Operator

[![Go Reference](https://img.shields.io/badge/go-1.26-00ADD8?logo=go)](go.mod)
[![License: Apache 2.0](https://img.shields.io/badge/license-Apache%202.0-blue.svg)](LICENSE)
[![CRDs](https://img.shields.io/badge/CRDs-1%20owned%20%2B%205%20mirrored-informational)](docs/)

Un opérateur Kubernetes qui répond à une question simple, **en temps réel, à chaque requête
d'inférence** : *« ce ServiceAccount a-t-il le droit, le budget et l'identité pour appeler ce
modèle maintenant ? »*

Il donne à chaque ServiceAccount une identité de gouvernance (tenant, budget, politique de
routage), branche une décision d'admission en temps réel sur le trafic IA (via Envoy), tient
un registre financier durable (réservation → règlement) pour ne jamais engager plus que le
budget disponible, et impose une double-validation humaine avant tout changement de routage
sensible.

> **Prérequis avant toute installation : `ai-finops-operator` doit déjà être installé et
> opérationnel sur le cluster.** GOV-AR ne fabrique pas ses propres données de budget/pricing —
> il les lit chez `ai-finops-operator`. Voir [Prérequis](#prérequis) ci-dessous.

Module Go indépendant (`github.com/ihsenalaya/ai-govar-operator`), installable seul (sa CRD et
son RBAC ne recoupent ceux d'aucun autre opérateur), mais avec cette dépendance d'exécution
explicite et assumée envers `ai-finops-operator` — ce n'est pas un reliquat d'un ancien
monolithe, c'est une intégration délibérée entre deux opérateurs indépendants.

## Table des matières

- [Prérequis](#prérequis)
- [Fonctionnalités](#fonctionnalités)
- [Architecture](#architecture)
- [CRDs](#crds)
  - [AIWorkloadBinding (possédée)](#aiworkloadbinding--la-carte-didentité-dun-serviceaccount)
  - [Les 5 CRDs miroir](#les-5-crds-miroir-lues-seulement)
- [Comment une décision d'admission est prise](#comment-une-décision-dadmission-est-prise)
- [Binaires & images](#binaires--images)
- [Installation](#installation)
- [Démarrage rapide (kind)](#démarrage-rapide-kind)
- [Console graphique](#console-graphique)
- [Configuration](#configuration)
- [Métriques Prometheus](#métriques-prometheus)
- [Modèle de sécurité](#modèle-de-sécurité)
- [Référence technique avancée](#référence-technique-avancée)
- [Dépannage](#dépannage)
- [Contribuer](#contribuer)
- [License](#license)

## Prérequis

**`ai-finops-operator` doit être installé et déjà en train de fonctionner** avant ce chart.
GOV-AR lit ses CRDs — `AIBudgetPolicy`, `AIRoutingPolicy`, `AIModel`, `AIProvider`,
`AIChangeRequest` — pour savoir combien un tenant peut dépenser, quel modèle est autorisé, et
à quel prix. Sans ça, GOV-AR n'a tout simplement pas l'information nécessaire pour décider.

Vérifiez avant d'installer ce chart :

```bash
kubectl get crd aibudgetpolicies.aiops.imperium.io airoutingpolicies.aiops.imperium.io \
  aimodels.aiops.imperium.io aiproviders.aiops.imperium.io aichangerequests.aiops.imperium.io
```

Ce qui se passe si ce prérequis n'est pas respecté :

| Ce qui manque | Conséquence |
|---|---|
| Les 5 CRDs ne sont pas installées | L'admission échoue avec une erreur technique brute (pas une décision) — signe évident que `ai-finops-operator` manque. |
| Les CRDs existent mais ne sont pas encore réconciliées | Toute décision devient **`REJECT`** (« policy pas prête »). |
| Tout est prêt, mais un modèle précis n'a pas encore de prix/qualité vérifiés | Ce modèle est ignoré ; en général la décision devient **`ABSTAIN`** (voir plus bas). |

## Fonctionnalités

- **Identité de gouvernance par workload** — un `AIWorkloadBinding` associe un ServiceAccount
  à un tenant, un budget et une politique de routage. Cette identité est résolue depuis le pod
  *authentifié* à l'exécution, jamais depuis ce que la requête prétend être : impossible à
  usurper.
- **Admission en temps réel** de chaque requête d'inférence, branchée sur Envoy, avec une
  décision toujours nette : **autoriser, mettre en file, refuser, s'abstenir, ou demander une
  approbation humaine**.
- **Registre financier durable** : chaque admission réserve un montant, chaque fin de requête
  le règle — jamais de double-dépense, tout est transactionnel (PostgreSQL en production).
- **Plusieurs façons de plafonner la dépense** par modèle : cap fixe du fournisseur, moyenne
  observée, marge de sécurité, ou une estimation calibrée statistiquement — avec repli
  automatique vers le mode le plus prudent en cas de doute sur la calibration.
- **Boucle de calibration continue** : un processus séparé recalcule régulièrement la fiabilité
  des estimations de coût et publie le résultat, pour que GOV-AR sache quand se méfier de ses
  propres estimations.
- **Double approbation humaine obligatoire** avant tout changement de routage sensible —
  personne ne peut approuver son propre changement, et une décision posée est définitive.
- **Aucune fuite de donnée métier dans les métriques** : pas de tenant, workload ou contenu de
  requête dans les labels Prometheus — l'audit détaillé passe par le registre protégé, pas par
  la supervision.

## Architecture

```
 ai-finops-operator (autre opérateur, prérequis)
   AIBudgetPolicy · AIRoutingPolicy · AIModel · AIProvider · AIChangeRequest
                 │  lu seulement (get/list/watch)
                 ▼
 requête client ──▶ Envoy ──▶ gov-ar-admission ──▶ registre (PostgreSQL)
                                    │
                                    ▼
                    govar-manager (contrôleur AIWorkloadBinding
                                    + webhooks d'approbation AIChangeRequest)

                    gov-ar-calibration-producer (processus séparé :
                    recalcule la fiabilité des estimations de coût,
                    publie le résultat dans AIRoutingPolicy.status)
```

Trois processus, trois responsabilités : le manager ne touche qu'à l'identité workload et aux
webhooks d'approbation ; le service d'admission est le seul à parler au registre financier et
à décider en temps réel ; le producteur de calibration ne fait que mesurer et publier la
fiabilité des estimations, indépendamment du reste.

## CRDs

Ce dépôt installe **une seule CRD** : `AIWorkloadBinding`. Il a aussi besoin, pour fonctionner,
de **cinq autres CRDs qu'il n'installe jamais lui-même** — elles appartiennent à
`ai-finops-operator`, qui doit les avoir installées avant.

| CRD | Qui l'installe | Rôle en une phrase |
|---|---|---|
| **AIWorkloadBinding** | ce dépôt | Identité de gouvernance d'un ServiceAccount. |
| AIBudgetPolicy | `ai-finops-operator` | Le budget disponible que GOV-AR vérifie avant d'admettre. |
| AIRoutingPolicy | `ai-finops-operator` | La politique de routage/calibration que GOV-AR applique. |
| AIModel / AIProvider | `ai-finops-operator` | Le catalogue de prix et de qualité des modèles. |
| AIChangeRequest | `ai-finops-operator` (schéma) + webhooks GOV-AR | Le changement de routage à faire approuver par deux personnes. |

Ce dépôt garde une copie technique, à jour manuellement, du schéma de ces 5 CRDs — uniquement
pour pouvoir compiler et tester son propre code (détails dans
[`config/crd/README.md`](config/crd/README.md)). Le champ de référence complet de ces 5 CRDs
reste documenté par `ai-finops-operator`, pas ici.

### AIWorkloadBinding — la carte d'identité d'un ServiceAccount

*« Ce ServiceAccount appartient à ce tenant, avec ce budget et cette politique de routage. »*

```yaml
apiVersion: aiops.imperium.io/v1alpha1
kind: AIWorkloadBinding
metadata:
  name: payments-api          # doit être EXACTEMENT le nom du ServiceAccount
  namespace: production
spec:
  serviceAccountName: payments-api
  tenantID: acme-corp
  team: payments
  application: payments-api
  budgetPolicyRef: { name: payments-budget }     # même namespace
  routingPolicyRef: { name: payments-routing }   # même namespace
  sensitivity: high
  allowedZones: [fr, eu]
```

À retenir : le nom de l'objet doit correspondre au ServiceAccount, et la spec est **immuable**
une fois créée (un changement de gouvernance = un nouvel objet, jamais une modification en
place). Le contrôleur vérifie que le ServiceAccount, le budget et la politique de routage
référencés existent bien, et pose `Ready=true` seulement si tout se résout correctement.
→ [Détails complets](docs/aiworkloadbinding.md)

### Les 5 CRDs miroir (lues seulement)

Vous n'avez rien à créer vous-même ici : `AIBudgetPolicy`, `AIRoutingPolicy`, `AIModel` et
`AIProvider` sont créées et gérées par `ai-finops-operator` ; `AIChangeRequest` aussi, mais ce
dépôt y ajoute ses propres webhooks d'approbation (voir plus bas). Ce qu'il faut juste savoir :
GOV-AR les **lit** (jamais n'écrit dessus, jamais ne les installe) pour décider.

## Comment une décision d'admission est prise

À chaque requête, `gov-ar-admission` répond toujours l'une de ces 5 décisions :

| Décision | Sens |
|---|---|
| **ADMIT** | Autorisé — un modèle faisable et finançable a été trouvé. |
| **QUEUE** | Mis en attente — le budget est momentanément insuffisant. |
| **REJECT** | Refusé — la politique de budget/routage n'est pas prête, ou ne cible pas cette requête. |
| **REQUIRE_APPROVAL** | Bloqué en attente d'une approbation humaine (routage canary). |
| **ABSTAIN** | Abstention — GOV-AR préfère ne pas décider plutôt que d'engager de l'argent sur une preuve qu'il ne peut pas vérifier. C'est le repli par défaut, sûr par construction. |

En résumé, dans l'ordre où c'est vérifié :

1. **L'identité du pod est d'abord authentifiée** (jamais ce que la requête prétend être).
2. **Les politiques de budget/routage doivent être prêtes et à jour** — sinon `REJECT`
   immédiat.
3. **Un routage canary en cours exige une approbation humaine déjà posée** — sinon
   `REQUIRE_APPROVAL`.
4. **Chaque modèle candidat est vérifié** : disponibilité, cible (équipe/application),
   sensibilité/zone, fraîcheur de la qualité observée, fraîcheur du prix — un candidat qui rate
   un de ces contrôles est écarté.
5. **Le candidat retenu doit être finançable** dans le budget restant du tenant — sinon
   `QUEUE` si c'est juste une question de budget, sinon la raison d'échec la plus pertinente
   détermine la décision (souvent `ABSTAIN`).
6. Si l'estimation de coût du modèle retenu repose sur une calibration statistique **jugée
   invalide ou périmée**, GOV-AR applique le repli configuré sur la politique de routage
   (mettre en attente, refuser, demander une approbation — ou, si configuré, admettre quand
   même avec le plafond le plus prudent possible).

Le détail exact de cet algorithme (fonctions, conditions précises) est dans la
[référence technique avancée](#référence-technique-avancée).

### Le changement de routage : approbation à deux personnes

Un `AIChangeRequest` d'action `authorize-gov-ar-route` ne peut jamais être auto-approuvé : la
personne qui approuve ou rejette doit être différente de la personne qui a créé la demande, et
appartenir à un groupe d'approbateurs dédié. Une fois la décision posée, elle est **définitive**
— aucune modification ultérieure n'est acceptée.

## Binaires & images

| Binaire | Rôle |
|---|---|
| `govar-manager` | Contrôleur `AIWorkloadBinding` + webhooks d'approbation `AIChangeRequest`. N'a aucun accès en écriture aux 5 CRDs miroir, ni à PostgreSQL. |
| `gov-ar-admission` | Le service d'admission temps réel — lit les 5 CRDs miroir, décide, tient le registre financier. |
| `gov-ar-calibration-producer` | Processus indépendant qui recalcule et publie la fiabilité des estimations de coût. |

## Installation

```bash
# 1. Secrets requis
kubectl -n govar-system create secret generic govar-identity-master \
  --from-literal=GOVAR_IDENTITY_MASTER_SECRET="$(openssl rand -hex 32)"
kubectl -n govar-system create secret generic govar-db \
  --from-literal=DATABASE_URL="postgres://govar:...@postgres:5432/govar?sslmode=require"

# 2. Chart
helm install govar ./charts/ai-govar-operator \
  --namespace govar-system --create-namespace \
  --set govArAdmission.enabled=true \
  --set govArAdmission.postgres.enabled=true \
  --set govArAdmission.postgres.existingSecret=govar-db \
  --set govArAdmission.identity.masterExistingSecret=govar-identity-master
```

Images par défaut : `ghcr.io/ihsenalaya/ai-govar-operator/{govar-operator,gov-ar-admission,gov-ar-calibration-producer}`.

> Le chart refuse volontairement de s'installer sans digest d'image immuable, secret
> d'identité ou PostgreSQL configuré (hors mode développement explicite) — c'est un
> garde-fou, pas un bug.

Vérification :

```bash
kubectl -n govar-system get deploy
kubectl get crd aiworkloadbindings.aiops.imperium.io   # seule CRD installée par ce chart
```

## Démarrage rapide (kind)

```bash
cd automatisation
./up.sh      # installe ai-finops-operator PUIS ce dépôt, en mode développement (sans PostgreSQL)
```

`up.sh` s'attend à trouver un checkout de `ai-finops-operator` en dossier voisin
(`../ai-finops-operator`) et s'arrête avec un message explicite si ce n'est pas le cas — c'est
le même prérequis qu'en production, juste vérifié plus tôt pour la démo locale.

```bash
kubectl -n govar-demo get aiwb
kubectl -n govar-demo logs job/govar-admission-traffic
```

Démontage : `./down.sh`.

## Console graphique

Une interface web pour créer/modifier `AIWorkloadBinding` sans écrire de YAML à la main —
**déployée automatiquement avec l'opérateur**, dans le cluster (`console.enabled: true` par
défaut). Elle tourne avec son **propre ServiceAccount et son propre RBAC**, scopé uniquement
à `AIWorkloadBinding` (`charts/ai-govar-operator/templates/console-rbac.yaml`) — pas de
compte de service partagé avec `govar-manager`.

```bash
kubectl -n <namespace> port-forward svc/<release>-ai-govar-operator-console 8090:8090
# → http://localhost:8090
```

**Cette console ne gère que `AIWorkloadBinding`** — la seule CRD que ce dépôt possède et
installe (voir [CRDs](#crds)). Pour créer/modifier `AIBudgetPolicy`, `AIRoutingPolicy`,
`AIModel`, `AIProvider` ou `AIChangeRequest`, utilise la console de `ai-finops-operator`, qui
en est le vrai propriétaire.

Rappel important : **`AIWorkloadBinding.spec` est immuable après création** (voir
[AIWorkloadBinding](#aiworkloadbinding--la-carte-didentité-dun-serviceaccount)) — la console
peut afficher le formulaire d'édition, mais toute tentative d'enregistrement après création
sera refusée par le cluster avec une erreur explicite ; il faut supprimer puis recréer
l'objet pour changer sa gouvernance. Désactivable via `--set console.enabled=false`.

### En développement local (sans passer par le chart)

`go run ./cmd/console-api` détecte automatiquement s'il tourne hors cluster et se rabat sur
ton kubeconfig local (`--kubeconfig`/`--context`/`--addr=:9090` pour surcharger) — même
binaire, seule la source des identifiants change.

### Avec le cluster kind de démo

Le [Démarrage rapide (kind)](#démarrage-rapide-kind) (`cd automatisation && ./up.sh`)
construit aussi l'image de la console et l'installe via le chart — elle est donc déjà là,
dans le cluster, une fois le script terminé (la console d'`ai-finops-operator`, installé ici
seulement comme prérequis, est volontairement désactivée dans cette démo — voir son propre
cluster kind pour ça).

**Validé de bout en bout** de cette façon : cluster kind réel, `govar-manager` +
`gov-ar-admission` réels (smoke test d'admission **PASSED**), pod `console-api` réel dans le
cluster connecté via son propre ServiceAccount — pas un processus local, pas seulement
contre envtest.

## Configuration

| Variable | Binaire | Rôle |
|---|---|---|
| `GOV_AR_IDENTITY_MASTER_SECRET` | gov-ar-admission | Secret racine (≥32 octets) pour l'authentification interne. **Obligatoire.** |
| `DATABASE_URL` | gov-ar-admission | Connexion PostgreSQL du registre financier. Obligatoire sauf en mode dev mémoire. |
| `GOV_AR_DEV_IN_MEMORY` | gov-ar-admission | `true` = registre en mémoire, développement uniquement. |
| `GOVAR_DATABASE_URL` | gov-ar-calibration-producer | Connexion PostgreSQL (identité séparée, moindre privilège). |
| `--leader-elect` | govar-manager | Élection de leader pour un déploiement multi-réplicas. |

Référence complète des variables : [`docs/gov-ar-operations.md`](docs/gov-ar-operations.md).

## Métriques Prometheus

Exposées par `gov-ar-admission` (port `8084`), jamais par le port metrics du manager :

| Métrique | Rôle |
|---|---|
| `govar_admission_decisions_total` | Nombre de décisions, par type (`ADMIT`/`QUEUE`/`REJECT`/`ABSTAIN`/`REQUIRE_APPROVAL`) et raison. |
| `govar_reserved_micros` / `govar_settled_micros` | Montants réservés / réglés. |
| `govar_decision_duration_seconds` | Latence de la décision d'admission. |
| `govar_drift_detected` / `govar_conservative_mode` | La calibration est-elle jugée fiable, et le repli prudent est-il actif. |

Aucune métrique ne porte d'identité tenant, workload ou contenu de requête — c'est volontaire.
Détails complets : [`docs/gov-ar-operations.md`](docs/gov-ar-operations.md).

## Modèle de sécurité

- **Identité non usurpable** : le binding est résolu depuis le pod authentifié (vérification
  Kubernetes native), jamais depuis un champ fourni par la requête.
- **RBAC strictement séparé par binaire** : le manager n'a aucun droit d'écriture sur la
  spec `AIWorkloadBinding` (seulement son statut) ; l'admission n'a que des droits de lecture
  sur les 5 CRDs miroir ; le producteur de calibration n'a accès qu'à son propre sous-statut.
- **Approbation à deux personnes** obligatoire et non contournable pour tout changement de
  routage sensible.
- **PostgreSQL** : identités distinctes et à moindre privilège pour l'admission et pour le
  producteur de calibration — jamais le même rôle.
- **Le chart refuse de se déployer** sans les garanties minimales de production (digest
  d'image, secrets, base de données) — un échec de rendu Helm est le comportement voulu, pas
  une régression.

## Référence technique avancée

Pour qui doit auditer ou déboguer en profondeur l'algorithme d'admission exact — pas
nécessaire pour une utilisation normale.

<details>
<summary><strong>Table de décision complète</strong> (<code>internal/govar/admission_policy.go</code>)</summary>

| Situation détectée | Décision |
|---|---|
| Politiques de budget/routage pas prêtes ou pas fraîches, ou cible non satisfaite | `REJECT` |
| Routage canary actif, aucune approbation résolue | `REQUIRE_APPROVAL` |
| Tous les candidats finançables épuisés par le budget disponible | `QUEUE` |
| Évidence de calibration invalide/périmée, et le repli configuré est `queue`/`reject`/`require_approval` | `QUEUE` / `REJECT` / `REQUIRE_APPROVAL` selon la config |
| Évidence de calibration invalide, et le repli configuré est `strict_provider_cap` | `ADMIT`, mais avec le plafond le plus prudent possible |
| Toute autre raison d'infaisabilité (modèle pas prêt, qualité périmée, prix incomplet, latence hors garde-fou, etc.) sans repli configuré | `ABSTAIN` (repli fail-closed par défaut) |
| Un candidat faisable et finançable existe | `ADMIT` |

`ABSTAIN` est le repli par défaut : GOV-AR préfère s'abstenir plutôt que d'engager de l'argent
sur une preuve qu'il ne peut pas vérifier. Un problème de fraîcheur des politiques donne
toujours `REJECT`, jamais `ABSTAIN` ; un problème de budget donne toujours `QUEUE`.

**Résolution de l'identité et des candidats** : le service authentifie le pod appelant, résout
son `AIWorkloadBinding`, récupère l'`AIBudgetPolicy`/`AIRoutingPolicy` référencées, puis
construit un candidat par couple `AIModel`/`AIProvider` du namespace. Un candidat est écarté à
la première violation parmi : fournisseur introuvable, cible équipe/application non
satisfaite, modèle/fournisseur pas prêt, modèle non déclaré routable, sensibilité/zone non
couverte, qualité observée périmée (> 24h), prix absent ou périmé (> 24h).

**Méthodes de plafonnement du coût** (configurées sur l'`AIRoutingPolicy`) : plafond fourni par
le fournisseur, moyenne observée, marge fixe, quantile fixe, quantile calibré statistiquement,
ou cohorte figée. Pour les deux méthodes calibrées, la fraîcheur et la validité de la
calibration sont revérifiées à chaque décision (fenêtre de 24h, détection de dérive) — un
échec déclenche le repli défini plus haut, pas un blocage brutal.

</details>

<details>
<summary><strong>Webhooks d'approbation AIChangeRequest</strong> (<code>internal/webhook/changeapproval</code>)</summary>

- **À la création** : le webhook enregistre l'identité authentifiée du demandeur — impossible
  à falsifier côté client.
- **À la mise à jour** : une décision (`Approved`/`Rejected`) n'est acceptée que si son auteur
  diffère du demandeur d'origine et appartient au groupe d'approbateurs dédié
  (`aiops.imperium.io:gov-ar-approval-reviewers`), et si le scope d'approbation n'a pas expiré.
- Chaque décision est cryptographiquement liée à la demande d'origine (empreintes calculées
  côté serveur, jamais fournies par le client) et devient **immuable** une fois posée.

</details>

<details>
<summary><strong>Boucle de calibration</strong> (<code>internal/govarcalibration</code>, <code>gov-ar-calibration-producer</code>)</summary>

Un processus séparé, toutes les minutes par défaut : il construit un intervalle de couverture
statistique à partir des observations réelles de coût, vérifie qu'il a assez de données pour
être fiable (sinon échoue plutôt que d'extrapoler), détecte une dérive si la couverture réelle
s'écarte trop de la cible, et publie le résultat dans `AIRoutingPolicy.status` — en revérifiant
que la politique n'a pas changé entre-temps avant d'écrire.

</details>

## Dépannage

- **Tout le trafic est en `ABSTAIN`** : vérifiez d'abord que les 5 CRDs `ai-finops-operator`
  existent, puis qu'elles sont `Ready`. Si tout est `Ready` mais que ça reste `ABSTAIN`,
  regardez le `reason_code` renvoyé par `/v1/admit` — il indique précisément quel modèle ou
  quelle donnée de calibration manque.
- **Erreur technique brute au lieu d'une décision** : `ai-finops-operator` n'est probablement
  pas installé du tout.
- **Dashboard Grafana partiel** : en mode développement (sans PostgreSQL), les panels liés au
  registre durable restent vides — c'est normal dans ce mode.
- **Ne jamais** installer ce chart en même temps qu'un ancien déploiement qui réconcilierait
  aussi `AIChangeRequest`/`AIWorkloadBinding` sur le même cluster — les webhooks seraient
  enregistrés deux fois.

## Contribuer

Les contributions sont bienvenues : ouvrez une issue avant une PR conséquente, gardez
`go build ./...`, `go vet ./...` et `go test ./...` verts.

## License

[Apache License 2.0](LICENSE).
