# Deploying the sidecar on Railway

This guide deploys the Porthole sidecar next to an app running on
[Railway](https://railway.com), so agents can query the app's live cluster
without ever holding its cookie. [Setting up your team](team-setup.md#production)
explains the why; this is the how.

The sidecar is a second service in your app's project and environment. It
reaches your app's replicas over Railway's private network, and you reach it
through an SSH tunnel: it has no public domain.

There are two ways. Neither adds a dependency to your app.

- **[Try it](#try-it-two-commands):** one command sets everything up, one
  removes it.
- **[Set it up to stay](#set-it-up-to-stay):** the same sidecar, with
  every step in your hands, for a team that keeps using it.

> **Status:** new. Verified on Railway (November 2026) with a test release
> and two replicas, in an environment with IPv4 and IPv6 private networking:
> both commands, with the cookie referenced from the app's variable and
> with one generated at build time (read from the running release), apps
> distributed over IPv6 and over IPv4, redeploys of the app, and Claude Code
> querying both replicas through the tunnel. Not yet used with a production
> app, and replicas in several regions (Railway's Pro plan) are untested.
> Please open an issue if a step fails.

## What your app needs

- **An Elixir release on OTP 27+,** with nothing from Porthole.
- **Long names on Railway's private network.** `mix release` starts with
  short names by default, which the sidecar cannot join (Erlang never
  connects long and short names). Unless your app already clusters, set
  this in `rel/env.sh.eex` and redeploy once. `mix release.init` creates the
  file; `mix phx.gen.release` does not:

  ```sh
  export RELEASE_DISTRIBUTION=name
  export RELEASE_NODE="my-app@$(hostname -i | awk '{print $1}')"
  export ERL_AFLAGS="-proto_dist inet6_tcp"
  ```

  The first address `hostname -i` gives on Railway is the replica's private
  IPv6 address, hence IPv6 distribution. Environments created before
  October 2025 have only IPv6 private networking; newer ones have both, and
  IPv4 works too, with an IPv4 address and without `ERL_AFLAGS`.
- **Preferably, a fixed cookie as a Railway variable** (`RELEASE_COOKIE` on
  your app's service). The sidecar then references it, and the cookie is
  never read or copied. Without one, `mix release` generates a cookie at
  build time, which changes on every deploy: `up` reads it from the running
  release, and you run `up` again after each deploy. See
  [step 1 of the production setup](team-setup.md#1-give-your-app-a-fixed-cookie).
- **An SSH key registered with Railway,** for `railway ssh` and the tunnel:
  `railway ssh keys add` (it lists the keys in `~/.ssh`). A key of its own,
  with a passphrase and loaded into your agent (`ssh-add`), keeps Railway
  access separate from your other keys.

## Try it: two commands

With the [Railway CLI](https://docs.railway.com/cli) logged in, from a
folder linked to your app's project and environment (`railway link`):

```console
$ mix archive.install hex porthole   # once
$ mix porthole.railway.up my-app
```

`my-app` is your app's service name. It adds a service, `my-app-porthole`,
to the same project and environment, then:

1. reads your app's distribution settings from its running release (with
   `railway ssh`);
2. gives the sidecar your app's cookie: a reference,
   `${{my-app.RELEASE_COOKIE}}`, when your app has that variable, or else
   the cookie of the running release, set from stdin. It is never printed,
   and the agent never gets it;
3. generates a token for you;
4. deploys the sidecar from the published image
   (`ghcr.io/mimiquate/porthole-sidecar`) and checks, through a temporary
   SSH tunnel, that it sees every replica;
5. prints the two commands that remain: the tunnel and the agent.

```text
my-app-porthole observes 2 node(s) of my-app: my-app@fd12:…:49d7, my-app@fd12:…:352

Open the tunnel, and keep it running while the agent works (it uses your
SSH key registered with Railway):

    ssh -N -o ExitOnForwardFailure=yes -o StrictHostKeyChecking=accept-new -L 4040:127.0.0.1:4040 2efd0230-…@ssh.railway.com

Connect your agent, e.g. Claude Code (this token is shown only once):

    claude mcp add --transport http my-app-porthole http://localhost:4040/ --header "Authorization: Bearer ph_…"
```

The SSH user in the tunnel command identifies the sidecar's service: it
stays the same across deploys. When you are done:

```console
$ mix porthole.railway.down my-app
$ claude mcp remove my-app-porthole
```

Run from a checkout of this repository, `--build` builds the sidecar from
source instead of deploying the published image (to try local changes). Only
the files git tracks are uploaded, as they are in your working tree:
untracked ones never leave your machine.

`--trace` lets the agent trace (see [tracing](team-setup.md#tracing)), and
`--trace-shapes` also lets it record shapes, which show map keys (see
[shapes and map keys](team-setup.md#shapes-and-map-keys)). Running `up`
again without them turns them off.

`down` asks you to type the sidecar's name, then deletes the service with
its variables and tokens. `up` marks the sidecars it creates, and both
commands only act on those: a sidecar you set up to stay is never updated or
deleted by them, even if its name matches. Use `--name` with both commands
to pick another name.

Running `up` again updates the same sidecar and issues a new token (the
previous one stops working). It keeps the sidecar's source: a sidecar built
with `--build` needs `--build` again, and one created from an image keeps
that image. Run `down` first to switch.

## Set it up to stay

The same sidecar, created by hand. Replace `my-app` with your app's service
name.

1. **Give your app a fixed cookie** as a `RELEASE_COOKIE` variable, if it
   has none, and redeploy it. Generated straight into the variable, it is
   never displayed:

   ```console
   $ openssl rand -hex 32 | railway variable set RELEASE_COOKIE --stdin --service my-app
   ```

2. **Generate a token** per person or agent: `mix porthole.gen.token ana`
   prints the token (give it to that person; it is shown once) and its
   fingerprint (`ana:fd07d5…`).

3. **Add the sidecar** from the published image:

   ```console
   $ railway add --service my-app-porthole \
       --image ghcr.io/mimiquate/porthole-sidecar:latest \
       --variables 'RELEASE_COOKIE=${{my-app.RELEASE_COOKIE}}' \
       --variables 'DNS_CLUSTER_QUERY=my-app.railway.internal' \
       --variables 'ERL_AFLAGS=-proto_dist inet6_tcp' \
       --variables 'PORTHOLE_TOKENS=ana:fd07d5…,ci:60303a…' \
       --variables 'PORTHOLE_BIND=127.0.0.1'
   ```

   | Variable | Why |
   |---|---|
   | `RELEASE_COOKIE` | A reference to your app's cookie: it stays in your app's variables |
   | `DNS_CLUSTER_QUERY` | How the sidecar finds your app's replicas: your app's `RAILWAY_PRIVATE_DOMAIN`, or the name it clusters with |
   | `ERL_AFLAGS` | Distribution over IPv6, as your app's. Leave it out when your app uses IPv4 |
   | `PORTHOLE_TOKENS` | The fingerprints of the tokens allowed in (only hashes) |
   | `PORTHOLE_BIND` | Listen on the container's loopback only, where the SSH tunnel arrives: other services in the project cannot reach the sidecar |

   `PORTHOLE_TRACE=true` lets agents trace; see
   [the sidecar's settings](team-setup.md#production) for the others. Do not
   give the sidecar a public domain: you reach it through SSH.

4. **Check it.** `railway logs --service my-app-porthole` shows, a few
   seconds after it starts, the nodes it found:

   ```text
   Porthole sidecar observing: my-app@fd12:…:49d7, my-app@fd12:…:352
   ```

   | What you see | Meaning |
   |---|---|
   | `observing: …`, with every replica | Ready |
   | `cannot connect to: …` | Usually the cookie differs from the app's: check the reference, and that your app's release really uses its `RELEASE_COOKIE` variable |
   | `found no nodes to observe` that persists | `DNS_CLUSTER_QUERY` is wrong, or the app does not run with long names |

5. **Open the tunnel and connect an agent.** The SSH user comes from
   `railway ssh config --service my-app-porthole --dry-run` (its `User`
   line):

   ```console
   $ ssh -N -L 4040:127.0.0.1:4040 <user>@ssh.railway.com
   $ claude mcp add --transport http my-app-porthole http://localhost:4040/ \
       --header "Authorization: Bearer ph_…"
   ```

   Pre-approve the tool, which is read-only: `/permissions`, allow
   `mcp__my-app-porthole__query`. Every query is recorded in the sidecar's
   logs (`porthole.audit` lines).

### Day to day

| Task | How |
|---|---|
| Give or remove someone's access | Set `PORTHOLE_TOKENS` with all the entries that should remain (`railway variable set`; it redeploys the sidecar) |
| Remove Porthole | `railway service delete --service my-app-porthole`: nothing was installed in the app |
| Deploy or scale the app | Nothing: the sidecar finds new replicas within seconds |
| Upgrade Porthole | `railway redeploy --from-source --service my-app-porthole` pulls the latest image (a plain `redeploy` runs the same image again) |
| Rotate the cookie | Change your app's `RELEASE_COOKIE` and redeploy both services |
| Review what agents looked at | `railway logs --service my-app-porthole`, `porthole.audit` lines |

## Railway notes

- **Apps that run as another user** (`nobody`, as `mix phx.gen.release
  --docker` sets up) work: on hosts where `railway ssh` gives a root that
  cannot read other users' processes, `up` reads the release's settings as
  its own user.
- **Deploying an app whose cookie is generated at build time** gives it a new
  cookie, and the sidecar loses its nodes until you run `up` again (with the
  same options, such as `--trace-shapes`). Setting `RELEASE_COOKIE` as a
  variable of the app avoids it: the cookie then stays the same across
  deploys.
- **After the sidecar is redeployed** (by `up`, or after a change to its
  variables), an SSH tunnel opened before still connects to the previous
  container, without an error: queries fail or hang. Close the tunnel and
  open it again.
- **Replicas:** set them in the service's settings (Scale), in one region.
  Multi-region replicas need Railway's Pro plan; deploys asking for them on
  other plans fail without an error message.
- **`railway up` uploads the current folder,** minus what `.gitignore`
  lists. Run it with your app's path, not from elsewhere.
