{{/* vim: set filetype=mustache: */}}
{{/*
Expand the name of the chart.
*/}}
{{- define "name" -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
Create chart name and version as used by the chart label.
*/}}
{{- define "chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
Common labels
*/}}
{{- define "labels.common" -}}
app.kubernetes.io/name: {{ include "name" . | quote }}
application.giantswarm.io/team: {{ index .Chart.Annotations "io.giantswarm.application.team" | quote }}
giantswarm.io/managed-by: {{ .Release.Name | quote }}
helm.sh/chart: {{ include "chart" . | quote }}
{{- end -}}

{{/*
Gateway Service annotations
*/}}
{{- define "service.annotations" -}}
{{- $service := .gateway.service }}
{{- $annotations := dict }}

{{- /* Enable External-DNS */}}
{{- $_ := set $annotations "external-dns.alpha.kubernetes.io/hostname" (printf "%s.%s" .gateway.dnsName (.gateway.overrideBaseDomain | default .baseDomain)) }}
{{- $_ := set $annotations "giantswarm.io/external-dns" "managed" }}

{{- /* Use AWS NLB */}}
{{- if and (eq .provider "capa") (dig "provider" "aws" "useNetworkLoadBalancer" true .gateway) }}
{{- /* Enable PROXY Protocol */}}
{{- $_ := set $annotations "service.beta.kubernetes.io/aws-load-balancer-proxy-protocol" "*" }}

{{- /* Configure Health Checks on port 80 for all listeners */}}
{{- $_ := set $annotations "service.beta.kubernetes.io/aws-load-balancer-healthcheck-port" "http-80" }}
{{- $_ := set $annotations "service.beta.kubernetes.io/aws-load-balancer-healthcheck-path" "/healthz" }}
{{- $_ := set $annotations "service.beta.kubernetes.io/aws-load-balancer-healthcheck-healthy-threshold" "2" }}
{{- /* Detect an unhealthy node quickly so the NLB drain starts well before envoy exits */}}
{{- $_ := set $annotations "service.beta.kubernetes.io/aws-load-balancer-healthcheck-interval" "10" }}
{{- $_ := set $annotations "service.beta.kubernetes.io/aws-load-balancer-healthcheck-unhealthy-threshold" "2" }}

{{- /* Make LB public by default */}}
{{- $_ := set $annotations "service.beta.kubernetes.io/aws-load-balancer-scheme" "internet-facing" }}

{{- /* Configure attributes */}}
{{- $_ := set $annotations "service.beta.kubernetes.io/aws-load-balancer-attributes" "load_balancing.cross_zone.enabled=true" }}
{{- $_ := set $annotations "service.beta.kubernetes.io/aws-load-balancer-target-group-attributes" "target_health_state.unhealthy.connection_termination.enabled=false,target_health_state.unhealthy.draining_interval_seconds=120,preserve_client_ip.enabled=false" }}

{{- /* Tag the NLB with the owning gateway name and namespace */}}
{{- $_ := set $annotations "service.beta.kubernetes.io/aws-load-balancer-additional-resource-tags" (printf "gateway.envoyproxy.io/owning-gateway-name=%s,gateway.envoyproxy.io/owning-gateway-namespace=%s" .gateway.name .root.Release.Namespace) }}
{{- end }}

{{- $annotations = mergeOverwrite $annotations (deepCopy (default dict $service.annotations)) }}
{{- $annotations | toYaml }}
{{- end }}

{{/*
Gateway Service loadBalancerClass
*/}}
{{- define "service.loadBalancerClass" -}}
{{- $service := .gateway.service }}
{{- if and (eq .provider "capa") (dig "provider" "aws" "useNetworkLoadBalancer" true .gateway) }}
{{- default "service.k8s.aws/nlb" $service.loadBalancerClass }}
{{- else }}
{{- default "" $service.loadBalancerClass }}
{{- end }}
{{- end }}

{{/*
Gateway Service externalTrafficPolicy
*/}}
{{- define "service.externalTrafficPolicy" -}}
{{- $service := .gateway.service }}
{{- if and (eq .provider "capa") (dig "provider" "aws" "useNetworkLoadBalancer" true .gateway) }}
{{- default "Local" $service.externalTrafficPolicy }}
{{- else }}
{{- default "Cluster" $service.externalTrafficPolicy }}
{{- end }}
{{- end }}

{{/*
Gateway EnvoyService defaults - computes provider-specific envoyService configuration
*/}}
{{- define "gateway.envoyServiceDefaults" -}}
{{- $envoyService := dict }}
{{- $loadBalancerClass := (include "service.loadBalancerClass" .) }}
{{- if $loadBalancerClass }}
{{- $_ := set $envoyService "loadBalancerClass" $loadBalancerClass }}
{{- end }}
{{- $_ := set $envoyService "externalTrafficPolicy" (include "service.externalTrafficPolicy" .) }}
{{- $_ := set $envoyService "annotations" ((include "service.annotations" .) | fromYaml) }}
{{- if .gateway.service.labels }}
{{- $_ := set $envoyService "labels" ((tpl (.gateway.service.labels | toYaml | toString) .root) | fromYaml) }}
{{- end }}
{{- $envoyService | toYaml }}
{{- end }}

{{/*
Gateway class EnvoyProxy - the envoyProxy values of the chart-managed GatewayClass the
gateway uses, or an empty dict. Takes a dict with "gateway" and "classes".
*/}}
{{- define "gateway.classEnvoyProxy" -}}
{{- $envoyProxy := dict }}
{{- range $_, $class := .classes }}
{{- if and $class $class.enabled (eq $class.name $.gateway.className) }}
{{- $envoyProxy = default dict $class.envoyProxy }}
{{- end }}
{{- end }}
{{- $envoyProxy | toYaml }}
{{- end }}

{{/*
Gateway readiness listener - "true" when the chart moves the envoy readiness probe of an
AWS NLB gateway to its own listener. Envoy Gateway's readiness probe (19003 /ready) and
the listener /healthz the NLB probes are the same health_check filter, so the shutdown
fails both at once. The chart adds a static listener on readinessListenerPort through
the EnvoyProxy bootstrap (type Merge, appended to Envoy Gateway's listeners) that
answers readinessListenerPath with a direct 200, and points the readiness probe at it.
Startup and liveness probes keep 19003 /ready.
Turned off with provider.aws.readinessListener: false. Also left out when the gateway or
the chart-managed GatewayClass it uses sets a bootstrap (the chart cannot merge two
bootstraps) or the class sets an envoyDeployment.patch (Envoy Gateway cannot merge two
StrategicMerge patches), and when the gateway patch sets containers or a type other than
StrategicMerge, which would replace the probe. The chart cannot see a GatewayClass it
does not manage, so such gateways turn it off themselves when the class sets a patch or
a bootstrap. Takes a dict with "provider", "gateway" and "classes".
*/}}
{{- define "gateway.readinessListener" -}}
{{- $class := (include "gateway.classEnvoyProxy" .) | fromYaml }}
{{- $patch := dig "envoyProxy" "envoyDeployment" "patch" dict .gateway }}
{{- $patch = ternary $patch dict (kindIs "map" $patch) }}
{{- $podSpec := dict }}
{{- $value := get $patch "value" }}
{{- if kindIs "map" $value }}
{{- $spec := get $value "spec" }}
{{- if kindIs "map" $spec }}
{{- $template := get $spec "template" }}
{{- if kindIs "map" $template }}
{{- $podSpec = get $template "spec" }}
{{- end }}
{{- end }}
{{- end }}
{{- $podSpec = ternary $podSpec dict (kindIs "map" $podSpec) }}
{{- if and (eq .provider "capa")
      (dig "provider" "aws" "useNetworkLoadBalancer" true .gateway)
      (dig "provider" "aws" "readinessListener" true .gateway)
      (not (dig "bootstrap" nil $class))
      (not (dig "envoyProxy" "bootstrap" nil .gateway))
      (not (dig "envoyDeployment" "patch" nil $class))
      (eq (get $patch "type" | default "StrategicMerge") "StrategicMerge")
      (not (get $podSpec "containers")) -}}
true
{{- end -}}
{{- end }}

{{- define "gateway.readinessListenerPort" -}}19004{{- end }}
{{- define "gateway.readinessListenerPath" -}}/ready{{- end }}

{{/*
Gateway readiness listener port check - fails the render when a listener of the gateway
takes the readiness listener port, which envoy would reject as a duplicate address.
Takes a dict with "gateway".
*/}}
{{- define "gateway.validateReadinessListenerPort" -}}
{{- $port := include "gateway.readinessListenerPort" . | int }}
{{- range $_, $l := .gateway.listeners }}
{{- if and $l (eq ($l.port | int) $port) }}
{{- fail (printf "gateway %q: listener %q uses port %d, which the chart reserves for the envoy readiness listener on AWS NLB gateways. Use another port or set provider.aws.readinessListener: false." $.gateway.name $l.name $port) }}
{{- end }}
{{- end }}
{{- end }}

{{/*
Gateway readiness listener bootstrap - the EnvoyProxy bootstrap that adds the readiness
listener. drain_type MODIFY_ONLY keeps /healthcheck/fail from draining it, so it answers
until envoy exits.
*/}}
{{- define "gateway.readinessListenerBootstrap" -}}
type: Merge
value: |
  static_resources:
    listeners:
    - name: giantswarm-readiness
      address:
        socket_address:
          address: 0.0.0.0
          port_value: {{ include "gateway.readinessListenerPort" . }}
      drain_type: MODIFY_ONLY
      bypass_overload_manager: true
      filter_chains:
      - filters:
        - name: envoy.filters.network.http_connection_manager
          typed_config:
            "@type": type.googleapis.com/envoy.extensions.filters.network.http_connection_manager.v3.HttpConnectionManager
            stat_prefix: giantswarm-readiness
            route_config:
              virtual_hosts:
              - name: readiness
                domains:
                - "*"
                routes:
                - match:
                    path: {{ include "gateway.readinessListenerPath" . }}
                  direct_response:
                    status: 200
            http_filters:
            - name: envoy.filters.http.router
              typed_config:
                "@type": type.googleapis.com/envoy.extensions.filters.http.router.v3.Router
{{- end }}

{{/*
Gateway Shutdown defaults - computes provider-specific shutdown configuration
*/}}
{{- define "gateway.shutdownDefaults" -}}
{{- $shutdown := dict }}
{{- /* Set defaults for AWS NLBs */}}
{{- /*
  Drain timers are aligned so the node always outlives the NLB connection drain.

  The NLB health check targets envoy's own /healthz, since with PROXY protocol it
  cannot probe the health check node port. Envoy Gateway serves the pod readiness
  probe (19003 /ready) from the same health_check filter, so failing /healthz also
  makes the pod not serving. With externalTrafficPolicy: Local the node then has no
  local endpoint and refuses new connections until the NLB notices (~20-30s).

  The chart avoids that with its readiness listener (see gateway.readinessListener):
  the pod readiness probe moves to a listener /healthcheck/fail does not flip, so the
  pod stays serving for the drain. /healthz then fails after a 1s delay (kept above
  0, since Envoy Gateway only drains the listeners explicitly with a delay) and the
  NLB stops sending new flows at ~20s while envoy still accepts them.
  draining_interval_seconds (120s) then ends at ~140s, and a minDrainDuration of 180s
  keeps envoy (and therefore the node) alive until all in-flight NLB flows have moved
  off the node, avoiding RST/520 on node disruption. Without the readiness listener
  the delay stays at 30s, which at least keeps the pod serving for 30s.
*/}}
{{- if and (eq .provider "capa") (dig "provider" "aws" "useNetworkLoadBalancer" true .gateway) }}
{{- $_ := set $shutdown "healthCheckFailureDelay" (ternary "1s" "30s" (eq (include "gateway.readinessListener" .) "true")) }}
{{- $_ := set $shutdown "drainTimeout" "200s" }}
{{- $_ := set $shutdown "minDrainDuration" "180s" }}
{{- end }}
{{- $shutdown | toYaml }}
{{- end }}

{{/*
Gateway EnvoyDeployment defaults - computes provider-specific deployment configuration.
For AWS NLBs this ensures the pod's terminationGracePeriodSeconds stays above the
drain timeout, spreads the proxy pods one-per-node so each NLB instance target maps
to a single envoy, and starts all new proxy pods next to the ones they replace before
any old pod terminates.
*/}}
{{- define "gateway.envoyDeploymentDefaults" -}}
{{- $envoyDeployment := dict }}
{{- if and (eq .provider "capa") (dig "provider" "aws" "useNetworkLoadBalancer" true .gateway) }}
{{- $pod := dict }}
{{- /* Prefer one proxy pod per node so each NLB instance target maps to a single
       envoy, improving NLB health-checking and traffic distribution. The spread only
       counts pods of the same revision (pod-template-hash), and new pods prefer nodes
       that already run a proxy of the gateway: a rollout then replaces each proxy on
       its own node, Cilium switches the node to the new pod as soon as it is ready,
       and the NLB target never goes unhealthy. Selects pods by the owning-gateway
       labels Envoy Gateway stamps on the proxy pods. */}}
{{- $podAffinityTerm := dict
      "labelSelector" (dict "matchExpressions" (list
        (dict "key" "gateway.envoyproxy.io/owning-gateway-name" "operator" "In" "values" (list .gateway.name))
        (dict "key" "gateway.envoyproxy.io/owning-gateway-namespace" "operator" "In" "values" (list .namespace))
      ))
      "topologyKey" "kubernetes.io/hostname" }}
{{- $podAntiAffinityTerm := merge (dict "matchLabelKeys" (list "pod-template-hash")) (deepCopy $podAffinityTerm) }}
{{- $_ := set $pod "affinity" (dict
      "podAntiAffinity" (dict "preferredDuringSchedulingIgnoredDuringExecution" (list (dict "weight" 100 "podAffinityTerm" $podAntiAffinityTerm)))
      "podAffinity" (dict "preferredDuringSchedulingIgnoredDuringExecution" (list (dict "weight" 50 "podAffinityTerm" $podAffinityTerm)))) }}
{{- $_ := set $envoyDeployment "pod" $pod }}
{{- /* Replace all proxy pods at once, keeping the old ones until the new ones are
       ready, so a proxy that breaks during an Envoy Gateway upgrade is replaced as
       fast as possible. */}}
{{- $_ := set $envoyDeployment "strategy" (dict "type" "RollingUpdate" "rollingUpdate" (dict "maxSurge" "100%" "maxUnavailable" 0)) }}
{{- /* terminationGracePeriodSeconds has no dedicated field on EnvoyProxy, so patch it.
       It must stay above shutdown.drainTimeout (200s). */}}
{{- $podSpec := dict "terminationGracePeriodSeconds" 240 }}
{{- /* The readiness listener probe, see gateway.readinessListener. */}}
{{- if include "gateway.readinessListener" . }}
{{- $probe := dict "httpGet" (dict "path" (include "gateway.readinessListenerPath" .) "port" (include "gateway.readinessListenerPort" . | int)) }}
{{- $_ := set $podSpec "containers" (list (dict "name" "envoy" "readinessProbe" $probe)) }}
{{- end }}
{{- $_ := set $envoyDeployment "patch" (dict "type" "StrategicMerge" "value" (dict "spec" (dict "template" (dict "spec" $podSpec)))) }}
{{- end }}
{{- $envoyDeployment | toYaml }}
{{- end }}

{{/*
EnvoyProxy spec - shared spec output for EnvoyProxy resources
Takes: envoyProxyValues (dict with all the envoyProxy configuration)
*/}}
{{/*
Resolve effective errorPages config by merging gatewayClass defaults with per-gateway overrides.
Per-gateway values take precedence over gatewayClass values.
Takes: dict with "class" (gatewayClass.errorPages) and "gateway" ($gateway.errorPages)
*/}}
{{- define "errorPages.effective" -}}
{{- $class := .class | default dict }}
{{- $gateway := .gateway | default dict }}
{{- $effective := deepCopy $class }}
{{- $effective = mergeOverwrite $effective (deepCopy $gateway) }}
{{- $effective | toYaml }}
{{- end -}}

{{- define "envoyProxy.spec" -}}
provider:
  type: Kubernetes
  kubernetes:
    {{- with .envoyDeployment }}
    envoyDeployment:
      {{- toYaml . | nindent 6 }}
    {{- end }}
    {{- with .envoyService }}
    envoyService:
      {{- toYaml . | nindent 6 }}
    {{- end }}
    {{- with .envoyHpa }}
    envoyHpa:
      {{- toYaml . | nindent 6 }}
    {{- end }}
    {{- with .envoyPDB }}
    envoyPDB:
      {{- toYaml . | nindent 6 }}
    {{- end }}
    {{- with .envoyServiceAccount }}
    envoyServiceAccount:
      {{- toYaml . | nindent 6 }}
    {{- end }}
{{- with .logging }}
logging:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with .telemetry }}
telemetry:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with .bootstrap }}
bootstrap:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- if .concurrency }}
concurrency: {{ .concurrency }}
{{- end }}
{{- with .extraArgs }}
extraArgs:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- if .mergeGateways }}
mergeGateways: {{ .mergeGateways }}
{{- end }}
{{- with .shutdown }}
shutdown:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- if .mergeType }}
mergeType: {{ .mergeType }}
{{- end }}
{{- end }}
