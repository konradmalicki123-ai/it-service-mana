---
lab6_change:
  id: "chg-20261207T141029Z"
  candidate: "itsmlab.local/lab6-candidate:1055994cf68c"
  stable: "ghcr.io/swasik/svcdesk-v2-seeded:2.0.0"
  strategy: canary
  change_type: normal
  risk: medium
  rollback_plan: "Put the edge weight of svcdesk-canary back to a trace and send user traffic to svcdesk-stable 2.0.0. The stable container stays up, so rollback is a weight change."
  started: "2026-12-07T14:10:29Z"
  finished: "2026-12-07T14:10:59Z"
  outcome: rolled-back
  reason: "Canary /kb/search completions stalled at 40 while it still had weight. Treating that as a hang."
  actions:
    - at: "2026-12-07T14:10:29Z"
      action: "Read the gate: availability bad share 0.2000, latency bad share 0.2000, minimum 40 requests"
      autonomy: read-only
    - at: "2026-12-07T14:10:30Z"
      action: "Started the candidate container from the image given to this run"
      autonomy: closed-loop
    - at: "2026-12-07T14:10:34Z"
      action: "Shifted 10 percent of edge traffic onto the candidate for step 1"
      autonomy: closed-loop
    - at: "2026-12-07T14:10:59Z"
      action: "Read Prometheus canary /kb/search availability and latency for step 1"
      autonomy: read-only
    - at: "2026-12-07T14:10:59Z"
      action: "Roll traffic back to svcdesk-stable 2.0.0"
      autonomy: approve-then-act
      approval: "deploy.config.yaml gate, committed before this run"
---

Canary /kb/search completions stalled at 40 while it still had weight. Treating that as a hang.
