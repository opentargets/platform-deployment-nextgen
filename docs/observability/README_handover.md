# Observability handover: resolve these before the owner leaves

Bring this page to the handover and fill in the answers, owners and links. Do not record passwords or token values.

Use the reviewed [reference README section](README.md#ai-starts-here) to understand the system
and [runbook section](runbook.md#ai-starts-here) for exact commands. The text before those
markers is preserved historical documentation and can contradict the reviewed sections.
If time is short, prioritise access, actual alert delivery, known incidents, recovery,
and ownership of the shared Slack/GeoIP dependencies.

## Blue/green facts to agree on first

- Blue and green are stable deployment names. Deploy/check the new version on one colour,
  then switch the main hostname to it. Platform and PPP make that choice independently.
- `prodColour` and the ArgoCD Application labels describe the **desired** selection.
  Check the deployed router and completed rollout before treating it as the actual route.
- The other colour is not necessarily idle: `staging.*` hostnames, release-specific
  hostnames and the legacy `/api/v4` route can send requests to it. Identify the hostname
  **and path** when deciding which application's metrics/logs to inspect.
- `stagingEnabled: false` pauses the other colour's workloads when the change is applied;
  it does not remove the ArgoCD Application or all router resources. Missing pod metrics
  for an intentionally stopped colour are different from a failed scrape.
- A namespace filter separates deployments, not request sources. It does not by itself
  distinguish main-hostname users from release-specific or validation traffic.

See [route and namespace inspection](runbook.md#find-the-live-application) for commands.

## Walk through it together on your laptop

| Time | Demonstration | Evidence to keep |
| --- | --- | --- |
| First 10 minutes | [Connect](runbook.md#connect-to-a-cluster) to both clusters with your own account; open Grafana and ArgoCD. | Your access works; required groups, approver and current login procedure are recorded. |
| Next 10 minutes | [Check which colour serves the hostname/path](runbook.md#find-the-live-application), [query its API requests](runbook.md#metrics-checks-and-queries) and [retrieve a recent pod log in Loki](runbook.md#log-checks-and-queries). | The deployed route, namespace and labels agree; dashboard data is fresh for that deployment. Check the other colour if the route or release requires it. |
| Next 10 minutes | [Inspect both alert rules](runbook.md#alert-verification-and-response), evaluate their queries, and have the owner demonstrate a Slack contact-point test from each cluster. | Both rules exist, thresholds make sense, both tests arrive, and messages can be attributed to a cluster. |
| Next 15 minutes | [Review an observability ArgoCD diff](runbook.md#review-and-sync), explain sync and rollback, and review a recent incident. Distinguish this from deploying an application colour or switching its traffic. | You can identify the deployed revision and a known-good rollback for the correct Application; incident response and escalation are clear. |
| Last 15 minutes | Review [Slack rotation](runbook.md#slack-setup-and-token-rotation), [GeoIP workflow](runbook.md#geoip-database-refresh) and [storage recovery arrangements](runbook.md#infrastructure-capacity-and-retention). | Run links, owners, retained versions/backups and an agreed follow-up list. |

A test notification proves the notification route, not rule evaluation. Have the owner
show the rule's actual query and state as well. For an end-to-end firing/resolution test,
agree a controlled test in development with the owner and remove any temporary rule afterward.
Do not assume such a test already exists or force a production workload into failure.

## Priority questions and known gaps

Reviewed on **3 December 2026** against the current charts, profiles, ArgoCD resources,
Terraform and local Helm renders, plus the external GeoIP workflow. No live cluster or
Slack delivery checks were run. Live state may differ. Where a behaviour is uncertain,
the question is to demonstrate it rather than assume it works.

### Resolve today

| Question to ask | Why this matters / source evidence | How to verify or act |
| --- | --- | --- |
| **Who owns incidents after today, and who is the backup? What requires an immediate response?** | No on-call rota, escalation chain, response targets or incident process is defined in this repo. | Record primary/backup contacts, business hours, paging route, incident channel and severity expectations below. |
| **Can I access everything with my own account, including outside office hours?** | GKE, ArgoCD, shared ops bucket, eu-dev Secret Manager and the Slack app are separate access boundaries. | Run the [access walkthrough](runbook.md#prerequisites) for both projects. Record group names/approvers, any VPN requirements and whether emergency access exists. |
| **Which alerts are actually evaluating and delivering? What warns us when monitoring itself is down?** | Only two Grafana rules are in Git; Prometheus Alertmanager is disabled. No external uptime, target-down, disk-full or dead-man alert is defined here. | Show both live rules, test delivery from each cluster, and link any out-of-repo alert policies/uptime service. A stopped Grafana cannot evaluate/send its own alerts. |
| **Is the CPU threshold really meant to be 0.005 cores?** | `High CPU load` uses a per-pod CPU rate in cores, threshold `0.005` (5 millicores), not percent. It matches both running Platform API colours, has no active-colour filter and does not match PPP API pod names. | Evaluate the expression against normal traffic; record intended units, baseline and a justified threshold. Review memory's 80% threshold too. |
| **Do both rules survive provisioning under the duplicate `Alert` / `cluster` group entries?** | Two YAML groups have the same organisation, folder and name. The render alone cannot establish the runtime outcome. | List the two rule UIDs using the [Grafana API command](runbook.md#alert-verification-and-response), inspect logs and establish whether grouping needs changing; duplicate entries alone do not prove a live provisioning failure. |
| **Where is Grafana's UI-only state backed up? Which dashboards/rules/users exist only in the UI?** | The rendered Grafana database volume is `emptyDir`; chart persistence defaults to disabled. | Inventory/export needed dashboards/rules before any restart. Agree Git provisioning or persistence and a tested recovery process. |
| **What is the actual observability backup/restore plan and tolerated data loss/downtime?** | Prometheus, Grafana and Loki are single-replica. No observability backups/restores are defined; GCS buckets have `force_destroy=true`. | If backups exist, obtain restore evidence and recovery steps for Prometheus PVC, Loki WAL/buckets, and Grafana state; otherwise record the missing recovery capability. Identify who can restore and where copies live. |
| **Who owns the Slack app and can rotate/revoke its token after departure?** | Both clusters depend on eu-dev's single `slack-token` secret; the credential is read into Grafana's environment at startup. | Show app owner/admin rights, channel membership/scopes and [rotation/recovery](runbook.md#slack-setup-and-token-rotation). Both Grafana instances need a restart after rotation. |
| **What is currently broken, noisy or awaiting a manual change?** | Git cannot reveal muted alerts, UI-only changes, production workarounds or personal scripts. | Review open incidents/tickets, silences, last rollout and rollback, and compare live ArgoCD state with Git. Record an owner/date per unresolved item. |

### Verify coverage and maintenance

| Question to ask | Repository finding | How to verify or act |
| --- | --- | --- |
| **Which panels should show both blue/green deployments, and which should focus on a particular hostname/path?** | Deployment names stay blue/green when traffic switches. Filters matching `staging` do not select the active colour, and both API colours use the `production` node pool. Platform Service annotations exclude PPP, but the dedicated OpenSearch pod job does not. | Compare both running namespaces and the deployed route. Agree how panels show colour changes over time; namespace alone cannot distinguish main-hostname, release-specific and validation requests. Record coverage for Platform, PPP, router, webapp and AI API. |
| **Do both API versions expose the metrics used by OT Dash?** | Colour profiles can run different API versions; production Platform green currently sets `api.legacy: true`. The handover PromQL uses `platform_api_*` names, which this deployment repo cannot guarantee the legacy image exports. | Inspect each running colour’s exporter and target health with [metrics checks](runbook.md#metrics-checks-and-queries). Record version-specific metric names; do not interpret a missing series as zero requests. |
| **Are node syslogs needed, and where are they actually collected?** | Alloy's node pipeline names `/var/log/syslog`, but the rendered pod has no host `/var/log` mount. GKE nodes use COS_CONTAINERD. | Inspect mounts, readable files, node OS logging and actual `log_source=node_logs` streams. Decide whether to fix this pipeline or rely on an agreed GCP source. |
| **Do infrastructure log exclusions actually work?** | The pipeline matches combined `app,container` values against a single-name regex; label availability also differs by workload. | Inspect actual excluded-component streams and Alloy drop metrics. Agree and test desired exclusions; do not assume infrastructure logs are absent. |
| **Who maintains the GeoIP workflow, data source and refresh schedule?** | The external `transform` workflow is verified: manual dispatch, no inputs, `IP_INFO_TOKEN`, GitHub-to-GCP Workload Identity, and upload to the shared GeoIP object. It has no schedule. Alloy downloads only at startup and its init script does not robustly report failure. | Use the [verified workflow and rollout steps](runbook.md#geoip-database-refresh). Confirm dispatch permission, IPInfo credential ownership, GCP identity access, latest successful run and refresh cadence. |
| **What retention is promised and what privacy rules apply to client IP logs?** | Prometheus requests 30 days; GCS deletes objects at age 30 days; no explicit Loki compactor retention is configured. Original `client_ip` remains in log bodies. | Agree retention, access, redaction and deletion requirements with the responsible owner. Verify oldest queryable data rather than promising a 30-day guarantee. |
| **How do we expand disks and recover a full disk?** | Prometheus has 30 Gi, Loki 12 Gi. Loki StatefulSet volume templates can complicate expansion. | Get the tested storage-class/PVC procedure and backup prerequisite; inspect [capacity and usage](runbook.md#infrastructure-capacity-and-retention). |
| **Are resource requests/limits and ops autoscaling sufficient?** | Ops pools are configured for 1–2 nodes. Loki single-binary has no explicit CPU/memory requests or limits in the current chart render. Several other components also rely on defaults. | Compare deployed requests, OOM history, traffic and scheduling capacity. Record the expected headroom, scaling limits and owner of resource tuning. |
| **Which batch jobs use Pushgateway, and who removes stale metrics?** | Pushgateway is installed, but no producer/lifecycle is defined here. | Inventory live Pushgateway jobs/metrics and link their producer repository and cleanup process. |
| **Are there external dashboards, GCP logs/alerts, SLOs or traces?** | This repo has OT Dash, no trace pipeline, and no managed external uptime/alert policies. GKE defaults may provide separate telemetry. | Show live GCP logging/monitoring settings and record links, owners, retention and costs. |
| **How do upgrades happen and how are schema changes tested?** | Charts are pinned. The bundled Grafana chart marks itself deprecated; future chart maintenance needs an owner. | Record the supported chart source/upgrade cadence, dev test procedure and release/rollback notes. Do not upgrade as part of this documentation handover. |

## Record the answers

Fill these fields during the meeting; leave unresolved fields visibly marked rather than
assuming an answer. Add links to the organisation's existing systems instead of duplicating secrets.

| Item | Answer / owner / link |
| --- | --- |
| Primary observability owner and backup | **Unconfirmed** |
| Incident channel, escalation and response expectations | **Unconfirmed** |
| GCP/Kubernetes groups, approver and network/VPN requirements | **Unconfirmed** |
| ArgoCD/Grafana current login and credential recovery location | **Unconfirmed** |
| Hostname/path → deployed router → colour/namespace mapping for each product | **Unconfirmed** |
| Live dashboard / external monitoring links | **Unconfirmed** |
| Slack workspace, app owner, channel ID and credential recovery owner | **Unconfirmed** |
| Successful test notification from dev / production (time and evidence) | **Unconfirmed** |
| Both alert rule UIDs present and evaluating in dev / production | **Unconfirmed** |
| Alert thresholds, missing coverage and agreed follow-ups | **Unconfirmed** |
| GeoIP workflow, inputs, source, credentials owner and schedule | **Unconfirmed** |
| Backup locations, retention, latest restore test and recovery owner | **Unconfirmed** |
| Agreed acceptable data loss and time to recover | **Unconfirmed** |
| Tested PVC expansion/full-disk recovery procedure | **Unconfirmed** |
| Recent incidents, temporary silences and manual/UI-only changes | **Unconfirmed** |
| Current/known-good revisions and last successful rollback | **Unconfirmed** |
| Remaining work: named owner, priority and due date per item | **Unconfirmed** |

## Handover complete when

- You can independently access both clusters and trace the relevant hostname/path to its deployed blue/green backend.
- You can find a recent metric and log, and explain a panel's filters and time range.
- Both alert rules and delivery routes have been demonstrated; missing coverage has an owner.
- You know the change/sync/rollback process and whom to contact during an incident.
- Shared Slack/GeoIP access will survive the coworker's departure.
- Recovery/storage procedures are supplied or explicitly tracked as gaps with owners.
- Any accepted monitoring limitations, manual steps and follow-up dates are recorded above.
