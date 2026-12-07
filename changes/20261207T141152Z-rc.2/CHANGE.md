---
lab6_change:
  id: "chg-20261207T141152Z"
  candidate: "itsmlab.local/lab6-candidate:0257e881e88d"
  stable: "ghcr.io/swasik/svcdesk-v2-seeded:2.0.0"
  strategy: canary
  change_type: normal
  risk: medium
  rollback_plan: "Put the edge weight of svcdesk-canary back to a trace and send user traffic to svcdesk-stable 2.0.0. The stable container stays up, so rollback is a weight change."
  started: "2026-12-07T14:11:52Z"
  finished: "2026-12-07T14:12:19Z"
  outcome: promoted
  reason: "Every canary step stayed inside the availability and latency bad-share gates from deploy.config.yaml, so the candidate took the remaining traffic."
  actions:
    - at: "2026-12-07T14:11:52Z"
      action: "Read the gate: availability bad share 0.2000, latency bad share 0.2000, minimum 40 requests"
      autonomy: read-only
    - at: "2026-12-07T14:11:52Z"
      action: "Started the candidate container from the image given to this run"
      autonomy: closed-loop
    - at: "2026-12-07T14:11:58Z"
      action: "Shifted 10 percent of edge traffic onto the candidate for step 1"
      autonomy: closed-loop
    - at: "2026-12-07T14:12:19Z"
      action: "Read Prometheus canary /kb/search availability and latency for step 1"
      autonomy: read-only
    - at: "2026-12-07T14:12:19Z"
      action: "Promote the candidate to all traffic"
      autonomy: approve-then-act
      approval: "deploy.config.yaml gate, committed before this run"
---

Every canary step stayed inside the availability and latency bad-share gates from deploy.config.yaml, so the candidate took the remaining traffic.
