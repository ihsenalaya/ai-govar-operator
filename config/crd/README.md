# config/crd

This module's CRD YAML comes from two different sources and is reconciled by
`make manifests` (see the `manifests` target in the root `Makefile`):

- **Generated (owned):** `bases/aiops.imperium.io_aiworkloadbindings.yaml` is produced
  by controller-gen from `api/v1alpha1/aiworkloadbinding_types.go`. ai-govar-operator
  owns, reconciles, and installs this CRD; it is the only CRD listed in
  `config/crd/kustomization.yaml` (the file kustomize/helm actually deploy).
  (`GOVARRouteSnapshot` has no CRD of its own: it is never fetched directly via
  `client.Get`, only embedded as a plain struct field inside other statuses.)

- **Hand-copied (read-only mirrors):** `mirrors/aiops.imperium.io_aibudgetpolicies.yaml`,
  `mirrors/aiops.imperium.io_airoutingpolicies.yaml`, `mirrors/aiops.imperium.io_aimodels.yaml`,
  `mirrors/aiops.imperium.io_aiproviders.yaml`, and `mirrors/aiops.imperium.io_aichangerequests.yaml`
  are copied verbatim from
  `ai-govar-operator/operators/ai-govar-operator/chart/ai-govar-operator/crds/`
  (equivalently, `ai-govar-operator/operateur/config/crd/bases/`) and are the
  single source of truth for these five CRDs' schema in this repo. **`mirrors/` is
  never written to by controller-gen and must only ever be updated by hand**, to track
  ai-finops-operator's real, authoritative schema for these types.

  Their corresponding Go types in `api/v1alpha1/` are otherwise byte-identical copies
  of ai-finops-operator's own type definitions -- same struct names, JSON tags and
  `+kubebuilder:*` markers, root/resource/subresource markers included. That is a
  deliberate simplification: controller-gen's `crd` generator decides what needs a
  CustomResourceDefinition purely by checking whether a type embeds
  `metav1.TypeMeta` + `metav1.ObjectMeta` (see `FindKubeKinds` in
  `sigs.k8s.io/controller-tools/pkg/crd/gen.go`) -- it does **not** consult the
  `+kubebuilder:object:root` marker at all (only the separate `object`/deepcopy
  generator does, to decide whether to also emit `DeepCopyObject()`). So stripping
  markers from these 5 mirror types would not have stopped `make manifests` from
  regenerating a CRD for them anyway; keeping the markers is simpler and lets
  controller-gen keep generating normal `DeepCopy()`/`DeepCopyInto()`/`DeepCopyObject()`
  for them exactly like it does for AIWorkloadBinding, with no hand-written
  `runtime.Object` glue needed.

  Instead, the `manifests` Makefile target generates into `bases/` as normal (which
  necessarily also (re)generates a same-named CRD for these 5 types, derived only from
  this module's own copy of their Go struct definitions) and then immediately
  overwrites those 5 files in `bases/` with the authoritative copies from `mirrors/`.
  The net effect after `make manifests` finishes is: `bases/` always holds
  ai-finops-operator's real schema for the 5 mirrors, never this module's local
  regeneration of them, and the intermediate regenerated version never survives on
  disk. This is what `internal/controller/suite_test.go`'s envtest
  (`CRDDirectoryPaths: [".../config/crd/bases"]`) actually installs, so tests exercise
  the real on-cluster schema (e.g. `AIRoutingPolicy`'s `status.govar.calibration.*`
  fields) rather than an approximation.

  ai-finops-operator's own chart remains the sole installer of these 5 CRDs on a real
  cluster; `config/crd/kustomization.yaml` (used by `config/default` for
  `make install`/`make deploy`) deliberately lists only the owned `aiworkloadbindings`
  CRD.
