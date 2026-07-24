#!/usr/bin/env bash
# One-command kind deployment of the ai-govar-operator with all its
# dependencies: kind cluster, Prometheus + Grafana, the operator chart
# (manager + fail-closed change-approval webhooks), the GOV-AR admission
# service in explicit development in-memory mode, demo test applications
# (catalog + workload bindings), and the governed-admission dashboard.
#
# Usage:  ./up.sh            # full stack
#         SKIP_MONITORING=1 ./up.sh   # operator + test apps only
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

require kind
require kubectl
require helm
require docker
require openssl

# 1. Cluster ------------------------------------------------------------------
if kind get clusters 2>/dev/null | grep -qx "${CLUSTER_NAME}"; then
  log "kind cluster '${CLUSTER_NAME}' already exists; reusing it."
else
  log "creating kind cluster '${CLUSTER_NAME}'..."
  kind create cluster --name "${CLUSTER_NAME}"
fi
kind export kubeconfig --name "${CLUSTER_NAME}"

# 2. Images ---------------------------------------------------------------------
log "building manager image ${IMAGE_NAME}:${IMAGE_TAG}..."
docker build -f "${DOCKERFILE}" -t "${IMAGE_NAME}:${IMAGE_TAG}" "${REPO_ROOT}"
kind load docker-image "${IMAGE_NAME}:${IMAGE_TAG}" --name "${CLUSTER_NAME}"

# The kind demo builds gov-ar-admission from the local source tree rather than
# pulling the published tag. The published 0.5.12-article3 image predates the
# /readyz nil-guard for devInMemory mode (server.workers is nil without
# PostgreSQL) and crash-loops the readiness probe. Building from source ships
# the fix; production still consumes the immutable published digest.
ADMISSION_LOCAL_IMAGE="gov-ar-admission"
ADMISSION_TAG="dev"
log "building the gov-ar-admission image ${ADMISSION_LOCAL_IMAGE}:${ADMISSION_TAG} from source..."
docker build -f "${ADMISSION_DOCKERFILE}" -t "${ADMISSION_LOCAL_IMAGE}:${ADMISSION_TAG}" "${REPO_ROOT}"
kind load docker-image "${ADMISSION_LOCAL_IMAGE}:${ADMISSION_TAG}" --name "${CLUSTER_NAME}"
# softwareSHA256 is inert in devInMemory (only read on the PostgreSQL path); the
# image id keeps a stable, well-formed value for the attestation env var.
ADMISSION_SOFTWARE_SHA="$(docker inspect --format '{{.Id}}' "${ADMISSION_LOCAL_IMAGE}:${ADMISSION_TAG}" | cut -d: -f2)"
log "admission image built from source: ${ADMISSION_LOCAL_IMAGE}:${ADMISSION_TAG}"

log "building console image console-api:${IMAGE_TAG}..."
docker build -f "${REPO_ROOT}/Dockerfile.console-api" -t "console-api:${IMAGE_TAG}" "${REPO_ROOT}"
kind load docker-image "console-api:${IMAGE_TAG}" --name "${CLUSTER_NAME}"

# 3. Monitoring ------------------------------------------------------------------
if [ -z "${SKIP_MONITORING:-}" ]; then
  log "installing kube-prometheus-stack in namespace ${MONITORING_NAMESPACE}..."
  helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null 2>&1 || true
  helm repo update prometheus-community >/dev/null
  helm upgrade --install monitoring prometheus-community/kube-prometheus-stack \
    --namespace "${MONITORING_NAMESPACE}" --create-namespace \
    --set grafana.sidecar.dashboards.enabled=true \
    --set grafana.sidecar.dashboards.searchNamespace=ALL \
    --set grafana.adminPassword=admin \
    --wait --timeout 10m
  SM_ARGS=(--set metrics.serviceMonitor.enabled=true --set metrics.serviceMonitor.labels.release=monitoring)
else
  warn "SKIP_MONITORING set — Prometheus/Grafana not installed."
  SM_ARGS=()
fi

# 4. Identity secret (server-only master for the ext_proc loopback) ---------------
kubectl create namespace "${NAMESPACE}" --dry-run=client -o yaml | kubectl apply -f -
if ! kubectl -n "${NAMESPACE}" get secret govar-identity-master >/dev/null 2>&1; then
  log "creating the GOV-AR identity master secret..."
  kubectl -n "${NAMESPACE}" create secret generic govar-identity-master \
    --from-literal=GOVAR_IDENTITY_MASTER_SECRET="$(openssl rand -hex 32)"
fi

# 5. Operator chart -----------------------------------------------------------------
# devInMemory is the EXPLICIT development mode: single replica, no PostgreSQL.
# Production requires govArAdmission.postgres.enabled=true and an OTLP endpoint.
# image.digest is cleared here: `kind load` does not preserve registry manifest
# digests, so a by-digest reference cannot be satisfied by the image loaded on
# the node. The kind demo pins by tag instead; softwareSHA256 stays enforced.
# Production keeps the immutable digest from values.yaml.
log "installing ai-govar-operator chart (release ${HELM_RELEASE})..."
helm upgrade --install "${HELM_RELEASE}" "${CHART_DIR}" \
  --namespace "${NAMESPACE}" \
  --set image.repository="${IMAGE_NAME}" \
  --set image.tag="${IMAGE_TAG}" \
  --set image.pullPolicy=Never \
  --set govArAdmission.enabled=true \
  --set govArAdmission.devInMemory=true \
  --set govArAdmission.image.repository="${ADMISSION_LOCAL_IMAGE}" \
  --set govArAdmission.image.tag="${ADMISSION_TAG}" \
  --set govArAdmission.image.digest="" \
  --set govArAdmission.image.pullPolicy=Never \
  --set govArAdmission.softwareSHA256="${ADMISSION_SOFTWARE_SHA}" \
  --set govArAdmission.identity.masterExistingSecret=govar-identity-master \
  --set console.image.repository=console-api \
  --set console.image.tag="${IMAGE_TAG}" \
  --set console.image.pullPolicy=Never \
  "${SM_ARGS[@]}" \
  --wait --timeout 5m

# 5b. FinOps operator (external prerequisite, required for admission to reach
# a decision) -----------------------------------------------------------------
# GOV-AR refuses a workload whose AIBudgetPolicy is not reconciled Ready, whose
# provider has no normalized pricing snapshot, or whose model carries no fresh
# quality observation. All three are produced by ai-finops-operator's
# controllers: the GOV-AR manager itself owns AIWorkloadBinding only, and this
# repo's copies of AIBudgetPolicy/AIRoutingPolicy/AIModel/AIProvider/
# AIChangeRequest are read-only mirrors (see config/crd/README.md), never
# installed by this chart. Without ai-finops-operator actually running, every
# admission request is a correct but permanent ABSTAIN.
#
# ai-finops-operator is a SEPARATE standalone repo, not part of this module.
# This script assumes it is checked out as a sibling directory (see
# FINOPS_REPO_DIR in common.sh) and builds/installs it from there as an
# external prerequisite for this kind demo only -- production clusters should
# install ai-finops-operator through its own release process instead.
if [ ! -d "${FINOPS_REPO_DIR}" ]; then
  die "ai-finops-operator checkout not found at '${FINOPS_REPO_DIR}'. GOV-AR admission has a hard runtime dependency on ai-finops-operator's CRDs/controllers (AIBudgetPolicy, AIRoutingPolicy, AIModel, AIProvider, AIQualityGate) -- clone/build ai-finops-operator as a sibling directory, or set FINOPS_REPO_DIR to point at your checkout."
fi
FINOPS_CHART="${FINOPS_REPO_DIR}/charts/ai-finops-operator"
FINOPS_IMAGE="${FINOPS_IMAGE:-finops-operator}"
log "building and loading the FinOps manager image (catalog controllers) from ${FINOPS_REPO_DIR}..."
docker build -f "${FINOPS_REPO_DIR}/Dockerfile" -t "${FINOPS_IMAGE}:${IMAGE_TAG}" "${FINOPS_REPO_DIR}"
kind load docker-image "${FINOPS_IMAGE}:${IMAGE_TAG}" --name "${CLUSTER_NAME}"
log "installing the FinOps operator so the catalog CRDs get reconciled..."
# console.enabled=false here: this script doesn't build/load
# ai-finops-operator's own console-api image, so leaving its console at the
# chart's default (enabled) would strand a pod in ImagePullBackOff. FinOps's
# own console is exercised by ai-finops-operator's own kind demo instead.
helm upgrade --install finops "${FINOPS_CHART}" \
  --namespace finops-system --create-namespace \
  --set image.repository="${FINOPS_IMAGE}" \
  --set image.tag="${IMAGE_TAG}" \
  --set image.pullPolicy=Never \
  --set console.enabled=false \
  --wait --timeout 5m

# 6. Test applications ------------------------------------------------------------
log "applying test applications in namespace ${DEMO_NAMESPACE}..."
kubectl create namespace "${DEMO_NAMESPACE}" --dry-run=client -o yaml | kubectl apply -f -
kubectl -n "${DEMO_NAMESPACE}" apply -f "${HERE}/test-apps/"

# Pricing evidence is rejected when observed more than 24h ago, so the checked-in
# timestamp is refreshed at apply time rather than going stale in git.
log "stamping the provider pricing observation..."
kubectl -n "${DEMO_NAMESPACE}" patch aiprovider azure-eu --type=merge \
  -p "{\"spec\":{\"pricing\":{\"observedAt\":\"$(date -u +%Y-%m-%dT%H:%M:%SZ)\"}}}"

# 7. Grafana dashboard ---------------------------------------------------------------
if [ -z "${SKIP_MONITORING:-}" ]; then
  log "importing the GOV-AR Grafana dashboard..."
  kubectl -n "${MONITORING_NAMESPACE}" create configmap govar-overview-dashboard \
    --from-file=govar-overview.json="${HERE}/dashboards/govar-overview.json" \
    --dry-run=client -o yaml | kubectl apply -f -
  kubectl -n "${MONITORING_NAMESPACE}" label configmap govar-overview-dashboard \
    grafana_dashboard="1" --overwrite
fi

# 8. Smoke test -----------------------------------------------------------------------
log "running the admission smoke test..."
sleep 5
kubectl -n "${DEMO_NAMESPACE}" wait --for=condition=complete --timeout=120s job/govar-smoke-test \
  && log "smoke test PASSED" \
  || warn "smoke test did not complete; inspect: kubectl -n ${DEMO_NAMESPACE} logs job/govar-smoke-test"

# 9. Summary ----------------------------------------------------------------------------
kubectl -n "${DEMO_NAMESPACE}" get aiwb 2>/dev/null || true

cat <<SUMMARY

============================================================
 ai-govar-operator is up on kind cluster '${CLUSTER_NAME}'.

 Installed: manager (AIWorkloadBinding + fail-closed AIChangeRequest
 approval webhooks) + gov-ar-admission service in EXPLICIT development
 in-memory mode (single replica, no PostgreSQL).

 Verify:
   kubectl -n ${NAMESPACE} get deploy
   kubectl -n ${DEMO_NAMESPACE} get aiwb
   kubectl -n ${DEMO_NAMESPACE} logs job/govar-smoke-test

 Console (graphical UI, running IN the cluster next to the operator —
 manages AIWorkloadBinding only, see the README):
   kubectl -n ${NAMESPACE} port-forward svc/${HELM_RELEASE}-ai-govar-operator-console 8090:8090
   -> http://localhost:8090

 Grafana (admin / admin):
   kubectl -n ${MONITORING_NAMESPACE} port-forward svc/monitoring-grafana 3000:80
   -> http://localhost:3000  (dashboard: "AI GOV-AR Operator — Governed Admission")

 Production notes:
   - PostgreSQL ledger: --set govArAdmission.postgres.enabled=true
     --set govArAdmission.postgres.existingSecret=<secret with DATABASE_URL>
   - OTLP tracing: --set govArAdmission.tracing.enabled=true
     --set govArAdmission.tracing.endpoint=http://otel-collector:4318
   - Envoy ext_proc integration: --set govArAdmission.extProc.envoyExample.enabled=true

 Tear down:  ./down.sh
============================================================
SUMMARY
