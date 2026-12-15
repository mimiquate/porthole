# Porthole

Read-only SQL over a live BEAM system, built for coding agents.

A porthole is a window you can look through but not pass through. Porthole
exposes a running node's processes, supervisors, ETS tables and applications
as SQL tables, so an agent can compose one precise question instead of calling
many narrow tools. It is a sibling of Airlock: Airlock controls what agents can
*do*, Porthole controls what they can *see*.

> **Status:** spike. The `observe` and `trace` capability tiers are implemented.

**Does it help?** In a [blind eval](evals/2026-09-shop-blind.md) on an
app with nine planted problems, an agent with Porthole found 9/9 in about a
minute without touching the node. The same agent with only a shell found
7/9 in about two minutes, made one wrong claim, and along the way copied a
whole mailbox and a whole ETS table, ran application code and enabled
tracing on a live process. [Two later Porthole runs](evals/2026-10-shop-blind.md)
found 7/9 and 8/9, with no wrong claims and nothing changed: the problems
they missed were ones they never looked at. These are single runs, so
indicative rather than conclusive. On a real application, an agent with
Porthole [found and explained an exponential memory
leak](case-studies/2026-12-subscription-context-leak.md) on the running app,
and confirmed its fix.

## Try it on your production app

Porthole is not a dependency of your app. It runs next to it, as a separate
sidecar that holds the app's cookie: agents get a URL and a token, never the
cookie. Your app is not changed or redeployed; any Elixir app on OTP 27+
whose nodes are clustered with long names works.

```console
$ mix archive.install hex porthole   # once; remove it with: mix archive.uninstall porthole
$ mix porthole.fly.up my-app                     # on Fly.io
$ mix porthole.k8s.up my-app --namespace prod    # or on Kubernetes (my-app is the Deployment)
$ mix porthole.railway.up my-app                 # or on Railway (my-app is the service)
```

`up` reads your app's settings, deploys the sidecar, checks that it sees
your nodes, and prints the two commands left: the tunnel, and the one that
connects your agent. `mix porthole.fly.down my-app` (or `k8s.down`, `railway.down`)
removes everything. Details: [Fly.io](guides/deploy-fly.md),
[Kubernetes](guides/deploy-kubernetes.md), [Railway](guides/deploy-railway.md).

The archive provides the commands that need no project (`fly.up`/`down`,
`k8s.up`/`down`, `railway.up`/`down`, `gen.token`); the ones that run queries locally
(`query`, `mcp`, `doctor`, `server`) run inside a project that depends on
Porthole. `up` and `down` use a Unix shell: on Windows, run them under WSL.
Archives are installed per Elixir version (asdf and mise keep one Mix home
per version), so install it with the Elixir version you run it with.

To install nothing at all, run the same commands through `Mix.install`:

```console
$ elixir -e 'Mix.install([:porthole]); Mix.Task.run("porthole.fly.up", ["my-app"])'
```

## Other ways to use it

```console
# From a checkout of Porthole: try it on a small app with planted problems
$ mix porthole.query --demo \
    "SELECT initial_call, sum(message_queue_len) AS queued FROM processes GROUP BY 1 ORDER BY 2 DESC LIMIT 3"

# Query a running app from a separate VM; sample over 5s for _delta columns
$ mix porthole.query --connect my_app@127.0.0.1 --cookie secret --window 5000 \
    "SELECT registered_name, reductions_delta FROM processes ORDER BY 2 DESC LIMIT 10"
```

The app being queried does not need Porthole: it only needs to be an Elixir
app on OTP 27+ that you can connect to with its cookie. If a node doesn't
answer, `mix porthole.doctor` checks each node (reachable, Elixir, OTP, a
real collection) and explains what to fix.

From a remote shell or IEx: `Porthole.print("SELECT ...")`, or
`Porthole.query/2` for a `Porthole.Result`.

For agents, Porthole is an MCP server with one `query` tool.

- **In development**, mount it in your router and connect the agent to it:

  ```elixir
  if Mix.env() == :dev do
    forward "/porthole", Porthole.MCP.Plug, auth: :localhost
  end
  ```

  ```console
  $ claude mcp add --transport http porthole http://localhost:4000/porthole
  ```

- **In production**, `mix porthole.server` runs a sidecar inside the cluster
  that holds the cookie and serves MCP over HTTP. Agents get a URL and a token
  (`mix porthole.gen.token`), never the cookie. The app itself is not
  changed or redeployed:

  ```console
  $ RELEASE_COOKIE=... mix porthole.server --connect my_app@10.0.1.12 --all-nodes --bind 0.0.0.0
  $ claude mcp add --transport http porthole https://porthole.internal:4040/ \
      --header "Authorization: Bearer ph_..."
  ```

### Example questions

```sql
-- Which ETS tables grow fastest, and who owns them? (--window 10000)
SELECT e.name, e.size_delta, p.registered_name AS owner
FROM ets_tables e JOIN processes p ON p.node = e.node AND p.pid = e.owner
ORDER BY e.size_delta DESC LIMIT 5;

-- Which application's processes use the most memory?
SELECT application, count(*), sum(memory) FROM processes GROUP BY 1 ORDER BY 3 DESC;

-- Orphans: no links, no monitors, not supervised
SELECT pid, initial_call FROM processes
WHERE links_count = 0 AND monitors_count = 0 AND monitored_by_count = 0
  AND pid NOT IN (SELECT child_pid FROM supervisors WHERE child_pid IS NOT NULL);
```

## Guides

- [What agents do with Porthole](guides/use-cases.md): the six situations
  teams use it in, with the queries and workflows for each.
- [Query cookbook](guides/cookbook.md): copy-paste queries by question, all
  tested against a live demo system.
- [Deploying the sidecar on Fly.io](guides/deploy-fly.md): try it on a
  production app with `mix porthole.fly.up my-app` (no change to the app),
  remove it with `mix porthole.fly.down my-app`, or set it up to stay.
- [Deploying the sidecar on Kubernetes](guides/deploy-kubernetes.md): the
  same, with `mix porthole.k8s.up my-app` / `k8s.down`, or a manifest.
- [Deploying the sidecar on Railway](guides/deploy-railway.md): the same,
  with `mix porthole.railway.up my-app` / `railway.down`, or by hand.
- [Setting up your team](guides/team-setup.md): development and production
  setup, agent instructions, policy, audit, and the trust boundary.
- [Evals](evals/README.md): reproducible runs of an agent with Porthole
  against one with only a shell, on an app with planted problems.

## Tables

| Table          | One row per       | Columns                                                                                                   |
|----------------|-------------------|-----------------------------------------------------------------------------------------------------------|
| `processes`    | process           | pid, registered_name, initial_call, current_function, waiting_on, label, application, ancestors, status, message_queue_len, memory, binary_memory, reductions, links/monitors/monitored_by counts |
| `supervisors`  | supervisor child  | pid, name, module, child_id, child_pid, child_status, child_type                                          |
| `ets_tables`   | ETS table         | id, name, owner, type, protection, size, memory                                                           |
| `ports`        | port / socket     | port, name, owner, local_address, remote_address, os_pid, input, output, queue_size, memory               |
| `applications` | loaded app        | name, vsn, description, running                                                                           |
| `system`       | node              | memory by category, process/atom/port/ETS counts vs limits, run_queue, schedulers, uptime, GC and port I/O counters |
| `allocators`   | memory allocator  | bytes taken from the OS vs in use (fragmentation), peak, large blocks                                     |

With a window and a `trace` argument, a query can also record what happens
during the window, in one of four more tables (tracing is off unless the
server enables it; see [tracing](guides/team-setup.md#tracing)):

| Table | One row per | Columns |
|-------|-------------|---------|
| `trace_messages` | message sent to a process (`messages_to`) | sender (with its name, initial call and who started it), receiver, tag (what kind of message), at_ms |
| `trace_calls` | process and function called (`calls`) | pid (with its name, initial call and who started it, if still alive), function, calls, time_us |
| `trace_exits` | exit of a process or of what it started (`exits`) | pid, name, initial_call, started_by, reason (class), location, at_ms |
| `trace_shapes` | call to one function (`shapes`) | pid, name, initial_call, started_by, args and result *shapes*, outcome (ok/error/returned/raised), duration_us, at_ms |

Every table has a `node` column. With a window, `processes` gains
`reductions_delta`, `memory_delta`, `message_queue_len_delta` and
`binary_memory_delta`, `ets_tables` gains `size_delta` and `memory_delta`,
`ports` gains `input_delta`, `output_delta` and `queue_size_delta`,
`allocators` gains `used_bytes_delta`, `allocated_bytes_delta` and
`unused_bytes_delta`, and `system` gains deltas for memory, process, port,
atom and ETS table counts, persistent terms, reductions, garbage collection
and port I/O.

## How it works

For every query, Porthole finds the tables the SQL mentions, collects them
right now on each requested node, loads the rows into a
fresh in-memory SQLite database, runs the query and throws the database away.
SQLite is a query engine here, not a replica: it provides the joins,
aggregates and subqueries, and the running system stays the source of truth.

- **Read-only.** A SQLite authorizer denies all writes, `ATTACH`, `PRAGMA` and
  schema changes. Collectors read metadata only, never ETS contents or process
  state.
- **Bounded.** Rows and bytes collected, rows and bytes returned, cell size, term size
  and query time are capped; `truncated` and `notes` say what was cut.
  Collection runs at low priority with a deadline enforced on each node, and
  queries are rate limited per client and capped in concurrency.
- **Not atomic.** Processes change while a table is walked.
- **Nothing to install on observed nodes.** Porthole sends its own fixed,
  read-only collection code over distribution and the node evaluates it
  (`:erl_eval`, part of OTP): any Elixir app on OTP 27+ can be observed
  without adding Porthole as a dependency or redeploying it. Agents never
  send code, only SQL, which runs on the querying node (the only one that
  needs SQLite; `exqlite` is an optional dependency). The price is CPU on
  the observed node: interpreted code is several times slower than compiled
  code, about 1.3 s of one scheduler (at low priority) to collect 100k
  processes. See [what evaluation
  costs](guides/team-setup.md#what-evaluation-costs).
- **Authenticated.** The HTTP server requires a bearer token per client; each
  token carries its own policy, and removing it revokes access.
- **Traces are bounded too.** A trace runs in an OTP trace session that the
  VM removes as soon as it ends (window over, query abandoned, connection
  lost); it lasts at most 10 s, stops early at an event or memory limit, and
  runs one at a time. Messages
  and exits keep metadata only: a message's sender and kind, never its
  contents; an exit's reason class, never its data. **Shapes show more:** the
  structure of a function's arguments and results, with their atoms and
  **map keys as they are** (keys can be personal data, such as emails), so
  they are off unless an operator enables them too (`trace_shapes: true`).
  Tracing itself is off unless the server enables it.
- **Policies** define every tier (`observe`, `trace`, `evaluate`, `mutate`)
  and compose by intersection: `config :porthole, :policy` ∩ session ∩
  request.
- **Auditable.** Every query from an agent is recorded as structured JSON
  (client, SQL, nodes, outcome, duration); every query also emits
  `[:porthole, :query, *]` telemetry.
- **Versions.** Elixir 1.18+ and OTP 27+ where queries run; observed nodes
  need Elixir and OTP 27+. Tested in CI.

## Security

Porthole's tool is read-only, but the sidecar holds your cluster's cookie:
read [what it guarantees and what it does not](SECURITY.md), and report
vulnerabilities privately as described there.

## Development

```console
$ mix test   # includes multi-node tests using :peer
```

`test/porthole/eval_test.exs` answers each eval question with one query
against the demo app (a small shop with planted problems, in `test/support`).
