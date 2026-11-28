#!/usr/bin/env bash
# Reproduces the Sablier session-expiry race against the Sablier and the "demo" group already deployed in the current
# kubectl context (manifests/). Each trial:
#   1. wakes the group with a poke (a 30 s session) and waits until every Deployment is ready;
#   2. follows Sablier's log and pokes again the moment the first "instance expired" line appears, so the new request
#      reads the sessions as they expire while the instances are still running;
#   3. checks the Deployments 15 s later (the new session is active: every one must be at 1) and 90 s later (it has
#      expired: every one must be at 0).
# A trial "hit the race" when a start request for an instance was logged within RACE_WINDOW_MS of that instance's
# expiry. A violation is any Deployment at the wrong replica count at either check.
#
#   EXPECT=bug    pass when at least one trial has a violation (the bug is reproduced)
#   EXPECT=fixed  pass when at least MIN_RACED trials hit the race and no trial has a violation
#
# Environment: TRIALS (default 3), EXPECT (bug), MIN_RACED (default TRIALS), SABLIER_URL (http://127.0.0.1:30000),
# OUT (directory for logs and the summary, default out).
set -euo pipefail

TRIALS=${TRIALS:-3}
EXPECT=${EXPECT:-bug}
MIN_RACED=${MIN_RACED:-$TRIALS}
SABLIER_URL=${SABLIER_URL:-http://127.0.0.1:30000}
OUT=${OUT:-out}
RACE_WINDOW_MS=${RACE_WINDOW_MS:-250}
GROUP=demo
NS=demo
SESSION=30s
mkdir -p "$OUT"

log() { echo "[$(date -u +%T)] $*" >&2; }
poke() {
  curl -s -o /dev/null -w '%{http_code}' \
    "$SABLIER_URL/api/strategies/poke?group=$GROUP&session_duration=$SESSION"
}
replicas() { kubectl -n "$NS" get deploy -o jsonpath='{range .items[*]}{.metadata.name}={.spec.replicas} {end}' | sed 's/ $//'; }
count() { kubectl -n "$NS" get deploy -o name | wc -l; }
all_ready() {
  local want n
  want=$(count)
  n=$(kubectl -n "$NS" get deploy -o jsonpath='{range .items[*]}{.status.readyReplicas}{"\n"}{end}' | grep -cx 1 || true)
  [ "$n" -eq "$want" ]
}
# Deployments whose spec.replicas is not $1, as "name=replicas" words.
wrong() { replicas | tr ' ' '\n' | grep -v -e "=$1\$" -e '^$' | paste -sd ' ' - || true; }
ns_of() { date -d "$1" +%s%N; }

# Start from a stopped group: scale everything to 0 (a stop from outside Sablier also drops its sessions).
reset_group() {
  kubectl -n "$NS" scale deploy --all --replicas=0 >/dev/null
  kubectl -n "$NS" wait pod --all --for=delete --timeout=120s >/dev/null 2>&1 || true
  sleep 5
}

# Did a start request land within RACE_WINDOW_MS of an expiry of the same instance? Reads the trial's log.
race_hit() {
  local file=$1 inst e s d
  while read -r inst; do
    e=$(grep "instance expired instance=$inst\b" "$file" | head -n1 | cut -d' ' -f1)
    [ -n "$e" ] || continue
    e=$(ns_of "$e")
    while read -r s; do
      d=$(( ($(ns_of "$s") - e) / 1000000 ))
      [ "${d#-}" -le "$RACE_WINDOW_MS" ] && { echo "$inst ${d}ms"; return 0; }
    done < <(grep "request to start instance received instance=$inst\b" "$file" | cut -d' ' -f1)
  done < <(grep -o 'instance expired instance=[^ ]*' "$file" | sed 's/.*instance=//' | sort -u)
  return 1
}

summary=$OUT/summary.md
{
  echo "| Trial | Race hit | During the new session (+15 s, want all 1) | After it (+90 s, want all 0) | Result |"
  echo "|---|---|---|---|---|"
} > "$summary"

violations=0
raced=0
for t in $(seq 1 "$TRIALS"); do
  log "trial $t/$TRIALS: resetting"
  reset_group
  start=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  log "trial $t: waking the group (poke $(poke))"
  for _ in $(seq 1 120); do all_ready && break; sleep 1; done
  all_ready || { log "trial $t: the group never became ready"; exit 2; }
  log "trial $t: ready ($(replicas)); waiting for the session to expire"
  timeout 120 kubectl -n sablier logs deploy/sablier -f --since=1s | grep --line-buffered -m1 "instance expired" >/dev/null || true
  code=$(poke)
  log "trial $t: poked on the first expiry ($code)"
  sleep 15
  during=$(replicas); bad_during=$(wrong 1)
  sleep 75
  after=$(replicas); bad_after=$(wrong 0)
  file=$OUT/trial-$t.log
  kubectl -n sablier logs deploy/sablier --timestamps --since-time="$start" | sed -E 's/\x1b\[[0-9;]*m//g' > "$file"
  if hit=$(race_hit "$file"); then raced=$((raced + 1)); hit_col="yes ($hit)"; else hit_col="no"; fi
  result=ok
  if [ -n "$bad_during" ] || [ -n "$bad_after" ]; then violations=$((violations + 1)); result=VIOLATION; fi
  log "trial $t: race=$hit_col during=[$during] after=[$after] -> $result"
  echo "| $t | $hit_col | $during${bad_during:+ **wrong: $bad_during**} | $after${bad_after:+ **wrong: $bad_after**} | $result |" >> "$summary"
done

{
  echo
  echo "Trials: $TRIALS, race hit: $raced, with a violation: $violations. Expected: $EXPECT."
} >> "$summary"

status=0
case $EXPECT in
  bug)
    if [ "$violations" -gt 0 ]; then verdict="Reproduced: $violations of $TRIALS trials left the group in the wrong state."
    else verdict="Not reproduced in $TRIALS trials."; status=1; fi ;;
  fixed)
    if [ "$violations" -gt 0 ]; then verdict="Still broken: $violations of $TRIALS trials left the group in the wrong state."; status=1
    elif [ "$raced" -lt "$MIN_RACED" ]; then verdict="Inconclusive: only $raced of $TRIALS trials hit the race (need $MIN_RACED)."; status=1
    else verdict="Fixed: $raced trials hit the race and none left the group in the wrong state."; fi ;;
  *) echo "EXPECT must be bug or fixed" >&2; exit 2 ;;
esac
echo "**$verdict**" >> "$summary"
cat "$summary"
[ -n "${GITHUB_STEP_SUMMARY:-}" ] && cat "$summary" >> "$GITHUB_STEP_SUMMARY"
exit $status
