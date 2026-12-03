# Open Targets nextgen deployment

This the repo for managing the deployment of the Open Targets Platform and PPP to three kubernetes environments:
- local (minikube)
- dev (GKE)
- production (GKE)

There is a Makefile for most operations such as creating the kubernetes clusters. 
Deployments are managed by ArgoCD. 

## Repository layout

- `helm/` — Helm charts: `platform` (the Open Targets Platform workloads), `router` (the
  edge nginx router), `argocd`, and `observability`.
- `profiles/` — per-environment values files. `devcluster`, `production` and `local`.
- `argocd/` — ArgoCD `Application` and `ApplicationSet` resources.
- `terraform/` — GKE clusters, node pools, IAM and GCS buckets.
- `docs/` — documentation.

## Observability

The observability stack (Prometheus, Grafana, Loki, Alloy) is documented in
[docs/observability/](docs/observability/):
[reference](docs/observability/README.md),
[known gaps](docs/observability/README_handover.md#priority-questions-and-known-gaps),
[runbook](docs/observability/runbook.md).

# AI starts here

Start with the [observability handover checklist](docs/observability/README_handover.md)
if you are taking over ownership. It lists the questions to resolve with the outgoing
owner and a practical walkthrough to do together.

- [Observability README](docs/observability/README.md#ai-starts-here): beginner's overview, architecture,
  metrics and logs, dashboards, alerts, storage, configuration, and known limitations.
- [Operational runbook](docs/observability/runbook.md#ai-starts-here): copyable commands for access,
  health checks, queries, deployment, rollback, troubleshooting, Slack token rotation,
  GeoIP updates, and infrastructure changes.

The stack runs in `devcluster` and `production`; there is no local deployment.
Both observability ArgoCD Applications track `main` and require **manual sync** in
the checked-in configuration. A merge alone does not deploy them. For first access,
follow [connect to a cluster](docs/observability/runbook.md#connect-to-a-cluster), then
run `make port-forward-grafana` and open <http://localhost:3000>.

Release process: https://opentargets.org/technical-knowledge-base/platform/release-process/

## Copyright

Copyright 2014-2024 EMBL - European Bioinformatics Institute, Genentech, GSK,
MSD, Pfizer, Sanofi and Wellcome Sanger Institute

This software was developed as part of the Open Targets project. For more
information please see: http://www.opentargets.org

Licensed under the Apache License, Version 2.0 (the "License"); you may not use
this file except in compliance with the License. You may obtain a copy of the
License at

http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
