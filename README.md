# well

Full-stack OCaml web framework. Single binary. No JavaScript for business logic.

## Quick start

```bash
well init myapp
cd myapp
make dev
```

Open http://localhost:4000. Done.

## The scaffold IS the tutorial

`well init` generates a working application with every feature of the framework demonstrated in real code:

| File | What it teaches |
|------|----------------|
| `home_page.mlx` | Routes, HTML rendering, sessions |
| `notes.ml` + `notes_page.mlx` | Type-safe SQL, CRUD, form handling |
| `counter_page.mlx` + `web/counter.mlx` | Server-rendered page with a Well.Web TEA component |
| `login_page.mlx` | Auth, sessions, middleware |
| `upload_page.mlx` | File upload, streaming download |
| `request_id.ml` | Custom middleware, request context |
| `task_access_impl.ml` | Service contracts, RPC, SQLite |
| `task_manager_impl.ml` | Service layers (Manager -> Access -> DB) |
| `TaskAccess.cyrograf` | Contract definitions (Cyrograf -> OCaml + TypeScript) |
| `layout.mlx` | Layout component, MLX/JSX syntax |

Don't read docs. Read the scaffold. It compiles, it runs, it's the source of truth.

## Learn with AI

The framework ships with a `/well` skill for coding agents. Every scaffolded project includes it at `.agents/skills/well/SKILL.md`.

```
# In your project directory, with your coding agent:
/well
# Then ask Claude to build whatever you need
```

The skill contains complete reference for routes, server-rendered MPA, Well.Web, type-safe SQL, contracts, middleware, sessions, testing — everything. Claude generates correct well code because it has the full context.

This is how you learn a framework in 2026. You don't read documentation that goes stale the moment it's written. You work with an AI that has the real patterns, verified against the real codebase. The scaffold is the working example. The skill is the knowledge. The compiler catches the rest.

## What's in the box

- **OCaml 5 + EIO** — effect-based concurrency, fiber-per-connection
- **MLX** — JSX syntax for OCaml (`.mlx` files)
- **MPA + Well.Web** — server-rendered pages with typed TEA Web Components compiled through js_of_ocaml
- **Type-safe SQL** — write real SQL, compiler validates it (`let%query`, `[@@deriving table]`)
- **Service contracts** — `.cyrograf` -> OCaml data + adapters + TypeScript/Go/Dart code generation (Cyrograf owns the language; TOML stays a compatibility input)
- **Registry Forms** — TOML-declared admin CRUD for low-volatility reference tables
- **MessageBus** — SQLite-backed persistent pub/sub
- **Channels** — authorized WebSocket gateway
- **Auto-TLS** — `Well.run ~domain:"myapp.com" ()` and Let's Encrypt certificates just happen
- **Capability libraries** — `well.rpc`, `well.runtime`, `well.http`, `well.db`, `well.net`, `well.mail`, `well.auth`, `well.events`, `well.publish`, `well.subscribe` expose one capability each; with `(implicit_transitive_deps false)` a component can only use what it declares, while `well.core` stays reserved for the composition root
- **Single binary deployment** — patchelf + bundled .so, no Docker needed

## Auto-TLS (Let's Encrypt)

One line. No nginx, no certbot, no cron, no config files.

```ocaml
let () = Well.run ~domain:"myapp.com" ()
```

That's it. On first start:
- Port auto-switches to 443
- Certificate is provisioned from Let's Encrypt via ACME HTTP-01
- Port 80 starts automatically (challenges + HTTPS redirect)
- Cert and key saved to `data/certs/`
- Background fiber renews before expiry

For testing against Let's Encrypt staging:

```ocaml
let () = Well.run ~domain:"myapp.com" ~acme_staging:true ()
```

Manual TLS still works:

```ocaml
let () = Well.run ~cert:"cert.pem" ~key:"key.pem" ~port:443 ()
```

Dev mode (no TLS, localhost:4000) remains the default:

```ocaml
let () = Well.run ()
```

## Connection limits & reverse proxies

`well.max_connections` (default `10000`) and `well.max_connections_per_ip`
(default `1000`) can be set in `well.toml` or via `Well.max_connections` /
`Well.max_connections_per_ip`. Setting either to `0` disables that limit
(consistent with `well.max_concurrent_requests`, `well.max_body_memory`, and
`well.max_pending_requests`).

When running Well behind a reverse proxy (e.g. Caddy or nginx on `127.0.0.1`),
every incoming TCP connection shares the proxy's peer IP, so
`max_connections_per_ip` effectively acts as a **global limit on in-flight
connections** for all users combined. Configure `well.max_connections_per_ip`
explicitly in `well.toml` to match your expected peak concurrency (or set `0`
if the proxy enforces connection limits itself).

The proxy should set `X-Forwarded-Proto: https` for HTTPS traffic, replacing
any value sent by the client (Caddy does so by default). When any value in that
header is `https`, Well marks the `well_session` cookie `Secure`; a forged value
can only add the attribute, never remove it.

## CLI

```bash
well init <name>         # new project
well test [-w] [-f pat] [--jobs n]  # run tests (watch, filter, concurrency)
well docs [--open]       # generate HTML documentation
well contract build      # generate contracts (.cyrograf -> lib/contract_generated)
well db diff             # show pending migrations
well repl                # interactive service shell
```

## Registry Forms

Registry Forms are for low-volatility back-office reference tables:
dictionaries, company lists, and simple admin tables. They are deliberately not
a public API layer or a workflow engine.

Declare registries in TOML:

```toml
# lib/registry/company.toml
[registry.company]
table = "companies"
title = "Companies"
display = ["name", "nip", "address"]
soft_delete = true

[registry.company.fields.name]
type = "string"
label = "Name"
required = true
unique = true

[registry.company.fields.nip]
type = "string"
label = "NIP"

[registry.company.fields.address]
type = "text"
label = "Address"
```

Register them before opening the app database:

```ocaml
let () =
  Well.Registry.setup_from_toml_file
    ~base_path:"/planner/registry"
    "lib/registry/company.toml"
```

The registry registers SQLite tables for Well auto-migration and exposes list,
new, edit and archive routes under the selected base path.

`well build` and `well release` include `lib/registry/` in the release archive
when it exists, so applications can read the same TOML path in development and
deployment.

## Build from source

```bash
git clone https://github.com/anthropics/well.git
cd well
make lock
make build
make install   # well, well-mlx-pp, ocamlmerlin-well, ocamlformat-mlx → ~/.local/bin
```

## Stack

OCaml 5.4, MLX 0.11, EIO, SQLite, dune 3.17. No Cohttp, no Conduit, no Jane Street Base.

Deploy = copy directory. Works on any Linux x86_64.

## License

MIT
