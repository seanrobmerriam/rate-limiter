# rate-limiter

A rate limiter API on Erlang/OTP. Your services ask it whether a caller may do
something now. It keeps one token bucket per policy and key, answers from
memory, and keeps every bucket on disk so a restart or a crash doesn't hand
everyone a fresh burst.

- **Token buckets** with a burst size and a steady refill rate per policy,
  counted exactly in integers.
- **Exact timing.** `retry_after_ms` is the precise wait: retrying that much
  later succeeds, a millisecond sooner doesn't.
- **Survives restarts and crashes.** Buckets live in Mnesia on disk, every
  answered take is fsynced first, and buckets refill for the time the
  service was down.
- **Safe retries** with an `Idempotency-Key` header.
- **Concurrent takes can't overspend.** 100 clients racing for a bucket of
  10 get exactly 10 yeses.
- **Bounded storage.** Buckets that have refilled completely are swept away.

The contract is in [docs/API.md](docs/API.md). CI runs the walkthrough script
below against the Docker image on every push, restart included.

## Run it

With Docker:

```sh
docker compose up -d --build   # serves on :8080, data on a named volume
./scripts/demo.sh
```

Or with rebar3 and OTP 27 or later:

```sh
rebar3 shell                   # serves on :8080, data in ./data
RESTART_CMD= ./scripts/demo.sh # skip the restart step outside Docker
```

The demo needs `curl` and `jq`.

## Walkthrough with curl

Create a policy: bursts of up to 10, refilling one token a second.

```sh
curl -s -X PUT localhost:8080/v1/policies/api -H 'content-type: application/json' \
  -d '{"capacity": 10, "refill_tokens": 1, "refill_interval_ms": 1000}'
```

```json
{
  "name": "api",
  "capacity": 10,
  "refill_tokens": 1,
  "refill_interval_ms": 1000,
  "created_at": "2026-12-28T07:21:41.117Z",
  "updated_at": "2026-12-28T07:21:41.117Z"
}
```

Ask whether `user:42` may make a request:

```sh
curl -s -X POST localhost:8080/v1/policies/api/buckets/user:42/take
```

```json
{
  "allowed": true,
  "policy": "api",
  "key": "user:42",
  "cost": 1,
  "limit": 10,
  "remaining": 9,
  "retry_after_ms": 0,
  "reset_after_ms": 1000
}
```

Once the bucket is empty the answer is `429` with the same shape, so a caller
can branch on the status alone:

```
HTTP/1.1 429 Too Many Requests
retry-after: 1

{"allowed": false, "policy": "api", "key": "user:42", "cost": 1, "limit": 10,
 "remaining": 0, "retry_after_ms": 985, "reset_after_ms": 9985}
```

Spend several tokens at once with `{"cost": 3}`, look at a bucket without
spending with `GET .../buckets/user:42`, and refill one with `DELETE`.

A take whose response was lost can be retried safely with an
`Idempotency-Key`. The retry gets the first decision back and spends nothing:

```sh
curl -si -X POST localhost:8080/v1/policies/api/buckets/batch/take \
  -H 'Idempotency-Key: order-42' -H 'content-type: application/json' -d '{"cost": 3}'
```

```
HTTP/1.1 200 OK
idempotent-replayed: true

{"allowed": true, "policy": "api", "key": "batch", "cost": 3, "limit": 10,
 "remaining": 7, "retry_after_ms": 0, "reset_after_ms": 3000}
```

(The header appears on the retry, not the first request.) The same key with a
different request is a `409`. Keys are kept for 24 hours.

Mistakes are [RFC 9457](https://www.rfc-editor.org/rfc/rfc9457) problems, and
unknown fields are rejected rather than ignored:

```json
{
  "type": "https://rate-limiter.dev/problems/validation",
  "title": "Validation failed",
  "status": 422,
  "detail": "unknown field: refill_interval"
}
```

## How a bucket works

A bucket holds at most `capacity` tokens and gains `refill_tokens` every
`refill_interval_ms`, continuously. A bucket nobody has used is full. Each
take spends `cost` tokens if it can and nothing if it can't.

Tokens are counted in integer units of one token × `refill_interval_ms`. In
those units the bucket gains exactly `refill_tokens` per millisecond, so a
policy like 3 tokens every 7ms is exact and nothing drifts. `remaining` is
rounded down only when it is reported.

Buckets refill from wall-clock time, so they keep refilling while the
service is down. A clock that steps back adds nothing, and never makes the
same milliseconds count twice.

Changing a policy settles its buckets at that moment: tokens earned so far
count at the old rate, the new rate applies from then on, and a full bucket
stays full. So it makes no difference whether the sweeper had already
removed a bucket.

## Configuration

| Variable | Default | |
|----------|---------|---|
| `PORT` | `8080` | |
| `DATA_DIR` | `data` with `rebar3 shell`, `/data/mnesia` in Docker | Mnesia directory |
| `SWEEP_INTERVAL_MS` | `60000` | How often full buckets and expired idempotency keys are removed |

## How it's built

- **Cowboy** for HTTP, **Mnesia** for storage, OTP 27's `json` module for
  JSON. The only dependencies are Cowboy and its two libraries.
- **The bucket is a pure module.** `rl_bucket` takes a policy, a stored
  bucket and the time and returns a decision. It is tested with examples and
  with PropEr properties over random policies and timelines, such as "a
  window of W ms never allows more than capacity + W × rate" and "retrying
  exactly `retry_after_ms` later succeeds".
- **One transaction per take.** The policy, the bucket (under a write lock)
  and any idempotency record are read and written in one Mnesia
  transaction, which serialises takes on the same key.
- **Group commit.** Mnesia hands commits to `disk_log`, which buffers them
  in memory for a moment, so a VM that dies right after answering could
  lose the write. `rl_syncer` runs `mnesia:sync_log/0` (flush plus fsync)
  after writes, one at a time, and each sync answers everyone who wrote
  while the previous one ran. Under load, one fsync covers many requests.
  Denied takes and peeks write nothing and skip it.
- **A crash test proves it.** The suite runs the service on a peer node,
  halts it with no shutdown at all, restarts it on the same data and checks
  every answered take is still spent. Without the sync it fails.
- **Time is injected.** Tests freeze and step `rl_clock` instead of sleeping.
- **Tests talk real HTTP** to a running service with `httpc`.

```sh
rebar3 eunit   # bucket arithmetic: examples and properties
rebar3 ct      # the API end to end, restarts and the crash test
```

CI also runs xref and Dialyzer, on OTP 27 and 28.

## What it doesn't do yet

- **No authentication.** Run it next to the services that call it, on a
  private network or behind your gateway.
- **One node.** Mnesia could replicate the tables across a cluster, but that
  needs a decision about what happens to limits during a network split, so it
  isn't switched on.
- **No `RateLimit` headers.** The IETF draft for them is still changing; the
  JSON body carries the same numbers.
- **One bucket per take.** A request that should count against several
  policies (per user and per organisation, say) needs one call each.
