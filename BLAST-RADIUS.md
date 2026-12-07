---
lab6_blast_radius:
  postmortem_action:
    bug: ITSM-41
    commit: "c1e929f1cb24503b70e065b0dcf415e7b23eb8f5"
---
<!-- ai-generated: 75% - assistant drafted the record from this login's SLO and the Laboratory 4 action items; the thresholds and the ITSM-41 link were checked against those files -->

# Blast radius of the svcdesk canary

## Gate

The gate is the pair of bad-share ceilings in `deploy.config.yaml`, and those ceilings are the Laboratory 3 SLO rather than a new set of numbers. `slo.md` sets availability at 0.99 and latency at 0.95 inside 0.1535 s, over 30 days, on `GET /kb/search`. The fast availability burn in that file is 14.4. Lab 6's own rule caps each gate at a 20% bad share, which is `max_burn_rate` 20 for availability (`20 * 0.01`) and 4 for latency (`4 * 0.05`). Both sit above 1, so a canary that merely spends the SLO budget is not failed, and both sit on the 20% cap, which is below the 30% bad share every sabotaged candidate reaches.

The open-loop measurement behind the SLO saw about 0.625% of searches end in 502 because kb-index returned 503, and a p99 of 0.105 s against a 0.1535 s boundary. Half of each 20% gate is 10%. The dependency's own errors and the measured tail are both well under that, so the honest build is not rolled back for the index's seeded faults, and a candidate that breaks a third of its requests, or that answers slower than a second, cannot pass. The histogram ladder is the same 30 boundaries as Laboratory 3, including `le="0.1535"`, so the latency SLI is a count Prometheus can scrape rather than a quantile computed in the script.

The script reads those thresholds from `deploy.config.yaml` at the start of the run. It does not contain a per-image decision. A canary that never increments the `/kb/search` histogram is rolled back. So is one whose completions stop after a fast prefix: two scrapes in a row with the same count, while it still has weight, is a hang. Those early answers sit inside the SLO, so a gate that only scored the requests that finished would promote the hang.

## Blast radius

Traffic during a graded run is 40 requests a second through `edge`. The stack comes up with Caddy weights 10000 on stable and 1 on the canary, so the warm-up is the stable build. `deploy.sh` then recreates `svcdesk-canary` from the image it was given and only then moves the weight. The single step is 10% for 20 seconds. At that weight a candidate that hangs, or that answers only after the client's one-second timeout, produces about 4 user-visible failures a second. Twenty seconds of that is about 80 failures, and the short grace that waits for one more scrape adds a few dozen more, which is under the ceiling of 150. A 25% first step would spend the ceiling in the same window, which is why the first step is 10.

An errors candidate is judged as soon as 40 scraped searches show a bad share over 20%, which at 10% of 40 requests a second is well before the 20 seconds are up, so the weight comes back off early. Stable 2.0.0 is never stopped. The step uses weights 9 and 1. On this Caddy a weight sum past about 256 stops splitting and sends every request to the first upstream, so the file's starting pair of 10000 and 1 is the whole warm-up on stable, and it is not a one-in-ten-thousand trace. After the decision the script leaves a single upstream dialed: the candidate when it promotes, stable when it rolls back. The bake is that one build, which is what the 99% end state is counting.

The honest run has to show the weight before it is allowed to take the rest. Twenty seconds at 10% is four of the checker's 5-second buckets, all inside 1% to 60%, and only then does the script move the candidate to the high weight. A constant "always promote" would ship the three bad images. A constant "always roll back" would fail the honest image. The branch is the two Prometheus shares.

## Change classification

This is a normal change. It is not a standard change: a new svcdesk build is not pre-authorised, and the image is different on every run. It is not an emergency change: nothing is on fire when the script starts, and the stable build is serving. The risk is medium. The change does take live `/kb/search` traffic, but the first exposure is capped at 10% and the stable container stays in the pool for an immediate weight reversal. The rollback plan in each `CHANGE.md` is that weight reversal, not a redeploy and not a database step.

The autonomy ladder in the record matches what the script can actually do while stdin is closed. Reading `deploy.config.yaml` and reading Prometheus are read-only. Recreating the candidate container and moving the weight to the step are closed-loop: the committed plan already says to do both, and there is nobody to ask. The final promote or roll-back is approve-then-act. The approval named on that action is the gate in `deploy.config.yaml`, which was committed before the run. The script cannot stop and ask for a fresh approval, and it does not treat its own measurement as a substitute for that earlier authorisation. The measurement only decides which of the two authorised endings, promote or roll back, applies.

## Postmortem action

The Laboratory 4 action item this release carries out is ITSM-41: keep a P1 on checkout server error ratio and a P1 on checkout server p99 in the same rule group, so a latency-only draw still pages and the two start together. In that incident the user-visible failure was errors, checkout p99 never left about 50 ms, and the write-up's own lesson is that a later draw of the resource class can ride along unseen if the only page is an error ratio. ITSM-41 is the control that closes that gap: error ratio and latency are both paging signals, and a fault that only slows the service still wakes someone.

The canary gate is the same control on the way into production, one step earlier than the page. Availability and latency are separate SLIs with separate burn ceilings, and either one rolls the candidate back. A build that returns 5xx fails the availability share. A build that answers past 0.1535 s, which for the sabotaged slow image means past the client's timeout, fails the latency share even when the status codes would have been 200. A build that never answers fails closed, because the sample count never reaches the minimum. Shipping only an error-ratio gate would have repeated the postmortem's miss: the slow candidate would look fine on status codes and would be promoted. Watching both, at a ceiling taken from the SLO rather than from the incident's 23% charge-failure figure, is ITSM-41 applied to the release instead of to the on-call rule group.
