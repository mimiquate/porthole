# Setting up your team

This guide covers what a team does so its agents can use Porthole:
installation, development and production setups, the instructions that tell
agents when and how to use it, and the human side of the workflow.

## Install

For development, add Porthole to your application. Only the node that *runs
queries* needs SQLite, so `exqlite` can be a dev-only dependency:

```elixir
def deps do
  [
    {:porthole, "~> 0.1", only: :dev},
    {:exqlite, "~> 0.41", only: :dev}
  ]
end
```

Nodes that are only *observed* (your production release) need nothing from
Porthole: no dependency, no configuration, no redeploy. Porthole sends its
own read-only collection code over distribution and the node evaluates it
with `:erl_eval`, which is part of OTP. Any Elixir app on OTP 27+ can be
observed as it runs today.

## Development

In development, mount Porthole inside your app and point the agent at it. No
named node, cookie, sidecar or token is needed.

**1. Add the dependencies for development:**

```elixir
{:porthole, "~> 0.1", only: :dev},
{:exqlite, "~> 0.41", only: :dev}
```

**2. Mount the endpoint in your router, in development only:**

```elixir
# lib/my_app_web/router.ex
if Mix.env() == :dev do
  forward "/porthole", Porthole.MCP.Plug, auth: :localhost
end
```

Put it outside any `pipe_through` (the endpoint is not a browser page).
`auth: :localhost` accepts requests only straight from your machine: other
addresses, proxied requests and browsers are rejected, and a warning is
logged when the router compiles. Never enable it in production.

**3. Connect the agent**, e.g. for Claude Code:

```console
$ claude mcp add --transport http porthole http://localhost:4000/porthole
```

or commit it for the whole team in `.mcp.json`:

```json
{
  "mcpServers": {
    "porthole": {"type": "http", "url": "http://localhost:4000/porthole"}
  }
}
```

That's it: with `mix phx.server` running, the agent has a `query` tool whose
description includes the full schema.

### Without Phoenix

Serve the same plug with Bandit, in development only, e.g. in your
application's children:

```elixir
children =
  if Mix.env() == :dev,
    do: [{Bandit, plug: {Porthole.MCP.Plug, auth: :localhost}, port: 4040}],
    else: []
```

and connect the agent to `http://localhost:4040/`.

### Over distribution instead

To inspect a node started separately (or a non-HTTP app), start it as a named
node and let the MCP server join it over stdio:

```console
$ iex --sname my_app@localhost --cookie dev -S mix
```

```json
{
  "mcpServers": {
    "porthole": {
      "command": "mix",
      "args": ["porthole.mcp", "--connect", "my_app@localhost", "--cookie", "dev"]
    }
  }
}
```

Run `mix compile` before the agent starts: this MCP server speaks over
stdout, and compiler output there would corrupt the protocol. The dev cookie
ends up next to the agent, which is fine in development and exactly what the
[production setup](#production) avoids.

### Checking the setup

`mix porthole.doctor` checks that each node can be observed: reachable,
running Elixir on OTP 27+, and a real collection. It explains what to fix
when something is off:

```console
$ mix porthole.doctor --connect my_app@localhost --cookie dev
✓ my_app@localhost  OTP 29, Elixir 1.20.4, latency 0ms, collection 5ms
```

To try Porthole without an app, `mix porthole.query --demo "..."` runs
queries against a small built-in app with planted problems.

## Tell your agent when to use it

Agents use tools they are told about. Add something like this to your
`AGENTS.md` / `CLAUDE.md`:

```markdown
## Inspecting the running system (Porthole)

The `porthole` MCP tool runs read-only SQL against the running app. Use it
instead of guessing about runtime state.

- After changing processes, supervisors or ETS tables, verify with a query that
  they exist where expected, then exercise the feature and check again.
- When something hangs or times out, follow `processes.waiting_on` to find who
  is blocked on whom.
- For resource problems, start with the `system` table, rank with
  `ORDER BY ... LIMIT`, and pass `window_ms` to measure change (`_delta` columns)
  before concluding something is growing.
- When memory looks wrong, check `allocators` before calling it a leak: memory
  taken from the OS but not in use is fragmentation, not a leak.
- If tracing is enabled, use a short `trace` to answer *who* or *why* once a
  snapshot points at a process or function; results are samples, so read
  `notes`.
- Explain findings in terms of our code: group or join by `initial_call`,
  `application` and `supervisors`, not raw pids.
- Join on `node` as well as pids. Aggregate in SQL; don't fetch raw rows.
- If a result says `truncated: true`, read `notes` before trusting counts.
- Porthole cannot kill, restart or change anything. Propose actions; a human
  takes them.
```

**Pre-approve the tool.** It is read-only, so asking for permission on every
query only adds friction, and in our runs Claude Code's auto-mode check
intermittently failed on it. Allow it for the whole team in the project's
`.claude/settings.json` (use the name you registered the server under):

```json
{"permissions": {"allow": ["mcp__porthole__query"]}}
```

Add team-specific knowledge too: the names of your critical processes and
tables, what "normal" looks like (e.g. "the pool has 10 connections per node,
mailboxes above 100 are unusual"), and links to your runbooks.

## Production

In production, agents reach the cluster through a **sidecar**: a separate VM
that joins the cluster as a hidden node, holds the distribution cookie, runs
the queries (it is the only place SQLite runs) and serves MCP over HTTP.
Agents get a **URL and a token, never the cookie**.

```
Agent ──HTTPS + token──▶ sidecar (holds the cookie) ──distribution──▶ your nodes
```

Your app does not change: it needs no Porthole dependency and no redeploy.
The sidecar is deployed separately, inside the cluster's private network, so
it keeps working when the app is struggling (which is when you need it) and
the app carries no extra NIF, port or process. Removing the sidecar removes
Porthole entirely.

Setting it up for the first time takes five steps, in this order.

### 1. Give your app a fixed cookie

The sidecar joins your cluster with the same cookie as your app, so the
cookie has to be a value you control. **If your app does not set one, `mix
release` generates a random cookie at build time**: your servers share it
(they come from the same build), but it changes on every deploy and nothing
outside the build knows it.

To check: if your app's cookie comes from a `RELEASE_COOKIE` secret (or a
fixed `cookie:` in the release config), it is fixed; otherwise it is
generated. In a remote console, `Node.get_cookie()` shows the current value.

To fix it, generate a value once and store it as a secret that both the app
and the sidecar receive as `RELEASE_COOKIE`:

```console
$ mix phx.gen.secret 32      # or: openssl rand -base64 32
```

For example `fly secrets set RELEASE_COOKIE=...` on Fly.io, or a Kubernetes
Secret mounted as an environment variable in both Deployments. Many teams
already do this so that clustering survives rolling deploys, when servers
from two builds run side by side.

### 2. Create a token per client

Each agent, team or person gets its own token, so the audit log says who
asked and each can be revoked on its own:

No server is needed for this: tokens are generated on your machine, in any
project with Porthole as a dependency (your app's, for development) or in a
checkout of Porthole.

```console
$ mix porthole.gen.token oncall
Token for oncall (give this to the client; it is shown only once):

    ph_EXAMPLE-not-a-real-token

Server configuration, either in config (one entry per client in the list):

    config :porthole, :tokens, [
      [id: "oncall", sha256: "fd07d512979f51c4..."]
    ]

or, for the sidecar, in PORTHOLE_TOKENS (comma separated):

    PORTHOLE_TOKENS=oncall:fd07d512979f51c4...

Connect an agent, e.g. Claude Code (the URL is known once the sidecar is
reachable, see step 4):

    claude mcp add --transport http porthole <SIDECAR_URL> --header "Authorization: Bearer ph_EXAMPLE-not-a-real-token"
```

Only the hash goes in the server's configuration. A token can carry a policy
that narrows what that client sees (in a config file, `PORTHOLE_CONFIG` for
the sidecar):

```elixir
config :porthole, :tokens, [
  [id: "oncall", sha256: "fd07d5..."],
  [id: "ci-deploy-check", sha256: "60303a...", policy: [max_result_rows: 50]],
  [id: "contractor", sha256: "b5bb9d...", policy: [nodes: [:"my_app@staging-1"]]]
]
```

Removing an entry revokes the token.

### 3. Run the sidecar

The sidecar is a small application in [`sidecar/`](https://github.com/mimiquate/porthole/tree/main/sidecar),
configured entirely by environment variables and shipped as a release or a
Docker image. It joins your cluster as a hidden node (so it does not appear
in your nodes' `Node.list/0`) and keeps following it: nodes that join or
leave are picked up within seconds, without a restart.

**You tell it where your app runs, not what its nodes are called.** It asks
each host's Erlang port mapper (epmd, port 4369, which your cluster already
uses) which nodes live there. Addresses that change on every deploy, and
node names that include a release id, are handled for you.

In the common case the sidecar needs three variables, all of which you
already have:

| Variable | Where it comes from |
|---|---|
| `RELEASE_COOKIE` | The same secret as your app (step 1) |
| `PORTHOLE_TOKENS` | `mix porthole.gen.token` (step 2) |
| `DNS_CLUSTER_QUERY` | The same value your app clusters with (Phoenix apps have it, e.g. `my-app.internal` on Fly.io or the headless Service name on Kubernetes) |

```console
$ cd sidecar && MIX_ENV=prod mix release
$ RELEASE_COOKIE="$RELEASE_COOKIE" PORTHOLE_TOKENS="oncall:fd07d5..." DNS_CLUSTER_QUERY="my-app.internal" \
  _build/prod/rel/porthole_sidecar/bin/porthole_sidecar start
```

The sidecar names itself `porthole@<its IP>` (from `POD_IP`,
`FLY_PRIVATE_IP`, or the host's address) and uses long names, as clusters
that find each other by address do.

**If your app does not cluster through DNS**, list where it runs instead:
`PORTHOLE_NODES=10.0.1.12,10.0.1.13` (hosts), or full node names if you know
them (`shop@10.0.1.12`). One reachable node is enough when it is connected
to the rest: the sidecar follows its peers.

All variables:

| Variable | Meaning | Default |
|---|---|---|
| `DNS_CLUSTER_QUERY` | DNS name(s) to find your app's hosts | |
| `PORTHOLE_NODES` | Hosts or full node names, comma separated | |
| `PORTHOLE_DISCOVERY` | `dns:<name>`, when your app uses another variable than `DNS_CLUSTER_QUERY` | |
| `PORTHOLE_NODE_PREFIX` | Only observe nodes whose name starts with this (if hosts run other Erlang nodes) | all |
| `PORTHOLE_FOLLOW_PEERS` | Also observe every node the found nodes are connected to | `true` |
| `PORTHOLE_TOKENS` | Clients, `id:sha256,...` | required |
| `PORTHOLE_PORT` / `PORTHOLE_BIND` | Where to listen | `4040` / `0.0.0.0` |
| `PORTHOLE_CERTFILE` / `PORTHOLE_KEYFILE` | Serve HTTPS | |
| `PORTHOLE_CONFIG` | An Elixir config file for per-token policies and the environment policy | |
| `PORTHOLE_TRACE` | `true` lets agents trace (see [tracing](#tracing)) | off |
| `PORTHOLE_TRACE_SHAPES` | `true` lets traces record shapes, which show map keys (see [shapes](#shapes-and-map-keys)); needs `PORTHOLE_TRACE` | off |
| `RELEASE_NODE` / `RELEASE_DISTRIBUTION` | Override the sidecar's own name / name type | `porthole@<IP>` / `name` |

The sidecar refuses to start without tokens or a place to look, and it logs
which nodes it observes, which it cannot connect to, and when it finds none.
Remote consoles and `rpc` calls (`rem-*`, `rpc-*` nodes) are never observed. `GET /healthz` answers `200 ok`
for liveness checks, and `mix porthole.doctor` checks each node in detail.

**Fly.io.** [Deploying the sidecar on Fly.io](deploy-fly.md) has the exact
commands, from creating the app to connecting an agent. To try Porthole on
a production app first, `mix porthole.fly.up my-app` sets up a sidecar in
one command (reading the cookie from the running app, so the app need not
have a fixed one yet) and `mix porthole.fly.down my-app` removes it.

**Docker.** Use the published image (amd64 and arm64):

```console
$ docker run -p 4040:4040 -e RELEASE_COOKIE="$RELEASE_COOKIE" \
    -e PORTHOLE_TOKENS="oncall:fd07d5..." -e DNS_CLUSTER_QUERY="my-app.internal" \
    ghcr.io/mimiquate/porthole-sidecar:latest
```

`:latest` follows `main`; releases add versioned tags (`:0.1.0`). The
image's Elixir/OTP need not match your cluster's: it runs OTP 27, which
observes apps on OTP 27 to 29 (tested). To build it yourself, from the
repository root: `docker build -f sidecar/Dockerfile -t porthole-sidecar .`
(choose versions with `--build-arg OTP_VERSION=...`).
On IPv6-only networks (such as Fly.io's), also pass
`ERL_AFLAGS="-proto_dist inet6_tcp"`, as your app does.

**Kubernetes.** [Deploying the sidecar on Kubernetes](deploy-kubernetes.md)
has the manifest, and `mix porthole.k8s.up my-app` / `mix porthole.k8s.down
my-app` to try it on a production Deployment first (verified on kind; not
yet on a managed cluster).

**Railway.** [Deploying the sidecar on Railway](deploy-railway.md) adds the
sidecar as a service of your app's project, referencing your app's
`RELEASE_COOKIE` variable, and `mix porthole.railway.up my-app` /
`mix porthole.railway.down my-app` try it first (verified with a test app;
not yet with a production one).

**Without the packaged sidecar**, any project that depends on `porthole`,
`exqlite`, `plug` and `bandit` can run the same server with
`mix porthole.server --connect my_app@10.0.1.12 --all-nodes --bind 0.0.0.0`
(with the cookie in `RELEASE_COOKIE`, so it stays off the command line), or
add `{Porthole.Server, ...}` to its
supervision tree. The server refuses to start without at least one token,
listens on `127.0.0.1` unless told otherwise, and serves HTTPS with
`--certfile`/`--keyfile`. Without those, terminate TLS in front of it
(ingress, load balancer): tokens must not travel in clear text outside a
trusted network.

### 4. Make the sidecar reachable for agents

The agent's machine must reach the sidecar's port (4040 by default). How is
up to you; the address you end up with is the sidecar URL:

| How | Sidecar URL |
|---|---|
| Nothing exposed: each person opens a tunnel when needed, e.g. `kubectl port-forward deploy/porthole 4040:4040` or `fly proxy 4040:4040 -a my-porthole` | `http://localhost:4040/` |
| An internal hostname behind your load balancer or ingress, over VPN or the office network | `https://porthole.mycompany.internal/` |
| A private network address | `https://10.0.1.50:4040/` |

Tunnels are the simplest start: nothing is exposed and the traffic is
encrypted by the tunnel. Avoid exposing the sidecar on the public internet;
it is authenticated, but the safest sidecar is one only your network can
reach. Anywhere outside a trusted network, use HTTPS (tokens are bearer
credentials).

### 5. Connect the agent

With the token from step 2 and the URL from step 4, e.g. for Claude Code:

```console
$ claude mcp add --transport http porthole http://localhost:4040/ \
    --header "Authorization: Bearer ph_EXAMPLE-not-a-real-token"
```

For people added later, when the URL is known, `mix porthole.gen.token ana
--url <SIDECAR_URL>` prints this command ready to paste. Other MCP clients
that support the Streamable HTTP transport with custom headers take the same
URL and header.

### Understand the trust boundary

Porthole guarantees that **its tool** is read-only: queries cannot write,
and collectors only read metadata. The only code that runs on your nodes is
Porthole's own collection code, fixed when the sidecar is built and checked
at compile time to call nothing but OTP's introspection functions; agents
send SQL, never code, and SQL runs on the sidecar. The cookie is different: in Erlang
distribution it grants full control of the cluster, and there is no
read-only cookie. The sidecar keeps it out of the agent's reach, which holds
as long as:

- **Porthole is the agent's only route into production.** An agent that
  also has SSH, `kubectl exec`, `bin/my_app rpc` or cloud credentials can
  bypass it.
- **The sidecar is protected like any service holding cluster credentials.**
  Whoever controls its host has the cookie.
- **Everything outside the cluster goes over TLS**, since tokens are bearer
  credentials.

Observe access still reveals information (process and table names, labels,
the addresses your nodes connect to, versions). That is usually fine for an
engineering team, but it is a deliberate grant: scope tokens with policies.

The requests are checked before any work is done: missing or unknown tokens
get `401`, requests from browsers (with an `Origin` header) get `403` unless
allowed with `:allowed_origins`, and bodies over 1 MB are rejected. A
client can narrow the nodes a query covers (the tool's `nodes` argument),
but never reach nodes outside the ones the server queries. SQLite's memory
is capped, sized from the policy (about 450 MB with the defaults), so a
query that builds huge values in SQL fails with an error instead of
exhausting the sidecar's memory.

### Policy

The environment policy is read from the sidecar's config. Every token's
policy and every request is intersected with it, so they can only narrow:

```elixir
config :porthole, :policy,
  tiers: [:observe],         # add :trace to let agents trace (see below)
  nodes: [:"my_app@10.0.1.12", :"my_app@10.0.1.13"],
  # What one query may collect and return.
  max_rows: 50_000,          # rows per table, per node
  max_bytes: 50_000_000,     # bytes loaded per query, split across nodes and tables
  max_result_rows: 500,
  max_result_bytes: 32_000,  # bytes returned, so one result does not fill an agent's context
  max_window_ms: 30_000,
  timeout_ms: 10_000,        # collection deadline (enforced on each node) and SQL time
  # How much load agents may put on the cluster.
  queries_per_minute: 60,    # per client (token)
  max_concurrent: 4,         # queries running at once, across all clients
  max_trace_events: 10_000,  # events one trace may produce per node
  max_trace_window_ms: 10_000, # longest trace (tracing costs while it runs)
  max_concurrent_traces: 1     # traces running at once, across all clients
```

The values above are the defaults. A token's `policy:` can lower any of them
for that client, for example `queries_per_minute: 10` for a CI job.

When a limit is hit, the query is not silently degraded:

- **Collection limits** cut the rows and the result says so in `notes`.
  `max_rows` is enforced on each node (*"processes on app@host: collection
  stopped at 50000 rows (max_rows)…"*). `max_bytes` is the querying node's
  memory budget for one query: each node and table gets an equal share, and
  rows beyond it are not loaded (*"processes on app@host: only 41210 rows
  were loaded, this node's share of the query's 50000000-byte budget…"*).
- **Load limits** reject the query with an error the agent can act on:
  `rate_limited` (*"60 queries per minute for this client; retry in 12s"*) or
  `busy` (*"4 queries are already running on this node; retry in a few
  seconds"*). Rejected queries do not count toward the rate.

The `observe` and `trace` tiers are implemented. `evaluate` and `mutate` are
defined so policies can be written against them, and they return a "not
enabled" error.

### Tracing

Snapshots tell an agent *what is*: a mailbox holds 40,000 messages, a
GenServer is busy, a supervisor restarts a child. A trace records *what
happens* during the window, to answer *who* and *why*: who sends to that
mailbox, where that GenServer spends its time, why the child exits. The
agent passes a `trace` argument with `window_ms` and queries the matching
table (see the [cookbook](cookbook.md#tracing-who-where-why)):

| `trace` | Table | What it records |
|---|---|---|
| `{"messages_to": "<name or pid>"}` | `trace_messages` | Each message sent to that process: sender, kind (`tag`), time |
| `{"calls": "<Module or Module.fun/arity>"}` | `trace_calls` | Calls and running time per process and function (counters) |
| `{"exits": "<name or pid>"}` | `trace_exits` | Exits of that process and of every process it starts: reason class, where |
| `{"shapes": "<Module.fun/arity>"}` | `trace_shapes` | Each call to that function: the shapes of its arguments and result, its outcome and its wall-clock duration |

**Tracing is off by default.** Enable it on the server with
`tiers: [:observe, :trace]` in the environment policy, `PORTHOLE_TRACE=true`
for the sidecar image, `--trace` with `mix porthole.fly.up` and `k8s.up`, or
`--allow-trace` with `mix porthole.mcp` and `mix porthole.server`. A token's
policy can still leave it out (`policy: [tiers: [:observe]]`).

What a trace keeps, and what it doesn't:

- **Metadata only, except shapes.** `trace_messages` keeps the sender, the time and the
  message's *tag* (its first element when it is an atom, a struct's name,
  or `call:<tag>` / `cast:<tag>` for GenServer requests), never the rest of
  the message. `trace_exits` keeps the reason's *class* (`FunctionClauseError`,
  `badarg`, `shutdown`) and where it was raised, never the arguments or state
  that crash reasons often carry. The rest is dropped on your node.
- **Who each process was.** Rows name their processes, identified on your
  node while the trace runs (registered name and initial call, as in
  `processes`, and who started them: the process a task works for, or its
  parent), so short-lived senders, exits and callers are named even though
  they are gone by the time the agent reads the result. `calls` asks at the
  end of the window, so it names only the processes still alive then.
- **Only the application's code.** `calls` and `shapes` refuse modules of
  OTP and Elixir themselves (`:lists`, `Enum`, `:gen_server`): tracing them
  would slow down everything on the node. Libraries you depend on (Phoenix,
  Ecto, Oban…) are allowed.
- **Not every message.** `messages_to` sees messages sent by processes of the
  same node. It does not see timer messages (`Process.send_after`, `:timer`,
  which the VM delivers), replies to the process's own calls (a
  `GenServer.call` reply goes to an alias, not to the pid), or messages from
  other nodes. A process driven by timers can show no rows while it is busy.
- **CPU time, not latency.** `trace_calls.time_us` counts time spent
  running a function, not waiting: a function that waits 200 ms on the
  database shows a few microseconds.

The agent's tool description explains all this when tracing is enabled, and
the audit log records each trace's target.

#### Shapes and map keys

A `shapes` trace answers what a function receives and returns *right now*:
the case of a third party that changed its payload format, or a function
that quietly returns `{:error, …}` while the code falls back to a default.
Error trackers only see what raises; shapes see every call. For each call it
records the **shape** of the arguments and of the result, its outcome (`ok`,
`error`, `returned`, `raised`) and its wall-clock duration:

```text
args:    (%{"carrier" => binary(3), "currency" => binary(3), "rate" => binary(5)})
result:  {:error, :invalid_rate}
```

A shape replaces every value with its type and size (`binary(5)`, `float`,
`list(20) of %{...}`), **but keeps atoms and map keys as they are**: they are
what makes a shape useful (`"rate"` became a string), and in most code they
are names, not data.

> **Warning: map keys can be personal data.** A map keyed by emails, user ids
> or tokens (`%{"ann@example.com" => ...}`, `%{4821 => ...}`) shows those keys
> to the agent, and through the agent to its model provider: string, atom
> **and integer** keys alike. Strings, numbers and other values never leave
> your node, but keys do: up to 16 per map (sorted for maps of up to 32 keys,
> in no particular order for larger ones), cut at 64 bytes.
>
> **So shapes are off unless you enable them,** separately from tracing:
> `trace_shapes: true` in the environment policy, `PORTHOLE_TRACE_SHAPES=true`
> for the sidecar, `--trace-shapes` with `mix porthole.fly.up` and `k8s.up`, or
> `--allow-trace-shapes` with `mix porthole.mcp` and `mix porthole.server`.
> Enable them only for code whose maps you know are keyed by names, not data.
> A token's policy can still turn them off for one client
> (`policy: [trace_shapes: false]`). Agents are only told about what their
> own token allows: without shapes, the tool's description and arguments
> don't mention them (without the `trace` tier, tracing at all), and a
> request for them says why they are off. Filtering
> keys that look like data is planned.

Shapes trace one function at a time (`Module.fun/arity`), of your
application, never of OTP or Elixir. Each call's event copies its arguments
into the tracing process: with large arguments (a big cache or state), a
trace reaches its memory limit (below) after a few calls and returns those as
a sample, with a note; with arguments of several megabytes, called often, the
backstop may stop it first, and the agent gets an error saying so. Pick a
function that handles the payload rather than the whole state.

A shape shows a function as `function`, without what it captures: data kept
alive inside a closure does not change a shape, so growth hidden there shows
up in memory (`ets_tables.memory`, `processes.memory`), not in shapes (see
[a case study](../case-studies/2026-12-subscription-context-leak.md)).

#### How a trace is bounded

A trace runs in its own OTP trace session (OTP 27+), next to any tracing your
team already does with `dbg` or `recon`, without disturbing it. The session
belongs to a process on your node, and the VM removes the session and every
trace setting it made as soon as that process ends, whatever the reason.
It ends at the end of the window, when the query is abandoned, or when the
connection to the sidecar drops; it also stops itself:

- **at the end of its window**, at most `max_trace_window_ms` (10 s by
  default, shorter than other windows: a trace costs for as long as it runs);
- **at the event limit** (`max_trace_events`, 10,000 by default per node),
  counted as the VM *produces* events, not as they are read: on every event,
  and by a watchdog process that checks every millisecond. Past the limit,
  the result is a sample of the first part of the window, and `notes` says
  how long it covers. Raising it lets a trace record more, but events wait in
  the tracing process until they are read (about 20,000 a second), so a
  large limit mostly runs into the memory limit below;
- **at a memory limit**: events copy what they trace (messages,
  arguments; large binaries are shared, not copied), so the watchdog also
  stops the trace when they hold 24 MB, keeping what came, with a note; past
  48 MB of heap the VM itself stops it. A single very large message or
  argument is copied before anything can react: memory can briefly exceed the
  limit by that much;
- **one at a time** (`max_concurrent_traces`, 1 by default): a second
  tracing query waits for the first to end (it gets a `busy` error with a
  retry hint), so the cost on a node is at most one trace's, whatever the
  number of agents;
- **within the deadline**: on a busy node the trace (at low priority, like
  all collection) reads its events slowly; what it has not read when its time
  is up is left out, and `notes` says so, instead of the query failing.

#### What tracing costs

Measured on a laptop (OTP 29, 8 schedulers), on a node without Porthole:

| While a trace runs | Cost |
|---|---|
| `calls`: each call to a traced function | +88 ns of running time (~2× on a trivial function; little on real work); call counts alone are free |
| `calls`: other functions | nothing measurable |
| `messages_to`: every message sent on the node | +~70 ns (the VM checks whether it is for the target) |
| `shapes`: each call to the traced function | +2–4 µs with a 1 KB JSON-like payload (a call and a return event, each copying its data; ~0.8 µs with small arguments), plus 1–40 µs to compute the shapes, in the tracing process at low priority. The event limit stops it after ~5,000 calls: a tight loop over that function was covered in ~2–3 s, a function called 500 times a second fully, a saturated node partially (800–1,100 calls, with a note) |
| Any trace: memory on the node | ~15–36 MB at peak in the measurements above (the tracer's queue, held under 24 MB, plus what it processes) |
| `messages_to` / `calls` / `shapes`: setting up | every process is flagged one at a time at low priority before the window starts (~0.2–0.35 s at 100k processes), without pausing the node; flagging them in one call paused other processes ~17 ms at 100k |
| Any trace: when it ends | the VM's `erts_trace_cleaner` removes the session's settings from every process: ~7 reductions per process (~650k at 100k processes), with no measurable pause |
| `messages_to` / `exits`: each recorded event | a copy to the tracing process, read at low priority |
| A flood (8 processes sending as fast as they can) | stopped at 10,000 events after ~20–50 ms; ~2 MB held while tracing |

Nothing stays behind: we checked that the session is gone after a normal
end, a killed query and a dropped connection, and that the flags a trace
sets on every process are removed with it (tests guard both). Keep windows
short; a few seconds answers most questions.

### Audit

Every query is recorded as one JSON object: who asked (the token id), from
where, the SQL, nodes, window, outcome and duration. By default it is logged
at `:info` level:

```text
[info] porthole.audit {"at":"2026-09-25T19:41:01.504Z","client":"oncall","remote_ip":"10.0.3.7","sql":"SELECT ...","nodes":["my_app@10.0.1.12"],"window_ms":null,"status":"ok","rows":2,"truncated":false,"error":null,"duration_ms":16}
```

To send records elsewhere, configure a function that receives each record:

```elixir
config :porthole, :audit, {MyOps.Audit, :record, []}
```

### Versions

Where queries run (your machine, the sidecar), Porthole needs Elixir 1.18+
and OTP 27+. Observed nodes need Elixir and OTP 27+, and nothing from
Porthole, so the sidecar and your app are upgraded independently. A node on
an older OTP, or without Elixir, answers with a clear error in `errors` (the
rest of the cluster still answers) and is never crashed by it.

### Cost

Each query collects only the tables it mentions, once (twice with a window).
Collecting `processes` calls `Process.info/2` for every process, like
`:observer`'s process tab, but through OTP's interpreter, which costs more
(see [what evaluation costs](#what-evaluation-costs)). Nothing runs between
queries, and nothing stays on observed nodes after a query.

On each observed node, collection:

- runs at **low priority**, so under load the application wins and Porthole
  waits, never the other way around;
- has a **deadline enforced on the node itself**: past `timeout_ms` (plus the
  window) the work is stopped there, not merely abandoned by the caller
  (Erlang's `:erpc` does not stop remote work when the caller times out);
- is **capped** by `max_rows` per table. On the querying node, `max_bytes`
  bounds what one query loads, and nodes are loaded one at a time as they
  answer.

Across the cluster, `max_concurrent` and `queries_per_minute` bound how much
collection agents can trigger.

**When a node is overloaded.** Low priority means Porthole only uses spare
CPU, so on a node whose schedulers are saturated, large tables take much
longer. In our measurements (a laptop with 8 schedulers, every scheduler
kept busy):

| Table | Idle | Saturated |
|---|---|---|
| `system`, `ets_tables` | milliseconds | milliseconds |
| `supervisors` (100k processes) | 55 ms | 0.2–0.6 s |
| `processes`, 10k processes | 0.3 s | 16 s |
| `processes`, 100k processes | 4 s | ~2 min |

(The `processes` figures were measured before collection became about 30%
faster; treat them as upper bounds.)

With the default 10 s deadline, `processes` therefore times out on a
saturated node with more than a few thousand processes: the query returns
an error for that node (the others still answer) and nothing keeps running
there. Start with `system`, whose `run_queue` shows the saturation itself,
and compare nodes: an overloaded node next to healthy ones is often the
answer. Collecting did not measurably slow the application in these
measurements, idle or saturated.

### What evaluation costs

Your nodes don't have Porthole's code, so they run its collection code
through `:erl_eval`, OTP's interpreter. That is what lets you observe an app
without installing anything, and it has a price: interpreted code is several
times slower than compiled code, and that time is spent on your node.

Measured on a laptop, on an idle node with 100k processes:

| | Compiled, for comparison | Evaluated (what runs on your node) |
|---|---|---|
| Collecting `processes` on the node | ~0.15 s | ~1.3 s |
| The whole query, end to end | | ~3.8 s |
| Data built on the node and sent to the sidecar | | ~19 MB (about 200 bytes per process) |

What that means in practice:

- **CPU.** A `processes` query costs roughly 13 µs of one scheduler per
  process on each node: about 0.1 s at 10k processes and about 1.3 s at 100k.
  It runs at low priority, so it uses spare capacity rather than taking it
  from your app. `system`, `applications` and `allocators` cost the same on
  any node (milliseconds);
  `ets_tables` and `ports` grow with the number of tables and ports, and
  `supervisors` with the number of supervisors (or with processes, with
  `all_supervisors`).
- **Memory.** The rows are built on the node and copied once before being
  sent, so a `processes` query briefly holds about 200 bytes per process
  there (about 20 MB at 100k processes). `max_rows` bounds it.
- **On the sidecar.** A query briefly holds what it loads (at most
  `max_bytes`, 50 MB by default) plus one node's rows, about 2–3 KB per
  process collected. In our measurements, the worst case (two nodes of 100k
  processes, four queries at once) peaked at 675 MiB: give the sidecar 1 GiB,
  as the Fly config and the Kubernetes setup do. For many large nodes, lower
  `max_concurrent` or `max_bytes`.
- **Volume.** With the defaults, at most 4 queries run at once across all
  clients, and each client runs at most 60 per minute. An agent that polls a
  large node every few seconds keeps a scheduler partly busy: lower
  `queries_per_minute` for such clients, and prefer `system` for health
  checks.

## The human side

Porthole changes what the agent can see, not who is responsible. Teams that
get value from it tend to:

- **Start in development.** Most of the value is in the daily loop of
  verifying changes. It is also where people learn to trust the answers.
- **Keep a human on the action.** In an incident, the agent investigates and
  proposes; a human restarts, kills, scales or rolls back.
- **Write down "normal".** An agent can tell that a mailbox has 5,000
  messages; only your team knows whether that is normal. Put it in the agent
  instructions.
- **Turn incidents into queries.** After an incident, save the query that
  found the cause in your runbook (or contribute it to the
  [cookbook](cookbook.md)). The next investigation starts there.
