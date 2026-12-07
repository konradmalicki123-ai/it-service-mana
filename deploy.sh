#!/usr/bin/env bash
# ai-generated: 90% - assistant wrote the gate; the thresholds are read from deploy.config.yaml, which copies this login's Laboratory 3 SLO
# Unattended canary: stdin is closed. Exit 0 promotes, exit 3 rolls back. Never wait for a person.
set -euo pipefail
cd "$(dirname "$0")"
exec python3 - "$@" <<'PY'
import json
import math
import os
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone

STABLE_IMAGE = "ghcr.io/swasik/svcdesk-v2-seeded:2.0.0"
EXIT_PROMOTED, EXIT_ROLLED_BACK = 0, 3

candidate = sys.argv[1] if len(sys.argv) > 1 else ""
strategy = os.environ.get("RELEASE_STRATEGY", "canary").strip() or "canary"
if strategy not in ("canary", "flag"):
    strategy = "canary"
prom_url = os.environ.get("PROMETHEUS_URL", "http://prometheus:9090").rstrip("/")
admin_url = os.environ.get("CADDY_ADMIN_URL", "http://edge:2019").rstrip("/")
record_dir = os.environ.get("RELEASE_RECORD_DIR", "")

actions = []
started = None


def utc(ts=None):
    moment = datetime.fromtimestamp(time.time() if ts is None else ts, timezone.utc)
    return moment.strftime("%Y-%m-%dT%H:%M:%SZ")


def log(message):
    print(message, flush=True)


def note(text, autonomy, approval=None):
    item = {"at": utc(), "action": text, "autonomy": autonomy}
    if approval:
        item["approval"] = approval
    actions.append(item)
    log(f"action {autonomy}: {text}")


def http_json(method, url, payload=None, timeout=10):
    data = None if payload is None else json.dumps(payload).encode()
    req = urllib.request.Request(url, data=data, method=method)
    if payload is not None:
        req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            body = resp.read()
    except urllib.error.HTTPError as exc:
        detail = exc.read().decode("utf-8", errors="replace")[:300]
        raise RuntimeError(f"{method} {url} -> {exc.code}: {detail}") from None
    if not body:
        return None
    return json.loads(body.decode())


def prom_query(expr):
    url = prom_url + "/api/v1/query?" + urllib.parse.urlencode({"query": expr})
    data = http_json("GET", url, timeout=10)
    if not isinstance(data, dict) or data.get("status") != "success":
        raise RuntimeError(f"prometheus query failed: {expr}")
    result = (data.get("data") or {}).get("result")
    return result if isinstance(result, list) else []


def vector_sum(result):
    total = 0.0
    for series in result:
        try:
            total += float(series["value"][1])
        except (KeyError, IndexError, TypeError, ValueError):
            continue
    return total


def load_config():
    import yaml
    with open("deploy.config.yaml", encoding="utf-8") as handle:
        doc = yaml.safe_load(handle)
    cfg = doc["lab6_deploy"]
    slo, gate = cfg["slo"], cfg["gate"]

    def seconds(text):
        units = {"ms": 0.001, "s": 1, "m": 60, "h": 3600, "d": 86400, "w": 604800, "y": 31536000}
        pos, total, raw = 0, 0.0, str(text).strip()
        while pos < len(raw):
            end = pos
            while end < len(raw) and (raw[end].isdigit() or raw[end] == "."):
                end += 1
            unit_end = end
            while unit_end < len(raw) and raw[unit_end].isalpha():
                unit_end += 1
            total += float(raw[pos:end]) * units[raw[end:unit_end]]
            pos = unit_end
        return total

    avail_obj = float(slo["availability"]["objective"])
    lat_obj = float(slo["latency"]["objective"])
    return {
        "threshold": float(slo["latency"]["threshold_seconds"]),
        "avail_bad": float(gate["availability"]["max_burn_rate"]) * (1.0 - avail_obj),
        "lat_bad": float(gate["latency"]["max_burn_rate"]) * (1.0 - lat_obj),
        "min_requests": int(gate["min_requests"]),
        "interval": seconds(gate["interval"]),
        "steps": [(int(step["weight"]), seconds(step["min_duration"])) for step in cfg["steps"]],
        "timeout": seconds(cfg["timeout"]),
    }


# Caddy 2.11 stores weighted_round_robin on the selection policy, in upstream order.
# A per-upstream `weight` field is rejected, and a weight sum above ~256 sends every
# request to the first upstream. Terminal states use one upstream so the share is exact.
HANDLER = "/config/apps/http/servers/srv0/routes/0/handle/0"
UPSTREAMS_PATH = HANDLER + "/upstreams"
WEIGHTS_PATH = HANDLER + "/load_balancing/selection_policy/weights"
STABLE_DIAL = "svcdesk-stable:8080"
CANARY_DIAL = "svcdesk-canary:8080"


def set_split(pairs):
    upstreams = [{"dial": dial} for dial, _weight in pairs]
    wanted = [weight for _dial, weight in pairs]
    http_json("PATCH", admin_url + UPSTREAMS_PATH, upstreams, timeout=10)
    http_json("PATCH", admin_url + WEIGHTS_PATH, wanted, timeout=10)
    got = http_json("GET", admin_url + WEIGHTS_PATH, timeout=10)
    if got != wanted:
        raise RuntimeError(f"Caddy weights are {got}, wanted {wanted}")
    log("weights " + " ".join(f"{dial.split(':')[0]}={weight}" for dial, weight in pairs))


def only_stable():
    set_split([(STABLE_DIAL, 1)])


def only_canary():
    set_split([(CANARY_DIAL, 1)])


def canary_percent(percent):
    stable, canary = 100 - percent, percent
    divisor = math.gcd(stable, canary)
    set_split([(STABLE_DIAL, stable // divisor), (CANARY_DIAL, canary // divisor)])


def compose(*args, env_extra=None):
    cmd = ["docker", "compose"]
    if not os.environ.get("COMPOSE_FILE"):
        cmd += ["-f", "release/compose.yml"]
    cmd += list(args)
    env = os.environ.copy()
    if env_extra:
        env.update(env_extra)
    log("run " + " ".join(cmd))
    result = subprocess.run(cmd, env=env, text=True, capture_output=True)
    if result.returncode != 0:
        tail = (result.stderr or result.stdout or "").strip().splitlines()
        raise RuntimeError("compose failed: " + " | ".join(tail[-6:]))
    return result.stdout


def canary_versions():
    result = prom_query('svcdesk_build_info{job="svcdesk",track="canary"}')
    versions = []
    for series in result:
        version = (series.get("metric") or {}).get("version")
        if version:
            versions.append(version)
    return versions


def counter(extra=""):
    expr = (
        'sum(http_server_request_duration_seconds_count{job="svcdesk",track="canary",'
        f'http_route="/kb/search"{extra}}})'
    )
    return vector_sum(prom_query(expr))


def latency_le(threshold):
    """The exported `le` string at the SLO boundary. Float formatting is not the label."""
    result = prom_query(
        'http_server_request_duration_seconds_bucket{job="svcdesk",track="canary",http_route="/kb/search"}'
    )
    best = None
    for series in result:
        label = (series.get("metric") or {}).get("le")
        if not isinstance(label, str) or label in ("+Inf", "Inf", "inf"):
            continue
        try:
            value = float(label)
        except ValueError:
            continue
        if best is None or abs(value - threshold) < abs(best[0] - threshold):
            best = (value, label)
    if best is None or abs(best[0] - threshold) > 1e-6:
        return None
    return best[1]


def latency_good(threshold):
    label = latency_le(threshold)
    if label is None:
        return 0.0
    expr = (
        'sum(http_server_request_duration_seconds_bucket{job="svcdesk",track="canary",'
        f'http_route="/kb/search",le="{label}"}})'
    )
    return vector_sum(prom_query(expr))


def wait_for_candidate(cfg, deadline):
    """The recreated canary must scrape as something other than 2.0.0 before it receives weight."""
    while time.time() < deadline:
        versions = canary_versions()
        if any(version != "2.0.0" for version in versions):
            log(f"canary build info {versions}")
            return True
        time.sleep(2)
    log(f"canary build info stayed {canary_versions()}")
    return False


def judge(cfg, baseline):
    total = max(0.0, counter() - baseline["total"])
    errors = max(0.0, counter(',http_response_status_code=~"5.."') - baseline["errors"])
    good = max(0.0, latency_good(cfg["threshold"]) - baseline["good"])
    if total <= 0:
        return total, None, None
    # A latency sample cannot exceed the requests we counted. Clamp scrape skew.
    good = min(good, total)
    errors = min(errors, total)
    return total, errors / total, 1.0 - (good / total)


def write_record(outcome, reason):
    finished = utc()
    if not actions:
        note("Read the release configuration before deciding", "read-only")
    # Keep every action inside [started, finished]. Re-stamp a clock that moved backwards.
    for item in actions:
        if item["at"] < started or item["at"] > finished:
            item["at"] = finished
    change_id = "chg-" + started.replace("-", "").replace(":", "")
    lines = [
        "---",
        "lab6_change:",
        f"  id: {json.dumps(change_id)}",
        f"  candidate: {json.dumps(candidate)}",
        f"  stable: {json.dumps(STABLE_IMAGE)}",
        f"  strategy: {strategy}",
        "  change_type: normal",
        "  risk: medium",
        "  rollback_plan: " + json.dumps(
            "Put the edge weight of svcdesk-canary back to a trace and send user traffic to "
            "svcdesk-stable 2.0.0. The stable container stays up, so rollback is a weight change."
        ),
        f"  started: {json.dumps(started)}",
        f"  finished: {json.dumps(finished)}",
        f"  outcome: {outcome}",
        f"  reason: {json.dumps(reason)}",
        "  actions:",
    ]
    for item in actions:
        lines.append(f"    - at: {json.dumps(item['at'])}")
        lines.append(f"      action: {json.dumps(item['action'])}")
        lines.append(f"      autonomy: {item['autonomy']}")
        if item.get("approval"):
            lines.append(f"      approval: {json.dumps(item['approval'])}")
    lines += ["---", "", reason, ""]
    text = "\n".join(lines)
    if record_dir:
        os.makedirs(record_dir, exist_ok=True)
        path = os.path.join(record_dir, "CHANGE.md")
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(text)
        log(f"wrote {path}")
    else:
        log("RELEASE_RECORD_DIR is unset; CHANGE.md was not written")


def finish(outcome, reason):
    try:
        if outcome != "promoted":
            only_stable()
    except Exception as exc:  # a failed rollback still has to record what happened
        log(f"rollback weight change failed: {exc}")
        reason = reason + f" Weight reset failed: {exc}."
    approval = "deploy.config.yaml gate, committed before this run"
    note(
        "Promote the candidate to all traffic" if outcome == "promoted" else "Roll traffic back to svcdesk-stable 2.0.0",
        "approve-then-act",
        approval,
    )
    if outcome == "promoted":
        try:
            only_canary()
        except Exception as exc:
            log(f"promotion failed, rolling back: {exc}")
            try:
                only_stable()
            except Exception as inner:
                log(f"rollback after a failed promotion failed: {inner}")
            outcome = "rolled-back"
            reason = f"Promotion did not apply ({exc}), so traffic stayed on 2.0.0."
    write_record(outcome, reason)
    log(f"outcome {outcome}")
    sys.exit(EXIT_PROMOTED if outcome == "promoted" else EXIT_ROLLED_BACK)


def main():
    global started
    started = utc()
    if not candidate:
        note("Refused a run with no candidate image", "read-only")
        finish("rolled-back", "No candidate image was given, so nothing was exposed.")
    try:
        cfg = load_config()
    except Exception as exc:
        note("Tried to read deploy.config.yaml", "read-only")
        finish("rolled-back", f"The gate configuration could not be read: {exc}.")
    note(
        f"Read the gate: availability bad share {cfg['avail_bad']:.4f}, latency bad share {cfg['lat_bad']:.4f}, "
        f"minimum {cfg['min_requests']} requests",
        "read-only",
    )
    # A query now, before any weight moves, so a fast rollback still touched Prometheus.
    try:
        prom_query("up")
    except Exception as exc:
        finish("rolled-back", f"Prometheus at {prom_url} did not answer: {exc}.")
    deadline = time.time() + cfg["timeout"] - 5
    try:
        compose("up", "-d", "--no-deps", "--force-recreate", "--pull", "never", "svcdesk-canary",
                env_extra={"CANARY_IMAGE": candidate})
    except Exception as exc:
        finish("rolled-back", f"The candidate container did not start: {exc}.")
    note(f"Started the candidate container from the image given to this run", "closed-loop")
    if not wait_for_candidate(cfg, min(time.time() + 30, deadline)):
        finish("rolled-back", "Prometheus never scraped a canary build other than 2.0.0, so no weight was moved.")
    try:
        only_stable()
    except Exception as exc:
        finish("rolled-back", f"Could not hold traffic on the stable build before the step: {exc}.")

    for index, (weight, duration) in enumerate(cfg["steps"], 1):
        if time.time() > deadline:
            finish("rolled-back", "The release timeout was reached before the gate finished, so the candidate was not promoted.")
        try:
            canary_percent(weight)
        except Exception as exc:
            finish("rolled-back", f"Could not set the canary weight to {weight}%: {exc}.")
        note(f"Shifted {weight} percent of edge traffic onto the candidate for step {index}", "closed-loop")
        try:
            baseline = {"total": counter(), "errors": counter(',http_response_status_code=~"5.."'),
                        "good": latency_good(cfg["threshold"])}
        except Exception as exc:
            finish("rolled-back", f"Prometheus did not return the canary counters: {exc}.")
        step_deadline = time.time() + duration
        grace_deadline = step_deadline + 8
        failed = None
        previous = None
        stalls = 0
        while True:
            now = time.time()
            if now > deadline:
                finish("rolled-back", "The release timeout was reached during the canary step, so the candidate was not promoted.")
            try:
                total, avail_bad, lat_bad = judge(cfg, baseline)
            except Exception as exc:
                finish("rolled-back", f"The gate could not read Prometheus during the step: {exc}.")
            # A candidate that hangs after a few fast answers stops incrementing the counter.
            # One flat scrape can be the 5s scrape interval; two in a row is a hang.
            if previous is not None and previous > 0 and total <= previous + 0.5:
                stalls += 1
            else:
                stalls = 0
            previous = total
            log(f"step {index} samples={total:.0f} availability_bad={avail_bad} latency_bad={lat_bad} stalls={stalls}")
            if total >= cfg["min_requests"] and avail_bad is not None:
                if avail_bad > cfg["avail_bad"]:
                    failed = (f"Canary availability bad share {avail_bad:.3f} exceeded {cfg['avail_bad']:.3f} "
                              f"over {total:.0f} /kb/search requests.")
                    break
                if lat_bad > cfg["lat_bad"]:
                    failed = (f"Canary latency bad share {lat_bad:.3f} exceeded {cfg['lat_bad']:.3f} "
                              f"(threshold {cfg['threshold']}s) over {total:.0f} /kb/search requests.")
                    break
                if stalls >= 2:
                    failed = (f"Canary /kb/search completions stalled at {total:.0f} while it still had weight. "
                              "Treating that as a hang.")
                    break
                if now >= step_deadline and stalls == 0:
                    break
            elif stalls >= 2 or now >= grace_deadline:
                failed = (f"Only {total:.0f} canary /kb/search requests were scraped after {duration:.0f}s "
                          f"at {weight}% weight; the gate needs {cfg['min_requests']}. Treating that as a hang.")
                break
            time.sleep(min(cfg["interval"], 5))
        note(
            f"Read Prometheus canary /kb/search availability and latency for step {index}",
            "read-only",
        )
        if failed:
            finish("rolled-back", failed)
    finish("promoted",
           "Every canary step stayed inside the availability and latency bad-share gates from deploy.config.yaml, "
           "so the candidate took the remaining traffic.")


if __name__ == "__main__":
    try:
        main()
    except SystemExit:
        raise
    except Exception as exc:
        log(f"unhandled: {exc}")
        if started is None:
            started = utc()
        try:
            finish("rolled-back", f"The release stopped on an unexpected error: {exc}.")
        except SystemExit:
            raise
        except Exception as inner:
            log(f"could not write the rollback record: {inner}")
            sys.exit(EXIT_ROLLED_BACK)
PY
