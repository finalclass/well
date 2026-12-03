---
name: well-front
description: Build client-side interactive UI with well.web — The Elm Architecture (TEA) in OCaml compiled to Web Components via js_of_ocaml. Use whenever adding interactive client components, custom elements (<well-*>), or anything needing state/updates on the client (counters, reactive forms, search-as-you-type, live filters, toggles). For server-rendered MPA pages use the `well` skill.
user-invocable: true
allowed-tools: Read, Edit, Write, Bash, Glob, Grep
---

# Well.Web — Client-Side Components (TEA)

You are building **client-side interactive UI** for a well app using **well.web**: The Elm Architecture (TEA) in OCaml, compiled to **Web Components** (custom elements) via js_of_ocaml.

State lives **on the client**. The runtime runs **in the browser** — no server round-trip per interaction. Server-rendered MPA pages embed components where local interaction is needed.

## When to use which skill

- **well-front** (this) — client-side interactivity: counters, reactive forms, search-as-you-type, live toggles, anything where the DOM updates from local state. Uses well.web / `<well-*>` custom elements.
- **`well`** — server-rendered pages, routes, models, services, SQL. The default for static and server-side content.
- **frontend-design** — visual aesthetics (typography, color, layout, motion). Pair it with well-front when a component also needs to *look* distinctive.

Use well.web for interactive fragments; ordinary page navigation remains MPA.

## Architecture in one line

```
DOM click → handler (dispatch msg) → update → new state → view → vdom → DOM
```

- **Model**: `state` record (immutable)
- **View**: pure function `state -> vdom`
- **Update**: pure function `state -> msg -> state * cmd`

All logic is OCaml, type-checked at compile time. The component ships as a custom element (e.g. `<well-counter>`), usable from any HTML page including server-rendered MLX.

## Project layout & build

```
myapp/
├── web/
│   ├── dune                    # (executable (name register) (modes js) ...)
│   ├── <feature>.mlx           # one component per file (the module IS the component)
│   └── register.ml             # entry: Well_web.component calls + app.js bundle root
└── static/
    └── dune                    # rule copies ../web/register.bc.js → static/app.js
```

- `web/dune` compiles `register.ml` (and the listed component modules) to `register.bc.js` via **js_of_ocaml**.
- `static/dune` copies that to `/static/app.js` (single bundle).
- Load it on any page: `<script type="module" src="/static/app.js" />`.

### Adding a new component

1. Create `web/<feature>.mlx` (a `COMPONENT` module — see contract below).
2. In `web/register.ml`, add `Well_web.component ~module_:(module <Feature>) ~tag_name:"well-<feature>" ()`.
3. In `web/dune`, add the module name to `(modules register <feature> ...)`.
4. Rebuild. Use `<well-<feature>></well-<feature>>` on any page.

## The COMPONENT contract

Every component is a module (the file) implementing:

```ocaml
module type COMPONENT = sig
  type state                      (* immutable record; [@@deriving js] recommended *)
  type msg                        (* internal messages *)
  type emits                      (* declared outputs to parent *)

  val props  : msg Props.t        (* declared, typed inputs (attributes) *)
  val init   : dispatch:(msg -> unit) -> state * (msg, emits) Cmd.t
  val update : state -> msg -> state * (msg, emits) Cmd.t
  val view   : state -> (msg -> unit) -> 'a Html.node -> msg Html.node
                                  (* 3rd arg = projected children from parent *)
end
```

Register it:
```ocaml
(* register.ml *)
let () =
  Well_web.component
    ~module_:(module Counter)
    ~tag_name:"well-counter"
    ?shadow_dom            (* optional, default false = light DOM (global CSS applies) *)
    ()
```

`Vdom` is the `Html` module re-exported — the same type used by server-rendered MLX, generic over `'msg` so handlers carry the component's message type.

### Structural rules (non-negotiable)

1. **File = module.** Do NOT nest `module Counter = struct ... end` inside the file. The file's top-level declarations ARE the component.
2. **Registration = top-level statement.** Use `let () = Well_web.component ...` in `register.ml`, not `let component = ...`.
3. **`module_` label has a trailing underscore** — `module` is an OCaml keyword.
4. **`view` takes 3 args:** `state`, `dispatch`, and `projected_children` (children passed in from the parent's HTML). If your component ignores projected children, name it `_children`.
5. **`state`/`msg`/`emits` are types declared at the top of the file**; OCaml infers them from `init`/`update`/`view`.

## Typed event handlers (Elm-style)

Handlers come from the `Html` module (re-exported as `Well_web.Vdom`):

```ocaml
type form_data = (string * string) list   (* named fields from FormData *)

type +'msg handler =
  | Msg of 'msg                        (* dispatch msg, ignore event *)
  | On_key of (string -> 'msg)         (* read event.key *)
  | On_value of (string -> 'msg)       (* read event.target.value *)
  | On_form of (form_data -> 'msg)     (* preventDefault + FormData fields *)
  | On_event of (Obj.t -> 'msg option) (* whole event, optional — generic fallback *)
```

### MLX desugaring

| MLX attribute | Handler variant | Value type |
|---|---|---|
| `on_click=EXPR` | `Msg EXPR` | bare `msg` value |
| `on_blur=EXPR`, `on_focus=EXPR` | `Msg EXPR` | `msg` |
| `on_keydown=EXPR` | `On_key EXPR` | `string -> msg` (named function) |
| `on_keyup=EXPR`, `on_keypress=EXPR` | `On_key EXPR` | `string -> msg` |
| `on_input=EXPR`, `on_change=EXPR` | `On_value EXPR` | `string -> msg` |
| `on_submit=EXPR` | `On_form EXPR` | `form_data -> msg` |
| `on_<other>=EXPR` | `On_event EXPR` | `Obj.t -> msg option` |

```mlx
(* Known event with bare msg value — NO Some/None boilerplate *)
<button on_click=Increment>(txt "+")</button>

(* Known events extracting a string — named function *)
let handle_key k = if k = "Enter" then Save else NoOp
let handle_value v = SetName v

<input on_keydown=handle_key on_input=handle_value />

(* Submit: uncontrolled inputs with name=; autofill works without on_input *)
let handle_submit fields = Submit fields
<form on_submit=handle_submit>
  <input name="email" type="email" />
  <input name="password" type="password" />
  <button type="submit">(txt "Go")</button>
</form>

(* Generic fallback for unknown events — returns msg option *)
let on_wheel _ev = Some Scrolled
<div on_wheel=on_wheel>(txt "")</div>
```

**Forms:** prefer uncontrolled fields (`name=`, no `value=` / no per-keystroke
`on_input` unless you need live validation). TEA state holds loading/error;
credentials come from `On_form` on submit. Runtime always `preventDefault`s.

### Inline OCaml expressions

Parenthesized expressions are supported, including inline functions for
handlers that expect a function. Bare function literals need parentheses.
The expected handler type still applies: on_click takes a message, whereas
on_input/on_change take string -> msg and on_submit takes form_data -> msg.

```mlx
<button on_click=Increment>(txt "+")</button>
<input on_input=(fun value -> Set_name value) />
<form on_submit=(fun fields -> Submit fields)>
  <input name="email" type="email" />
  <button type="submit">(txt "Save")</button>
</form>
```

### Programmatic API (in `.ml` files without MLX)

```ocaml
let open Html in
element
  ~handlers:[ ("click", on_click Increment) ]
  ~text:"+"
  "button" ()

(* Name a child loop (parent view) — not a vdom key, not a ref *)
Html.element "dg-docs-table" ~addr:"project-docs" ()
```

`Html.on_click : 'msg -> 'msg handler` is the `Msg` constructor.
`~addr` writes `data-well-addr`; the child's loop is then a `Cmd.send` target.

## Props — typed inputs (attributes)

```ocaml
module Props : sig
  type 'msg decl
  type 'msg t = 'msg decl list
  val int    : string -> on:(int    -> 'msg) -> ?default:int    -> unit -> 'msg decl
  val float  : string -> on:(float  -> 'msg) -> ?default:float  -> unit -> 'msg decl
  val bool   : string -> on:(bool   -> 'msg) -> ?default:bool   -> unit -> 'msg decl
  val string : string -> on:(string -> 'msg) -> ?default:string -> unit -> 'msg decl
  val list   : string -> eq:('a -> 'a -> bool) -> on:('a list -> 'msg) -> 'msg decl
  val of_eq  : string -> eq:('a -> 'a -> bool) -> on:('a      -> 'msg) -> 'msg decl
end
```

The string is the HTML attribute name; `~on` produces the message carrying
the parsed value. At connect, the runtime hydrates declared host attributes
and properties through update before the first render. Scalar defaults apply
when an input is absent. Attribute changes and property setters dispatch input
messages through the TEA loop.

```ocaml
let props : msg Well_web.Props.t = [
  Well_web.Props.int "step" ~default:1 ~on:(fun v -> Set_step v) ();
]
```

`<well-counter step="2">` initializes the component with `Set_step 2`.
Use `Props.list` or `Props.of_eq` for OCaml/JS properties; use
`Props.attr_or_prop` with explicit string/JS parsers for an input that
supports both attribute JSON and typed properties.

## Cmd — effects going out

```ocaml
module Cmd : sig
  type dom_detail =
    | String of string
    | Int of int
    | Float of float
    | Bool of bool
    | Js of Bridge.value

  type ('msg, 'emits) t
  val none     : ('msg, 'emits) t
  val msg      : 'msg -> ('msg, 'emits) t
  val emit     : 'emits -> ('msg, 'emits) t
  val emit_dom : name:string -> ?detail:dom_detail -> unit -> ('msg, 'emits) t
  val focus    : string -> ('msg, 'emits) t
  val batch    : ('msg, 'emits) t list -> ('msg, 'emits) t
  val perform  : (dispatch:('msg -> unit) -> unit) -> ('msg, 'emits) t
  val send     : addr:string -> 'a -> ('msg, 'emits) t
  val is_none  : ('msg, 'emits) t -> bool
end
```

- `Cmd.none` — no effect (the common case).
- `Cmd.emit (CountChanged n)` — typed emit → host `CustomEvent` **`well-emit`** with `detail = emits`. Parent may also use `Cmd.emit_dom ~name:"…"` for a specific event name.
- `Cmd.send ~addr child_msg` — parent → child: put `child_msg` on that loop's `dispatch`. See **addr** below.
- `Cmd.msg m` — schedule a self-message (async bus hop through EffectsManager → LoopManager).
- `Cmd.focus "selector"` — rAF + `querySelector` on host + `.focus()`.
- `Cmd.batch [c1; c2]` — run commands in order (nested OK).
- `Cmd.perform (fun ~dispatch -> …)` — general effect. Keep `update` pure; schedule XHR/timeout inside `perform` and `dispatch` completion msgs from callbacks:

```ocaml
| Submit ->
    ({ state with loading = true },
     Well_web.Cmd.perform (fun ~dispatch ->
       Http.post ~url ~fields ~on_done:(fun r -> dispatch (Got_result r))))
| Got_result r ->
    (* pure map result → state / Cmd.emit / Cmd.msg *)
```

`init`'s returned cmd is flushed after mount; `init ~dispatch` is a **live**
dispatch (not a no-op). Do not stash `dispatch` in a `ref` as the primary async
pattern — use `Cmd.perform`.

### `Cmd.perform` discipline (non-negotiable)

| Do | Don't |
|---|---|
| Async I/O only (XHR, `Proxy`, timeout, Promise) + `dispatch` completion msgs | DOM parent navigation / bubbling events inside `perform` |
| Parent outputs → `Cmd.emit` / `Cmd.emit_dom` | `emit`/`emit_dom` simulated via raw DOM in `perform` |
| Focus → `Cmd.focus "selector"` | Manual `querySelector` + `.focus()` in `perform` |
| Keep `update`/`init` pure constructors of `Cmd.t` | Side effects directly in `update`/`init` body |
| Use `Cmd.perform` for deferred work | **`dispatch_ref` / stashing `dispatch` in a `ref` as the primary async pattern** |

EffectsManager runs commands; component code only builds them.

For polling, schedule the next timeout from update after a completion message.
The timeout dispatches a Tick message; update starts the next request. This
keeps recurring work tied to a mounted loop. A self-recursing timer inside an
effect can survive unmount. Verify that leaving the page or detaching the
component stops further reads.

## Contract RPC from the browser (Proxy)

For service contracts, **use the generated OCaml browser Proxy** — do not hand-roll
`Http.get/post` or JSON wire under a contract.

- Generate: `well contract build` (or `dune build`) → `lib/contract_generated/adapters_browser/`
  (`rpc.ml` + per-service modules with `module Proxy`).
- Mirror of TS `Proxy` / `rpc.ts`: same `POST /rpc/<Service>/<method>`, same
  positional Drut arrays (`to_drut`/`from_drut`).
- Headers: `Content-Type: application/json`, `X-Requested-With: XMLHttpRequest`
  (same-origin XHR may skip the CSRF token; `Origin` / `Sec-Fetch-Site` still
  apply). Optional `X-CSRF-Token` from `<meta name="csrf-token">` or
  `window.__WELL_CSRF` (not `__DG_CSRF` — set meta/`__WELL_CSRF` if migrating DG).
- Callback is `(response, string) result`. **Always handle `Error`**: HTTP
  non-2xx, network failure, non-JSON body, Well service body
  `{"error":"..."}` on 2xx, and `from_drut` decode failures — all surface as
  `Error msg` (no uncaught exception into `Cmd.perform` / EffectsManager).
- Call site (inside `Cmd.perform`):

```ocaml
Cmd.perform (fun ~dispatch ->
  Security.Proxy.initiate_otp_login req ~on_done:(function
    | Ok resp -> dispatch (Got_ok resp)
    | Error msg -> dispatch (Got_err msg)))
```

Link the app jsoo executable against the generated `contract_browser` library
(and `yojson` / jsoo). Server in-process clients stay on `build/ocaml/`.

## addr — name a child loop (parent → child)

`addr` is the identity of a **running TEA loop**, set when the parent
renders the child host. It is not `key` (vdom list reconciliation) and not
a `ref` / instance handle. Do not use `querySelector`, host methods, a
window CustomEvent bus, or a fake pulse attribute (`refresh=n`).

```ocaml
Html.element "dg-docs-table"
  ~addr:"project-docs"
  ~attrs:[("scopes", scopes_json)]
  ()
```

MLX: `addr="project-docs"` on the host tag (same `~addr`; the HTML wire is
`data-well-addr`). Addr is optional — hosts without it stay unaddressable.

Multiple instances of the same tag are distinguished by different addrs.
Two hosts with the same addr: last writer wins (application bug).

### send vs emit

| Direction | API | What it does |
|---|---|---|
| child → parent | `Cmd.emit` / `Cmd.emit_dom` | CustomEvent on the **child** host (bubbles up) |
| parent → child data | `Props` / host attributes | declared inputs (hydrate / live setters) |
| parent → child command | `Cmd.send ~addr msg` | child's `msg` on that loop's `dispatch` |

`Cmd.send` is an effect (EffectsManager). Do not call `dispatch` from
`view`. Missing addr is a **no-op** (the loop may be unmounted).

Typing: the registry is an existential mailbox. `Cmd.send ~addr m` is
only convention-safe — `m` must be the **target** loop's `msg`. Prefer a
helper in the child module so only that module names its msgs:

```ocaml
(* child module, e.g. dg_docs_table.mlx *)
type msg = Reload | ...
let send ~addr (m : msg) = Well_web.Cmd.send ~addr m

let load state = (* existing load path *)
let update state = function
  | Reload -> load state
  | ...

(* parent update — no host object *)
| Mass_files_closed ->
    (state, Dg_docs_table.send ~addr:"project-docs" Reload)
```

Framework reference for parent commands: `lib/well_web/test_addr_send/addr_send_test.ml`
in the Well checkout.

## emits — declared outputs

A typed variant listing what the component may emit up. This is the component's contract with its parent:

```ocaml
type emits = CountChanged of int | Reset
```

The parent listens (in shell HTML or a parent component) and reacts. Outputs
travel **up** (`emit`); parent commands travel **down** by `addr` +
`Cmd.send` — the child never reaches into the parent's state.

## Reference example: `web/counter.mlx`

```mlx
(* Counter — config-driven step counter.
   @input  step : int (default 1)
   @output CountChanged : int — new count after each change *)

type state = { count : int; step : int }
type msg = Increment | Decrement | Reset | Set_step of int
type emits = CountChanged of int

let props : msg Well_web.Props.t = [
  Well_web.Props.int "step" ~default:1 ~on:(fun v -> Set_step v) ();
]


let init ~dispatch:_ = ({ count = 0; step = 1 }, Well_web.Cmd.none)

let update state : msg -> state * (msg, emits) Well_web.Cmd.t = function
  | Increment ->
    let s = { state with count = state.count + state.step } in
    (s, Well_web.Cmd.emit (CountChanged s.count))
  | Decrement ->
    let s = { state with count = state.count - state.step } in
    (s, Well_web.Cmd.emit (CountChanged s.count))
  | Reset -> ({ count = 0; step = state.step }, Well_web.Cmd.none)
  | Set_step v -> ({ state with step = v }, Well_web.Cmd.none)

let view state _dispatch _children =
  let open Html in
  <div class'="counter" style="display:flex; gap:8px; align-items:center;">
    <button on_click=Decrement>(Html.txt "-")</button>
    <span class'="count" style="font-family:monospace; width:32px; text-align:center;">
      (Html.txt (string_of_int state.count))
    </span>
    <button on_click=Increment>(Html.txt "+")</button>
    <button on_click=Reset>(Html.txt "reset")</button>
  </div>
```

Register in `web/register.ml`:
```ocaml
let () =
  Well_web.component ~module_:(module Counter) ~tag_name:"well-counter" ()
```

Use on a page (`lib/pages/<x>_page.mlx`):
```mlx
Well.get "/counter" @@ fun _req ->
<Layout title="Counter">
  <well-counter step="2"></well-counter>
  <script attrs=[("type", "module"); ("src", "/static/app.js")] />
</Layout>
```

## MLX pitfalls

- **`class'`, not `class`** — `class` is reserved. `style` works bare.
- **Bare-string children are auto-wrapped** to `Html.txt`. For any other expression, wrap in parens: `(txt x)`, `(string_of_int n |> txt)`.
- **`(txt "")` for empty output** — there is no `empty` node. Use it in conditional else-branches.
- **`{...}` is record syntax ONLY** — not interpolation. Use `(expr)` for function calls.
- **Parenthesize inline `fun`** — `on_input=(fun value -> Set_name value)` is valid; `on_click` expects a message value.
- **`addr=` names a TEA loop**, not a vdom `key` and not an app prop. Desugars to `Html.element ~addr`; HTML wire is `data-well-addr`. Parent commands: `Cmd.send ~addr`.

## Verification

After writing/changing a component:
```bash
make build          # well build: web/ → register.bc.js, then static/dune copies it to static/app.js
```
Open the page that embeds `<well-*>` and confirm the custom element renders and reacts to clicks/inputs.

## Companion skills

- **`well`** — backend: routes, models, services, SQL.
- **`frontend-design`** — visual design quality when a component must look distinctive.
- **`idesign-architecture`** — decomposition (parent = Manager of state; this component = leaf with declared inputs/outputs).
