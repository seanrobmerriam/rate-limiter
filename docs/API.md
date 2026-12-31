# Rate Limiter API

A small service that answers one question for your other services: may this
caller do this now? Each caller is a **key** (a user id, an API token, an IP
address) and each kind of limit is a **policy**. The service keeps one token
bucket per policy and key, and the buckets survive a restart.

This document is the contract. The code and the tests follow it.

## Conventions

- Request and response bodies are JSON (`Content-Type: application/json`).
- Timestamps are RFC 3339 in UTC with milliseconds, for example
  `2026-12-28T07:10:00.123Z`.
- Durations are whole milliseconds in fields ending in `_ms`.
- Errors use [RFC 9457](https://www.rfc-editor.org/rfc/rfc9457) problem
  details with `Content-Type: application/problem+json`:

  ```json
  {
    "type": "https://rate-limiter.dev/problems/validation",
    "title": "Validation failed",
    "status": 422,
    "detail": "capacity must be an integer from 1 to 1000000000"
  }
  ```

| Status | When |
|--------|------|
| 400 | A required body is missing, is not valid JSON, or is not an object |
| 404 | The policy does not exist, or no such route |
| 405 | The method is not supported on this path |
| 409 | An idempotency key was reused for a different request |
| 415 | A body was sent with a content type other than JSON |
| 422 | The body parsed but a field is invalid |

A denied `take` is not an error. It answers `429` with the same decision body
as an allowed one (see below), so callers can branch on the status alone.

The service has no authentication. It is meant to sit behind your own gateway
or on a private network, next to the services that call it.

## How a bucket works

A policy sets three numbers:

- `capacity`: the most tokens a bucket can hold, which is the largest burst.
- `refill_tokens` and `refill_interval_ms`: the bucket gains `refill_tokens`
  every `refill_interval_ms`, continuously rather than in steps. A policy of
  `capacity 10, refill_tokens 1, refill_interval_ms 1000` allows a burst of
  10, then one request a second.

A bucket that has never been used is full. Each `take` spends `cost` tokens
(1 by default) if the bucket has that many, and spends nothing if it doesn't.

Tokens are counted exactly, in integers, so there is no rounding drift. The
service tracks each bucket in units of one token × `refill_interval_ms`;
`remaining` is that value divided by `refill_interval_ms`, rounded down.

**Time.** Buckets refill from wall-clock time, so a bucket keeps refilling
while the service is down: after a restart it holds what it would have held
had the service kept running. If the clock steps backwards, the bucket gains
nothing until the clock catches up; it never loses tokens.

**Changing a policy.** Buckets keep what they have earned when a policy
changes, and refill at the new rate from that moment. A bucket holding 3 of
10 tokens still holds 3 tokens after the capacity changes to 20, and at most
the new capacity if it shrinks. A bucket that was full when the policy
changed is full under the new one, just like a bucket that was never used.
Replacing a policy rewrites its active buckets in the same transaction, so it
takes time in proportion to the number of keys in use.

## Policies

### `PUT /v1/policies/{name}`

Create a policy or replace one. `name` is 1 to 64 characters from
`A-Z a-z 0-9 . _ -`.

```json
{
  "capacity": 10,
  "refill_tokens": 1,
  "refill_interval_ms": 1000
}
```

- `capacity` (required): integer from 1 to 1,000,000,000.
- `refill_tokens` (required): integer from 1 to 1,000,000,000.
- `refill_interval_ms` (required): integer from 1 to 86,400,000 (one day).

Unknown fields are rejected with `422`, so a typo can't silently fall back to
a default.

`201 Created` for a new policy, `200 OK` when it replaced one:

```json
{
  "name": "api",
  "capacity": 10,
  "refill_tokens": 1,
  "refill_interval_ms": 1000,
  "created_at": "2026-12-28T07:10:00.123Z",
  "updated_at": "2026-12-28T07:10:00.123Z"
}
```

### `GET /v1/policies`

`200 OK` with every policy, sorted by name:

```json
{ "policies": [ { "name": "api", "capacity": 10, "...": "..." } ] }
```

### `GET /v1/policies/{name}`

`200 OK` with the policy, or `404`.

### `DELETE /v1/policies/{name}`

Delete the policy and every bucket under it. `204 No Content`, or `404`.

## Buckets

`{key}` is any UTF-8 string of 1 to 256 bytes, percent-encoded in the path as
usual (`user%3A42` or `user:42` both work; a `/` must be sent as `%2F`).

### `POST /v1/policies/{name}/buckets/{key}/take`

Spend tokens from a bucket. The body is optional:

```json
{ "cost": 1 }
```

- `cost` (optional, default 1): integer from 1 to the policy's `capacity`. A
  larger cost could never succeed, so it is a `422` rather than a denial.

The answer is a decision, `200 OK` if allowed and `429 Too Many Requests` if
not, with the same body either way:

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

- `limit`: the policy's capacity.
- `remaining`: whole tokens left after this decision.
- `retry_after_ms`: when allowed, `0`. When denied, how long until the bucket
  holds `cost` tokens. Retrying sooner is denied again.
- `reset_after_ms`: how long until the bucket is full, `0` if it is full now.

A `429` also carries `Retry-After` in whole seconds, rounded up, for HTTP
clients that read it.

With `Idempotency-Key: <key>` (1 to 255 printable ASCII characters), the
first decision for that key is stored for 24 hours. A retry with the same key
and the same policy, bucket and cost gets the stored decision back, with the
same status and an `Idempotent-Replayed: true` header, and spends nothing.
The same key with a different policy, bucket or cost is a `409`. This makes it
safe to retry a `take` whose response was lost.

### `GET /v1/policies/{name}/buckets/{key}`

Look at a bucket without spending anything. `200 OK`:

```json
{
  "policy": "api",
  "key": "user:42",
  "limit": 10,
  "remaining": 9,
  "reset_after_ms": 1000
}
```

A bucket that has never been used, or has refilled completely, reports
`remaining` equal to `limit`. This is never a `404` unless the policy is
missing.

### `DELETE /v1/policies/{name}/buckets/{key}`

Refill a bucket to full, for support tools and tests. `204 No Content`, or
`404` if the policy is missing.

## Health

### `GET /healthz`

`200 OK` with `{"status": "ok"}` once the store is ready to serve.

## Storage and restarts

Policies and buckets are stored in Mnesia `disc_copies` tables: every read is
served from memory, and every write is synced to Mnesia's transaction log on
disk (fsync) before the request is answered. A restart, a crash of the
service, or the machine losing power (on a disk that honours fsync) keeps
every answered `take` spent, and every bucket refills for the time the
service was down.

Syncing is shared: requests that write while a sync is running wait for the
next one together, so one fsync covers many requests under load. A denied
`take` and a peek write nothing and do not wait for the disk.

A full bucket is the same as no bucket, so buckets that have refilled
completely are removed in the background. Storage grows with the number of
keys that are active, not the number ever seen.
