#!/usr/bin/env bash
#
# disarm-all.sh / arm-all.sh entrypoint - see disarm-all.sh below.
#
# Copyright 2026.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
#
# Watchdog-safety runbook tool: live, cluster-wide disarm/re-arm of BOTH
# medik8s remediators (SNR + SBR) on a running cluster - no agent restarts,
# no evictions.
#
#   disarm: patches spec.watchdogMode=Disarmed on both config CRs and waits
#           for the strict WatchdogsDisarmed=True condition on each.
#   arm:    patches spec.watchdogMode=Armed and waits for WatchdogsArmed=True.
#
# On PartialDisarm it prints the affected node list with the planned-reboot
# action and exits NON-ZERO immediately - it never hangs waiting for a True
# that mixed hardware cannot produce. Same for stale reports
# (AgentReportsStale). Known limitation (v1, by design): the operation is
# not atomic across the two operators - the runbook says verify BOTH
# conditions before proceeding.
#
# Usage:
#   ./disarm-all.sh disarm [namespace]   # default namespace: openshift-workload-availability
#   ./disarm-all.sh arm    [namespace]
#
# Requires: oc (or kubectl), jq.

set -euo pipefail

MODE="${1:-}"
NAMESPACE="${2:-openshift-workload-availability}"
SNR_KIND=selfnoderemediationconfig
SBR_KIND=storagebasedremediationconfig
SNR_NAME=self-node-remediation-config
SBR_NAME="${SBR_CONFIG_NAME:-storage-based-remediation-config}"
TIMEOUT="${WAIT_TIMEOUT:-10m}"

if [[ "$MODE" != "disarm" && "$MODE" != "arm" ]]; then
    echo "Usage: $0 disarm|arm [namespace]" >&2
    exit 2
fi

if command -v oc >/dev/null 2>&1; then
    KCTL=oc
else
    KCTL=kubectl
fi

if ! command -v jq >/dev/null 2>&1; then
    echo "jq is required" >&2
    exit 2
fi

if [[ "$MODE" == "disarm" ]]; then
    SPEC_VALUE="Disarmed"
    CONDITION="WatchdogsDisarmed"
else
    SPEC_VALUE="Armed"
    CONDITION="WatchdogsArmed"
fi

# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------

patch_mode() {
    local kind="$1" name="$2"
    if ! "$KCTL" -n "$NAMESPACE" get "$kind" "$name" >/dev/null 2>&1; then
        echo "NOTE: $kind/$name not found in namespace $NAMESPACE - skipping (operator not installed?)"
        return 1
    fi
    echo ">>> patching $kind/$name: spec.watchdogMode=$SPEC_VALUE"
    "$KCTL" -n "$NAMESPACE" patch "$kind" "$name" --type=merge \
        -p "{\"spec\":{\"watchdogMode\":\"$SPEC_VALUE\"}}"
}

# wait_for_condition KIND NAME prints the condition's status and reason and
# returns 0 only when status=True. Non-True outcomes return non-zero
# IMMEDIATELY (never hangs on hardware that cannot produce True) - but only
# once the condition is generation-current AND the non-True outcome has been
# stable for a grace period: right after the patch the condition still
# reflects the PREVIOUS request, and a few seconds of Partial/Stale are part
# of every transition. Permanent outcomes (nowayout-hold nodes) persist
# forever and trip the grace period; the deadline still bounds everything.
wait_for_condition() {
    local kind="$1" name="$2"
    local deadline=$(( $(date +%s) + 600 ))  # 10 minutes, bounded
    local nontrue_since=0
    while :; do
        local json status reason generation observed
        json=$("$KCTL" -n "$NAMESPACE" get "$kind" "$name" -o json 2>/dev/null) || {
            echo "failed to read $kind/$name" >&2; return 3; }
        status=$(echo "$json" | jq -r --arg c "$CONDITION" \
            '[.status.conditions[]? | select(.type==$c)] | if length>0 then .[0].status else "missing" end')
        reason=$(echo "$json" | jq -r --arg c "$CONDITION" \
            '[.status.conditions[]? | select(.type==$c)] | if length>0 then .[0].reason else "missing" end')
        generation=$(echo "$json" | jq -r '.metadata.generation // 0')
        observed=$(echo "$json" | jq -r --arg c "$CONDITION" \
            '[.status.conditions[]? | select(.type==$c)] | if length>0 then .[0].observedGeneration else 0 end')
        if [[ "$status" == "True" && "$observed" == "$generation" ]]; then
            echo "    $kind/$name: $CONDITION=True ($reason)"
            return 0
        fi
        local current_gen=0
        if [[ "$observed" =~ ^[0-9]+$ && "$generation" =~ ^[0-9]+$ ]] && (( observed >= generation )); then
            current_gen=1
        fi
        if (( ! current_gen )); then
            # The rollup still reflects the previous request: the
            # transition is in flight, keep waiting.
            nontrue_since=0
        else
            if (( nontrue_since == 0 )); then
                nontrue_since=$(date +%s)
            fi
            if (( $(date +%s) - nontrue_since >= 60 )); then
                if [[ "$reason" == "PartialDisarm" || "$reason" == "PartialArm" ]]; then
                    print_partial "$json" "$kind/$name"
                    return 1
                fi
                if [[ "$reason" == "AgentReportsStale" ]]; then
                    echo "    $kind/$name: $CONDITION=$status/$reason (stable) - agent reports are" >&2
                    echo "    stale or missing; treat the fencing state as unknown for the listed" >&2
                    echo "    nodes. Investigate the agents (offline? restarting? API-partitioned?)" >&2
                    echo "    and re-run this tool." >&2
                    return 1
                fi
                echo "    $kind/$name: $CONDITION=$status/$reason (stable)" >&2
                return 1
            fi
        fi
        if (( $(date +%s) >= deadline )); then
            echo "    $kind/$name: timed out waiting for $CONDITION (status=$status reason=$reason)" >&2
            return 1
        fi
        sleep 5
    done
}

print_partial() {
    local json="$1" what="$2"
    echo "    $what: $CONDITION is False/Partial - NOT safe to proceed:" >&2
    local nodes
    nodes=$(echo "$json" | jq -r '.status.watchdog.nodes // {} |
        "still armed:    " + ((.armed // []) | join(", ")) + "\n" +
        "nowayout-hold:  " + ((.nowayoutHold // []) | join(", ")) + "\n" +
        "unknown state:  " + ((.unknown // []) | join(", ")) + "\n" +
        "unarmed by design: " + ((.armingBlocked // []) | join(", ")) + "\n" +
        "stale reports:  " + ((.stale // []) | join(", "))')
    echo "$nodes" | sed 's/^/        /' >&2
    echo "    ACTION: nodes in nowayout-hold cannot be disarmed (the watchdog keeps running;" >&2
    echo "    the agent pets it forever and fencing is suppressed). Plan a controlled node" >&2
    echo "    reboot for them as part of this maintenance window. Nodes that are still armed" >&2
    echo "    have not completed the disarm - check their agents." >&2
}

# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------

declare -a RESULTS=()
FAILED=0

for spec in "$SNR_KIND:$SNR_NAME" "$SBR_KIND:$SBR_NAME"; do
    kind="${spec%%:*}"
    name="${spec##*:}"
    if patch_mode "$kind" "$name"; then
        if wait_for_condition "$kind" "$name"; then
            RESULTS+=("$kind/$name: OK")
        else
            RESULTS+=("$kind/$name: FAILED")
            FAILED=1
            # Do NOT wait for the second operator once one is not True:
            # exit non-zero immediately with the actionable node list.
            break
        fi
    fi
done

echo
echo "==================== disarm-all: $MODE summary ===================="
for r in "${RESULTS[@]:-}"; do [[ -n "$r" ]] && echo "  $r"; done
if (( FAILED )); then
    echo "RESULT: NOT completed - see the node list above."
    echo "NOTE (v1 limitation): this tool is not atomic across operators - one"
    echo "operator may have completed while the other did not. The runbook says:"
    echo "verify BOTH conditions before proceeding with the upgrade."
    exit 1
fi
if [[ "$MODE" == "disarm" ]]; then
    echo "RESULT: all reporting watchdogs verified stopped. Safe to upgrade."
    echo "Remember: pause Node Healthcheck while disarmed, and re-arm with"
    echo "'$0 arm' + wait for WatchdogsArmed=True before unpausing."
else
    echo "RESULT: fencing restored on every reporting node."
fi
