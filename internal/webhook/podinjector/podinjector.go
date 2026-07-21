/*
Copyright 2026.

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
*/

// Package podinjector mirrors only the annotation-key/token-audience string
// contract that cmd/gov-ar-admission needs to validate against the pod
// annotations that the sidecar-injecting mutating webhook (owned by
// ai-finops-operator's internal/sidecarproxy and ai-confidential-operator's
// internal/webhook/podinjector) stamps onto workload pods.
//
// The upstream monolith's internal/webhook/podinjector package also contains
// a mutating admission Handler (pod sidecar injection) and a confidential.go
// ValidationHandler (ConfidentialInferencePolicy mutation), both of which
// pull in changeapproval/metrics/pkg-crypto dependencies gov-ar-admission
// never uses -- gov-ar-admission only ever reads these constants (see
// cmd/gov-ar-admission/main.go's token-audience check and trusted-annotation
// comparison). Duplicating the full package here would drag in unrelated
// injection/mutation logic that never runs in this binary, so only the
// constant contract is mirrored, per this project's "duplicate exactly what
// is needed" convention (see e.g. status.go / govar_calibration_status_publisher.go
// being trimmed per-repo to their own callers' usage).
//
// Keep this const block byte-identical to the same-named consts in
// ai-finops-operator's internal/sidecarproxy and
// ai-confidential-operator's internal/webhook/podinjector: all three
// operators must agree on the wire-level annotation keys and token audience
// for the header-proxy/GOV-AR-admission handshake to work across operators.
package podinjector

const (
	ApplicationKey       = "aiops.imperium.io/application"
	GOVARTenantKey       = "aiops.imperium.io/govar-tenant"
	GOVARBudgetPolicyKey = "aiops.imperium.io/govar-budget-policy"
	GOVARRoutingKey      = "aiops.imperium.io/govar-routing-policy"
	GOVARZonesKey        = "aiops.imperium.io/govar-allowed-zones"
	GOVARSensitiveKey    = "aiops.imperium.io/govar-sensitive-data"
	GOVARTokenAudience   = "gov-ar-admission"
)
