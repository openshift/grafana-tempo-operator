# AGENTS.md

This file provides guidance to AI assistants when working with code in this repository.

## Project Overview

The Tempo Operator is a Kubernetes operator for managing [Grafana Tempo](https://github.com/grafana/tempo), a distributed tracing backend, on Kubernetes and OpenShift.

**Custom Resources** (`api/tempo/v1alpha1`):
- `TempoStack`: microservices deployment, one workload per component (see below).
- `TempoMonolithic`: single-pod deployment (`internal/manifests/monolithic`).

Operator configuration types live in `api/config/v1alpha1`; operator logic in `internal/`.

**TempoStack components** (manifests in `internal/manifests/<component>/`):
- **Gateway** (optional): authentication, authorization and multi-tenancy in front of the distributor and query-frontend.
- **Distributor**: receives traces and forwards them to the ingesters.
- **Ingester** (StatefulSet): batches traces into blocks and writes them to object storage.
- **Query-frontend**: splits queries and distributes them to the queriers. Jaeger UI runs in the same pod.
- **Querier**: reads traces from the ingesters and object storage.
- **Compactor**: compacts and deduplicates blocks in object storage.
- **Metrics-generator** (optional): derives metrics from ingested spans.

Write path: gateway → distributor → ingester → storage. Read path: gateway → query-frontend → querier → ingester and storage.

## Changelog

Every PR that affects user-facing behavior must include a changelog entry. Create a new YAML file in the `.chloggen/` directory, using `.chloggen/TEMPLATE.yaml` as the template. Name the file after the change (e.g. `fix-query-timeout.yaml`). Do **not** edit `CHANGELOG.md` directly; it is generated from `.chloggen/` entries at release time.

## Development Commands

```bash
make build              # Build operator binary
make lint               # Run golangci-lint
make fmt                # Format Go code
make reset              # Regenerate all generated files (code, manifests, bundle, API docs)
```

After changing anything under `api/` or `config/`, run `make reset` and commit the result. CI fails if generated files are out of date.

### Development Deployment
Use the `/deploy` skill, or invoke the script directly:
```bash
hack/deploy-tempo-operator.sh
```

### Testing

Unit tests use testify; the controller, webhook and gateway handler suites use Ginkgo with envtest.

```bash
make test                                     # All unit tests (sets up envtest)
go test ./internal/manifests/... -run TestX   # Single test (packages without envtest)
```

E2E tests use [Chainsaw](https://github.com/kyverno/chainsaw). See `tests/CLAUDE.md` for details.

```bash
make e2e                                      # Kubernetes and OpenShift
make e2e TEST_DIR=./tests/e2e/reconcile       # Single test
make e2e-upgrade                              # Upgrade tests
make e2e-openshift                            # OpenShift only; may take up to 30 minutes, adjust the command timeout
```

To keep test resources for debugging, run chainsaw directly with `--skip-delete` (`bin/chainsaw-<version> test --test-dir <dir> --skip-delete`).

## Technical Details

- **Versions:** component versions are set in the Makefile (`TEMPO_VERSION`, `JAEGER_QUERY_VERSION`, `TEMPO_GATEWAY_VERSION`, ...).
- **Images:** all operand images are configurable via `RELATED_IMAGE_*` environment variables on the manager deployment (`config/manager/manager.yaml`).
- **Webhooks:** enabled when deployed via manifests; disabled in `make run`.
- **Bundle variants:** `BUNDLE_VARIANT=community` (default, Kubernetes) or `openshift`, matching `config/overlays/`.
- **Dependencies:** cert-manager provides webhook certificates when deploying via `make deploy` (not needed for OLM installs).
