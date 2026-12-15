# Case study: a subscription context that doubled on every operation (2026-12)

A real incident on a customer's application, found, explained and confirmed
fixed with an agent using Porthole, in about a day. The application is
anonymized: names below are stand-ins (`MyAppWeb`, `fetch/3`), and figures
are as measured.

## Summary

- **The app:** Phoenix with Absinthe GraphQL subscriptions over websockets,
  on Elixir 1.19 and OTP 28, running on Railway. The app has no Porthole
  dependency.
- **The bug:** a change merged five days earlier made two data loaders keep
  the whole GraphQL context inside a closure. The websocket transport carries
  the context from one operation to the next, so every subscription stored
  two copies of the previous context, and its size in ETS doubled with each
  operation: 227 MB per row after about 16 operations on one socket.
- **Found:** while testing Porthole's Railway support. An agent asked about
  the node's health saw one ETS table holding 1.82 GB in 8 rows.
- **Explained:** the next morning, with a windowed `ets_tables` query read
  after each step in the app (the rows doubled in size every time) and a
  `shapes` trace on the function that builds the context (from the second
  operation on, it received a context that already held a loader).
- **Confirmed fixed:** after a two-line fix was deployed, the same six steps
  kept the rows at 24 KB, where they had grown to 1.2 MB the day before.

## How it was run

- **Porthole:** the Railway support from its pull request at the time
  (`mix porthole.railway.up`), with tracing and shapes enabled for the
  investigation (`--trace-shapes`, which is opt-in because shapes show map
  keys). The sidecar ran next to the app in its Railway project, reached
  through an SSH tunnel.
- **The agent:** Claude Code with Porthole's MCP tool. On the first day it
  was told to answer *only* through Porthole and to note anything odd about
  the tool after each answer. On the second, it also had the app's source,
  a local checkout to reproduce the bug, and a browser to drive the app.
- **People:** a developer of the app asked the questions and reviewed the
  fix.

## Day 1: the signal

Asked "How healthy is the node?", the agent collected `system`, `allocators`
and `ets_tables`. The node was otherwise idle (run queue 0, 1,021
processes), but:

```sql
-- window_ms: 5000
SELECT e.name, e.owner, p.registered_name, p.initial_call, e.type, e.size,
       e.memory, e.size_delta, e.memory_delta
FROM ets_tables e LEFT JOIN processes p ON p.node = e.node AND p.pid = e.owner
ORDER BY e.memory DESC LIMIT 10;
```

| Table | Type | Rows | Memory |
|---|---|---|---|
| `MyAppWeb.Endpoint.Registry.KeyPartition18` | duplicate_bag | **8** | **1.82 GB** |
| `MyAppWeb.Endpoint.Registry.KeyPartition16` | duplicate_bag | 6 | 12 MB |
| `code_server` | set | 6,042 | 6.7 MB |

- **One table held 83% of the VM's memory,** in 8 rows: about 227 MB per row.
  The table is a partition of the registry that Absinthe keeps subscriptions
  in.
- **Three sources agreed on the size:** `ets_tables.memory`,
  `system.memory_ets` and the ETS allocator's `used_bytes`, so it was not a
  reporting artifact.
- **The allocators showed an earlier, bigger spike:** process heaps
  (`eheap_alloc`) had peaked at 5.97 GB since boot, and `temp_alloc` at
  2.66 GB.
- **Total memory went from 927 MB to 2.19 GB** between two queries 75 seconds
  apart.

```sql
SELECT allocator, used_bytes, allocated_bytes, unused_bytes, max_allocated_bytes
FROM allocators ORDER BY allocated_bytes DESC LIMIT 8;
```

The agent guessed that each subscription stored something huge, and said it
could not confirm what: Porthole shows a table's size, never its contents.
Later that day, the node restarted (`uptime_ms` dropped from about 65
minutes to 14), and the partition was empty. Porthole cannot say why a node
restarted; with process heaps peaking near 6 GB, memory is the likely cause.

## Day 2: the cause

The developer asked the agent to find the cause with Porthole, with tracing
enabled. The agent redeployed the sidecar with `--trace-shapes` and worked
on three fronts.

**A shapes trace on the context function.** Absinthe builds each operation's
context in the schema's `context/1` callback:

```text
trace: {"shapes": "MyAppWeb.Schema.context/1"}, window_ms: 10000
```

The websocket's process called it with **no `loader` key** for its first
subscription, and with **`loader` already present** for every later one: the
context was being carried over, including the data loader the previous
operation had added. Traces last at most 10 seconds, so the agent ran them
back to back while the app was used.

**The registry's size, step by step.** The agent drove the app in a browser
on one websocket: each switch of the active organization makes the frontend
re-subscribe. After each step it read the registry partition holding that
socket's rows (`size` and `memory` from `ets_tables`, net of the ~218 KB an
empty partition reports):

| Step | Rows | Size |
|---|---|---|
| Page load | 4 | 10 KB |
| Switch | 4 | 30 KB |
| Back, switch | 4 | 145 KB |
| Back | 4 | 298 KB |
| Switch | 4 | 605 KB |
| Back | 4 | 1.2 MB |
| Tab closed | 0 | 0 |

Same rows, doubling in size: about 16 such steps on one socket give the
227 MB rows of day 1, and closing the socket frees them, which is why the
restart "fixed" it.

**A local reproduction.** Feeding each operation's returned context into the
next, as the transport does, the flattened size of the context reached
294 MB by the 16th operation, while its size on the process heap stayed at
0.04 MB.

## Root cause

Two data loaders were built with a capture like:

```elixir
&fetch(&1, &2, ctx[:current_user])
```

`ctx[:current_user]` is evaluated when the function runs, so the closure
keeps the **whole** context `ctx`, including the loader already in it. The
websocket transport stores each operation's returned context and passes it
to the next one, so every new context holds the previous one, twice (one
reference per loader).

On the process heap this costs almost nothing: the nested contexts share
their terms. But subscribing writes the context into the registry's ETS
table, and **ETS copies terms flat, without sharing**: two references per
generation double the stored size on every operation.

The first such loader had been there for months, but alone it only made the
size grow linearly. The change that added the second one, five days before,
made it exponential.

The fix binds the user before building the closure:

```elixir
current_user = ctx[:current_user]
&fetch(&1, &2, current_user)
```

## The fix, confirmed

In a local check through the real transport, 12 subscribe/unsubscribe cycles
on one socket:

| Subscription | Fixed | Unfixed |
|---|---|---|
| 1 | 8 KB | 8 KB |
| 3 | 64 KB | 114 KB |
| 6 | 64 KB | 1.1 MB |
| 9 | 64 KB | 9.3 MB |
| 12 | 64 KB | 74.9 MB |

After the fix was deployed, the agent repeated day 2's steps
in the browser, reading the same partition through Porthole:

| Step | Before the fix | After the fix |
|---|---|---|
| Page load | 10 KB | 5 KB |
| Switch | 30 KB | 24 KB |
| Switch | 145 KB | 24 KB |
| Back | 298 KB | 24 KB |
| Switch | 605 KB | 24 KB |
| Back | 1.2 MB | 24 KB |

The single step from 5 to 24 KB is expected: from the second subscription
on, the stored context carries one loader, and no longer nests.

## What Porthole could and could not see

- **ETS memory was the signal, not shapes.** A shape shows a function as
  `function`, without what it captures: the context's shape stayed the same
  size (about 5,000 characters) while its real size doubled. Shapes showed
  *that* a loader was carried over; `ets_tables.memory` showed *what it
  cost*.
- **Never the contents.** Porthole shows a table's rows and memory, not what
  is in them, so the 227 MB rows could only be explained with the code and a
  reproduction.
- **Small rows hide behind a table's baseline.** An empty partition reports
  about 218 KB (per-scheduler locks of a `write_concurrency` table, at 24
  schedulers), so the agent subtracted it to see rows of a few KB.
- **No history.** Growth showed up by repeating the same query after each
  step; restarts by watching `uptime_ms`.
- **Ten-second traces.** Enough for one step in the app at a time, run back
  to back.
- **Operational friction:**
  - The app's cookie was generated at build time, so each deploy of the app
    cut the sidecar off until `up` ran again; a fixed `RELEASE_COOKIE`
    variable avoids that.
  - After the sidecar was redeployed, the open SSH tunnel still pointed at
    the previous container, and had to be reopened.

## What it suggests for Porthole

- **Show what a function captures** in shapes, within the same privacy rules,
  so a growing closure is visible in the trace itself.
- **Memory as the OS and the container see it** (resident memory, the
  container's limit), to tell how close a node is to being killed.
- **Bytes per row, net of an empty table,** in `ets_tables`.
