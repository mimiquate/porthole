# Changelog

## Unreleased

### Tracing

- **`trace_exits` names the exception of a crashed request.** An exit
  reason that also says which call it came from, `{reason, {mod, fun,
  args}}`, was reported as `other`, with no location: the caller of a
  server that crashed (`GenServer.call`, `Task.await`), and every request
  that raises under Plug.Cowboy, whose request process wraps the reason
  once more with a stacktrace. The class and location now come from the
  reason inside (`Plug.Conn.NotSentError`, `Plug.Cowboy.Handler.maybe_send/2`).
  Found on a real Phoenix app, where two crashed requests read `other`.

## 0.3.0 - 2026-12-15

### Railway

`mix porthole.railway.up my-app` and `mix porthole.railway.down my-app` try
the sidecar on an app running on Railway, as `fly.up` and `k8s.up` do on
Fly.io and Kubernetes: the sidecar is a service in the app's project, found
over Railway's private network and reached through an SSH tunnel. When the
app's cookie is a `RELEASE_COOKIE` variable, the sidecar references it
(`${{my-app.RELEASE_COOKIE}}`) and the cookie is never read; otherwise it is
read from the running release over `railway ssh`. See
[Deploying the sidecar on Railway](guides/deploy-railway.md).

The sidecar now names itself with an address of the family its distribution
uses (`ERL_AFLAGS`): hosts with both, such as Railway's, list IPv6 first,
which broke sidecars for apps distributed over IPv4.

The sidecar listens on the container's loopback only (`PORTHOLE_BIND`),
where the SSH tunnel arrives, so other services in the project cannot reach
it. Running `up` again redeploys it from its source, so a sidecar on the
published `:latest` image is upgraded.

`up` (all platforms) tells that an app distributes over IPv6 from
`-proto_dist inet6_tcp` in any of `ERL_AFLAGS`, `ERL_FLAGS`, `ERL_ZFLAGS`
and `ELIXIR_ERL_OPTIONS`, or from a node name with an IPv6 address (which
also covers the flag set in `vm.args`), not only from `ERL_AFLAGS`.

`up` (all platforms) now reads the settings of a release that runs as
another user, such as `nobody` in what `mix phx.gen.release --docker`
generates, when the remote shell is a root without `CAP_SYS_PTRACE` (Docker
drops it by default; found on Railway): it reads them as the release's own
user, with `setpriv` or `su`. When it still cannot, it says so, instead of
"no running Elixir release found here".

### Queries and agents

From an agent's session on a real Phoenix app (OTP 28, 24 schedulers):

- **Sockets count the bytes they receive.** `ports.input` read 0 on every
  TCP socket: `erlang:port_info/2` does not count what a socket receives.
  Sockets now report `inet:getstat/2`'s received and sent bytes.
- **Results are limited in bytes too:** `max_result_bytes` (32 KB by
  default) leaves out the rows past it, with a note, so that one result
  does not fill an agent's context. Rows were already limited.
- **A window no `_delta` column uses is skipped:** the query runs on one
  snapshot, without waiting, and says so.
- **Docs for agents:** `ets_tables.memory` counts per-scheduler locks that
  `system.memory_ets` does not (a sum over tables can be twice the total),
  and pids are reused after a node restarts (check `system.uptime_ms`).

### Docs

- **A first case study:** [an exponential memory leak found and confirmed
  fixed with Porthole](case-studies/2026-12-subscription-context-leak.md)
  on a customer's app (anonymized), including what Porthole could not see.
- The tracing guide says that a shape shows a function without what it
  captures; the Railway guide covers cookies generated at build time and
  a tunnel left pointing at a redeployed sidecar.

## 0.2.0 - 2026-11-20

### Tracing

A query can now record what happens during its window, to answer *who* and
*why* where snapshots only show *what*. Pass `trace` (MCP tool), `--trace
KIND=TARGET` (`mix porthole.query`) or `:trace` (`Porthole.query/2`, which
also accepts modules, names, pids and `{module, function, arity}`) with a
window, and query the matching table:

- `messages_to` → `trace_messages`: who sends to a process, and what kind of
  message (its tag, never its contents).
- `calls` → `trace_calls`: calls and CPU time per process and function, from
  VM counters (no events).
- `exits` → `trace_exits`: exits of a process and of every process it
  starts, with the reason's class and where it was raised (never its data).
- `shapes` → `trace_shapes`: every call to one function, with the *shapes*
  of its arguments and result (types and sizes in place of values; atoms and
  map keys as they are), its outcome (`ok`, `error`, `returned`, `raised`)
  and its wall-clock duration: for silent `{:error, …}` returns and changed
  payload formats.

Rows say who each process was (registered name, initial call, who started
it), identified on the node while the trace runs, so short-lived processes
are named after they exit.

**Off by default.** Enable tracing with `tiers: [:observe, :trace]`,
`PORTHOLE_TRACE=true` (sidecar), `--trace` (`fly.up`, `k8s.up`) or
`--allow-trace` (`mcp`, `server`). **Map keys can be personal data**, so
shapes need their own opt-in: `trace_shapes: true`,
`PORTHOLE_TRACE_SHAPES=true`, `--trace-shapes` or `--allow-trace-shapes`. A
token's policy can turn either off, and agents are only told about what
their token allows.

**Bounded.** Each trace runs on the node by evaluation (nothing installed),
in an OTP trace session the VM removes, with every setting it made, when the
trace ends for any reason (window over, query abandoned, connection lost).
New policy limits: `max_trace_window_ms` (10 s), `max_trace_events` (10,000
per node, counted as events are produced), `max_concurrent_traces` (1). A
watchdog also stops a trace when its events hold 24 MB, keeping what came.
Setup flags processes one at a time, without pausing the node. On a busy
node a trace returns what it read in time, with a note. Measured costs are
in the team-setup guide.

### Memory and load

- **`allocators` table:** one row per VM memory allocator, with the bytes it
  took from the operating system and the bytes in use. The gap is
  fragmentation, which `erlang:memory/0` does not show: it explains a node
  whose OS-level memory is well above `system.memory_total`. After recon's
  `recon_alloc`, read-only.
- **`system` counts garbage collections and port I/O:** `gc_count`,
  `gc_bytes_reclaimed`, `io_input_bytes` and `io_output_bytes`, with
  `_delta` columns over a window. It also reports `persistent_term`
  (`persistent_term_count`, `persistent_term_memory`), and `atom_count` and
  `ets_count` get `_delta` columns.
- **Finding a leak** (cookbook): tell a leak from fragmentation or native
  memory, find which kind of data grows and where (process state, processes
  that never exit, binaries held by idle processes, ETS, atoms, persistent
  terms), and compare two snapshots minutes apart for slow leaks.

### Fixes

- `fly.up` / `k8s.up` no longer crash when the temporary tunnel exits just
  as it starts: it is reopened, as for one that exits later.

## 0.1.1 - 2026-10-07

- `fly.up` / `k8s.up` reopen the temporary tunnel they check the sidecar
  through if it exits (a dropped connection ends `fly proxy` and
  `kubectl port-forward`), instead of failing with "could not reach the
  sidecar" while the sidecar is fine.
- Docs: the archive is installed per Elixir version (asdf and mise keep one
  Mix home per version).

## 0.1.0 - 2026-10-07

The first release. Porthole lets coding agents inspect a live Erlang/Elixir
system with read-only SQL, without installing anything in the app.

### What it does

- **Six tables** over a live system: `processes`, `supervisors`, `ets_tables`,
  `ports`, `applications` and `system`, with a `node` column for clusters,
  and `_delta` columns over a sampling window (`window_ms`).
- **One SQL query** per question (joins, aggregates, recursive CTEs), run
  in a throwaway in-memory SQLite database. A read-only authorizer denies
  writes, `ATTACH`, `PRAGMA` and schema changes.
- **Nothing to install in the observed app.** Porthole sends its own
  read-only collection code over Erlang distribution and the node evaluates
  it with OTP's `:erl_eval`: any Elixir app on OTP 27+ can be observed as it
  runs.
- **Bounded and gentle on production nodes:** collection runs at low
  priority with a deadline enforced on the node itself; rows, bytes, result
  rows, time, sampling windows, SQLite's memory, concurrency and the rate of
  queries per client are capped, and every cut is reported in `notes`.

### How to use it

- **Try it on production:** `mix porthole.fly.up APP` (Fly.io) or
  `mix porthole.k8s.up DEPLOYMENT` (Kubernetes) starts a sidecar next to an
  app without changing it; `fly.down` / `k8s.down` remove it. Install the
  commands with `mix archive.install hex porthole`.
- **Keep it:** the sidecar (`ghcr.io/mimiquate/porthole-sidecar`, or the
  `sidecar/` release) serves MCP over HTTP with per-client bearer tokens,
  per-token policies and an audit log. See the Fly.io and Kubernetes guides.
- **In development:** an in-app MCP endpoint (`Porthole.MCP.Plug`,
  `auth: :localhost`), MCP over stdio (`mix porthole.mcp`), and
  `mix porthole.query` / `Porthole.query/2`.
- **`mix porthole.doctor`** checks every node and says what to fix.

### Verified

- Fly.io, on two Phoenix apps (one without a fixed cookie).
- Amazon EKS (Kubernetes 1.34, Graviton nodes) and kind.
- OTP 27 to 29 (a sidecar on one observes apps on the others), Elixir 1.18
  to 1.20.
- Blind agent evals on an app with nine planted problems: 9/9, 7/9 and 8/9
  in three runs, with no wrong claims ([evals](evals/README.md)).

### Known limits

- Only the `observe` capability tier is implemented; tracing is planned.
- Node names must use long names; on Kubernetes, the pod IP as host
  (StatefulSet-style hostnames are not supported yet).
- On an overloaded node, large tables can time out: collection only uses
  spare CPU, by design. `system` stays fast.
- `fly.up` / `k8s.up` need a Unix shell (WSL on Windows).
- GKE and AKS are untested.
