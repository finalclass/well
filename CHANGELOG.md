# Changelog

## Unreleased

### Added
- **Dedicated I/O domain, per-request worker dispatch, and opt-in CPU concurrency budget.**
  Accepted plain HTTP connections, keep-alive waits, and bounded HTTP framing
  run on a dedicated I/O domain so neither `Well.every` periodic jobs nor
  blocking handlers stall accept or keep-alive I/O; TLS connections execute on
  worker pool domains so handshake and record crypto scale across workers.
  `Well.every` continues to run on the main domain by default (opt in to worker
  pool execution with `~in_pool:true`; warning: callbacks using `~in_pool:true`
  run on worker domains and must not touch unsynchronized main-domain state
  such as `ref`/`Hashtbl`/non-thread-safe `Lazy` or call `Well.Service.cast`).
  `Well.max_concurrent_requests` (`well.max_concurrent_requests`) defaults to
  `0` (disabled, matching previous behavior) and is strictly opt-in; when
  enabled, active CPU slots are bound to the request fiber, release
  automatically across Eio suspension, timers, and I/O (or explicitly via
  `Well.yielding`), and exclude `Well.stream` writes. Opt-in request admission
  limits `Well.max_body_memory` (`well.max_body_memory`, default `0` =
  unlimited; incremental chunk reservation with additive headroom for
  `<= 16 KiB` requests when enabled) and `Well.max_pending_requests`
  (`well.max_pending_requests`, default `0` = unlimited) return `503 Service
  Unavailable` with `Retry-After: 1` and `Connection: close` when exhausted.
  Default `Well.max_connections_per_ip` is raised from `100` to `1000`
  (configurable via `well.max_connections_per_ip`, alongside
  `well.max_connections`, default `10000`; `0` disables either limit, matching
  the other limit keys). Behind a reverse proxy where all traffic arrives from
  one peer IP, `max_connections_per_ip` acts as a global in-flight connection
  cap and should be configured explicitly. Listen backlog is `1024`, and
  connection-limit rejections emit a rate-limited warning (at most once per IP
  per second with a suppressed count) and perform a clean HTTP `503` +
  `Retry-After: 1` + `Connection: close` half-close and bounded drain (64 KiB /
  100 ms) to avoid TCP `RST` errors on burst clients.
- **14-day CAP metrics retention with hourly rollup and resilient `well.sqlite` contention handling.**
  `Well.Metrics` retains minute-level aggregates for ~25 hours and atomically
  rolls older complete hours into `WITHOUT ROWID` hourly tables up to
  `well.metrics.retention_days` (default `14`, configurable via
  `Well.Metrics.set_retention_days`). CAP `/_cap/metrics` reads are strictly
  read-only and add symmetric 168-hour `Last 7 days`, `Previous 7 days`, and
  `Last 14 days` windows alongside the available history range. A single
  background flusher handles periodic flush/retention off the HTTP request path
  and stops cleanly before `Well.Db.close_well_db ()`. Connections to
  `well.sqlite` use a short `busy_timeout=75` with bounded cooperative retries
  (leaving application pools untouched), and transient `Session_store`
  contention returns `503 Service Unavailable` with `Retry-After: 1`.

- **Capability libraries.** `well.core` stays the full framework for the
  composition root. Narrow libraries re-export one capability each so a
  project built with `(implicit_transitive_deps false)` can give every
  component only what its architectural role allows:
  `well.rpc` (`Well_rpc`: RPC context type and wire codec),
  `well.runtime` (`Well_runtime`: config, env, logging, TOML, civil clock,
  timers, URL/MIME helpers), `well.http` (`Well_http`: request/response
  types, routing, middleware, sessions, forms, flash), `well.db`
  (`Well_db`: SQLite pool, queries, tables, registries), `well.net`
  (`Well_net`: outbound HTTP, S3, CDP, raw Eio capabilities), `well.mail`
  (`Well_mail`), `well.auth` (`Well_auth`: Auth, OAuth, OAuthProvider),
  `well.events` (`Well_events`: typed topics), `well.publish`
  (`Well_publish`) and `well.subscribe` (`Well_subscribe`). Service
  registration and dispatch by name remain only in `well.core`.

- **Graceful shutdown.** On SIGTERM or SIGINT `Well.run` closes the listening
  socket at once, answers requests already in progress with
  `Connection: close`, lets every `Well.every` task finish the run in
  progress and starts no further run, then exits. The wait is bounded by
  `Well.drain_timeout` (default 20 s) and skipped by a second signal.
  `Well.Drain` (`Well_runtime.Drain`) exposes `requested`, `hold` and `admit`
  for application work that shutdown should wait for. WebSocket connections
  and connections that sent no request are not waited for. Before, the server
  kept accepting for 0.5 s and then cut everything.
- **CSRF tokens survive a restart.** Tokens are stored in `well.sqlite`
  (table `_well_csrf_tokens`) instead of process memory, so a form rendered
  before a restart can still be submitted after it.

### Fixed
- **Compound primary keys in auto-migration.** `Well.Db.create_table_sql`
  emits a table constraint `PRIMARY KEY (a, b, ...)` for several
  `[@primary_key]` fields, as `[@@deriving table]` already did. SQLite
  rejected the former per-column form, so such tables were never created.
- **Migration log.** `auto_migrate` logs `created table` / `added column`
  only when SQLite accepts the statement; a rejected statement is logged at
  `error` level with the SQLite message and the SQL.
- **Connections no longer hang when a worker fails.** `Well.run` closes every
  accepted connection when its handling ends, including when the worker
  raises (for example a TLS client that disconnects during the handshake).
  Before, such a connection was only logged as `worker error` and left open,
  so the client waited until it gave up or the process exited.
- **Client address on worker domains.** The address used for the per-IP
  connection limit is formatted without the shared `Format.str_formatter`.
  Worker domains used to get an empty string, so the per-IP limit counted all
  their clients together, and concurrent connections could fail with
  `Invalid_argument("Format: Unsynchronized access to formatter")` and hang
  as above.

### Breaking changes
- **`Well.every` and shutdown.** A task whose function never returns (an
  endless loop inside one run) now delays shutdown until `Well.drain_timeout`
  expires. Return from the function when `Well.Drain.requested ()` is true.
- **Tables belong to one database file.** `[@@deriving table ~database:"x.sqlite"]`
  and `Well.Db.register_table ~database` assign a table to a database file
  (default `Well.Db.default_database`, `app.sqlite`). `create_pool`,
  `open_db`, `auto_migrate` and `diff` handle only the tables of their
  database; `Well.Db.tables_in` lists them and `with_test_db` still migrates
  every registered table. Before, every pool created every registered table
  in its own file. A table kept outside `app.sqlite` must now name its
  database.
- **`well.ppx` output:** `[@@deriving table]` now expands to
  `Well_db.register_table` and `[@@deriving topic]` to `Well_events.topic`.
  `well.ppx` declares `well.db`, `well.events` and `sqlite3` as runtime
  libraries, so preprocessed libraries receive them automatically.
- **`Well.cors`:** `origins` is required and must be non-empty. There is no
  default `["*"]`. Call `Well.cors ~origins:[...] ()`. The middleware never
  sets `Access-Control-Allow-Credentials`.

### Security
- **Session cookie over HTTPS:** every `Set-Cookie` for `well_session`
  (issued by Well, regenerated, or written by the application, including
  clearing ones) carries `Secure` when the request arrived over HTTPS, either
  through Well's own TLS or through a reverse proxy that reports `https` in
  `X-Forwarded-Proto` (any value of a comma-separated chain). Plain HTTP
  responses stay unchanged.
- **CSRF:** unsafe methods are rejected when `Sec-Fetch-Site` is `cross-site`
  or `same-site`, or when `Origin` is `null` / does not match `Host`, even if
  `X-Requested-With: XMLHttpRequest` is set. Same-origin XHR without a token
  still passes.

### Fixes
- **Registry uniqueness and atomic save:** `Well.Registry` enforces field
  uniqueness in OCaml during a single serialized write boundary on one pooled
  connection, so concurrent conflicting saves cannot both succeed. Unique
  fields no longer create database `UNIQUE` indexes; registry-owned legacy
  indexes are dropped on upgrade without rewriting rows. Blank optional
  identifiers may repeat, and generated row ids include a process-local
  sequence so rapid consecutive saves stay distinct.
- **Request isolation:** `Well.run` (and `Well.with_test_server`) dispatch every
  accepted connection through the bounded `Eio.Executor_pool` across domains,
  defaulting to at least two workers, or `Domain.recommended_domain_count ()`
  when larger. This preserves independent progress when CPU affinity exposes
  only one CPU. Explicit positive worker counts remain unchanged. Previously the default
  `workers = 0` handled each connection with `Eio.Net.accept_fork` on one
  scheduler, so a slow synchronous handler starved unrelated requests.
- **CSRF shared state:** the CSRF token store serializes cross-domain writes,
  session-ID migration and maintenance pruning under one lock. Pruning
  snapshots the store under the lock and checks the session store outside it,
  so a slow maintenance pass never blocks request handling.
- **Auth OTP:** `verify_otp` no longer inserts a `_well_users` row when the
  email is unknown. A valid code for a missing account is consumed and
  returns `Error "Invalid or expired code"`. `initiate_otp` still does not
  check whether the email exists.
- **Well.Web SVG blit:** `Bridge.create_element` uses `document.createElementNS`
  for SVG tags (`svg`, `path`, `g`, …). HTML `createElement("svg")` produced
  non-SVG nodes that did not paint. `div` and other HTML tags are unchanged.
- **Cap users:** Delete on `/_cap/users` calls `window.confirm` first
  (`data-lv-confirm`). Cancel does not send the LiveView delete.

### New features
- **Well.Web `addr` + `Cmd.send`:** a parent names a child loop with
  `Html.element ~addr` (MLX `addr=`, HTML `data-well-addr`) and puts that
  child's `msg` on the loop's `dispatch` via `Cmd.send ~addr msg`. Missing
  addr is a no-op; last writer wins if two hosts share an addr. Not `key`,
  not a ref, not `querySelector`.
- **Well.Web `Props.attr_or_prop`:** one prop kind that hydrates from an HTML
  attribute string (`of_string`) or a JS property value (`of_js`, objects
  used as-is — no `JSON.stringify`). The name is in `observedAttributes` and
  still gets a prototype setter. Empty string / parse failure is a no-op and
  must not throw in `connectedCallback`. Property wins over attribute when
  both exist. `Props.json` is not shipped — decode in the app.

## v1.3.1 — 2026-08-10

### Fixes
- **jsoo bundle size:** do not link `js_of_ocaml-ppx` as a runtime library in
  `well.web` / `bridge` / `effects_manager`, scaffold `web/dune`, or generated
  `ocaml_browser` dune. Keep it only in `(preprocess (pps js_of_ocaml-ppx))`.
  Linking the PPX pulled Ppxlib/Astlib/compiler-libs into browser `app.js`
  (multi‑MB). Syntax (`##`, etc.) still works via preprocess.

## v1.3.0 — 2026-02-27

### Breaking changes
- Cap admin panel URL prefix changed from `/_well/` to `/_cap/`
- LiveView `subscriptions` field removed — `init` now returns `(model, string list)` tuple with dynamic subscriptions

### New features
- `well.pushLive(msg, topic?)` — send messages to LiveView from external JS
- Dynamic LiveView subscriptions (can depend on init props, e.g. keyed topics)

### Fixes
- `well build` — fix package name detection when dune-project has inline `(package` in pins

## v1.2.0 — 2026-02-27

### New features
- `well build` — production build with patchelf + bundled .so → `_release/`
- `well release` — build + versioned `.tar.gz` archive (`<name>-v<version>.tar.gz`)
- OAuth 2.0 — Google, GitHub, Microsoft, Facebook providers
- Auth + Mailer modules
- S3 client
- Telemetry system
- Cap admin panel — routes, connections, REPL, log viewer, user management
- Keyed topics, request/reply pattern in MessageBus
- Basic auth middleware
- Typed events in MessageBus (`subscribe`, `replay_typed`, `prune`)

### Improvements
- Replace full HTML morph with binary diff patches (smaller WS payloads)
- Full HTML5 tag/attribute coverage + wildcard routes
- Consolidate framework SQLite into single `well.sqlite`
- WS preconnect script (avoids HTTP/1.1 connection pool exhaustion)
- Version-tagged releases (reads `(version ...)` from `dune-project`)
- Scaffold pins well from GitHub instead of local path
- Production hardening: security, reliability, correctness (23 fixes)
- Structured logging, system stats in Cap admin
- Rate limiter skips static files, fix connection timeouts

### Tests
- 437 tests total

## v1.1.0

### New features
- `Well.Form` — applicative form validation with `let+`/`and+`
- `Well.Console` — built-in admin panel at `/_cap/`
- Unified pub/sub system (typed MessageBus)

### Improvements
- Fix MIME types for static files
- Upgrade to OCaml 5.4

## v1.0.0

Initial release — core HTTP server, WebSocket, LiveView engine, HTML library,
test framework, static file serving, CLI with `well init` scaffold.
