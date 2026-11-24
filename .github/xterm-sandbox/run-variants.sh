#!/usr/bin/env bash
# Runs the sandbox probe in one pod per security setting and writes a results table.
# Usage: run-variants.sh <image> <rendered xterm deployment> <rendered xterm deployment with xterm.privileged=true>
set -euo pipefail
IMG="$1"; RENDER="$2"; RENDER_PRIVILEGED="$3"; NS=xterm-sandbox
OUT="${GITHUB_STEP_SUMMARY:-/dev/stdout}"
kubectl create namespace "$NS" >/dev/null 2>&1 || true

base='{"runAsUser":1001,"runAsGroup":1001,"runAsNonRoot":true,"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]}}'
unconfined=$(jq -c '. + {seccompProfile:{type:"Unconfined"}}' <<<"$base")
runtimedefault=$(jq -c '. + {seccompProfile:{type:"RuntimeDefault"}}' <<<"$base")
unmasked=$(jq -c '. + {procMount:"Unmasked"}' <<<"$unconfined")
unmasked_rd=$(jq -c '. + {procMount:"Unmasked"}' <<<"$runtimedefault")
userns_default_proc=$unconfined
chart_sc() { yq -o=json -I=0 '.spec.template.spec.containers[] | select(.name == "xterm") | .securityContext // {}' "$1"; }
chart_hostusers() { local v; v=$(yq '.spec.template.spec.hostUsers' "$1"); [[ "$v" == null ]] && v=true; echo "$v"; }
chart_sc_default=$(chart_sc "$RENDER"); chart_hu_default=$(chart_hostusers "$RENDER")
chart_sc_privileged=$(chart_sc "$RENDER_PRIVILEGED"); chart_hu_privileged=$(chart_hostusers "$RENDER_PRIVILEGED")

# name | hostUsers | container securityContext | probe mode | description
variants=(
  "privileged|true|{\"privileged\":true,\"runAsUser\":1001,\"runAsGroup\":1001}|fresh|privileged: true (the chart on dev)"
  "a-unconfined|true|$unconfined|fresh|drop ALL, no privilege escalation, seccomp Unconfined"
  "a-runtimedefault|true|$runtimedefault|fresh|drop ALL, no privilege escalation, seccomp RuntimeDefault"
  "b0-userns-default-proc|false|$userns_default_proc|fresh|a + hostUsers: false, /proc left masked"
  "b-userns-unmasked|false|$unmasked|fresh|a + hostUsers: false + procMount: Unmasked"
  "c-userns-unmasked-rd|false|$unmasked_rd|fresh|b with seccomp RuntimeDefault"
  "d-bind-proc|true|$unconfined|bind|a, with /proc bound instead of mounted (the agent's approach)"
  "chart-default|$chart_hu_default|$chart_sc_default|fresh|the chart's default xterm settings (hostUsers $chart_hu_default)"
  "chart-privileged|$chart_hu_privileged|$chart_sc_privileged|fresh|the chart with xterm.privileged=true (hostUsers $chart_hu_privileged)"
)

{
  echo "| variant | settings | sandbox | another uid-1001 process, seen from the sandbox | uid map, detail |"
  echo "|---|---|---|---|---|"
} >> "$OUT"

for v in "${variants[@]}"; do
  IFS='|' read -r name hostusers sc mode desc <<<"$v"
  pod=$(jq -n --arg name "$name" --arg img "$IMG" --arg mode "$mode" --argjson sc "$sc" --argjson hu "$hostusers" '{
    apiVersion: "v1", kind: "Pod", metadata: {name: $name},
    spec: {restartPolicy: "Never", hostUsers: $hu,
      containers: [{name: "probe", image: $img, imagePullPolicy: "Never", args: [$mode], securityContext: $sc,
                    volumeMounts: [{name: "work", mountPath: "/work"}]}],
      volumes: [{name: "work", emptyDir: {}}]}}')
  sandbox="-"; leak="-"; detail=""
  if ! err=$(kubectl -n "$NS" apply -f - <<<"$pod" 2>&1); then
    sandbox="rejected"; detail=$(tr '\n' ' ' <<<"$err" | cut -c1-240)
  else
    phase=""
    for _ in $(seq 1 90); do
      phase=$(kubectl -n "$NS" get pod "$name" -o jsonpath='{.status.phase}')
      [[ "$phase" == Succeeded || "$phase" == Failed ]] && break
      waiting=$(kubectl -n "$NS" get pod "$name" -o jsonpath='{.status.containerStatuses[0].state.waiting.reason}')
      [[ "$waiting" == CreateContainerError || "$waiting" == RunContainerError || "$waiting" == CreateContainerConfigError ]] && break
      sleep 2
    done
    log=$(kubectl -n "$NS" logs "$name" 2>&1 || true)
    echo "::group::$name"; echo "$pod" | jq -c .spec; echo "$log"
    kubectl -n "$NS" get pod "$name" -o jsonpath='{.status.containerStatuses[0].state}'; echo; echo "::endgroup::"
    if grep -q '^SANDBOX_OK' <<<"$log"; then
      sandbox="runs ($(grep '^SANDBOX_OK' <<<"$log" | cut -d' ' -f2-))"
    elif [[ -n "$log" ]]; then
      sandbox="fails"; detail=$(grep -v -E '^(OUTSIDE|BWRAP_EXIT)' <<<"$log" | tr '\n' ' ' | cut -c1-240 || true)
    else
      sandbox="pod did not start"
      events=$(kubectl -n "$NS" get events --field-selector "involvedObject.name=$name" -o jsonpath='{range .items[*]}{.reason}: {.message}{"\n"}{end}' | grep -v -E '^(Scheduled|Pulled): ' | tail -3 || true)
      echo "$events"
      detail=$(tr '\n' ' ' <<<"$events" | cut -c1-300)
    fi
    if grep -q '^LEAK' <<<"$log"; then leak="readable"; elif grep -q '^NO_LEAK' <<<"$log"; then leak="not readable"; fi
    if grep -q '^ARGV_VISIBLE' <<<"$log"; then leak="$leak; command line visible"; elif grep -q '^ARGV_HIDDEN' <<<"$log"; then leak="$leak; command line hidden"; fi
    grep -q '^UID_MAP' <<<"$log" && detail="$(grep '^UID_MAP' <<<"$log" | cut -c9-80) $detail"
  fi
  echo "| $name | $desc | $sandbox | $leak | ${detail//|/\\|} |" >> "$OUT"
  printf '%s\t%s\t%s\n' "$name" "$sandbox" "$leak" >> /tmp/xterm-sandbox-results.tsv
  kubectl -n "$NS" delete pod "$name" --wait=false >/dev/null 2>&1 || true
done

# The chart's default must run the shell without exposing another process's environment or command line.
row=$(grep -P '^chart-default\t' /tmp/xterm-sandbox-results.tsv)
if [[ "$row" != *"runs ("* || "$row" != *"not readable; command line hidden"* ]]; then
  echo "::error::the chart's default xterm settings do not run the sandbox cleanly: $row"
  exit 1
fi
echo "chart default OK: $row"
