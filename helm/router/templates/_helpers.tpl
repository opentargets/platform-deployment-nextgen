{{- define "router.namespace" -}}
{{- .Values.namespaceOverride | default (printf "%s-%s-router" .Values.envPrefix .Values.product) -}}
{{- end -}}

{{/* An A record's target: a literal IP (dnsTargetOverride) when adopting a record whose
     live value was patched directly, so it doesn't collide with a mutually-exclusive
     rrdatasRefs already set; otherwise a live reference to the ComputeAddress. Takes a
     dict: Values, computeAddressName, namespace (the ComputeAddress's own namespace). */}}
{{- define "router.dnsTarget" -}}
{{- if .Values.dnsTargetOverride -}}
rrdatas:
  - {{ .Values.dnsTargetOverride }}
{{- else -}}
rrdatasRefs:
  - kind: ComputeAddress
    name: {{ .computeAddressName }}
    namespace: {{ .namespace }}
{{- end -}}
{{- end -}}

{{- define "router.proxyConfig" -}}
events {}
http {
  # Resolve colour Services at request time and refresh cached addresses.
  resolver kube-dns.kube-system.svc.cluster.local valid=10s ipv6=off;
  resolver_timeout 5s;
  geo $real_client_ip $limit {
    default 1;
    {{- range .security.rateLimiterWhitelist }}
    {{ . }} 0;
    {{- end }}
  }
  # Google's load balancer appends "<client-ip>, <lb-ip>" to whatever X-Forwarded-For the
  # client sent, so only the second-to-last entry can be trusted; earlier ones are spoofable.
  map $http_x_forwarded_for $real_client_ip {
    ~([^,\s]+)\s*,\s*[^,\s]+\s*$  $1;
    default     $remote_addr;
  }
  map $limit $limit_key {
    0 "";
    1 $real_client_ip;
  }
  map $http_x_forwarded_proto $forwarded_proto {
    default $http_x_forwarded_proto;
    "" $scheme;
  }
  limit_req_zone $limit_key zone=api_limit:10m rate=40r/s;
  {{- if and .userAgentRules .security.blockedUserAgents }}
  # Listed User-Agents (exact string, or ~/~* regex) are refused outright.
  map $http_user_agent $blocked_user_agent {
    default 0;
    {{- range .security.blockedUserAgents }}
    {{ . | quote }} 1;
    {{- end }}
  }
  {{- end }}
  {{- if and .userAgentRules .security.rateLimitedUserAgents }}
  # Each listed User-Agent (exact string, or ~/~* regex) gets its own bucket across all
  # client IPs; unlisted agents get an empty key and are only limited per IP.
  map $http_user_agent $ua_key {
    default "";
    {{- range .security.rateLimitedUserAgents }}
    {{ . | quote }} $http_user_agent;
    {{- end }}
  }
  map $limit $ua_limit_key {
    0 "";
    1 $ua_key;
  }
  limit_req_zone $ua_limit_key zone=ua_limit:10m rate=40r/s;
  {{- end }}
  {{- $server := dict "blockUserAgents" (and .userAgentRules .security.blockedUserAgents) "uaLimit" (and .userAgentRules .security.rateLimitedUserAgents) "streaming" .streaming }}
  {{- $locations := list (dict "path" "/" "upstream" .upstream) }}
  {{- with .legacyUpstream }}
  {{- /* api.<subdomain>/api/v4 stays on the one running Scala colour (docs/release-subdomains.md). */}}
  {{- $locations = append $locations (dict "path" "/api/v4" "upstream" .) }}
  {{- end }}
  {{- /* default_server: load balancer health checks don't send a known hostname. */}}
  {{- include "router.server" (merge (dict "default" true "locations" $locations) $server) | nindent 2 }}
  {{- range .releaseServers }}
  {{- include "router.server" (merge (dict "name" .name "locations" (list (dict "path" "/" "upstream" .upstream "rewrite" .rewrite))) $server) | nindent 2 }}
  {{- end }}
}
{{- end -}}

{{/* One nginx server. Every server and location shares the same rate limits, User-Agent rules
     and headers. Takes a dict: default, name (server_name), blockUserAgents, uaLimit, streaming,
     locations (each: path, upstream, rewrite). */}}
{{- define "router.server" -}}
server {
  listen 8080{{ if .default }} default_server{{ end }};
  {{- with .name }}
  server_name {{ . }};
  {{- end }}
  {{- if .blockUserAgents }}
  if ($blocked_user_agent) {
    return 403;
  }
  {{- end }}
  location = /nginx-health {
    access_log off;
    return 200 "ok\n";
    add_header Content-Type text/plain;
  }
  {{- range .locations }}
  location {{ .path }} {
    limit_req zone=api_limit burst=80 nodelay;
    {{- if $.uaLimit }}
    limit_req zone=ua_limit burst=80 nodelay;
    {{- end }}
    limit_req_status 429;
    set $upstream {{ .upstream | quote }};
    {{- with .rewrite }}
    {{- /* After set: rewrite ... break stops later rewrite-module directives, set included. */}}
    {{ . }}
    {{- end }}
    proxy_pass http://$upstream;
    {{- if $.streaming }}
    proxy_http_version 1.1;
    proxy_set_header Connection "";
    proxy_buffering off;
    {{- end }}
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto $forwarded_proto;
  }
  {{- end }}
}
{{- end -}}

{{/* The releases that have hostnames, as a JSON list of {id, colour, legacy} sorted by id:
     the prod colour's, plus the idle colour's while stagingEnabled. When both colours hold
     the same release, the live colour keeps it. Reads release and api.legacy from the colour
     profiles (colourProfiles.<colour>, passed with --set-file), and fails rather than drop a
     route when either is missing, unparseable or has a release that isn't YY.MM. */}}
{{- define "router.releases" -}}
{{- $v := .Values -}}
{{- $profiles := dict -}}
{{- range list "blue" "green" -}}
{{- $raw := index ($v.colourProfiles | default dict) . | default "" | toString -}}
{{- if not (trim $raw) -}}
{{- fail (printf "releaseHosts.enabled needs colourProfiles.%s: the %s colour profile, passed with --set-file (fileParameters in the router Application)" . .) -}}
{{- end -}}
{{- $p := fromYaml $raw -}}
{{- if hasKey $p "Error" -}}
{{- fail (printf "colourProfiles.%s does not parse as YAML: %s" . $p.Error) -}}
{{- end -}}
{{- $release := $p.release | default "" | toString -}}
{{- if not (regexMatch "^[0-9]{2}\\.[0-9]{2}$" $release) -}}
{{- fail (printf "colourProfiles.%s: release %q is not YY.MM" . $release) -}}
{{- end -}}
{{- $legacy := eq (dig "api" "legacy" false $p | toString) "true" -}}
{{- $_ := set $profiles . (dict "id" (replace "." "" $release) "colour" . "legacy" $legacy) -}}
{{- end -}}
{{- $running := list $v.prodColour -}}
{{- if $v.stagingEnabled -}}
{{- $running = append $running (ternary "green" "blue" (eq $v.prodColour "blue")) -}}
{{- end -}}
{{- $byId := dict -}}
{{- range $running -}}
{{- $r := index $profiles . -}}
{{- if not (hasKey $byId $r.id) -}}
{{- $_ := set $byId $r.id $r -}}
{{- end -}}
{{- end -}}
{{- $out := list -}}
{{- range keys $byId | sortAlpha -}}
{{- $out = append $out (index $byId .) -}}
{{- end -}}
{{- toJson $out -}}
{{- end -}}

{{/* The colour to pin api.<subdomain>/api/v4 to: the one running legacy (Scala) colour, while
     the other running colour is not legacy. Empty otherwise. */}}
{{- define "router.legacyColour" -}}
{{- $legacy := list -}}
{{- $modern := 0 -}}
{{- range include "router.releases" . | fromJsonArray -}}
{{- if .legacy -}}
{{- $legacy = append $legacy .colour -}}
{{- else -}}
{{- $modern = add1 $modern -}}
{{- end -}}
{{- end -}}
{{- if and (eq (len $legacy) 1) (gt $modern 0) -}}
{{- first $legacy -}}
{{- end -}}
{{- end -}}

# helm/platform/templates/_helpers.tpl has an identical define — keep both in sync if either changes.
{{- define "subdomain" -}}
{{- $product := .Values.product -}}
{{- $domain := .Values.domain -}}
{{- if eq $product "platform" -}}
{{- printf "platform.%s" $domain -}}
{{- else if eq $product "ppp" -}}
{{- printf "partner-platform.%s" $domain -}}
{{- else -}}
{{- printf "%s.%s" $product $domain -}}
{{- end -}}
{{- end }}
