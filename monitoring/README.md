# Watchdog safety alert recipes (TOOLS-1)

Recommended Prometheus alerts for the medik8s watchdog-safety features
(SNR `self-node-remediation` and SBR `storage-based-remediation` agents,
v1). The metric names are defined in Phase 1 so they stay stable across
phases; the agents expose them on their metrics endpoints.

| Alert | Severity | Meaning / action |
| ----- | -------- | ---------------- |
| `Medik8sWatchdogNowayoutDetected` | warning | A node's watchdog cannot ever be stopped once started (`medik8s_watchdog_nowayout{device}` == 1). An armed nowayout device reboots the node unconditionally if its agent dies. Review the node (`SNRWatchdogArmed`/`SBRWatchdogArmed` node condition) and set `watchdogNowayoutPolicy: Refuse` (or accept the risk explicitly with `AllowNowayout`). |
| `Medik8sWatchdogNowayoutHold` | warning | A node is in nowayout-hold: the armed nowayout watchdog could not be stopped, the agent pets it forever and fencing is suppressed (`medik8s_watchdog_nowayout_hold{node}` == 1). NOT a disarm - plan a controlled node reboot as part of the maintenance window. |
| `Medik8sWatchdogDisarmActive` | warning | A node has been in watchdog maintenance mode (fencing suppressed) for more than 24 hours (`medik8s_watchdog_disarm_active{node}` == 1). Cluster protection is knowingly absent; either the upgrade is stuck or the disarm was forgotten. |

For clusters without a Prometheus stack, the same states are visible as
Node conditions (`SNRWatchdogArmed`/`SBRWatchdogArmed`), node annotations
(`*/watchdog-state`, `*/watchdog-nowayout`), config-CR conditions
(`WatchdogsDisarmed`, `WatchdogsArmed`, `WatchdogDisarmBlocked`,
`WatchdogNowayoutDetected`) and events.

Apply with:

```
oc apply -f watchdog-safety-prometheusrule.yaml
```

The rule uses `medik8s.io/*` labels when available and plain alert names
otherwise; adjust the `namespace`/labels to your monitoring stack.
