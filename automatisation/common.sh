#!/usr/bin/env bash
# Shared configuration for the ai-govar-operator kind automation.
set -euo pipefail

CLUSTER_NAME="${CLUSTER_NAME:-govar-operator}"
NAMESPACE="${NAMESPACE:-govar-system}"
DEMO_NAMESPACE="${DEMO_NAMESPACE:-govar-demo}"
MONITORING_NAMESPACE="${MONITORING_NAMESPACE:-monitoring}"
IMAGE_NAME="${IMAGE_NAME:-govar-operator}"
IMAGE_TAG="${IMAGE_TAG:-dev}"
HELM_RELEASE="${HELM_RELEASE:-govar}"
# Published admission image (fail-closed digest pinning is kept even in dev).
ADMISSION_IMAGE="ghcr.io/ihsenalaya/ai-govar-operator/gov-ar-admission"

# This repo IS the operator (no operateur/ monolith subdir): automatisation/
# sits directly under the repo root, so one level up is the repo root itself.
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${HERE}/.." && pwd)"
CHART_DIR="${HERE}/../charts/ai-govar-operator"
DOCKERFILE="${REPO_ROOT}/Dockerfile"
ADMISSION_DOCKERFILE="${REPO_ROOT}/Dockerfile.gov-ar-admission"
CALIBRATION_DOCKERFILE="${REPO_ROOT}/Dockerfile.gov-ar-calibration-producer"

# External prerequisite: gov-ar-admission cannot reach ADMIT on anything
# without ai-finops-operator's CRDs and controllers (AIBudgetPolicy,
# AIRoutingPolicy, AIModel, AIProvider, AIQualityGate) already installed and
# reconciling on the cluster -- it owns none of the catalog/policy data GOV-AR
# reads (see config/crd/README.md and the README's "Prerequisite" section).
# ai-finops-operator is a SEPARATE standalone repo/module, not part of this
# one. Default assumes it is checked out as a sibling directory; override
# FINOPS_REPO_DIR if your checkout lives elsewhere.
FINOPS_REPO_DIR="${FINOPS_REPO_DIR:-${REPO_ROOT}/../ai-finops-operator}"

log()  { printf '\033[36m[govar-kind]\033[0m %s\n' "$*"; }
warn() { printf '\033[33m[govar-kind] WARN:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[31m[govar-kind] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }

require() {
  command -v "$1" >/dev/null 2>&1 || die "'$1' is required but not installed"
}
