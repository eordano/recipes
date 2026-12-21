# Route Redlib Traffic Through a Rotating SOCKS5 Proxy Pool

A nixpkgs overlay that builds the [Nachtalb fork of redlib](https://github.com/Nachtalb/redlib)
(release 2026.1210.1) and patches its HTTP client so all Reddit traffic goes
through a pool of SOCKS5 proxies. It stays on one proxy while that proxy works
and moves to the next one when it stops answering.

## Why the fork

Reddit moved towards logged-in-only access in late 2026. Upstream redlib 0.36
and 0.40.0 ask one API without an account; for comment pages and search Reddit
answers that with a block page. 0.40.0's default Chrome and Firefox profiles
got the block page for listings too.

The fork asks several backends in turn (the anonymous API, the GraphQL API the
Android app uses, the logged-out HTML, and the website with a logged-in
session), changes its browser profile when Reddit blocks one, and reads
sessions from `REDLIB_REDDIT_COOKIE_FILE`, which it rereads while running. In
December 2026 it served listings, comments, search, user pages and wikis
through a proxy with no session at all. Upstream is merging it
(redlib-org/redlib#616).

## The problem the patch solves

Reddit blocks requests from datacenter and cloud address ranges. The fork reads
`ALL_PROXY` itself, but it takes one proxy. When that exit dies or gets
blocked, the instance is down until somebody changes the variable and restarts
it.

## What the patch does

`src/client.rs`:

- `ALL_PROXY` (fallback `HTTPS_PROXY`) is a comma-separated list of
  `socks5://host:port` URIs, ordered fastest first. Order it however you like:
  a latency probe, a hand-ranked list.
- Every client redlib builds uses the proxy at a shared index.
- `advance_backend()` moves the index on and rebuilds the clients, at most once
  in 5 seconds. It runs when a request to Reddit fails to connect, when Reddit
  answers 5xx, and when the OAuth client cannot be created (otherwise a dead
  first proxy keeps redlib in its start-up retry loop for ever).
- When the fork changes its browser profile because Reddit blocked it, the
  proxy moves on as well: the block page looks the same for a blocked profile
  and a blocked address.
- `socks5://` is rewritten to `socks5h://`: the proxy resolves Reddit's names,
  not the host.

redlib refuses to start (a panic on the first request) when neither variable is
set or none of the URIs parses. The pool is mandatory in this build, so a
missing proxy never turns into requests from the host's own address.

### Caching and concurrency (`redlib-perf.patch`)

- `src/backends/mod.rs`: raises `fetch_fresh`'s LRU cache from `max_size = 100, ttl_secs = 30`
  to `max_size = 2000, ttl_secs = 180` (3 minutes), and routes `Kind::Subreddit` paths
  (`/r/<sub>/about.json` and `/r/<sub>/api/widgets`) through a separate `fetch_fresh_long`
  cache (`max_size = 2000, ttl_secs = 3600`, 1 hour).
- `src/subreddit.rs`: in `community()`, computes the listing path up front and fetches
  `Post::fetch_from()` concurrently with `subreddit()` and `widgets()` via `tokio::join!`
  when the feed is not filtered out, avoiding a second sequential Reddit RTT on cold
  subreddit loads while keeping NSFW gating, quarantine, and error handling intact.

## The build

The fork's client, `wreq`, compiles BoringSSL. The overlay adds what that needs
to nixpkgs' redlib 0.36 recipe: `cmake`, `perl`, `git` (the BoringSSL crate
applies its patches with it), `pkg-config` and `zstd` (nixpkgs makes `zstd-sys`
use the system library) and the bindgen hook.

The check phase is off: many of the fork's tests call Reddit, and its test
binary aborts in the offline sandbox.

The patch adds no crate, so the vendor hash is the one of the fork's
`Cargo.lock`. After a version bump set it to `prev.lib.fakeHash`, build, and
copy the `got:` value.

## Usage

```nix
{
  nixpkgs.overlays = [ (import ./overlays/redlib-adaptive-socks-proxy) ];

  systemd.services.redlib.environment.ALL_PROXY =
    "socks5://10.0.0.2:1080,socks5://10.0.0.3:1080";
}
```

The directory contains:

- `default.nix`: the overlay (version, source, vendor hash, build inputs).
- `redlib-socks-connector.patch`: the change to `src/client.rs`,
  `src/oauth.rs` and `src/backends/scraped.rs`.
- `redlib-perf.patch`: cache sizing/TTL tuning in `src/backends/mod.rs` and
  parallel metadata + listing fetches in `src/subreddit.rs`.

## Caveats

- Regenerate the patch for a new redlib version: clone the tag, apply, fix the
  rejects, `git diff`.
- You supply the proxies. The overlay runs no SOCKS server and no prober.
- No SOCKS authentication is tested. `wreq` accepts `socks5://user:pass@host`,
  so it may work as is.
- An advance does not close the previous proxy's idle connections; they time
  out on their own.
