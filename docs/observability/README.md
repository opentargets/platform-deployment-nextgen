# Observability stack

Reference documentation for the Open Targets observability stack: what runs, how data
flows through it, and where to change things.

- **[runbook.md](runbook.md)** — deployment commands, diagnostics, and a symptom-to-cause
  triage table.

The stack is deployed by ArgoCD from `helm/observability/`. The shared configuration lives in
`helm/observability/values.yaml`; every value that differs per environment lives in
`profiles/<environment>/observability.yaml`.

## Components at a glance

The observability chart (`helm/observability/`) depends on four upstream charts. Each is
pinned to an exact version in `helm/observability/Chart.yaml` and resolved through
`Chart.lock`.

| Chart        | Version | Repository                                           | Provides                                                                           |
| ------------ | ------- | ---------------------------------------------------- | ---------------------------------------------------------------------------------- |
| `prometheus` | 27.39.0 | `https://prometheus-community.github.io/helm-charts` | Prometheus server, node-exporter, pushgateway, kube-state-metrics                  |
| `grafana`    | 10.5.15 | `https://grafana.github.io/helm-charts`              | Grafana, with the dashboard and datasource sidecars                                |
| `loki`       | 7.0.0   | `https://grafana.github.io/helm-charts`              | Loki in single-binary mode, the nginx gateway, the canary and the memcached caches |
| `alloy`      | 1.8.0   | `https://grafana.github.io/helm-charts`              | Alloy, which collects and enriches logs                                            |

Prometheus and Loki each run a single replica. Their PVCs are `30Gi` and `12Gi` on the
`hyperdisk-balanced` storage class respectively. Loki's data is stored in buckets instead of the PVC.

## Architecture

### Metrics

```mermaid
flowchart LR
    API[platform api<br/>:8080] -->|prometheus.io/scrape| PROM[Prometheus server<br/>observability-prometheus-server]
    CH[ClickHouse<br/>:9363] -->|prometheus.io/scrape| PROM
    OS[OpenSearch<br/>:9600] -->|prometheus.io/scrape| PROM
    KSM[kube-state-metrics] --> PROM
    NE[node-exporter] --> PROM
    APISRV[kube-apiserver<br/>/metrics] --> PROM
    CAD[cadvisor] --> PROM
    PROM --> GRAF[Grafana]
    PROM --> PROMQL[PromQL queries]
```

Prometheus scrapes annotated Services and pods directly via `kubernetes_sd_configs`. For the Platform resources discovery is driven by `prometheus.io/scrape` annotations
on the Services in `helm/platform/templates/services.yaml`.

### Logs

```mermaid
flowchart LR
    POD[container stdout/stderr<br/>/var/log/pods/*/...] --> ALLOY[Alloy DaemonSet<br/>observability-alloy]
    SYSLOG["/var/log/syslog"] --> ALLOY
    ALLOY -->|loki.write| GW[nginx gateway<br/>observability-loki-gateway:80]
    GW -->|/loki/api/v1/push| LOKI[Loki single-binary<br/>observability-loki:3100]
    LOKI --> GCS["GCS bucket<br/>*-loki-gcp-chunks"]
    LOKI --> GRAF[Grafana]
    GEOIP["geoip.mmdb<br/>gs://open-targets-ops/observability"] --> ALLOY
```

Alloy runs as a DaemonSet on every non-staging node and tails both the node's `/var/log/syslog`
and the container log files of every pod on that node. It writes to the Loki **gateway** (an nginx
reverse proxy), not to Loki directly — the gateway terminates the HTTP path and forwards to the
single-binary Loki pod.

The data uses the `geoip.mmdb` database to enrich the logs with locations based on IP addresses.

## Deployment and placement

Every observability component runs on the dedicated `ops` GKE node pool.

Defined in `terraform/main.tf:162-220`:

- Node pool name: `${var.global_prefix}-ops`
- Node label: `pool: ops`
- Taint: `workload=ops:NO_SCHEDULE`

Components that must run on that pool set a required node affinity on `pool In [ops]` and a
toleration for `workload=ops:NoSchedule`. Alloy and node-exporter instead use `pool NotIn
[staging]`, so they run everywhere except the staging pool — they need per-node coverage, and
the staging pool runs no platform workloads.

The `ops` pool starts with a single node and autoscales between `var.ops_min_node_count` and
`var.ops_max_node_count`. Those variables have no default in `terraform/variables.tf:81-89`, so
the pool size is supplied in the `devculster` and `production` profiles.

## Delivery model

Two ArgoCD `Application` resources manage the stack:

| Application     | File                                   | Cluster                            | Values file                               |
| --------------- | -------------------------------------- | ---------------------------------- | ----------------------------------------- |
| `observability` | `argocd/devcluster-observability.yaml` | devcluster (`open-targets-eu-dev`) | `/profiles/devcluster/observability.yaml` |
| `observability` | `argocd/production-observability.yaml` | production (`open-targets-prod`)   | `/profiles/production/observability.yaml` |

Both point at `path: helm/observability` with `targetRevision: main`. Neither defines a
`syncPolicy` block, so both inherit ArgoCD's default of automated sync with pruning and
self-healing. A merge to `main` is therefore applied to the cluster without an explicit
`argocd app sync`.

## Metrics pipeline

### Scrape jobs

Configured under `prometheus.serverFiles.prometheus.yml.scrape_configs`. The base file
`helm/observability/values.yaml` defines all ten jobs; the profile files do not redefine
the list, because Helm replaces lists wholesale rather than merging them element by element.

| Job                                 | What it scrapes                                              |
| ----------------------------------- | ------------------------------------------------------------ |
| `prometheus`                        | Prometheus itself                                            |
| `kubernetes-apiservers`             | The kube-apiserver `/metrics` endpoint                       |
| `kubernetes-nodes`                  | node-exporter on each node                                   |
| `kubernetes-nodes-cadvisor`         | The kubelet's cadvisor endpoint on each node                 |
| `kubernetes-service-endpoints`      | Every annotated Service endpoint, at a short interval        |
| `kubernetes-service-endpoints-slow` | The same endpoints, at a longer interval                     |
| `prometheus-pushgateway`            | The pushgateway                                              |
| `kubernetes-services`               | HTTP probes of annotated Services via `blackbox-exporter`    |
| `kubernetes-pods`                   | Every annotated pod, at a short interval                     |
| `kubernetes-pods-slow`              | The same pods, at a longer interval                          |
| `opensearch`                        | OpenSearch's `/_prometheus/metrics` endpoint                 |

The `-slow` variants exist to reduce scrape volume: the fast jobs sample frequently for
short-lived workloads, the slow jobs provide a lower-resolution history for the same targets.

### Relabel logic

The `kubernetes-service-endpoints` and `kubernetes-pods` jobs carry the logic that determines
which series exist. This is not obvious from reading the YAML alone, so it is worth stating
plainly:

- **Staging is excluded.** A `drop` rule matches `.*staging.*` against the service, pod and
  node names, so staging workloads never enter production's metrics. The same exclusion
  appears as a `metric_relabel_configs` drop on `^staging$` for the `environment` label.
- **PPP is excluded from the platform metrics.** The `opensearch` and ClickHouse endpoints
  drop the partner-platform traffic.
- **`node_environment` is derived from the GKE node name.** The relabel rules extract
  `production`, `staging` or `ops` from the node name and attach it as the
  `node_environment` label. Most dashboard queries filter on
  `node_environment="production"`, because the cluster also hosts staging nodes.
- **`honor_labels: true`** is set on the endpoint and pod jobs, so a target's own labels win
  over the labels Prometheus would otherwise attach.

## Logs pipeline

### Alloy

Alloy's configuration lives inline in the `alloy.alloy.configMap.content` key of the values
files. It defines two independent pipelines that both terminate at `loki.write "default"`.

**`node_logs`** reads `/var/log/syslog` and tags it with `log_source = "node_logs"`.

**`pod_logs`** uses `discovery.kubernetes` with `role = "pod"`, scoped to pods on the local
node (`spec.nodeName = $HOSTNAME`), then relabels the discovered targets into log labels. The
`__path__` is derived from the pod UID and container name to reach
`/var/log/pods/*<uid>/*.log`.

Both pipelines apply `stage.drop` rules that exclude infrastructure containers — Loki,
manager, Grafana, Alloy, konnectivity-agent, GKE metadata server, Calico, prom-to-sd,
recorder, secrets-store, dnsmasq and others — plus a rule dropping the `observability/loki`
job so Loki does not ingest its own logs.

Pod logs additionally pass through:

- `stage.json`, extracting `client_ip` from the JSON log body
- `stage.geoip`, resolving `client_ip` to a country using the GeoIP database
- `stage.structured_metadata`, attaching the resolved GeoIP fields

The geolocation information is passed as structured metadata in order to avoid un necessary increases in the cardinality of the logs.

### GeoIP database

An init container (`geoip-init`) downloads the MaxMind database from
`gs://open-targets-ops/observability/geoip.mmdb` into `/geoip`. It uses the `gcloud-sdk`
image and retries up to five times. The file is mounted into the Alloy container via
`alloy.mounts.extra`.

This database is generated using the tool [platform-deployment-ipdb-transformer](https://github.com/opentargets/platform-deployment-ipdb-transformer). This tool is being runned manually using github actions, in the future it could be automatically runned every week or so.

## Loki storage

| Setting            | Value                                                       |
| ------------------ | ----------------------------------------------------------- |
| Schema             | TSDB, `v13`                                                 |
| Object store       | GCS                                                         |
| Index prefix       | `loki_index_`                                               |
| Index period       | `24h`                                                       |
| Schema start date  | `2024-04-01`                                                |
| Chunks bucket      | `devcluster-loki-gcp-chunks` / `production-loki-gcp-chunks` |
| Ruler bucket       | `devcluster-loki-gcp-ruler` / `production-loki-gcp-ruler`   |
| Replication factor | `1`                                                         |

The buckets are created in Terraform (`terraform/main.tf:437-473`) with a 30-day lifecycle
delete rule, and are exposed as outputs in `terraform/outputs.tf:2-13`.

Loki accesses GCS through Workload Identity rather than static keys. The `loki-sa` service
account is annotated with the GKE service account for the environment
(`profiles/production/observability.yaml`), and the IAM binding granting
`roles/storage.objectViewer` on the `open-targets-ops` bucket to the node service account
is defined in `terraform/security.tf:127-133`. That binding is applied only in the
production project (`count = var.project_id == "open-targets-prod" ? 1 : 0`).

## Dashboards

### OT Dash

The dashboard is defined in the file `helm/observability/dashboards/ot-dashboard.json`. The dashboard uid `dde21982-294c-47be-b5ee-032de07f75a6`.

It is provisioned by sidecar rather than by a Grafana provisioning file:

1. `helm/observability/templates/configmaps.yaml` creates a ConfigMap containing the
   dashboard JSON, labelled `grafana_dashboard: ot-dashboard`.
2. `helm/observability/templates/secrets.yaml` creates a Secret containing the datasource
   definitions, labelled `grafana_datasource: ot-dashboard`.
3. Grafana's dashboard and datasource sidecars watch for those labels and load the contents
   into the running instance.

Two datasources are defined:

| Name       | Type         | UID                    | URL                                                                 |
| ---------- | ------------ | ---------------------- | ------------------------------------------------------------------- |
| Prometheus | `prometheus` | `prometheusdatasource` | `http://observability-prometheus-server.observability.svc:80`       |
| Loki       | `loki`       | _(none)_               | `http://observability-loki-gateway.observability.svc.cluster.local` |

The Loki datasource sends `X-Scope-OrgID: default` on every request.

The grafana password can be obtained at any time by using:

``` bash
make get-password-grafana
```

### Panels

| Panel                    | Source     | Question it answers                                                  |
| ------------------------ | ---------- | -------------------------------------------------------------------- |
| Node status              | Prometheus | Which nodes are up?                                                  |
| CPU usage                | Prometheus | How loaded are the nodes?                                            |
| Memory usage             | Prometheus | How much memory is in use?                                           |
| Requests source          | Loki       | Map visualisation of where do API requests come from geographically? |
| Top 10 queries Increase  | Prometheus | Which GraphQL queries are most used?                                 |
| Log level API            | Loki       | How many API log lines at each level (Ex. ERROR, DEBUG,...)?         |
| Top 5 Countries          | Loki       | Which countries send the most API requests?                          |
| _Row: API_               |            |                                                                      |
| CPU load                 | Prometheus | How much CPU is the API consuming?                                   |
| GraphQL requests         | Prometheus | Request rate per instance                                            |
| DB requests              | Prometheus | Database query rate per database                                     |
| Cache hit per query name | Prometheus | Which queries miss the cache most?                                   |
| Cache hit rate           | Prometheus | Overall cache effectiveness                                          |
| _Row: k8s nodes_         |            |                                                                      |
| CPU usage                | Prometheus | Per-node CPU                                                         |
| Memory usage             | Prometheus | Per-node memory                                                      |
| Network activity         | Prometheus | Per-node receive/transmit rates                                      |
| Traffic drop             | Prometheus | Per-node dropped packets                                             |

The dashboard has no template variables, so there is no environment or cluster selector — it
always shows the cluster it is deployed in.

## Alerting

Grafana provisions the **OT Slack** contact point from
`grafana.alerting.contactpoints.yaml` in the shared values.

Both clusters read `projects/open-targets-eu-dev/secrets/slack-token/versions/latest`.
The GKE Secret Manager CSI driver mounts it at `/mnt/secrets/slack/slack_token` in
Grafana. The startup command reads that file into `slack_token` before invoking
Grafana's normal `/run.sh` entrypoint, so alerting provisioning can expand `$slack_token`.
No Slack token value is stored in Helm values or a chart-managed Kubernetes Secret.

The `grafana-sa` Kubernetes service account in namespace `observability` is granted
`roles/secretmanager.secretAccessor` on that single shared secret by
`google_secret_manager_secret_iam_member.grafana_slack_token` in `terraform/security.tf`.
Each environment's Terraform state grants its own cluster identity access, including
production's cross-project access to eu-dev.

See [Slack setup and token rotation](runbook.md#slack-setup-and-token-rotation) for rollout
order and verification.

## Environment differences

The shared configuration lives in `helm/observability/values.yaml` and is identical for both
environments. The profile files override only the following values.

| Setting                        | devcluster                                                    | production                                                  |
| ------------------------------ | ------------------------------------------------------------- | ----------------------------------------------------------- |
| Loki chunks bucket             | `devcluster-loki-gcp-chunks`                                  | `production-loki-gcp-chunks`                                |
| Loki ruler bucket              | `devcluster-loki-gcp-ruler`                                   | `production-loki-gcp-ruler`                                 |
| Workload Identity GSA          | `devcluster-node@open-targets-eu-dev.iam.gserviceaccount.com` | `production-node@open-targets-prod.iam.gserviceaccount.com` |
| `cluster` label (node logs)    | `dev_cluster`                                                 | `production`                                                |
| `cluster` label (pod logs)     | `devcluster`                                                  | `production`                                                |

The two `cluster` labels are set through `global.cluster` and `global.nodeLogsCluster` in the
profile, and are substituted into the Alloy configuration in the base file.

The `local` (minikube) environment has **no** observability deployment. There is no
`profiles/local/observability.yaml` and no ArgoCD Application for it.

## Editing the stack

1. Edit `helm/observability/values.yaml` if the change applies to **every** environment. Edit
   the **profile** file — `profiles/devcluster/observability.yaml` or
   `profiles/production/observability.yaml` — if it applies to one environment only.
2. Keep lists whole. Helm replaces a list instead of merging it element by element, so a
   profile that redefines `prometheus.serverFiles.prometheus.yml.scrape_configs` loses the
   shared list rather than adding to it. The same applies to `tolerations` and `affinity`.
3. Validate locally:
   ```bash
   helm lint helm/observability -f profiles/production/observability.yaml
   helm template observability helm/observability \
     -f profiles/production/observability.yaml --namespace observability
   ```
4. Commit and merge to `main`. ArgoCD syncs both environments automatically.

## Out of scope

This document covers the observability stack only. It does not cover Terraform provisioning of the GKE clusters, node pools and GCS buckets.

# AI starts here

The original text above is preserved
unchanged.

**Taking over today?** Start with the [handover checklist](README_handover.md). It contains
prioritised questions, a walkthrough and a place to record answers without secrets.

## Start here

1. [Connect to a cluster](runbook.md#connect-to-a-cluster) and [open the UIs](runbook.md#open-the-uis).
2. [Check health](runbook.md#daily-health-check), [find the live application](runbook.md#find-the-live-application), and query [metrics](runbook.md#metrics-checks-and-queries) and [logs](runbook.md#log-checks-and-queries).
3. [Verify alerts](runbook.md#alert-verification-and-response) and [investigate problems](runbook.md#troubleshooting).
4. [Change, validate and deploy](runbook.md#change-validate-and-deploy), or [roll back](runbook.md#rollback).
5. Maintain [Slack credentials](runbook.md#slack-setup-and-token-rotation), [GeoIP](runbook.md#geoip-database-refresh), and [capacity/storage](runbook.md#infrastructure-capacity-and-retention).

## Basic vocabulary

| Term | Meaning here |
| --- | --- |
| Metrics / PromQL | Numbers sampled over time, stored in Prometheus / the language for querying them. |
| Logs / LogQL | Individual messages collected by Alloy and stored in Loki / the language for querying them. |
| Dashboard / datasource | A Grafana page of charts and queries / the service supplying those results. |
| Alert / contact point | A query with a threshold and duration / the notification destination. Grafana evaluates our alerts. |
| Trace | A request's path across services. No distributed tracing pipeline or trace store is configured here. |
| Target / scrape | A metrics endpoint / Prometheus fetching it. `up=1` means a successful scrape, not a guarantee that user requests succeed. |
| Label / time series | A dimension such as namespace or pod / one metric with its particular labels. Unbounded label values increase memory and cost. |
| Namespace / context | A Kubernetes resource grouping / the cluster and credentials used by commands. |
| Deployment / StatefulSet / DaemonSet | Controllers for interchangeable pods / stable pods with storage / a pod on each eligible node. |
| PVC | PersistentVolumeClaim: a request for persistent disk. It is not a backup. |
| Helm / ArgoCD / Terraform | Renders Kubernetes resources / applies Git's desired resources / manages GCP infrastructure and IAM. |

## Environments

| Setting | Development | Production |
| --- | --- | --- |
| Profile and cluster name | `devcluster` | `production` |
| GCP project | `open-targets-eu-dev` | `open-targets-prod` |
| Zone | `europe-west1-c` | `europe-west1-d` |
| Namespace / ArgoCD Application | `observability` / `observability` | `observability` / `observability` |
| Application manifest | [devcluster](../../argocd/devcluster-observability.yaml) | [production](../../argocd/production-observability.yaml) |
| Values overlay | [devcluster](../../profiles/devcluster/observability.yaml) | [production](../../profiles/production/observability.yaml) |
| Loki chunks bucket | `devcluster-loki-gcp-chunks` | `production-loki-gcp-chunks` |
| Loki ruler bucket | `devcluster-loki-gcp-ruler` | `production-loki-gcp-ruler` |
| Loki / Alloy Google service account | `devcluster-node@open-targets-eu-dev.iam.gserviceaccount.com` | `production-node@open-targets-prod.iam.gserviceaccount.com` |
| Pod log `cluster` label | `devcluster` | `production` |

Each product uses **blue and green deployments**. A release can follow this sequence:

1. Green serves public traffic while the new version is deployed and checked on blue.
2. Traffic is switched to blue. The deployments keep their blue/green names.
3. A later release can deploy to green and switch traffic back to green.

The router's `prodColour` selects the default colour for the main public hostname. In the
configuration, `role=prod` identifies the selected ArgoCD Application and `role=staging`
identifies the other colour; `stagingEnabled` controls whether the other colour runs.
These are configuration names for changing roles, not additional application deployments
named “prod” and “staging”. Router proxies and hostnames still use those suffixes.
`stagingEnabled: false` pauses the other colour's workloads when applied; the Application
and router resources can remain present. Before deploying/checking that colour, verify it
is enabled and running. It need not be idle: release-specific hostnames can serve it,
and the main API hostname's `/api/v4` path can stay on the legacy API colour while the
default route serves the newer colour. Inspect the hostname **and path** in the
[deployed router](runbook.md#find-the-live-application).

Keep the **cluster**, **deployment colour**, and **traffic selection** separate:
`production-blue-platform` and `production-green-platform` are both in the production
cluster, whichever colour is selected. The metric label `node_environment="production"`
identifies a **node pool**; both API colours are configured to use that pool. Discover the
selected namespace before querying that deployment's metrics. Its metrics can include
main-hostname, release-specific and validation traffic together. There is no local/minikube
observability profile or Application.

## Architecture and components

```mermaid
flowchart LR
  API[Platform API :9000/metrics] --> P[Prometheus]
  CH[ClickHouse :9363/metrics] --> P
  OS[OpenSearch :9200/_prometheus/metrics] --> P
  K[Kubelet, cAdvisor and exporters] --> P
  POD[Pod logs via Kubernetes API] --> A[Alloy]
  SYS[Node syslog: host mount missing] -.-> A
  GEO[GeoIP database in GCS] --> A
  A --> GW[Loki gateway]
  GW --> L[Loki]
  L --> GCS[GCS log buckets]
  P --> G[Grafana dashboards and alerts]
  L --> G
  SM[Secret Manager Slack token] --> G
  G --> S[OT Slack]
```

Versions are pinned by [Chart.yaml](../../helm/observability/Chart.yaml) and
[Chart.lock](../../helm/observability/Chart.lock). Application versions are from the bundled
charts, not a live cluster inventory.

| Component | Chart / application version | Role and rendered workload |
| --- | --- | --- |
| Prometheus | `27.39.0` / `v3.6.0` | `observability-prometheus-server` Deployment; collects and stores metrics. |
| Grafana | `10.5.15` / `12.3.1` | `observability-grafana` Deployment; dashboards and alert evaluation. |
| Loki | `7.0.0` / `3.6.7` | `observability-loki` StatefulSet, single-binary mode, one replica. |
| Alloy | `1.8.0` / `v1.16.0` | `observability-alloy` DaemonSet; collects/enriches logs. |
| kube-state-metrics | Prometheus dependency | `observability-kube-state-metrics` Deployment; Kubernetes object state. |
| node-exporter | Prometheus dependency | `observability-prometheus-node-exporter` DaemonSet; host CPU, memory, disk and network. |
| Pushgateway | Prometheus dependency | `observability-prometheus-pushgateway` Deployment; pushed batch-job metrics. No producer is defined here. |
| Loki gateway | Loki dependency | `observability-loki-gateway` Deployment; nginx routes writes and queries. |
| Loki caches | Loki dependency | `observability-loki-chunks-cache` and `observability-loki-results-cache` StatefulSets; memcached query acceleration. |
| Loki canary | Loki dependency | `loki-canary` **DaemonSet** on eligible ops nodes; synthetic checks. `replicas: 1` in values does not make it a Deployment. |

Most components require `pool=ops` and tolerate `workload=ops:NoSchedule`. Alloy and
node-exporter instead exclude `pool=staging` for per-node coverage. Both environments
configure 1–2 ops nodes, machine type `c4d-standard-4`, with 30 GB boot disks. Boot disks
are separate from PVCs. Prometheus requests 1 CPU / 4 Gi memory and limits memory to 6 Gi.
Loki single-binary has no explicit CPU/memory requests or limits in the current chart
render. Other components consume capacity too; inspect rendered/live requests before resizing.

## Where to change things

| Change | Source of truth |
| --- | --- |
| Shared scrape jobs, Alloy pipeline, resources, Grafana alerts and Prometheus retention | [helm/observability/values.yaml](../../helm/observability/values.yaml) |
| Environment buckets, IAM annotations and log cluster labels | `profiles/<environment>/observability.yaml` (linked above) |
| Dependency versions | `helm/observability/Chart.yaml` and `Chart.lock` |
| OT Dash | [ot-dashboard.json](../../helm/observability/dashboards/ot-dashboard.json) |
| Dashboard ConfigMap | [templates/configmaps.yaml](../../helm/observability/templates/configmaps.yaml) |
| Datasources and Slack SecretProviderClass | [templates/secrets.yaml](../../helm/observability/templates/secrets.yaml) |
| Application scrape annotations and ports | [services.yaml](../../helm/platform/templates/services.yaml), [_helpers.tpl](../../helm/platform/templates/_helpers.tpl) |
| Metrics NetworkPolicies / OpenSearch exporter installation | `helm/platform/templates/{api,clickhouse,opensearch}.yaml` |
| ClickHouse metrics and internal log retention | [config.xml](../../helm/platform/files/clickhouse/config.xml) |
| API log level | `api.logLevel` in platform values/profiles; passed as `PLATFORM_API_LOG_LEVEL` |
| GKE, ops pool, buckets and Secret Manager add-on | [terraform/main.tf](../../terraform/main.tf), `profiles/<environment>/variables.tfvars` |
| Workload Identity and grants | [terraform/security.tf](../../terraform/security.tf) |
| Deployment/port-forward shortcuts | [Makefile](../../Makefile) |

Precedence: upstream chart defaults → shared observability values → environment overlay.
**Helm replaces whole lists**, including scrape jobs and tolerations. A profile defining
`scrape_configs` replaces every shared job. Validate both environments after edits.

Both observability Applications track `main` and omit `spec.syncPolicy.automated`.
They therefore require **manual sync** in this repository. The Makefile explicitly syncs
with `--prune`; a merge alone does not deploy. Check live policy for out-of-band changes.
This corrects the earlier automatic-sync claim; see [ArgoCD sync policy](https://argo-cd.readthedocs.io/en/stable/user-guide/auto_sync/).
Makefile help calls these Helm deployments, but the targets actually use ArgoCD.

## Metrics pipeline and coverage

There are **ten** explicit scrape jobs. The rendered default scrape interval is 1 minute,
timeout 10 seconds. Slow jobs override this to 5 minutes / 30 seconds.

| Job | Discovery / endpoint |
| --- | --- |
| `prometheus` | `localhost:9090` |
| `kubernetes-apiservers` | API server `/metrics` over HTTPS |
| `kubernetes-nodes` | Kubelet `/metrics` through API-server node proxy; **not** node-exporter |
| `kubernetes-nodes-cadvisor` | Kubelet `/metrics/cadvisor` through the same proxy |
| `kubernetes-service-endpoints` | Services with `prometheus.io/scrape: "true"`, including exporters |
| `kubernetes-service-endpoints-slow` | Services explicitly marked `prometheus.io/scrape_slow: "true"` |
| `prometheus-pushgateway` | Services with `prometheus.io/probe: pushgateway` |
| `kubernetes-pods` | Pods with `prometheus.io/scrape: "true"` |
| `kubernetes-pods-slow` | Pods explicitly marked `prometheus.io/scrape_slow: "true"` |
| `opensearch` | All `app=opensearch` pods, port `9200`, path `/_prometheus/metrics` |

Fast jobs drop slow-marked targets: these are separate sets, not two resolutions of every
target. There is no blackbox-exporter/external uptime job. This is standalone Prometheus,
not kube-prometheus-stack; a ServiceMonitor alone does not configure these jobs.

API metrics use **9000**, separate from HTTP 8080. ClickHouse uses **9363**; the fast endpoint
job drops its 8123/9000 ports. OpenSearch uses the exporter plugin on **9200**, not performance
analyzer port 9600. Its pod setup installs the plugin. Application metrics NetworkPolicies
admit Prometheus from namespace `observability` to these ports.

Coverage is uneven:

- API/ClickHouse/OpenSearch **Service** annotations enable Platform and disable PPP.
  The dedicated OpenSearch **pod** job has no product or active-colour filter and can
  collect both products and both running colours.
- Several jobs drop names containing `staging`. Blue/green deployment names remain the
  same after a traffic switch, so this does not select the active colour. Node/cAdvisor
  jobs are also not globally filtered to that colour. Monitoring both deployments can
  be useful during a release; dashboards intended to show public traffic need a separate,
  explicit route/deployment selection and, where available, request-source labels.
  A namespace filter alone cannot isolate main-hostname traffic.
- The fast endpoint job extracts `node_environment` from GKE node names. It is not
  present on every job; database pool names differ. Inspect actual labels first.
- `honor_labels: true` on endpoint, pod and OpenSearch jobs lets target labels take precedence.
- Router, webapp and AI API have no dedicated application metrics scrape configured here.

See [target diagnostics and PromQL](runbook.md#metrics-checks-and-queries).
`rate(counter[5m])` is per second; `increase(counter[1h])` is the increase over an hour.
An empty result can mean missing targets/labels or no traffic; it is not a healthy zero.

## Logs pipeline and GeoIP

Alloy config lives in `alloy.alloy.configMap.content`. Pod discovery is restricted to
`spec.nodeName=$HOSTNAME`, with `HOSTNAME` set by the chart to the Kubernetes node name.
**`loki.source.kubernetes` reads pod logs via the Kubernetes API**, despite the relabelled
`__path__`. It is not a pod file tailer; see the [Alloy source reference](https://grafana.com/docs/alloy/latest/reference/components/loki/loki.source.kubernetes/).

A separate `local.file_match` / `loki.source.file` pipeline attempts `/var/log/syslog`.
The rendered pod has **no host `/var/log` mount**. Treat node syslog collection as unverified.
A configured path does not establish that host logs are available.

Pod labels include `namespace`, `pod`, `container`, `app`, `job`, `container_runtime` and
`cluster`. `job` is `<namespace>/<container>`. `app` comes from `app.kubernetes.io/name`,
so pods using only `app: api` may not populate it. Start queries with namespace/container.
Node logs use `log_source=node_logs`. Dev's initial `cluster=dev_cluster` is followed by a
static-label stage setting `cluster=devcluster`; inspect actual and historical labels.

Both pipelines contain intended infrastructure exclusions. The combined `app,container`
source is matched against a single-name regex; do not assume every listed component is
excluded without inspecting live streams/drop metrics.

Pod processing extracts JSON `client_ip`, resolves it using `/geoip/location.mmdb`, and
attaches country/continent names and codes as structured metadata. This avoids adding
indexed stream labels. The original IP remains in the body; confirm access/retention
requirements. Country fields can be filtered after the LogQL stream selector.

`geoip-init` downloads `gs://open-targets-ops/observability/geoip.mmdb` into an `emptyDir`
at startup. Existing pods need restarting to pick up updates. Its `{1..5}` loop runs
under `sh` and does not reliably fail on download failure; the final success message is
not proof. Verify the file. The external
[IP database transformer](https://github.com/opentargets/platform-deployment-ipdb-transformer)
has a verified manual `transform` workflow with no inputs and no schedule. It reads
IPInfo data using `IP_INFO_TOKEN` and uploads the converted MMDB to this GCS object.
See the [workflow and rollout steps](runbook.md#geoip-database-refresh); dispatch permission,
credential ownership and the desired cadence still need owner confirmation.

Alloy writes and Grafana queries use `observability-loki-gateway`, with tenant header
`X-Scope-OrgID: default`. This selects a tenant; it is not a password.
See [LogQL and ingestion checks](runbook.md#log-checks-and-queries).

## Storage, retention and identity

| Data | Configuration | Consequence |
| --- | --- | --- |
| Prometheus | One replica; 30 Gi `hyperdisk-balanced` PVC; `retention: 30d` | Disk must hold the history. No remote-write or metrics backup is configured here. |
| Loki | One replica, replication factor 1; 12 Gi `hyperdisk-balanced` PVC plus GCS | Local state/WAL is still important; loss can lose unflushed logs. |
| Loki GCS | TSDB v13 from `2024-04-01`, prefix `loki_index_`, index period `24h`; both buckets delete objects at age 30 days | Object lifecycle is not a verified compactor retention policy or exact 30-day query guarantee. No explicit compactor retention is configured. |
| Grafana | Persistence disabled by chart default; rendered database volume is `emptyDir` | Pod replacement loses local UI-only data/users/alert state. Git-provisioned objects can be recreated. Export needed changes first. |
| ClickHouse internal logs | Selected system log tables have 3-day TTL; console logging at `error` | Separate from Loki retention. |

Both Loki buckets set `force_destroy=true`: Terraform deletion can remove stored logs.
No observability backup/restore process is defined here. Obtain tested recovery procedures
and acceptable data loss/downtime from the owner.

Workload Identity maps Kubernetes accounts `observability/loki-sa` and
`observability/alloy-sa` to the environment's Google **node service account**.
Terraform grants that account project-level `roles/storage.admin`, supplying Loki bucket
read/write access. The production-only `roles/storage.objectViewer` grant on
**open-targets-ops** supports shared GeoIP access; it is not Loki chunks write access.
Dev's effective shared-bucket access also needs verification.

Grafana's `observability/grafana-sa` directly receives Secret Manager access through a
Workload Identity principal. Each environment's Terraform grants that identity access to
`projects/open-targets-eu-dev/secrets/slack-token`; production access crosses projects.
Use [IAM/storage commands](runbook.md#infrastructure-capacity-and-retention) to investigate 403s.

## Dashboards and alerting

**OT Dash**, UID `dde21982-294c-47be-b5ee-032de07f75a6`, is loaded from
`dashboards/ot-dashboard.json` by ConfigMap `grafana-dashboards`, label `grafana_dashboard`.
Secret `grafana-datasources`, label `grafana_datasource`, provisions the datasources.
Grafana sidecars watch these objects. Datasource UIDs are **prometheusdatasource** and
**lokidatasource**; preserve them when editing panels/rules. The URLs point to Prometheus
and the Loki gateway in the same cluster.

The dashboard defaults to the last hour and refreshes every 5 seconds. There is no
cluster/colour selector. Panels cover node status/CPU/memory/network, API CPU, GraphQL/DB
rates, cache-hit estimates, top queries, log levels and countries. Each query applies
its own filters. The cache estimate divides misses by GraphQL requests; it is not
necessarily an application-wide cache success ratio. Geo panels' `!= "ppp"` filters
log bodies, not namespaces. See [export/edit instructions](runbook.md#dashboard-and-alert-changes).

Alerting is **Grafana-managed**. Prometheus Alertmanager is disabled and its rendered
alert/recording rule files are empty. Loki storage/ruler settings alone do not establish
an alerting route: no Loki rules or Alertmanager destination are defined here.

| Grafana rule | Meaning | Threshold / timing |
| --- | --- | --- |
| `High memory` (`fg5dp4ucx5vk0c`) | Node used/total memory, name-based staging exclusion, joined to `up` | Greater than `0.8` (80%) for 10 minutes; evaluation every 5 minutes. |
| `High CPU load` (`cg5dqp0zx9xq8f`) | 5-minute CPU rate per API pod matching `.*platform-api-.*` | Greater than **0.005 cores (5 millicores)** for 10 minutes; evaluation every 5 minutes. This is not a percentage. |

Both set `noDataState: NoData`, `execErrState: Error`, and notify **OT Slack**, recipient
`ot-k8s-cluster-alerts`, including resolved messages. Two entries use the same group name
and folder (`Alert` / `cluster`); verify **both** rules are actually provisioned/evaluating.
No environment label is added by these rules; confirm how notifications distinguish clusters.
A contact-point test proves delivery, not rule evaluation or suitable thresholds.

The shared Slack secret's `latest` version is mounted at `/mnt/secrets/slack/slack_token`.
Grafana's startup wrapper exports `slack_token` for provisioning. No token value belongs
in Git. Rotation requires **both Grafana instances to restart**, since the process retains
its startup environment. The top-level `alerting.enabled` is not used as a conditional
by the custom templates; setting it false is not a documented disable switch.

The [alert runbook](runbook.md#alert-verification-and-response) covers checking, testing,
responding and silencing. Missing independent monitoring/outage coverage, threshold
rationale, recovery and ownership are prioritised in the [handover questions](README_handover.md#priority-questions-and-known-gaps).
