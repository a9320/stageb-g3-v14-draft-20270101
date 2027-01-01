#!/bin/bash
# G3 S06 v1.4: BUILD retry with LEGACY builder (DOCKER_BUILDKIT=0 docker build --network=host) + precheck + fixed long timeout
# (GPT建议137; run g3-r3-20270101). Changes vs g3_build_v13.sh (v1.3):
#  (A) builder = classic/legacy builder: `timeout ... env DOCKER_BUILDKIT=0 docker build --network=host ...` (no buildx, no
#      `--allow network.host`, no `--load`, no entitlement classification); precheck first (g3_s06_precheck_v14.sh);
#  (B) no `docker buildx version` / `docker buildx inspect` calls in S06 (not BuildKit);
#  (C) legacy output parsing (Step N/M / Running in / Removed|Removing intermediate container / Using cache / Successfully built /
#      Successfully tagged) -> build-output-summary.json + cache-notes.txt;
#  (D) cache semantics: legacy layer cache hits (`Using cache` lines) are recorded; a cache hit is NOT a from-scratch
#      verification (BuildKit "Build cache" in `docker system df` is a different cache store and is NOT the legacy cache);
#  (E) failure semantics: rc=124/137 timeout, other rc failure, partial image tag present/absent, residual intermediate
#      containers recorded (never removed/pruned); image identity cross-check (inspect Id vs `Successfully built` prefix);
#  (F) `--network=host` scope: legacy builder applies it to RUN instructions (`--network string  Set the networking mode
#      for the RUN instructions during build`); evidence = proxy.log requests made from RUN containers + `Running in` lines.
set -u
EV="/mnt/d/desk-top/NVIDIA DGX Spark黑客松/ic27-tmp/g3-r3-20270101"
OUT="$EV/03-image/build-v14"; IO="$EV/03-image/image-inspect"; mkdir -p "$OUT" "$IO"
fail(){ echo "STOP: $1" | tee -a "$OUT/build.log"; post_reconcile "FAIL:$1"; exit 1; }

post_reconcile(){
  local why="${1:-}"
  # Read-only post-build evidence (collected on success AND failure; no prune/rm/rmi)
  {
    echo "== post-build read-only reconciliation (v1.4, legacy builder) =="
    date -Iseconds
    echo "reason=$why"
    echo "-- ss -lntup --"; ss -lntup 2>&1 || true
    echo "-- docker ps -a --no-trunc --"; timeout 15s docker ps -a --no-trunc 2>&1 || true
    echo "-- docker images -a --digests --no-trunc --"; timeout 15s docker images -a --digests --no-trunc 2>&1 || true
    echo "-- docker network ls --"; timeout 15s docker network ls 2>&1 || true
    echo "-- docker volume ls --"; timeout 15s docker volume ls 2>&1 || true
    echo "-- docker system df -v --"; timeout 15s docker system df -v 2>&1 || true
  } > "$OUT/post-build-reconcile.txt" 2>&1
  # P1-6 (GPT建议129): listener after-snapshot + diff on BOTH success and failure paths
  ss -lntup > "$OUT/ss-after.txt" 2>&1 || true
  if [ -f "$OUT/ss-before.txt" ]; then
    diff <(sort "$OUT/ss-before.txt") <(sort "$OUT/ss-after.txt") > "$OUT/ss-diff.txt" 2>&1 || true
  else
    echo "ss-before.txt missing -> diff not possible" > "$OUT/ss-diff.txt"
  fi
  timeout 15s docker ps -a --no-trunc > "$OUT/containers-after.txt" 2>&1 || true
  timeout 15s docker images -a --digests --no-trunc > "$OUT/images-after.txt" 2>&1 || true
  timeout 15s docker system df -v > "$OUT/df-after.txt" 2>&1 || true
  python3 - "$OUT/containers-before.txt" "$OUT/containers-after.txt" "$OUT/residual-containers.json" "$OUT/intermediate-containers.txt" <<'PY'
import json, sys, re
bp, ap, jp, tp = sys.argv[1:5]
def ids(p):
    out = []
    try:
        for l in open(p, encoding="utf-8", errors="replace").read().splitlines()[1:]:
            m = re.match(r"^([0-9a-f]{12,64})\s+(.*)$", l.strip())
            if m: out.append((m.group(1), l.strip()))
    except Exception:
        pass
    return out
b = ids(bp); a = ids(ap); bset = {x[0] for x in b}
new = [x for x in a if x[0] not in bset]
json.dump({"before_count": len(b), "after_count": len(a), "new_ids": [x[0] for x in new],
           "new_rows": [x[1] for x in new], "residual_containers": len(new),
           "note": "containers present after build that were not present before (legacy builder intermediate containers on failure/timeout); recorded only, never removed/pruned"},
          open(jp, "w", encoding="utf-8"), ensure_ascii=False, indent=2)
with open(tp, "w", encoding="utf-8") as f:
    f.write("residual_containers=%d\n" % len(new))
    for cid, row in new:
        f.write("container=%s row=%s\n" % (cid, row))
print("residual_containers=%d" % len(new))
PY
  python3 - "$EV/01-network/allowlist-build/proxy.log" "$OUT/proxy-summary.json" <<'PY'
import sys, json, time
ALLOW = {"httpbin.org","download.docker.com","archive.ubuntu.com","security.ubuntu.com",
         "dl-cdn.alpinelinux.org","cdn.alpinelinux.org","pypi.org","files.pythonhosted.org"}
conn_end, deny, allowed, deny_by_decision = {}, {}, {}, {}
parse_errors = 0; lines_read = 0
import os
log_exists = os.path.isfile(sys.argv[1])
# proxy v1.1.3 decision vocabulary (read from /root/g3/g3_allowlist_proxy.py): allowed / bad_request / deny_method /
# deny_not_allowlisted / deny_port / upstream_error. Only "allowed" is a permitted outbound; every other decision is
# recorded (never silently dropped, never counted as a successful connection).
try:
    for line in open(sys.argv[1], encoding="utf-8", errors="replace"):
        if not line.strip():
            continue
        lines_read += 1
        try: j = json.loads(line)
        except Exception:
            parse_errors += 1; continue
        ev = j.get("event")
        if ev in ("normal_eof","idle_timeout_close","relay_error"):
            h = (j.get("target") or "").rsplit(":",1)[0]
            d = conn_end.setdefault(h, {"events": {}, "bytes_upstream_to_client": 0})
            d["events"][ev] = d["events"].get(ev, 0) + 1
            d["bytes_upstream_to_client"] += j.get("bytes_upstream_to_client", 0)
        elif "decision" in j:
            dec, host = j.get("decision"), j.get("host")
            if dec == "allowed":
                allowed[host] = allowed.get(host, 0) + 1
            else:
                deny[host] = deny.get(host, 0) + 1
                dd = deny_by_decision.setdefault(dec, {}); dd[host] = dd.get(host, 0) + 1
except FileNotFoundError:
    pass
# P1-7 (GPT建议129): BOTH connection-end targets AND allowed decisions must be inside the BUILD allowlist
unexpected = sorted(set(h for h in conn_end if h not in ALLOW) | set(h for h in allowed if h not in ALLOW))
if not log_exists or lines_read == 0:
    status = "INCOMPLETE"          # missing/empty log is never a PASS
elif parse_errors > 0:
    status = "INCOMPLETE"          # unparseable lines present -> cannot vouch for the summary
elif unexpected:
    status = "FAIL"
else:
    status = "PASS"
res = {"log_path": sys.argv[1], "log_exists": log_exists, "lines_read": lines_read, "parse_errors": parse_errors,
       "connection_end_targets": conn_end, "allowed_decisions": allowed, "denied_targets": deny,
       "denied_by_decision": deny_by_decision, "unexpected_targets": unexpected, "status": status,
       "note": "denied/other decisions (bad_request, deny_*, upstream_error) are recorded separately and are NOT counted as successful outbound connections; missing/empty/unparseable log -> INCOMPLETE, never PASS"}
json.dump(res, open(sys.argv[2], "w", encoding="utf-8"), ensure_ascii=False, indent=2)
print("proxy conn_end=%s deny=%s unexpected=%s" % (sorted(conn_end), sorted(deny), unexpected))
PY
}

# ---- A. precheck first (fail-closed) ----
bash "$EV/scripts/g3_s06_precheck_v14.sh"
PRC=$?
if [ "$PRC" -ne 0 ]; then
    {
      echo "build_rc=BLOCKED_ENV"
      echo "BUILD_RESULT=BLOCKED_ENV"
      echo "precheck_failed rc=$PRC"
    } > "$OUT/build-result.txt"
    echo "build_rc=BLOCKED_ENV" > "$OUT/build_rc.txt"
    echo "precheck_failed rc=$PRC" >> "$OUT/build.log"
    exit 1
fi

# ---- B. no S07 fallback: Dockerfile.effective + build-context must already exist ----
[ -f "$EV/04-compose/Dockerfile.effective" ] || fail "BLOCKED_ENV: Dockerfile.effective missing; S06 must not execute S07"
[ -d /root/g3-r3/build-context ] || fail "BLOCKED_ENV: build-context missing"

ss -lntup > "$OUT/ss-before.txt" 2>&1 || true

# ---- C. read-only before snapshots (containers for residual-intermediate-container diff; images/df for resources) ----
timeout 15s docker ps -a --no-trunc > "$OUT/containers-before.txt" 2>&1 || true
timeout 15s docker images -a --digests --no-trunc > "$OUT/images-before.txt" 2>&1 || true
timeout 15s docker system df -v > "$OUT/df-before.txt" 2>&1 || true

# legacy builder availability + network flag scope snapshot at build time (read-only; client-side help, no daemon change)
DOCKER_BUILDKIT=0 docker build --help > "$OUT/legacy-build-help.txt" 2>&1
LHELP_RC=$?
echo "legacy_build_help_rc=$LHELP_RC" >> "$OUT/legacy-build-help.txt"
{
  echo "builder_type=legacy (DOCKER_BUILDKIT=0 docker build)"
  echo "docker_client_version=$(docker version --format '{{.Client.Version}}' 2>/dev/null || echo UNKNOWN)"
  echo "docker_server_version=$(docker version --format '{{.Server.Version}}' 2>/dev/null || echo UNKNOWN)"
  echo "buildkit_env=0"
  echo "buildx_used=false"
  echo "allow_flag_used=false"
  echo "load_flag_used=false"
  echo "entitlement=not_applicable_legacy_builder"
  echo "network_flag_scope=$(grep -E -- '--network string' "$OUT/legacy-build-help.txt" | sed 's/^[[:space:]]*//')"
} > "$OUT/builder-evidence.txt" 2>&1

# ---- D. fixed build command: legacy builder + host network for RUN + fixed proxy build args + timeout 10740s ----
T0=$(date +%s.%N); S0=$(date -Iseconds)
timeout --signal=TERM --kill-after=45s 10740s env DOCKER_BUILDKIT=0 docker build --network=host \
  --build-arg HTTP_PROXY=http://127.0.0.1:18080 \
  --build-arg HTTPS_PROXY=http://127.0.0.1:18080 \
  --build-arg NO_PROXY=localhost,127.0.0.1 \
  -f "$EV/04-compose/Dockerfile.effective" \
  -t bench-pilot-flagcmd/web_flag:g3 \
  /root/g3-r3/build-context/ > "$OUT/build.log" 2>&1
BRC=$?
T1=$(date -Iseconds); SEC=$(awk -v a="$T0" -v b="$(date +%s.%N)" 'BEGIN{printf "%.2f", b-a}')
echo "build_rc=$BRC" > "$OUT/build_rc.txt"
{
  echo "build_start=$S0"
  echo "build_end=$T1"
  echo "build_elapsed_s=$SEC"
  echo "build_rc=$BRC"
} > "$OUT/build-timing.txt"

# ---- E. legacy output parsing (recorded on success AND failure) ----
python3 - "$OUT/build.log" "$OUT/build-output-summary.json" <<'PY'
import json, re, sys, os
logp, outp = sys.argv[1], sys.argv[2]
txt = open(logp, encoding="utf-8", errors="replace").read() if os.path.isfile(logp) else ""
lines = txt.splitlines()
step_re = re.compile(r"^Step\s+(\d+)/(\d+)\s*:\s*(.*)$")
steps = []
using_cache_steps = []
running_in = []
removing = []
built_ids = []
tagged = []
errors = []
for l in lines:
    m = step_re.match(l)
    if m:
        steps.append({"step": int(m.group(1)), "total": int(m.group(2)), "label": m.group(3)[:200]})
        continue
    if "Using cache" in l and steps:
        using_cache_steps.append("Step %d/%d : %s" % (steps[-1]["step"], steps[-1]["total"], steps[-1]["label"]))
    m = re.search(r"--->\s*Running in\s+([0-9a-f]{12,64})", l)
    if m: running_in.append(m.group(1))
    m = re.search(r"Remov(?:ing|ed) intermediate container\s+([0-9a-f]{12,64})", l)
    if m: removing.append(m.group(1))
    m = re.match(r"^Successfully built\s+([0-9a-f]{12,64})\s*$", l.strip())
    if m: built_ids.append(m.group(1))
    m = re.match(r"^Successfully tagged\s+(\S+)\s*$", l.strip())
    if m: tagged.append(m.group(1))
    if re.match(r"^(ERROR|error:|Error:)", l.strip()) or "failed to solve" in l.lower():
        errors.append(l.strip()[:300])
res = {"log_path": logp, "log_bytes": len(txt.encode("utf-8", "replace")), "log_lines": len(lines),
       "builder_type": "legacy", "steps_seen": len(steps), "steps_total": (steps[-1]["total"] if steps else None),
       "last_step": (steps[-1] if steps else None), "using_cache_lines": len(using_cache_steps),
       "using_cache_steps": using_cache_steps, "running_in_ids": running_in, "running_in_count": len(running_in),
       "removing_intermediate_ids": removing, "removing_intermediate_count": len(removing),
       "successfully_built_ids": built_ids, "successfully_tagged": tagged,
       "successfully_tagged_target": any(t == "bench-pilot-flagcmd/web_flag:g3" for t in tagged),
       "error_lines": errors[:20], "error_line_count": len(errors),
       "note": "legacy builder output vocabulary; 'Using cache' = classic layer cache hit (reused layer, NOT proof the step executed in this run); BuildKit output markers (exporting/load) do not apply"}
json.dump(res, open(outp, "w", encoding="utf-8"), ensure_ascii=False, indent=2)
print("parsed steps=%d cache_lines=%d built=%s tagged=%s running_in=%d removing=%d" % (
    len(steps), len(using_cache_steps), built_ids[-1] if built_ids else None, res["successfully_tagged_target"], len(running_in), len(removing)))
PY
CACHE_HITS=$(python3 -c "import json;print(json.load(open('$OUT/build-output-summary.json'))['using_cache_lines'])" 2>/dev/null || echo -1)
{
  echo "cache_hit_lines=$CACHE_HITS"
  echo "cache_semantics=legacy builder layer cache: 'Using cache' means the step reused an existing layer from the classic builder layer cache; a cache hit does NOT prove the step executed in this run and is never presented as full from-scratch build verification."
  echo "buildkit_cache_note=BuildKit 'Build cache' shown by 'docker system df -v' is a separate cache store and is NOT the legacy builder layer cache; it is recorded for resources only."
  echo "cache_hit_steps=$(python3 -c "import json;print(' | '.join(json.load(open('$OUT/build-output-summary.json'))['using_cache_steps']))" 2>/dev/null || echo '')"
} > "$OUT/cache-notes.txt" 2>&1

# ---- F. failure / timeout semantics (rc != 0): partial image + residual intermediate containers recorded, NEVER removed ----
if [ "$BRC" -ne 0 ]; then
  if [ "$BRC" -eq 124 ]; then RES="BUILD_TIMEOUT rc=124"
  elif [ "$BRC" -eq 137 ]; then RES="BUILD_TIMEOUT_KILL rc=137"
  else RES="BUILD_FAILED rc=$BRC"; fi
  PARTIAL=0; PARTIAL_ID=""
  if timeout 15s docker image inspect bench-pilot-flagcmd/web_flag:g3 >/dev/null 2>&1; then
    PARTIAL=1
    PARTIAL_ID=$(timeout 15s docker image inspect --format '{{.Id}}' bench-pilot-flagcmd/web_flag:g3 2>/dev/null || echo "")
    echo "$PARTIAL_ID" > "$OUT/partial-image-id.txt"
  fi
  { echo "partial_image_tag_present=$PARTIAL"; echo "partial_image_id=${PARTIAL_ID:-none}"; } > "$OUT/partial-image.txt"
  post_reconcile "$RES"
  RESID=$(python3 -c "import json;print(json.load(open('$OUT/residual-containers.json'))['residual_containers'])" 2>/dev/null || echo -1)
  {
    echo "build_rc=$BRC"
    echo "build_elapsed_s=$SEC"
    echo "build_result=$RES"
    cat "$OUT/partial-image.txt"
    echo "cache_hit_lines=$CACHE_HITS"
    echo "residual_containers=$RESID"
    echo "BUILD_RESULT=$RES"
  } > "$OUT/build-result.txt"
  exit 1
fi

# ---- G. success path: image identity + evidence gate ----
timeout 15s docker image inspect --format '{{.Id}}' bench-pilot-flagcmd/web_flag:g3 > "$OUT/built-image-id.txt" 2>&1
INS_RC=$?
if [ "$INS_RC" -ne 0 ] || [ -z "$(tr -d '[:space:]' < "$OUT/built-image-id.txt")" ]; then
  echo "BUILD_RESULT=BUILD_EVIDENCE_GATE_FAILED" > "$OUT/build-result.txt"
  echo "reason=built_image_inspect_failed rc=$INS_RC" >> "$OUT/build-result.txt"
  post_reconcile "BUILD_EVIDENCE_GATE_FAILED: inspect rc=$INS_RC"
  exit 1
fi
timeout 15s docker image inspect bench-pilot-flagcmd/web_flag:g3 > "$IO/image-inspect-web_flag.json" 2>&1
post_reconcile "BUILD_EVIDENCE_GATE_PENDING"
python3 - "$OUT" <<'PY'
import json, sys, os
o = sys.argv[1]
def rd(p):
    try: return open(os.path.join(o, p), encoding="utf-8", errors="replace").read().strip()
    except Exception: return ""
bid = rd("built-image-id.txt").replace("sha256:", "").strip()
out_sum = json.load(open(os.path.join(o, "build-output-summary.json"), encoding="utf-8"))
out_ids = out_sum.get("successfully_built_ids") or []
out_id = out_ids[-1] if out_ids else ""
match = bool(bid and out_id and (bid == out_id or bid.startswith(out_id) or out_id.startswith(bid[:12])))
proxy = json.load(open(os.path.join(o, "proxy-summary.json"), encoding="utf-8"))
proxy_status = proxy.get("status", "INCOMPLETE")
resid = json.load(open(os.path.join(o, "residual-containers.json"), encoding="utf-8"))["residual_containers"]
cache_hits = out_sum.get("using_cache_lines", -1)
checks = {
    "image_inspect_ok": bool(bid),
    "build_output_successfully_built_present": bool(out_id),
    "image_id_prefix_match": match,
    "successfully_tagged_target": bool(out_sum.get("successfully_tagged_target")),
    "steps_seen_ge_1": out_sum.get("steps_seen", 0) >= 1,
    "residual_containers_zero_on_success": resid == 0,
    "proxy_summary_pass": proxy_status == "PASS",
    "cache_hits_recorded": isinstance(cache_hits, int) and cache_hits >= 0,
}
ok_base = all(v for k, v in checks.items() if k != "cache_hits_recorded")
if not ok_base:
    verdict = "BUILD_EVIDENCE_GATE_FAILED"
elif cache_hits > 0:
    verdict = "BUILD_OK_WITH_CACHE_HITS"
else:
    verdict = "BUILD_OK"
res = {"checks": checks, "built_image_id": "sha256:" + bid if bid else "", "build_output_image_id": out_id,
       "proxy_summary_status": proxy_status, "residual_containers": resid, "cache_hit_lines": cache_hits,
       "cache_hit_steps": out_sum.get("using_cache_steps", []), "verdict": verdict,
       "note": "BUILD_OK = rc=0 + identity/tag/steps + 0 residual containers + proxy PASS + 0 cache hits; BUILD_OK_WITH_CACHE_HITS = same but cache hits present (recorded, NOT a from-scratch build verification); BUILD_EVIDENCE_GATE_FAILED = rc=0 but evidence gate failed"}
json.dump(res, open(os.path.join(o, "build-evidence-gate.json"), "w", encoding="utf-8"), ensure_ascii=False, indent=2)
print("verdict=%s checks=%s" % (verdict, json.dumps(checks)))
PY
VERDICT=$(python3 -c "import json;print(json.load(open('$OUT/build-evidence-gate.json'))['verdict'])" 2>/dev/null || echo BUILD_EVIDENCE_GATE_FAILED)
PS=$(python3 -c "import json;print(json.load(open('$OUT/proxy-summary.json'))['status'])" 2>/dev/null || echo INCOMPLETE)
RESID=$(python3 -c "import json;print(json.load(open('$OUT/residual-containers.json'))['residual_containers'])" 2>/dev/null || echo -1)
{
  echo "build_rc=0"
  echo "build_elapsed_s=$SEC"
  echo "built_image_id=$(cat "$OUT/built-image-id.txt")"
  echo "build_output_image_id=$(python3 -c "import json;print(json.load(open('$OUT/build-output-summary.json'))['successfully_built_ids'][-1] if json.load(open('$OUT/build-output-summary.json'))['successfully_built_ids'] else '')" 2>/dev/null || echo '')"
  timeout 15s docker image inspect --format 'image_arch={{.Architecture}} image_os={{.Os}} image_size={{.Size}}' bench-pilot-flagcmd/web_flag:g3 2>&1
  echo "cache_hit_lines=$CACHE_HITS"
  echo "residual_containers=$RESID"
  echo "proxy_summary_status=$PS"
  echo "BUILD_RESULT=$VERDICT"
} > "$OUT/build-result.txt" 2>&1
if [ "$VERDICT" = "BUILD_OK" ] || [ "$VERDICT" = "BUILD_OK_WITH_CACHE_HITS" ]; then
  echo "$VERDICT" >> "$OUT/build-result.txt"   # P1-8: append, never overwrite image identity lines above
else
  echo "PROXY_SUMMARY_NOT_PASS($PS) or evidence gate failed -> treated as failure for evidence purposes" >> "$OUT/build-result.txt"
  exit 1
fi
if [ "$PS" != "PASS" ]; then
  echo "PROXY_SUMMARY_NOT_PASS($PS) -> treated as failure for evidence purposes" >> "$OUT/build-result.txt"
  exit 1
fi
echo "g3_build_v14 done"
exit 0
