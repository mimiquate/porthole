# Porthole

Hex package: `porthole` · Root module: `Porthole` · Mix task prefix: `mix porthole.*`

The name: a porthole is a window you can look through but not pass through, just as this layer is
read-only. Porthole is a sibling to Airlock (Mimiquate's agent sandboxing library):
Airlock controls what agents can *do*, Porthole controls what they can *see*.

## What this is

A read-only query layer that lets coding agents inspect a live BEAM system with SQL.
Motivated by José Valim's "Evolving programming languages in the AI era"
(dashbit.co/blog/evolving-ai-era, Sep 2026): the Erlang VM already exposes processes,
supervisors, ETS, ports, etc.; the missing piece is exposing that *safely* and
*composably* to agents, instead of human-oriented tools like debuggers and `:observer`.

Agents write queries such as "processes with mailbox > 500 grouped by initial_call"
instead of calling many narrow tools.

Mimiquate open-source project. Code should be idiomatic, well-typed (specs), documented,
and production-minded.

## Current phase: spike

Goal: something an agent can use against a real running app, measured against an
eval set of real diagnostic questions (see below).

**Guiding principle: keep it as simple as possible.** The first version over-engineered
column pruning, custom sampling and inter-node encoding; it was cut roughly in half with no
loss on the eval set. Prefer fewer columns, fewer options and less code. Add complexity only
when a real question needs it.

### In scope (implemented)

- **Tables:** `processes`, `supervisors`, `ets_tables`, `ports`, `applications`, `system`,
  `allocators`; and, filled by a trace, `trace_messages`, `trace_calls`, `trace_exits`,
  `trace_shapes` (see Tracing below).
- **Windowed sampling:** the `window_ms` option snapshots tables that declare delta
  columns at the start of the window, collects again at the end, and adds
  `<column>_delta` columns (e.g. `reductions_delta`, `memory_delta`, `size_delta`).
- **Term summarization:** arbitrary terms (labels, child ids) are rendered with `inspect/2`
  when small, or as a JSON *shape* (type, size, keys, truncated preview), always within
  256 bytes. Drill-down is not implemented.
- **Policy struct** with all capability tiers defined. `:observe` and `:trace` are
  implemented; `:evaluate` and `:mutate` return a clear "not enabled" error.
- **Tracing** (`Porthole.Trace`, the `trace` tier; implemented 2026-10-23, off unless the
  environment policy allows it: `tiers: [:observe, :trace]`, sidecar `PORTHOLE_TRACE=true`,
  `--trace` on `fly.up`/`k8s.up`, `--allow-trace` on `mcp`/`server`, and `--trace KIND=TARGET`
  on `mix porthole.query`). No new tool: `query` takes a `trace` argument (one key), run
  during `window_ms` (required), filling a table joinable with the others; what is traced
  comes only from the validated argument, never from the SQL (trace tables named without
  the matching trace, or a trace whose table is not queried, are bad requests). Kinds:
  `messages_to` → `trace_messages` (sender, receiver, *tag*: the first element of a tuple
  when an atom, a struct's name, `call:<tag>`/`cast:<tag>` for GenServer requests; nothing
  else of the message), `calls` → `trace_calls` (`call_time` counters per process and
  function: no events; refuses preloaded, kernel, stdlib, elixir and compiler modules),
  `exits` → `trace_exits` (the target and its `$ancestors` descendants, with `procs` +
  `set_on_spawn` so restarts are traced; reason *class* only, VM errors named as Elixir
  exceptions, and location). `Porthole.Gather.trace/7` (events) and `trace_calls/5` (counters) run on the node by evaluation
  (allowed modules gained `:trace` and `:code`). Policy limits `max_trace_events` (10,000 per
  node) and `max_trace_window_ms` (10 s: lower than `max_window_ms`, since a trace costs while
  it runs). Trace notes are `:cut` (event limit, unread events, rows: `truncated`) or `:info`
  (nothing traced on a node: not `truncated`). Notes say when a trace stopped at the limit, read only part of its events, or found
  nothing to trace (not running, not loaded, refused, no such function).
  Implementation lessons:
  - A message sent by registered name has the *name* as its receiver in send match specs:
    the match spec lists the pid and the registered name (by-name sends were missed).
  - `call_time` counts running time only (300 ms of sleep counted 0), excluding other
    traced functions it calls: documented on `time_us`.
  - Exit reasons of VM errors are `{function_clause, Stack}` etc., not Elixir exceptions;
    names are mapped (`FunctionClauseError`, `MatchError`...). Descendants that a crashing
    process spawns (e.g. log capture) appear too, usually as `normal`.
  - Reading at low priority on a saturated node (8 flooders) took 7–14 s for 10k events,
    close to the deadline (window + timeout): the tracer stops reading `read_ms` (3/4 of
    the timeout) after the trace stops and returns what it read, with a note. Measured
    after the fix: idle 2–4 s, saturated 8 s with 8.4k events; the flood stopped after
    12–50 ms; sessions always gone. Events beyond the limit are left unread (freed at exit).
  - The window's end must be checked while reading, not only in `receive ... after`
    (which fires only on an empty mailbox): a sender just faster than the tracer reads kept
    traces running past their window until the event limit or the heap cap (found in
    review, 2026-10-23; the evaluated tracer reads only ~20k events/s on a quiet laptop, and
    a backlog of ~200k events reaches the heap cap, losing the results; the default 10k
    limit keeps the backlog small).
  - First real use (ex-tools, 2026-10-23): agents could not say what short-lived senders or
    exited processes were (gone before they could look them up), so the tracer identifies
    them on the node (registered name, `$initial_call` or initial call), cached per pid:
    senders when their first event is read; for `exits`, the subtree at the start and each
    child at its `spawn` event, falling back to the spawn MFA (`gen:init_it` args give the
    callback module) when it is already gone. Two overreaches also came from the docs:
    `messages_to` cannot see timer messages (the VM sends them) nor `GenServer.call`
    replies (sent to an alias, not the pid), and `time_us` was read as latency; both are
    now spelled out in the column docs the agent sees.
  - Second real use (2026-10-23): tasks (Ecto preloads, `Task.async`) showed as
    `:erlang.apply/2`, so rows also say who started each process: the first of `$callers`
    (who a task works for) or of `$ancestors`, or for an exit the spawn event's parent.
    A sender that exits the instant it sends cannot be asked anything (NULL).
  - Cost at 100k processes (2026-10-23, laptop, a probe recording its longest scheduling
    gap): `trace:process(S, all, ...)` paused other processes 16–19 ms (it flags every
    process in one blocking step; ~170 ms expected at 1M), so `messages_to` and `calls` set
    `new_processes` in one call and flag existing processes one at a time from the
    low-priority tracer (try/catch: they may exit meanwhile): pauses back to noise (~1–3 ms),
    setup 0.2–0.35 s, and the window now starts after setup. Ending any session makes
    `erts_trace_cleaner` (a VM process) walk every process: ~650k reductions at 100k, with
    no measurable pause (`exits`, which flags few processes, costs the same cleanup).
  - **Shapes** (2026-10-26, branch `trace-shapes`): `{"shapes": "Mod.fun/arity"}` →
    `trace_shapes`, one row per call with argument and result shapes, outcome and wall-clock
    `duration_us` (call and return events, paired per process with a stack). The input
    and output trace is the legitimate gap next to error trackers (which see what raises,
    with history): silent `{:error, ...}` returns, format drift, latency. Decisions: show
    every map key (cut at 64 bytes, 16 per map), atoms too, never other values; be loud
    about it in the docs; key filtering is a later privacy enhancement. **Opt-in** (the
    user, 2026-10-26: teams must never find out by mistake that personal data reached an
    agent): `trace_shapes` is off in the environment policy unless enabled (`true`,
    `PORTHOLE_TRACE_SHAPES=true`, `--trace-shapes` on `fly.up`/`k8s.up`,
    `--allow-trace-shapes` on `mcp`/`server`); session and request policies can only turn
    it off; the tool description mentions shapes only where enabled. Measured (spike): +370 ns per call for return events alone, +800
    ns with call events, bounded by the event limit (5,000 calls); evaluated shapes cost
    1–41 µs per term. `{message, false}` in a match spec suppresses the call event but
    keeps return/exception events. Demo: `Shop.Shipping.Rates.parse/1` (eval question 9).
    Review findings: sorting a map's keys to take 16 cost 64 ms for 100k keys, per call
    (now `:maps.iterator`/`next`, ~2 ms; maps of up to 32 keys still come sorted); call
    events copy the arguments, so a function called often with MB-sized arguments gets its
    tracer killed at the heap cap (by design): the collector now explains `:killed` instead
    of "collection failed: :killed".
  - Shapes measured end to end (2026-10-26, a peer without Porthole, the app module loaded
    on it, a 1.2 KB order payload, 4.9 KB in memory): a hot loop and a saturated node got
    the tracer killed at its 32 MB heap cap: copying arguments into events reaches it long
    before 10k events, and on the heap a GC moving a backlog in tripped the cap first. Fixed
    for every trace kind: the tracer queues off heap (`message_queue_data: off_heap`,
    process memory still counts the queue), the watchdog also stops the trace at 24 MB of
    process memory (`stopped: :memory`, events kept, a note), and the heap cap is 48 MB as a
    backstop. After: hot loop ~4,900 calls in 1.8–2.8 s; 500 calls/s all of them (~1,600 in
    5 s); saturated 800–1,100 calls with the too-busy note, ~13 s; +2.2–3.7 µs per traced
    call with that payload; node memory +15–36 MB at peak; no session left.
  - Review of the memory handling (2026-10-26): the watchdog's message waits behind the
    backlog, so a slow tracer reached the window's end first and reported `:window`, losing
    why the trace was cut and overstating coverage; the watchdog now sends its reason and
    time, checked after `read`. Times (`at_ms`, `elapsed_ms`) are from the window's start,
    after setup. `max_concurrent_traces` (1) in the policy and `Porthole.Limiter`: up to
    `max_concurrent` traces could run on a node, each with its own 24 MB and setup.
  - `trace_calls/5` review (2026-10-26): `call_time` keeps the counters of processes that
    exited during the window (checked: 100 short-lived callers, all counted), so calls
    are not under-reported; but rows were unbounded before the cut to `max_rows` (one per
    process × function) and the process had no heap cap: now the 48 MB cap and a fold that
    stops at `max_rows + 1`. Rows name processes still alive at the end (helpers copied
    from `trace/7`, since evaluated functions cannot share them); times from the window's
    start.
  - Opt-in review (2026-10-26): enforcement was right everywhere, but `tools/list` described
    tracing and shapes from the environment policy alone, so a token without them was still
    told about them (then refused). The description and the `trace` argument now follow the
    client's effective policy (environment ∩ token).
  - Parsing and agent-text review (2026-10-26): targets capped at 516 bytes (names are
    atoms); Elixir callers may pass modules, names, pids and `{m, f, a}` (agents send text);
    the tool description states the 10 s window, the memory limit, one trace at a time, and
    that exited processes are identified by the rows' columns, not by joining `processes`;
    `trace_calls` says its process is the one *running* the function (a GenServer's callbacks:
    the server). `Porthole.Trace`'s doctests were never run (one was broken): now they are.
    With multi-MB arguments every few ms, either the watchdog stops the trace (rows kept) or
    the 48 MB heap cap kills it first (several large events read between GCs): both explained.
  - Flags set on every process (`flag_all`) belong to the session and are removed with it,
    including the default for new processes: checked with `trace:session_info(Pid)` before,
    during and after each kind (2026-10-26), and guarded by a remote test.
  - Tests: `trace_test.exs` (local) and `trace_remote_test.exs` (peer with only Elixir:
    evaluation, nothing loaded, session gone after a normal end, a killed query, a dropped
    connection, and a flood). Eval question 4b: who floods the stuck mailbox
    (`Shop.Orders.EventRelay`, `order_event`), the blind eval's one miss.
  Spike 2026-10-22 (OTP 29 laptop, `:peer` nodes with only Elixir, all code evaluated on the
  node with `:erl_eval`, as collection is):
  - **Cleanup is done by the VM.** A session handle keeps its session alive; when the
    process holding it dies, the session and all its settings are removed. Verified: holder
    exits, is killed, the querying node dies (holder linked to it), the connection drops
    (with a hidden querying node; a visible one gets disconnected by `global`). A copy of
    the handle on another node does not keep it alive. So: the holder lives on the observed
    node, linked to the query process, with its own deadline. No guard of our own needed.
  - **Isolation:** a Porthole session tracing a function that `dbg`/`erlang:trace` already
    traces leaves the other tracer working, during and after. The tracer's own calls are not
    traced.
  - **Counters (no messages), 2M calls to `Integer.to_string/1`, ~74 ns each:** `call_count`
    not measurable, `call_memory` +19 ns, `call_time` +88 ns (~2× on a trivial function).
    `call_time`/`call_memory` need the `call` flag on processes; with it on every process,
    untraced functions cost nothing measurable.
  - **Events flood an evaluated tracer.** Counting the events it reads, the tracer stopped
    with 18k / 82k / 1.8M events queued for budgets of 1k / 10k / 100k (up to 578 MB): the
    VM produces far faster than interpreted code reads. The budget must count events
    *produced*: (1) on each event, stop when read + queued ≥ budget; (2) a max-priority
    watchdog (holds the handle, checks the tracer's queue every 1 ms; nearly no work);
    (3) `max_heap_size` with kill as a backstop (loses the results). All three, budget 10k:
    10.3k–12.8k events delivered, ~2–2.5 MB, idle or CPU-saturated node. Without the
    watchdog, a low-priority tracer on a saturated node falls behind. Keep budgets ~10k:
    reading 100k events at low priority on a saturated node took >30 s.
  - **"Who sends to X":** `trace:send/3` with a match spec on the receiver plus the `send`
    flag on every process: 1M unrelated sends 144 → 212 ms (+~70 ns each), zero events.
    Send trace messages carry the message itself (copied to the tracer; no way to drop it
    without a NIF tracer module), so the heap cap matters there. Call traces can drop
    arguments with the `arity` process flag.
  - **Unloaded modules:** `trace:function` on a module not loaded yet matches 0 functions
    and the module then loads untraced (interactive-mode code loading). Check the count and
    say so.
- **Front doors:**
  - CLI: `mix porthole.query` (local, `--demo`, or `--connect` to a running node)
  - remote shell / IEx: `Porthole.print/2`
  - MCP over stdio: `mix porthole.mcp`, a single `query` tool whose description embeds the schema
    (for development, next to the agent)
  - MCP over HTTP: `mix porthole.server` / `Porthole.Server` (`Porthole.MCP.Plug` on Bandit), the
    production sidecar, with per-client bearer tokens (`mix porthole.gen.token`, only SHA-256
    hashes in config), per-token policies, Origin checks, and structured audit (`Porthole.Audit`)
  - In-app development endpoint: `forward "/porthole", Porthole.MCP.Plug, auth: :localhost`
    (loopback-only, rejects proxied requests and browsers; never in production)
  - `mix porthole.doctor` (`Porthole.Doctor`): per-node reachability, Elixir, OTP,
    latency and a real collection, with what to fix; `GET /healthz` on the HTTP plug
- **`mix porthole.fly.up APP` / `fly.down APP`** (`Porthole.Fly`): a zero-change production
  trial on Fly.io. `up` reads the running release's cookie and distribution settings from
  `/proc/<beam>/environ` over `fly ssh console` (works for generated per-build cookies too),
  imports it as the sidecar's secret via stdin (never printed, never in argv), generates a
  token, deploys the published image (`ghcr.io/mimiquate/porthole-sidecar:latest`; `--image`
  to override, `--build` to build from the checkout), checks through a temporary
  `fly proxy` that nodes are observed, and prints the tunnel + `claude mcp add` commands.
  `down` destroys only apps that are Porthole sidecars (`PORTHOLE_PORT` in their config).
  `PORTHOLE_FLY` overrides the `fly` executable (tests use a fake). Verified with a
  Docker-backed fake `fly` and on real Fly (2026-10-02: ex-tools, and my-poll, which has no
  Porthole dependency and a build-generated cookie). `up` marks its sidecars
  (`PORTHOLE_TRIAL` env) and both commands only act on marked ones, so a team's permanent
  sidecar is never touched; `down` asks for the name to be typed.
- **`mix porthole.k8s.up DEPLOYMENT` / `k8s.down`** (`Porthole.Kube`; shared code in
  `Porthole.Trial`): the same trial on Kubernetes. Creates a Deployment, a Secret and a
  headless Service selecting the app's pods (the sidecar finds them by DNS), all labelled
  `porthole.mimiquate.com/trial=<sidecar>`; `down` deletes by that label. When the pod spec
  takes `RELEASE_COOKIE` from a Secret (`secretKeyRef` or `envFrom`), the sidecar references
  it and the cookie is never read (the inspection script runs with `nocookie`). Requires long
  names with the pod IP as host; hostname-based names (StatefulSets) are refused for now.
  Checks `auth can-i` first; waits until it sees as many nodes as ready pods; a token
  fingerprint annotation on the pod template rolls the sidecar when tokens change (pods read
  Secrets only at start). Verified on kind 2026-10-05 (Secret cookie, build-time cookie,
  NetworkPolicy deny and allow, permanent-sidecar refusal, the permanent manifest).
  Lesson (a known BEAM issue, see RabbitMQ's 2022 write-up): recent systemd, containerd 2.x
  and kind set the open-files limit to ~1e9; the VM sizes its port table from it (up to
  134M ports), reserving GBs: OOMKilled at start under a memory limit. The sidecar release
  sets `+Q 65536` in `sidecar/rel/vm.args.eex` (the image also sets `ERL_MAX_PORTS`).
  Verified in Docker with `--ulimit nofile=1073741816`: OOMKilled without the cap, runs with
  `+Q` alone. Idle sidecar on an 8-core host: ~60 MiB VM, ~140 MiB container (scheduler
  allocators, stacks).
- **Sidecar memory during queries** (measured 2026-10-05, Docker, 8 schedulers, app nodes of
  10k/100k processes): a query's cost on the querying node was ~4.5–4.9 KB per loaded process,
  because rows were shaped in per-node tasks, copied to the query process and held as maps for
  every node at once (256 MiB was not enough for one 100k-process node). Now: remote results
  are encoded on the node (`Remote.run_encoded/4`, `term_to_binary`) and passed between
  processes as a shared binary, decoded and loaded into SQLite one node at a time
  (`Collector.reduce/7`), with a GC after each table, and each query runs in its own process
  (memory freed when it ends): ~2–3 KB per process. Worst case measured: 675 MiB (2 nodes ×
  50k rows loaded, 4 concurrent queries). Sidecars get 1 GiB (Fly `fly.toml`, k8s limit).
  Memory grows with `max_concurrent` × (`max_bytes` loaded + one node's rows + other nodes'
  encoded results waiting): for many large nodes, lower `max_concurrent` or `max_bytes`.
  Not done (≈15 MiB per query): shaping rows lazily instead of as a list per table.
- **Robustness pass before going public** (2026-10-07), all local:
  - Soak: 3,000 mixed queries (every table, joins, windows, the schema, and deliberate
    errors) through the HTTP sidecar release against a 20k-process node, 4 at a time:
    every outcome as expected, no HTTP errors, nothing logged; afterwards the sidecar was
    back to its baseline (memory, processes, ports; atoms +58 once, from decoding the
    target's data) and the target node was exactly unchanged.
  - Failures mid-query (with a *hidden* querying node, as the sidecar is: a visible one
    makes `global` disconnect others "to prevent overlapping partitions"): a node dying,
    a node too busy for the deadline (worker gone after), a dropped connection (the next
    query reconnects), a node replaced during a window, another cookie. Each: the others
    answer, a clear per-node error, nothing left running.
  - 20 nodes × 10k processes: count 4.2 s, 5 s window 15 s, 4 concurrent 20 s, peak
    324 MiB on the querying node; the 50 MB budget still loaded every node in full.
  - 28 hostile/malformed inputs through the MCP handler: no crash after the fixes.
  - The MCP Inspector (official client, SDK protocol 2025-11-25) lists the tool and calls it.
  - Found and fixed: a token's default policy capped every limit at its default, so the
    environment policy could never raise one (`Policy.new/1` now constrains only what it
    sets); empty SQL crashed the query; the audit log wrote the whole SQL (now 4 KB); invalid
    SQL and writes collected every table first (now checked against the empty schema
    first: 2.4 s → 3 ms, and nodes are never touched); `initialize` echoed any protocol
    version (now negotiates); outside a project, query/mcp/doctor/server failed with Mix's
    "Could not find a Mix.Project" (now says what the archive provides).
  - Known and accepted: only the first of several SQL statements runs (the tool says "one
    SELECT"); `up`/`down` need a Unix shell (Windows: WSL).
- **Compiled fast path: parked on branch `compiled-fast-path`** (2026-10-06, not merged by
  decision). Nodes whose `Porthole.Gather` source fingerprint matches the sidecar's run it
  compiled instead of evaluated: 5–7× less work on idle nodes, but little gain when the node
  is saturated, and it rewards keeping app and sidecar versions in lock-step. Revisit if real
  users with large nodes report collection CPU cost.
- **Sidecar image**: `.github/workflows/sidecar-image.yml` publishes `sidecar/Dockerfile` to
  `ghcr.io/mimiquate/porthole-sidecar` for amd64 and arm64: `:latest` and `:sha-…` from
  `main`, `:X.Y.Z` from `vX.Y.Z` tags. The package must be public for Fly and clusters to
  pull it without credentials.
- **`sidecar/`**: a separate Mix project (depends on the library by path) that packages the
  production sidecar as a release and Docker image, configured only by env vars
  (`PortholeSidecar.Config`), tracking the cluster every 5s (seeds, their peers, DNS
  discovery; `PortholeSidecar.Cluster`) and passing `nodes: &Cluster.nodes/0` so each query
  resolves the current node set. Keep it thin: logic belongs in the library.
- **Guides** for the community in `guides/`: use cases, query cookbook, team setup.

### Out of scope (for now)

- Tracing beyond the first version: exceptions with a *shape* mode (structure of arguments
  and returns without values) for integration incidents is next; values with redaction
  later; never breakpoints or pausing processes. See Tracing above.
- Eval, `:sys.get_state`, any mutation
- History / continuous collection / persistence (that is closer to a telemetry product)
- Joining with static program data (xref / call graph); planned later
- Redaction beyond basic `Inspect` respect (planned; don't design it out)
- Column pruning and filter pushdown (tried and removed for simplicity). Measured again
  2026-10-02: all 15 `process_info` items for 100k processes take 144 ms compiled, and no
  item dominates (each costly one is 60–90 ms alone, mostly shared overhead), so pruning
  items would save little. The cost is in evaluation (below), not in the items.
- Phase 2 of the production roadmap: Kubernetes is verified on EKS (2026-10-05, 1.34, 2
  Graviton nodes, Phoenix 1.8 + dns_cluster, OTP 29 app / OTP 27 sidecar; see the guide's
  status) and kind; GKE/AKS untested. EKS findings: AL2023 nodes set nofile to 65536 (no
  port-table issue); `kubectl auth can-i create pods/exec` asks about pods named "exec":
  subresources need `--subresource=exec` (fixed); 2 × 100k-process nodes: count 6 s, 5 s
  window 18 s, 4 concurrent ~12 s each, sidecar peak 513 MiB. Fly.io is verified in production (2026-10-01, elixir_toolbox /
  ex-tools, guides/deploy-fly.md): discovery from `ex-tools.internal` with image-id node
  names, IPv6, `fly proxy`, a real agent querying. First-deploy lesson: a cookie copied by
  hand differed from the app's ("Invalid challenge reply" in the app's logs); Fly secret
  digests are value-based, so equal digests confirm equal cookies. IPv6 distribution itself is
  verified locally (2026-09-30: node named with an uncompressed IPv6 address, found via
  host and via DNS). IPv6 lessons: pass parsed addresses to `:erl_epmd.names/1` (an IPv6
  string is taken for a hostname and fails with nxdomain), try both compressed and
  uncompressed spellings of IPv6 node names, and prefer the DNS address family of the
  sidecar's own distribution; more client snippets. Sidecar and app are upgraded
  independently since collection by evaluation (no Porthole on observed nodes); an OTP 27
  sidecar observes OTP 27–29 apps and vice versa (tested 2026-10-01), so one prebuilt image
  can serve everyone. The Docker image is
  verified (2026-09-28): compose with an app on long names and a fixed cookie, discovery
  from DNS_CLUSTER_QUERY, scaling 1→2→1, wrong cookie, missing config, non-root user.
  The builder image tag must exist on Docker Hub (hexpm/elixir tags carry a Debian date). Phase 3: large-node benchmarks, filter pushdown if needed, redaction, package
  split, security review, real-incident evals. Phase 1 (HTTP transport, tokens, per-token
  policy, audit, rate/concurrency limits, on-node deadlines, low priority, byte caps, CI) is
  done
- Crash reasons (would need a logger-fed ring buffer, i.e. state; needs a decision) and
  mailbox contents (`process_info(:messages)` copies the whole queue; risky)

## Architecture decisions

### Per-query snapshots, no sync

SQLite is a throwaway query engine, **not a replica** of node state:

1. Receive the SQL query.
2. Determine which tables it mentions (a word match on table names; no SQL parsing).
3. Collect those tables, with all their columns, right now.
4. Load them into a fresh in-memory SQLite (`exqlite`), run the query, and discard the database.

The BEAM remains the source of truth, so there is nothing to keep in sync. SQLite is there for
the query language (joins, GROUP BY, subqueries, recursive CTEs), which is what makes queries
composable; it is not a storage layer.

Read-only is enforced by a SQLite authorizer (installed after loading) that denies writes,
`ATTACH`, `PRAGMA` and schema changes. Don't add SQL-level validation on top of it.

SQLite's heap is capped (`PRAGMA hard_heap_limit`, set by Porthole before loading; process-wide;
`max_concurrent` × 2 × `max_bytes` + 64 MiB, ~445 MiB by default). Found in the security review
(2026-10-06): one query (`hex(zeroblob(N))`, a string doubled in a recursive CTE) could make
SQLite allocate gigabytes, outside every Porthole limit, and get the sidecar OOM-killed. Past
the cap the query fails with a clear error. A client's `nodes` argument (`:only_nodes`) can only
narrow the server's node set (before, it replaced it, letting a token holder target any node
whose name was an existing atom); malformed values are a bad request, not a crash.

Per-query collection was chosen over periodic sampling on purpose: no cost when nobody is
looking, answers are exact "now", no state. History is out of scope.

### Layering

- **Core:** a pure-Elixir collector API (functions returning rows/maps). Stable, and
  usable without SQL.
- **Query layer:** SQL over in-memory SQLite, built on the core. It could be swapped later
  (e.g. for Datalog) without touching the collectors.
- **Front doors:** CLI + MCP, which are thin.

### Multi-node: collection by evaluation

- **Observed nodes need no Porthole** (decision 2026-10-01): only Elixir and OTP 27+.
  This is what makes a production trial possible without changing or redeploying the app,
  and lets sidecar and app be upgraded independently.
- Each table is two halves: `gather/1` names a function in `Porthole.Gather` that reads raw
  data on the node, and `shape/1` turns it into rows on the querying node (shaping, term
  rendering and deltas never run on production nodes).
- `Porthole.Remote` sends the *compiled* code of those functions (Erlang abstract code) and
  the node evaluates it with `:erl_eval` via `:erpc`. Nothing is loaded on the node. The
  querying node calls `Porthole.Gather` directly for itself.
- **Rules for `Porthole.Gather`, enforced at build time** by `Porthole.Gather.Check`
  (`@after_compile`; a violation fails the build): call only OTP modules plus
  `Enum.reduce/3` (what `for` compiles to; the node may run another Elixir version), and
  no calls to sibling functions (an evaluated fun cannot see them; use anonymous helpers).
  The check also stores each function's abstract code in `Porthole.Gather.Code` at build
  time, because releases strip debug info.
- Trust model: the only code evaluated on nodes is Porthole's own, fixed at build time and
  read-only. Agents send SQL, never code; SQL runs on the querying node. Evaluating needs
  nothing beyond the cookie the querying node already holds.
- Pids, ports and refs are rendered as their own node sees them (`Remote.pid/1`).
- Cost: evaluation dominates. `erl_eval` pays for every interpreted step and variable
  binding, so gather functions do as little per item as possible: one call and one match
  per process, `:lists` functions (compiled on the node) where possible, and tuples rather
  than keyword lists. `Remote.run` passes bindings as a map: with the default orddict,
  binding many variables per process made evaluation 2–3× slower (verified on OTP 27–29).
  100k processes (2026-10-02): `processes` gather 1.3 s evaluated vs 153 ms compiled;
  end to end ~3.8 s, result 19 MB (was ~5.4 s and 47 MB with a function mapped over each
  item). Things that were slower: `:lists.zipwith` over `process_info` (extra list work).
- Every row gets a `node` column; all nodes' rows go into one in-memory DB.
- Only the querying node needs `exqlite`. Keep `Porthole.Gather` free of NIF deps.
- **Decision (2026-09-28): production means a separate sidecar, with a fixed cookie.**
  Running Porthole embedded in the app (plug in the prod router) was considered and set aside:
  it avoids cookie handling, but an overloaded or down app takes Porthole with it (exactly
  when it is needed) and it puts a NIF and a port on production nodes. The cost of the
  sidecar is that the app must use a fixed cookie shared as a secret (`RELEASE_COOKIE`), since
  `mix release` otherwise generates one per build. The team-setup guide makes this step 1 of
  the production setup; don't document the sidecar as if teams already had a shared cookie.
  The sidecar finds nodes by *where* the app runs (DNS / hosts + epmd names), never by
  requiring node names up front.

### Cost controls (important)

- Collect only the referenced tables. `Process.info/2` uses an explicit item list, and
  process dictionary entries are read key by key (`{:dictionary, key}`), never whole.
- Nothing runs between queries.
- `:erpc` does **not** stop remote work when the caller times out (verified). Collection
  therefore runs in a low-priority worker with a deadline enforced on the observed node
  itself, and the tables leave out the collecting processes (`self()` and `$callers`).
  Never rely on the caller's timeout alone to bound work on a production node.
- Hard caps (policy): rows collected per table per node (`max_rows`, on the node), bytes
  loaded per query (`max_bytes`, the querying node's memory budget: split evenly across
  nodes and tables; decision 2026-10-05), rows and bytes returned (`max_result_bytes`,
  32 KB by default: a 55 KB supervision tree filled an agent's context, 2026-12-09),
  query/collection timeout, window length; cells are cut at 1 KB. Every cut sets `truncated`
  and adds a human-readable entry to `notes` saying which limit cut it.
- Load limits (policy, enforced by `Porthole.Limiter`): `max_concurrent` queries on the
  querying node across all clients, and `queries_per_minute` per identified client (the
  `:client` query option; MCP passes the token id or "stdio"; library calls without a client
  are only concurrency-limited). Rejections are `:busy` / `:rate_limited` errors with a retry
  hint; rejected queries don't count. The limiter monitors query processes so crashes free
  slots, and it only starts where SQLite is available: observed nodes run no Porthole
  processes (tested), and don't need Porthole at all.
- The snapshot is **not atomic**, since processes change during the walk. Document this.
- Measured under CPU saturation (2026-10-02, laptop, 8 schedulers, 16 busy loops): the
  `processes` walk is ~30–50× slower than idle at low priority (10k processes: 0.34 s →
  16 s; 100k: 4.3 s → ~120 s), so it times out at the default 10 s on saturated nodes;
  `system` and `ets_tables` stay in milliseconds. Collecting did not measurably affect app
  latency. Normal priority was tried and rejected: only 3–5× faster (100k still 20–38 s)
  and it caused 180–300 ms stalls in app processes. Reduce work instead of raising
  priority.

### Trust boundary (important)

Porthole guarantees that *its tool* is read-only. The node running queries holds the
distribution cookie, which grants full control of the cluster (there is no read-only cookie).
In production the HTTP sidecar keeps the cookie inside the cluster and agents only get a URL
and a token. That holds only if Porthole is the agent's only route into production and the
sidecar host is protected; the stdio transport puts the cookie next to the agent and is for
development. Never present Porthole as a security boundary on its own.

HTTP requests are checked before any work: bearer token (401), `Origin` allowlist (403,
DNS-rebinding protection), 1 MB body cap. The server refuses to start without tokens and
binds to 127.0.0.1 by default. Plug and Bandit are optional deps; modules using them are
wrapped in `if Code.ensure_loaded?(...)`.

### Versions

Elixir 1.18+ (built-in `JSON`) and OTP 27+ where queries run. Observed nodes: Elixir (any
recent version) and OTP 27+ (`Process.info/2` with `{:dictionary, key}` fails on OTP 25;
OTP 26 is untested). CI (`.github/workflows/ci.yml`) runs 1.18/27, 1.19/28 and 1.20/29.
The gather code checks the OTP version per query and reports old nodes, and nodes without
Elixir, in `errors`; never add checks that could crash a host application at boot.

### Capability tiers (the model is designed now, only Observe is implemented)

| Tier     | Examples                                    | Gate                  |
|----------|---------------------------------------------|-----------------------|
| observe  | table queries, sampled stats                | allowed by policy     |
| trace    | budgeted trace sessions                     | allowed with budgets  |
| evaluate | code eval, `:sys.get_state`                 | sandboxed / dev only  |
| mutate   | kill, `:sys.replace_state`, hot code load   | human approval        |

Policies compose by **intersection** (environment ∩ session ∩ request budget), following the
same model as Airlock. Every query should be audit-loggable: queries emit
`[:porthole, :query, *]` telemetry, and the MCP server logs every query to stderr.

## Tables

Each table is a module in `lib/porthole/tables/` implementing `Porthole.Table` (`name`,
`description`, `columns`, `key`, `deltas`, `gather/1`, `shape/1`) and listed in
`Porthole.Table.all/0`. Its node-side half is a function in `Porthole.Gather`.
Every table also gets a `node` column at load time. Column docs live in the modules and flow
into the MCP tool description, so keep them short and useful to an agent.

- `processes`: pid, registered_name, initial_call, current_function, waiting_on, label,
  application, ancestors, status, message_queue_len, memory, binary_memory, reductions,
  links/monitors/monitored_by counts. Deltas: reductions, memory, message_queue_len,
  binary_memory.
  - `initial_call` is translated like `:proc_lib.translate_initial_call/1` (via
    `$initial_call`); supervisors' `{supervisor, Mod, 1}` renders as `Mod.init/1`.
  - `waiting_on`: a process blocked in a gen call or `Task.await` monitors its target, and
    that is its most recent (last) monitor. Relies on undocumented VM ordering; best effort.
  - `application` is derived from the group leader (application master).
- `supervisors`: one row per child: pid, name, module, child_id, child_pid, child_status,
  child_type. Found by walking each application's supervision tree (application master →
  its helper process → top supervisor, then children of type supervisor), so the cost
  depends on the number of supervisors, not processes (100k processes, saturated node:
  0.2–0.6 s vs 82 s for a full scan; measured 2026-10-02). The `all_supervisors` query
  option (MCP argument, `--all-supervisors`) scans every process instead, which also finds
  supervisors outside any application tree. Both recognize supervisors by `$initial_call`
  (Supervisor, DynamicSupervisor, Task.Supervisor) and only call those: a child declared
  `type: :supervisor` that is not one is never sent `which_children` (it would crash it;
  tested). `which_children` with a 1s timeout, `unreachable` if no answer. No
  strategy or restart counts: those need `:sys.get_state` (evaluate tier). Restart loops
  are detected via the supervisor's `reductions_delta`.
- `ets_tables`: id, name, owner, type, protection, size, memory. Deltas: size, memory.
  Metadata only, never contents.
- `ports`: port, name, owner, local/remote address, os_pid, input, output, queue_size,
  memory. Deltas: input, output, queue_size. Only inet-driver sockets (`gen_tcp`/`gen_udp`),
  not the NIF-based `:socket` module.
- `applications`: name, vsn, description, running.
- `system`: one row per node: memory by category, process/atom/port/ETS counts vs limits,
  run_queue, schedulers, reductions, uptime. The starting point of most investigations.
  Scheduler utilization is deliberately absent (it requires flipping a VM flag).
- Trace tables (`Table.traces/0`, filled during the window by the `trace` argument, see
  Tracing): `trace_messages`, `trace_calls`, `trace_exits`.

## Eval set (replace with real incidents from client work)

Each question is an acceptance test. Compare an agent that has this tool against one with only
shell/remote console access.

1. Which GenServer is serializing calls and driving p99 latency up?
2. What's leaking memory, and on which node?
3. Which supervisor is restart-looping, and what are its children?
4. Which processes have the largest mailboxes, grouped by what spawned them?
5. Which ETS tables are growing fastest over a 10s window, and who owns them?
6. Which processes burn the most reductions over a 5s window?
7. Are there orphaned processes (no links, no monitors, not supervised)?
8. Which application's processes account for most memory?

9. Which input makes a function fail silently (a trace of shapes)?

Added beyond the original set: is any VM limit getting close (`system`)? Who is leaking
sockets (`ports`)? Is there a deadlock (recursive CTE over `waiting_on`)? Who floods the stuck
mailbox (4b, a trace: `trace_messages`)?

All of these are answered with one query each in `test/porthole/eval_test.exs` against
`Porthole.Demo`.

## Working conventions

  Also GC and port I/O counters (`gc_count`, `gc_bytes_reclaimed`, `io_input_bytes`,
  `io_output_bytes`), `persistent_term` count and memory (`persistent_term:info/0`; large
  binaries in terms count in `memory_binary`), all with deltas, and deltas for `atom_count`
  and `ets_count` (2026-10-28). The cookbook's "Finding a leak" section uses them with
  `allocators` and `processes`; slow leaks are found by comparing two snapshots minutes
  apart (Porthole keeps no history, by design).
- `allocators`: one row per memory allocator (`erlang:system_info({allocator, A})`, OTP 23+
  format: per instance, `mbcs`/`sbcs`/`mbcs_pool` with `blocks` [{type, [{size, ...}]}]
  and `carriers_size`): used (blocks) vs allocated from the OS (carriers), unused,
  peak, single-block carriers. Explains RSS above `memory_total` (fragmentation). After
  recon_alloc (recon 2.5.6 checked), read-only, ~0.5 ms to read; summed on the querying
  node. Deltas: used, allocated, unused.
- Write tests with a real test supervision tree and spawned processes. Don't mock the runtime.
  Multi-node tests use `:peer` nodes with only Elixir on their code path (no Porthole, no
  `exqlite`), which proves observed nodes need nothing from Porthole.
- `Porthole.Demo` (`test/support/porthole/demo.ex`, also compiled in dev for
  `mix porthole.query --demo`) starts `:shop`, a small OTP application with planted problems,
  one per eval question: serializing server, leak, restart loop, stuck mailbox, growing ETS,
  hot loop, orphan, socket leak, deadlocked pair. Add one when adding an eval question.
  Start it with `Porthole.Demo.start/1` (unlinked, so it survives `iex -S mix run -e`), stop
  it with `stop/0`.
- **Keep the demo blind.** Everything visible at runtime (module, registered, table and
  application names, child ids, messages) must look like an ordinary app: no "demo",
  "leak", "slow", "crash" or similar. The first agent eval recognized the old descriptive
  names and read the answers off them. The answer key lives only in the moduledoc.
- Every ```sql block in `guides/` is executed by `test/porthole/guides_test.exs` against the
  demo (`-- window_ms: N` in a block turns on sampling). When the schema changes, the guides
  must still pass. Check new guide queries return sensible rows, not just that they run.
- All outputs are agent-facing: structured, bounded, with explicit truncation markers.
- Before finishing: `mix format`, `mix compile --warnings-as-errors`, `mix test`, and
  `mix docs` without warnings.
