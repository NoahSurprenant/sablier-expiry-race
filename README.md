# Sablier session-expiry race: reproduction

A reproduction, runnable in GitHub Actions, of a race in [Sablier](https://github.com/sablierapp/sablier) (Kubernetes
provider, in-memory session store): a request that arrives in the instant a group's session expires can leave part of
the group **running with no session**, so Sablier never stops it, or stopped while the new session is active.

Upstream: [sablierapp/sablier#1325](https://github.com/sablierapp/sablier/issues/1325) and the draft fix
[#1326](https://github.com/sablierapp/sablier/pull/1326).

## What happens

Seen first in production with Sablier 1.21.0: a group of four Deployments woken by a scheduled `poke` had its 30-minute
session expire; another scheduled poke arrived 25 ms later. Two Deployments were stopped and stayed stopped, the other
two were started and never stopped again, and Sablier logged nothing more about them. The running ones waited for a
database that had been stopped.

Reading the 1.21.0 code, the sequence is:

1. The store finds the session expired (on its timer, or on the read of the new request). The expiry callback marks the
   instance stopped on purpose, then stops it in a goroutine (`OnInstanceExpired`).
2. The new request finds no session and dispatches a start. The instance is still running and ready, so the start
   finishes at once and nothing marks it for undoing (`markStoppedOnPurpose` found no start in progress).
3. The expiry's scale-to-0 lands, then the start's scale-to-1 lands after it.
4. The Kubernetes provider turns the scale-to-0 into an `InstanceEventStopped`, after an inspect that waits behind the
   client rate limiter, seconds later. `RemoveInstance` deletes the session the new request wrote.
5. The Deployment is running and has no session: nothing will ever expire it.

The other outcome is the start being undone ("stopping instance again after its start ... it was stopped on purpose
while starting"), which leaves an instance stopped while the request that wanted it running has an active session.

## What the workflow checks

[`repro.sh`](repro.sh) runs against a [kind](https://kind.sigs.k8s.io/) cluster with Sablier
([`manifests/sablier.yml`](manifests/sablier.yml), debug logging, `--sessions.expiration-interval=30s`) and a group of four
nginx Deployments ([`manifests/group.yml`](manifests/group.yml)). Each trial:

1. pokes the group with a 30 s session and waits until all four are ready;
2. follows Sablier's log and pokes again the moment the first `instance expired` line appears;
3. checks the Deployments 15 s later (the new session is active: all must be at 1 replica) and 90 s later (it has
   expired: all must be at 0).

It also records whether the trial **hit the race**: a start request logged within 250 ms of the same instance's expiry.
The summary table, each trial's Sablier log and the full log are in the run's summary and artifacts.

| Run | Sablier | Passes when |
|---|---|---|
| Every push and pull request | released 1.21.0, pinned by digest | at least one trial leaves the group in the wrong state (the bug reproduces) |
| By hand, `expect: fixed` | built from `sablier_repository` at `sablier_ref` | every trial hits the race and none leaves the group in the wrong state |

## Check a fix

Actions, **Reproduce**, **Run workflow**: `sablier_repository` = the fork (e.g. `someone/sablier`), `sablier_ref` = the
branch or SHA, `expect` = `fixed`, `trials` = 5 or more. The job builds `./cmd/sablier` from that ref, runs it in the same
cluster and fails if any trial shows the bug or too few trials hit the race (an inconclusive run is not a pass).

## Run it locally

Any cluster where `localhost:30000` reaches the NodePort (`kind create cluster --config kind.yml`):

```bash
sed "s#SABLIER_IMAGE#docker.io/sablierapp/sablier:1.21.0#" manifests/sablier.yml | kubectl apply -f -
kubectl apply -f manifests/group.yml
kubectl -n sablier rollout status deploy/sablier
TRIALS=3 EXPECT=bug ./repro.sh
```

Each trial takes about two minutes.
