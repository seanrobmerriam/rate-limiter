# rate-limiter

A rate limiter API on Erlang/OTP: per-key token buckets that survive restarts.

The contract is in [docs/API.md](docs/API.md). Work in progress.

```sh
rebar3 ct        # integration tests over real HTTP
rebar3 shell     # serves on :8080
```
