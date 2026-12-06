type db_runner = {run: 'a. (Sqlite3.db -> 'a) -> 'a}

type config =
  { public_base_url: unit -> string
  ; resource_path: string
  ; resource_name: string
  ; token_prefix: string
  ; refresh_token_prefix: string
  ; auth_code_prefix: string
  ; client_id_prefix: string
  ; client_secret_prefix: string
  ; supported_scopes: string list
  ; available_grants: unit -> (string * bool) list
  ; validate_grants: string list -> bool
  ; normalize_scope_ids:
      user_id:int -> string list option -> (string list option, string) result
  ; is_user_active: user_id:int -> bool
  ; now_s: unit -> int
  ; with_db: db_runner
  ; with_tx: db_runner
  ; pending_ttl_seconds: int
  ; code_ttl_seconds: int
  ; access_token_ttl_seconds: int
  ; refresh_token_ttl_seconds: int
  ; dcr_rate_limit_per_minute: int
  ; cimd_allowed_test_origin: unit -> string option
  ; on_connection_use: (connection_id:int -> now:int -> unit) option
  ; authorization_endpoint_path: string
  ; token_endpoint_path: string
  ; registration_endpoint_path: string
  ; protected_resource_metadata_path: string }

type t =
  { config: config
  ; schema_ready: bool Atomic.t
  ; schema_eio_mu: Eio.Mutex.t
  ; schema_sys_mu: Mutex.t
  ; dcr_rate_mu: Mutex.t
  ; dcr_rate_table: (string, int list) Hashtbl.t
  ; dcr_rate_ops: int ref }

type oauth_error =
  { code: string
  ; description: string }

type register_client_request =
  { client_name: string option
  ; redirect_uris: string list
  ; grant_types: string list option
  ; response_types: string list option
  ; token_endpoint_auth_method: string option
  ; client_uri: string option }

type registered_client =
  { client_id: string
  ; client_secret: string option
  ; client_name: string
  ; client_uri: string
  ; redirect_uris: string list
  ; grant_types: string list
  ; response_types: string list
  ; token_endpoint_auth_method: string
  ; client_id_issued_at: int
  ; client_secret_expires_at: int option }

type register_client_result =
  | Registered of registered_client
  | Invalid of oauth_error
  | Rate_limited of oauth_error

type prepare_authorization_request =
  { user_id: int
  ; session_id: string
  ; client_id: string
  ; redirect_uri: string
  ; response_type: string
  ; scope: string
  ; state: string
  ; code_challenge: string
  ; code_challenge_method: string
  ; resource: string }

type consent_option =
  { grant: string
  ; selected_by_default: bool }

type authorization_prompt =
  { consent_id: string
  ; client_id: string
  ; client_name: string
  ; client_origin: string
  ; redirect_uri: string
  ; offline_access: bool
  ; available_grants: consent_option list }

type redirect_error =
  { redirect_uri: string
  ; state: string
  ; code: string
  ; description: string }

type prepare_authorization_result =
  | Prompt of authorization_prompt
  | Redirect_error of redirect_error
  | Invalid_request of oauth_error
  | Not_allowed of oauth_error

type decide_authorization_request =
  { user_id: int
  ; session_id: string
  ; consent_id: string
  ; approve: bool
  ; grants: string list
  ; scope_ids: string list option }

type decide_authorization_result =
  | Redirect of string
  | Invalid_selection of
      { prompt: authorization_prompt
      ; reason: string }
  | Expired
  | Forbidden

type exchange_token_request =
  { grant_type: string
  ; client_id: string
  ; client_secret: string option
  ; auth_method: string
  ; code: string option
  ; redirect_uri: string option
  ; code_verifier: string option
  ; refresh_token: string option
  ; scope: string option
  ; resource: string option }

type issued_token =
  { access_token: string
  ; token_type: string
  ; expires_in: int
  ; refresh_token: string option
  ; scope: string }

type exchange_token_result =
  | Issued of issued_token
  | Unauthorized_client of oauth_error
  | Token_error of oauth_error

type verified_token =
  { user_id: int
  ; connection_id: int
  ; client_id: string
  ; client_name: string
  ; grants: string list
  ; scope_ids: string list option }

type connection =
  { id: int
  ; user_id: int
  ; client_id: string
  ; client_name: string
  ; resource: string
  ; grants: string list
  ; offline_access: bool
  ; created_at: int
  ; last_used_at: int option
  ; revoked_at: int option
  ; scope_ids: string list option }

open struct
  module Crypto = Oauth_provider_crypto
  module Uri = Oauth_provider_uri
  module Cimd = Oauth_provider_cimd
  module Store = Oauth_provider_store

  let ( let@ ) step next =
    match step with
    | Ok value -> next value
    | Error err -> err

  let max_dcr_metadata_bytes = 32 * 1024

  let dcr_auth_methods = ["none"; "client_secret_post"; "client_secret_basic"]

  let dcr_grant_types = ["authorization_code"; "refresh_token"]

  let oauth_error code description = {code; description}

  let valid_scope_id s =
    let len = String.length s in
    len >= 1
    && len <= 128
    && not (String.exists (fun c -> c <= ' ' || c = '\127') s)

  let default_normalize_scope_ids ~user_id:_ = function
    | None -> Ok None
    | Some raw ->
        let trimmed = List.map String.trim raw in
        if trimmed = []
        then Error "A non-empty list of scope IDs is required"
        else if not (List.for_all valid_scope_id trimmed)
        then Error "Scope IDs must be valid non-empty identifiers"
        else
          let unique = List.sort_uniq String.compare trimmed in
          if List.length unique > 500
          then Error "Too many scope IDs selected"
          else Ok (Some unique)

  let effective_supported_scopes cfg =
    if List.mem "offline_access" cfg.supported_scopes
    then cfg.supported_scopes
    else cfg.supported_scopes @ ["offline_access"]

  let default_grants_of_scopes scopes =
    scopes
    |> List.filter (fun s -> not (String.equal s "offline_access"))
    |> List.mapi (fun idx s -> (s, idx = 0))

  let default_validate_grants scopes grants =
    grants <> []
    && List.for_all
         (fun g -> (not (String.equal g "offline_access")) && List.mem g scopes)
         grants

  let configured_origin cfg = Uri.normalize_origin (cfg.public_base_url ())

  let resolve_origin ?origin cfg =
    let configured = configured_origin cfg in
    if configured <> ""
    then configured
    else
      match origin with
      | Some raw when String.trim raw <> "" -> Uri.normalize_origin raw
      | _ -> ""

  let default_protected_resource_metadata_path ~resource_path =
    "/.well-known/oauth-protected-resource"
    ^ Uri.normalize_resource_path resource_path

  let canonical_resource_of_cfg ?origin cfg =
    Uri.canonical_resource
      ~origin:(resolve_origin ?origin cfg)
      ~resource_path:cfg.resource_path

  let matches_resource_of_cfg ?origin cfg raw =
    Uri.matches_resource
      ~origin:(resolve_origin ?origin cfg)
      ~resource_path:cfg.resource_path
      raw

  let protect_cooperative eio_mu sys_mu f =
    let in_eio =
      try
        Eio.Fiber.check () ;
        true
      with
      | Eio.Cancel.Cancelled _ as exn -> raise exn
      | Stdlib.Effect.Unhandled _ -> false
    in
    if in_eio
    then (
      Eio.Mutex.lock eio_mu ;
      Fun.protect ~finally:(fun () -> Eio.Mutex.unlock eio_mu) f )
    else Mutex.protect sys_mu f

  let ensure_schema_internal ?with_tx provider =
    match with_tx with
    | Some tx -> tx.run Store.ensure_schema_on_db
    | None ->
        if not (Atomic.get provider.schema_ready)
        then
          protect_cooperative
            provider.schema_eio_mu
            provider.schema_sys_mu
            (fun () ->
              if not (Atomic.get provider.schema_ready)
              then (
                provider.config.with_tx.run Store.ensure_schema_on_db ;
                Atomic.set provider.schema_ready true ) )

  let run_read ?with_db ?with_tx provider f =
    ensure_schema_internal ?with_tx provider ;
    let runner =
      match (with_db, with_tx) with
      | Some db, _ -> db
      | None, Some tx -> tx
      | None, None -> provider.config.with_db
    in
    runner.run f

  let run_write ?with_tx provider f =
    ensure_schema_internal ?with_tx provider ;
    let runner = Option.value ~default:provider.config.with_tx with_tx in
    runner.run f

  let prune_rate_table table ~cutoff =
    Hashtbl.filter_map_inplace
      (fun _ timestamps ->
        let kept = List.filter (fun t -> t > cutoff) timestamps in
        if kept = [] then None else Some kept )
      table

  let dcr_rate_allowed provider ~client_ip ~now =
    let limit = provider.config.dcr_rate_limit_per_minute in
    if limit <= 0
    then true
    else
      let cutoff = now - 60 in
      let ip =
        let trimmed = String.trim client_ip in
        if trimmed = "" then "direct" else trimmed
      in
      Mutex.protect provider.dcr_rate_mu (fun () ->
          incr provider.dcr_rate_ops ;
          if !(provider.dcr_rate_ops) >= 100
          then (
            provider.dcr_rate_ops := 0 ;
            prune_rate_table provider.dcr_rate_table ~cutoff ) ;
          let recent =
            Hashtbl.find_opt provider.dcr_rate_table ip
            |> Option.value ~default:[]
            |> List.filter (fun t -> t > cutoff)
          in
          if List.length recent >= limit
          then (
            Hashtbl.replace provider.dcr_rate_table ip recent ;
            false )
          else (
            Hashtbl.replace provider.dcr_rate_table ip (now :: recent) ;
            true ) )

  let string_list_bytes items =
    List.fold_left (fun acc s -> acc + String.length s) 0 items

  let opt_string_bytes = function
    | None -> 0
    | Some s -> String.length s

  let opt_list_bytes = function
    | None -> 0
    | Some items -> string_list_bytes items

  let validate_dcr_size (req : register_client_request) =
    let total =
      opt_string_bytes req.client_name
      + string_list_bytes req.redirect_uris
      + opt_list_bytes req.grant_types
      + opt_list_bytes req.response_types
      + opt_string_bytes req.token_endpoint_auth_method
      + opt_string_bytes req.client_uri
    in
    if total > max_dcr_metadata_bytes
    then
      Error
        (oauth_error "invalid_client_metadata" "Registration payload too large")
    else Ok ()

  let valid_utf8_name ~max_len s =
    let rec count index length =
      if index = String.length s
      then Some length
      else
        let decoded = String.get_utf_8_uchar s index in
        if not (Uchar.utf_decode_is_valid decoded)
        then None
        else count (index + Uchar.utf_decode_length decoded) (length + 1)
    in
    match count 0 0 with
    | Some n -> n >= 1 && n <= max_len
    | None -> false

  let validate_dcr_redirect_uris uris =
    let cleaned = List.map String.trim uris in
    if cleaned = []
    then Error (oauth_error "invalid_redirect_uri" "redirect_uris is required")
    else if List.length cleaned > 16
    then Error (oauth_error "invalid_redirect_uri" "Too many redirect_uris")
    else if not (List.for_all Uri.valid_redirect_uri cleaned)
    then
      Error
        (oauth_error
           "invalid_redirect_uri"
           "All redirect_uris must use https or loopback http without fragments" )
    else Ok cleaned

  let validate_dcr_grants grants_opt =
    let raw = Option.value ~default:dcr_grant_types grants_opt in
    if List.length raw > 8
    then
      Error
        (oauth_error
           "invalid_client_metadata"
           "Too many grant_types in registration" )
    else
      let grants =
        raw |> List.map String.trim |> List.sort_uniq String.compare
      in
      if
        List.mem "authorization_code" grants
        && List.for_all (fun g -> List.mem g dcr_grant_types) grants
      then Ok grants
      else
        Error (oauth_error "invalid_client_metadata" "Unsupported grant_types")

  let validate_dcr_responses responses_opt =
    let raw = Option.value ~default:["code"] responses_opt in
    if List.length raw > 8
    then
      Error
        (oauth_error
           "invalid_client_metadata"
           "Too many response_types in registration" )
    else
      let responses =
        raw |> List.map String.trim |> List.sort_uniq String.compare
      in
      if responses = ["code"]
      then Ok responses
      else
        Error
          (oauth_error
             "invalid_client_metadata"
             "Only response_type code is supported" )

  let validate_dcr_auth_method auth_opt =
    let method_ = Option.value ~default:"none" auth_opt |> String.trim in
    if List.mem method_ dcr_auth_methods
    then Ok method_
    else
      Error
        (oauth_error
           "invalid_client_metadata"
           "Unsupported token_endpoint_auth_method" )

  let validate_dcr_name ~fallback name_opt =
    let raw = Option.value ~default:"" name_opt |> String.trim in
    if raw = ""
    then Ok fallback
    else if valid_utf8_name ~max_len:100 raw
    then Ok raw
    else
      Error
        (oauth_error
           "invalid_client_metadata"
           "client_name must be valid UTF-8 up to 100 characters" )

  let validate_dcr_client_uri uri_opt =
    let raw = Option.value ~default:"" uri_opt |> String.trim in
    if Uri.valid_client_uri raw
    then Ok raw
    else Error (oauth_error "invalid_client_metadata" "Invalid client_uri")

  let public_dcr_metadata_hash
      ~client_name
      ~client_uri
      ~redirect_uris
      ~grant_types
      ~response_types =
    let canonical =
      Yojson.Safe.to_string
        (`Assoc
           [ ("client_name", `String client_name)
           ; ("client_uri", `String client_uri)
           ; ( "redirect_uris"
             , `List (List.map (fun s -> `String s) redirect_uris) )
           ; ("grant_types", `List (List.map (fun s -> `String s) grant_types))
           ; ( "response_types"
             , `List (List.map (fun s -> `String s) response_types) ) ] )
    in
    Crypto.sha256_hex canonical

  let registered_of_row
      ?client_secret
      ?client_secret_expires_at
      (row : Store.client_row) : registered_client =
    { client_id= row.client_id
    ; client_secret
    ; client_name= row.client_name
    ; client_uri= row.client_uri
    ; redirect_uris= row.redirect_uris
    ; grant_types= row.grant_types
    ; response_types= row.response_types
    ; token_endpoint_auth_method= row.token_endpoint_auth_method
    ; client_id_issued_at= row.created_at
    ; client_secret_expires_at }

  let resolve_cimd_client ?with_db ?with_tx provider ~client_id ~now =
    let cached =
      run_read ?with_db ?with_tx provider (fun db ->
          Store.find_client db ~client_id )
    in
    match cached with
    | Some row
      when row.kind = "cimd" && Option.value ~default:0 row.expires_at > now ->
        Ok row
    | _ -> (
        let allowed_test_origin = provider.config.cimd_allowed_test_origin () in
        match Cimd.resolve ?allowed_test_origin ~client_id () with
        | Error msg -> Error (oauth_error "invalid_client" msg)
        | Ok doc ->
            let cacheable = doc.cache_ttl_seconds > 0 in
            let expires_at =
              if cacheable then Some (now + doc.cache_ttl_seconds) else None
            in
            let row : Store.client_row =
              { client_id= doc.client_id
              ; kind= "cimd"
              ; client_name= doc.client_name
              ; client_uri= doc.client_uri
              ; redirect_uris= doc.redirect_uris
              ; grant_types= doc.grant_types
              ; response_types= doc.response_types
              ; token_endpoint_auth_method= "none"
              ; secret_hash= None
              ; metadata_hash= None
              ; created_at= now
              ; expires_at }
            in
            if cacheable
            then
              run_write ?with_tx provider (fun db ->
                  Store.upsert_client db ~now row )
            else if Option.is_some cached
            then
              run_write ?with_tx provider (fun db ->
                  Store.delete_cimd_client db ~client_id ) ;
            Ok row )

  let resolve_client ?with_db ?with_tx provider ~client_id ~now =
    let cid = String.trim client_id in
    if cid = ""
    then Error (oauth_error "invalid_request" "client_id is required")
    else if Uri.is_cimd_client_id cid
    then resolve_cimd_client ?with_db ?with_tx provider ~client_id:cid ~now
    else
      match
        run_read ?with_db ?with_tx provider (fun db ->
            Store.find_client db ~client_id:cid )
      with
      | Some row when row.kind = "dcr" -> Ok row
      | _ -> Error (oauth_error "invalid_client" "Unknown client_id")

  let parse_requested_scopes cfg raw =
    let tokens =
      String.split_on_char ' ' (String.trim raw)
      |> List.map String.trim
      |> List.filter (fun s -> s <> "")
      |> List.sort_uniq String.compare
    in
    let supported = effective_supported_scopes cfg in
    if List.for_all (fun s -> List.mem s supported) tokens
    then Ok (List.mem "offline_access" tokens)
    else Error (oauth_error "invalid_scope" "Requested scope is not supported")

  let consent_options_of_grants (cfg : config) grants =
    let defaults = cfg.available_grants () in
    List.map
      (fun grant ->
        let selected_by_default =
          List.assoc_opt grant defaults |> Option.value ~default:false
        in
        {grant; selected_by_default} )
      grants

  let prompt_of_pending cfg ~consent_id (pending : Store.pending_auth_row) :
      authorization_prompt =
    { consent_id
    ; client_id= pending.client_id
    ; client_name= pending.client_name
    ; client_origin= pending.client_origin
    ; redirect_uri= pending.redirect_uri
    ; offline_access= pending.offline_access
    ; available_grants= consent_options_of_grants cfg pending.available_grants
    }

  let validate_authorize_params ?origin cfg (req : prepare_authorization_request)
      =
    if String.trim req.response_type <> "code"
    then
      Error ("unsupported_response_type", "Only response_type=code is supported")
    else if String.trim req.code_challenge_method <> "S256"
    then Error ("invalid_request", "PKCE code_challenge_method must be S256")
    else if not (Crypto.valid_code_challenge (String.trim req.code_challenge))
    then Error ("invalid_request", "Valid PKCE code_challenge is required")
    else if not (matches_resource_of_cfg ?origin cfg req.resource)
    then
      Error ("invalid_target", "Resource indicator does not match this server")
    else
      match parse_requested_scopes cfg req.scope with
      | Error err -> Error (err.code, err.description)
      | Ok offline_access -> Ok offline_access

  let format_scope_string ~grants ~offline_access =
    let scopes =
      if offline_access then grants @ ["offline_access"] else grants
    in
    String.concat " " scopes

  let verify_client_auth
      (client : Store.client_row)
      ~(auth_method : string)
      ~(client_secret : string option) =
    match client.token_endpoint_auth_method with
    | "none" ->
        if auth_method = "none" && Option.is_none client_secret
        then Ok ()
        else
          Error
            (oauth_error
               "invalid_client"
               "Public client must not send client_secret" )
    | expected -> (
      match (auth_method = expected, client_secret, client.secret_hash) with
      | true, Some secret, Some expected_hash
        when Crypto.constant_time_equal (Crypto.sha256_hex secret) expected_hash
        ->
          Ok ()
      | _ -> Error (oauth_error "invalid_client" "Client authentication failed")
      )

  let issue_token_pair
      cfg
      db
      ~connection_id
      ~grants
      ~offline_access
      ~issue_refresh
      ~now : issued_token =
    let access_token = cfg.token_prefix ^ Crypto.random_hex 32 in
    Store.insert_access_token
      db
      ~connection_id
      ~token_hash:(Crypto.sha256_hex access_token)
      ~grants
      ~now
      ~expires_at:(now + cfg.access_token_ttl_seconds) ;
    let refresh_token =
      if issue_refresh
      then (
        let rt = cfg.refresh_token_prefix ^ Crypto.random_hex 32 in
        Store.insert_refresh_token
          db
          ~connection_id
          ~token_hash:(Crypto.sha256_hex rt)
          ~now
          ~expires_at:(now + cfg.refresh_token_ttl_seconds) ;
        Some rt )
      else None
    in
    { access_token
    ; token_type= "Bearer"
    ; expires_in= cfg.access_token_ttl_seconds
    ; refresh_token
    ; scope= format_scope_string ~grants ~offline_access }

  let code_binding_matches
      (code_row : Store.auth_code_row)
      ~(client : Store.client_row)
      ~(req : exchange_token_request) =
    let redirect_uri =
      Option.value ~default:"" req.redirect_uri |> String.trim
    in
    let verifier = Option.value ~default:"" req.code_verifier |> String.trim in
    if not (String.equal code_row.client_id client.client_id)
    then
      Error
        (oauth_error "invalid_grant" "Client mismatch for authorization code")
    else if not (String.equal code_row.redirect_uri redirect_uri)
    then Error (oauth_error "invalid_grant" "redirect_uri mismatch")
    else if
      not (Crypto.verify_pkce_s256 ~verifier ~challenge:code_row.code_challenge)
    then Error (oauth_error "invalid_grant" "PKCE verification failed")
    else Ok ()

  let check_code_exchange_state
      ?origin
      cfg
      (code_row : Store.auth_code_row)
      ~(req : exchange_token_request)
      ~now =
    let resource = Option.value ~default:"" req.resource |> String.trim in
    let current_resource = canonical_resource_of_cfg ?origin cfg in
    if code_row.expires_at <= now
    then Error (oauth_error "invalid_grant" "Authorization code expired")
    else if not (String.equal code_row.resource current_resource)
    then Error (oauth_error "invalid_target" "Resource indicator mismatch")
    else if resource <> "" && not (matches_resource_of_cfg ?origin cfg resource)
    then Error (oauth_error "invalid_target" "Resource indicator mismatch")
    else if not (cfg.validate_grants code_row.grants)
    then
      Error (oauth_error "invalid_grant" "Granted scopes are no longer valid")
    else if not (cfg.is_user_active ~user_id:code_row.owner_id)
    then Error (oauth_error "invalid_grant" "User account is not active")
    else Ok ()

  let handle_code_row
      ?origin
      cfg
      db
      ~code_hash
      ~client
      ~req
      ~now
      (row : Store.auth_code_row) =
    let@ () =
      match code_binding_matches row ~client ~req with
      | Ok () -> Ok ()
      | Error err -> Error (Token_error err)
    in
    if Option.is_some row.consumed_at
    then (
      Option.iter
        (fun connection_id ->
          Store.revoke_connection_by_id db ~connection_id ~now )
        row.connection_id ;
      Token_error
        (oauth_error "invalid_grant" "Authorization code has already been used")
      )
    else
      let@ () =
        match check_code_exchange_state ?origin cfg row ~req ~now with
        | Ok () -> Ok ()
        | Error err -> Error (Token_error err)
      in
      let effective_offline_access =
        row.offline_access && List.mem "refresh_token" client.grant_types
      in
      let connection_id =
        Store.create_connection
          db
          ~owner_id:row.owner_id
          ~client_id:row.client_id
          ~client_name:row.client_name
          ~resource:row.resource
          ~grants:row.grants
          ~offline_access:effective_offline_access
          ~scope_ids:row.scope_ids
          ~now
      in
      if not (Store.mark_auth_code_consumed db ~code_hash ~connection_id ~now)
      then (
        Store.revoke_connection_by_id db ~connection_id ~now ;
        Token_error
          (oauth_error
             "invalid_grant"
             "Authorization code has already been used" ) )
      else
        let issued =
          issue_token_pair
            cfg
            db
            ~connection_id
            ~grants:row.grants
            ~offline_access:effective_offline_access
            ~issue_refresh:effective_offline_access
            ~now
        in
        Issued issued

  let exchange_authorization_code
      ?with_tx
      ?origin
      provider
      ~(client : Store.client_row)
      ~(req : exchange_token_request)
      ~now =
    if not (List.mem "authorization_code" client.grant_types)
    then
      Token_error
        (oauth_error
           "unauthorized_client"
           "Client is not authorized for authorization_code grant" )
    else
      let code = Option.value ~default:"" req.code |> String.trim in
      if code = ""
      then Token_error (oauth_error "invalid_request" "code is required")
      else
        let code_hash = Crypto.sha256_hex code in
        run_write ?with_tx provider (fun db ->
            match Store.find_auth_code db ~code_hash with
            | None ->
                Token_error
                  (oauth_error "invalid_grant" "Invalid authorization code")
            | Some row ->
                handle_code_row
                  ?origin
                  provider.config
                  db
                  ~code_hash
                  ~client
                  ~req
                  ~now
                  row )

  let validate_refresh_scope cfg ~granted ~offline_access scope_opt =
    match Option.map String.trim scope_opt with
    | None
     |Some "" ->
        if cfg.validate_grants granted
        then Ok (granted, offline_access)
        else
          Error
            (oauth_error "invalid_scope" "Granted scopes are no longer valid")
    | Some raw ->
        let allowed =
          if offline_access then granted @ ["offline_access"] else granted
        in
        let requested =
          String.split_on_char ' ' raw
          |> List.map String.trim
          |> List.filter (fun s -> s <> "")
          |> List.sort_uniq String.compare
        in
        if not (List.for_all (fun s -> List.mem s allowed) requested)
        then
          Error
            (oauth_error
               "invalid_scope"
               "Requested scope exceeds granted permissions" )
        else
          let effective_grants =
            List.filter (fun g -> List.mem g requested) granted
          in
          if effective_grants = [] || not (cfg.validate_grants effective_grants)
          then
            Error
              (oauth_error
                 "invalid_scope"
                 "At least one valid access grant scope is required" )
          else
            let effective_offline =
              offline_access && List.mem "offline_access" requested
            in
            Ok (effective_grants, effective_offline)

  let check_refresh_state
      ?origin
      cfg
      (row : Store.refresh_token_lookup)
      ~(req : exchange_token_request)
      ~now =
    let resource = Option.value ~default:"" req.resource |> String.trim in
    let current_resource = canonical_resource_of_cfg ?origin cfg in
    if
      Option.is_some row.token_revoked_at
      || Option.is_some row.connection_revoked_at
    then Error (oauth_error "invalid_grant" "Connection has been revoked")
    else if not row.offline_access
    then
      Error
        (oauth_error
           "invalid_grant"
           "Offline access is not enabled for this connection" )
    else if row.token_expires_at <= now
    then Error (oauth_error "invalid_grant" "Refresh token expired")
    else if not (String.equal row.resource current_resource)
    then Error (oauth_error "invalid_target" "Resource indicator mismatch")
    else if resource <> "" && not (matches_resource_of_cfg ?origin cfg resource)
    then Error (oauth_error "invalid_target" "Resource indicator mismatch")
    else if not (cfg.is_user_active ~user_id:row.owner_id)
    then Error (oauth_error "invalid_grant" "User account is not active")
    else
      validate_refresh_scope
        cfg
        ~granted:row.grants
        ~offline_access:row.offline_access
        req.scope

  let handle_refresh_row
      ?origin
      cfg
      db
      ~(client : Store.client_row)
      ~req
      ~now
      (row : Store.refresh_token_lookup) =
    if not (String.equal row.client_id client.client_id)
    then
      Token_error
        (oauth_error "invalid_grant" "Client mismatch for refresh token")
    else if Option.is_some row.rotated_at
    then (
      Store.revoke_connection_by_id db ~connection_id:row.connection_id ~now ;
      Token_error (oauth_error "invalid_grant" "Refresh token reuse detected") )
    else
      let@ grants, offline_access =
        match check_refresh_state ?origin cfg row ~req ~now with
        | Ok pair -> Ok pair
        | Error err -> Error (Token_error err)
      in
      if not (Store.mark_refresh_token_rotated db ~token_id:row.token_id ~now)
      then (
        Store.revoke_connection_by_id db ~connection_id:row.connection_id ~now ;
        Token_error (oauth_error "invalid_grant" "Refresh token reuse detected")
        )
      else (
        Store.touch_connection db ~connection_id:row.connection_id ~now ;
        let issued =
          issue_token_pair
            cfg
            db
            ~connection_id:row.connection_id
            ~grants
            ~offline_access
            ~issue_refresh:true
            ~now
        in
        Issued issued )

  let exchange_refresh_token
      ?with_tx
      ?origin
      provider
      ~(client : Store.client_row)
      ~(req : exchange_token_request)
      ~now =
    if not (List.mem "refresh_token" client.grant_types)
    then
      Token_error
        (oauth_error
           "unauthorized_client"
           "Client is not authorized for refresh_token grant" )
    else
      let token = Option.value ~default:"" req.refresh_token |> String.trim in
      if token = ""
      then
        Token_error (oauth_error "invalid_request" "refresh_token is required")
      else
        let token_hash = Crypto.sha256_hex token in
        run_write ?with_tx provider (fun db ->
            match Store.find_refresh_token db ~token_hash with
            | None ->
                Token_error
                  (oauth_error "invalid_grant" "Invalid refresh token")
            | Some row ->
                handle_refresh_row
                  ?origin
                  provider.config
                  db
                  ~client
                  ~req
                  ~now
                  row )

  let approve_pending_authorization
      cfg
      db
      ~consent_id
      ~consent_hash
      ~(pending : Store.pending_auth_row)
      ~(req : decide_authorization_request)
      ~now =
    let selected =
      req.grants
      |> List.map String.trim
      |> List.filter (fun g -> g <> "")
      |> List.sort_uniq String.compare
    in
    match cfg.normalize_scope_ids ~user_id:req.user_id req.scope_ids with
    | Error reason ->
        Invalid_selection
          {prompt= prompt_of_pending cfg ~consent_id pending; reason}
    | Ok scope_ids ->
        if
          selected = []
          || (not
                (List.for_all
                   (fun g -> List.mem g pending.available_grants)
                   selected ) )
          || not (cfg.validate_grants selected)
        then
          Invalid_selection
            { prompt= prompt_of_pending cfg ~consent_id pending
            ; reason= "Invalid grant selection" }
        else if
          not
            (Store.consume_pending_auth
               db
               ~consent_hash
               ~owner_id:req.user_id
               ~session_id:req.session_id
               ~now )
        then Expired
        else
          let code = cfg.auth_code_prefix ^ Crypto.random_hex 32 in
          Store.insert_auth_code
            db
            ~now
            { code_hash= Crypto.sha256_hex code
            ; owner_id= req.user_id
            ; client_id= pending.client_id
            ; client_name= pending.client_name
            ; redirect_uri= pending.redirect_uri
            ; code_challenge= pending.code_challenge
            ; resource= pending.resource
            ; grants= selected
            ; offline_access= pending.offline_access
            ; issue_refresh_token= pending.issue_refresh_token
            ; expires_at= now + cfg.code_ttl_seconds
            ; consumed_at= None
            ; connection_id= None
            ; scope_ids } ;
          let redirect_url =
            Uri.append_query_params
              pending.redirect_uri
              [("code", code); ("state", pending.state)]
          in
          Redirect redirect_url

  let connection_of_row (row : Store.connection_row) : connection =
    { id= row.id
    ; user_id= row.owner_id
    ; client_id= row.client_id
    ; client_name= row.client_name
    ; resource= row.resource
    ; grants= row.grants
    ; offline_access= row.offline_access
    ; created_at= row.created_at
    ; last_used_at= row.last_used_at
    ; revoked_at= row.revoked_at
    ; scope_ids= row.scope_ids }

  let use_due ~last_used_at ~now =
    Option.value ~default:0 last_used_at <= now - 60

  let record_connection_use ?with_tx provider ~connection_id ~now =
    try
      match provider.config.on_connection_use with
      | Some hook -> hook ~connection_id ~now
      | None ->
          run_write ?with_tx provider (fun db ->
              Store.record_connection_use_best_effort db ~connection_id ~now )
    with
    | Eio.Cancel.Cancelled _ as exn -> raise exn
    | _ -> ()

  let json_string_opt pairs key =
    match List.assoc_opt key pairs with
    | Some (`String s) -> Ok (Some s)
    | Some `Null
     |None ->
        Ok None
    | Some _ -> Error ("Field " ^ key ^ " must be a string")

  let json_string_list_opt pairs key =
    match List.assoc_opt key pairs with
    | None
     |Some `Null ->
        Ok None
    | Some (`List items) ->
        let rec loop acc = function
          | [] -> Ok (Some (List.rev acc))
          | `String s :: rest -> loop (s :: acc) rest
          | _ -> Error ("Field " ^ key ^ " must contain only strings")
        in
        loop [] items
    | Some _ -> Error ("Field " ^ key ^ " must be an array of strings")

  let form_param_opt params name =
    match List.assoc_opt name params with
    | Some s when String.trim s <> "" -> Some (String.trim s)
    | _ -> None

  let parse_register_client_json_internal body :
      (register_client_request, oauth_error) result =
    if String.length body > max_dcr_metadata_bytes
    then
      Error
        (oauth_error "invalid_client_metadata" "Registration payload too large")
    else
      match Yojson.Safe.from_string body with
      | `Assoc pairs -> (
        match
          ( json_string_opt pairs "client_name"
          , json_string_list_opt pairs "redirect_uris"
          , json_string_list_opt pairs "grant_types"
          , json_string_list_opt pairs "response_types"
          , json_string_opt pairs "token_endpoint_auth_method"
          , json_string_opt pairs "client_uri" )
        with
        | ( Ok client_name
          , Ok (Some redirect_uris)
          , Ok grant_types
          , Ok response_types
          , Ok token_endpoint_auth_method
          , Ok client_uri ) ->
            Ok
              { client_name
              ; redirect_uris
              ; grant_types
              ; response_types
              ; token_endpoint_auth_method
              ; client_uri }
        | Ok _, Ok None, Ok _, Ok _, Ok _, Ok _ ->
            Error
              (oauth_error "invalid_redirect_uri" "redirect_uris is required")
        | Error msg, _, _, _, _, _
         |_, Error msg, _, _, _, _
         |_, _, Error msg, _, _, _
         |_, _, _, Error msg, _, _
         |_, _, _, _, Error msg, _
         |_, _, _, _, _, Error msg ->
            Error (oauth_error "invalid_client_metadata" msg) )
      | _ ->
          Error
            (oauth_error
               "invalid_client_metadata"
               "Request body must be a JSON object" )
      | exception _ ->
          Error (oauth_error "invalid_client_metadata" "Invalid JSON body")

  let register_client_unchecked
      ?with_tx
      provider
      ~now
      (req : register_client_request) : register_client_result =
    let cfg = provider.config in
    let@ () =
      match validate_dcr_size req with
      | Ok () -> Ok ()
      | Error err -> Error (Invalid err)
    in
    let@ redirect_uris =
      match validate_dcr_redirect_uris req.redirect_uris with
      | Ok v -> Ok v
      | Error err -> Error (Invalid err)
    in
    let@ grant_types =
      match validate_dcr_grants req.grant_types with
      | Ok v -> Ok v
      | Error err -> Error (Invalid err)
    in
    let@ response_types =
      match validate_dcr_responses req.response_types with
      | Ok v -> Ok v
      | Error err -> Error (Invalid err)
    in
    let@ token_endpoint_auth_method =
      match validate_dcr_auth_method req.token_endpoint_auth_method with
      | Ok v -> Ok v
      | Error err -> Error (Invalid err)
    in
    let@ client_uri =
      match validate_dcr_client_uri req.client_uri with
      | Ok v -> Ok v
      | Error err -> Error (Invalid err)
    in
    let fallback_name =
      Oauth_provider_uri.host_of_uri (List.hd redirect_uris)
    in
    let@ client_name =
      match validate_dcr_name ~fallback:fallback_name req.client_name with
      | Ok v -> Ok v
      | Error err -> Error (Invalid err)
    in
    if token_endpoint_auth_method = "none"
    then
      let metadata_hash =
        public_dcr_metadata_hash
          ~client_name
          ~client_uri
          ~redirect_uris
          ~grant_types
          ~response_types
      in
      let row =
        run_write ?with_tx provider (fun db ->
            match
              Oauth_provider_store.find_dcr_by_metadata_hash db ~metadata_hash
            with
            | Some existing -> existing
            | None ->
                let fresh : Oauth_provider_store.client_row =
                  { client_id=
                      cfg.client_id_prefix ^ Oauth_provider_crypto.random_hex 16
                  ; kind= "dcr"
                  ; client_name
                  ; client_uri
                  ; redirect_uris
                  ; grant_types
                  ; response_types
                  ; token_endpoint_auth_method
                  ; secret_hash= None
                  ; metadata_hash= Some metadata_hash
                  ; created_at= now
                  ; expires_at= None }
                in
                Oauth_provider_store.upsert_client db ~now fresh ;
                fresh )
      in
      Registered (registered_of_row row)
    else
      let client_id =
        cfg.client_id_prefix ^ Oauth_provider_crypto.random_hex 16
      in
      let secret =
        cfg.client_secret_prefix ^ Oauth_provider_crypto.random_hex 32
      in
      let row : Oauth_provider_store.client_row =
        { client_id
        ; kind= "dcr"
        ; client_name
        ; client_uri
        ; redirect_uris
        ; grant_types
        ; response_types
        ; token_endpoint_auth_method
        ; secret_hash= Some (Oauth_provider_crypto.sha256_hex secret)
        ; metadata_hash= None
        ; created_at= now
        ; expires_at= None }
      in
      run_write ?with_tx provider (fun db ->
          Oauth_provider_store.upsert_client db ~now row ) ;
      Registered
        (registered_of_row
           ~client_secret:secret
           ~client_secret_expires_at:0
           row )
end

let default_with_db : db_runner = {run= Db.with_well_db}

let default_with_tx (with_db : db_runner) : db_runner =
  let eio_mu = Eio.Mutex.create () in
  let sys_mu = Mutex.create () in
  { run=
      (fun f ->
        protect_cooperative eio_mu sys_mu (fun () ->
            with_db.run (fun db -> Oauth_provider_store.with_tx db f) ) ) }

let make_config
    ~public_base_url
    ?(resource_path = "")
    ?(resource_name = "")
    ?(token_prefix = "woa_")
    ?(refresh_token_prefix = "wor_")
    ?(auth_code_prefix = "wac_")
    ?(client_id_prefix = "wcl_")
    ?(client_secret_prefix = "wcs_")
    ?(supported_scopes = ["read"; "offline_access"])
    ?available_grants
    ?validate_grants
    ?(normalize_scope_ids = default_normalize_scope_ids)
    ~is_user_active
    ?(now_s = fun () -> int_of_float (Unix.gettimeofday ()))
    ?(with_db = default_with_db)
    ?with_tx
    ?(pending_ttl_seconds = 600)
    ?(code_ttl_seconds = 120)
    ?(access_token_ttl_seconds = 3600)
    ?(refresh_token_ttl_seconds = 30 * 86400)
    ?(dcr_rate_limit_per_minute = 60)
    ?(cimd_allowed_test_origin = fun () -> None)
    ?on_connection_use
    ?(authorization_endpoint_path = "/oauth/authorize")
    ?(token_endpoint_path = "/oauth/token")
    ?(registration_endpoint_path = "/oauth/register")
    ?protected_resource_metadata_path
    () : config =
  let available_grants =
    Option.value
      ~default:(fun () -> default_grants_of_scopes supported_scopes)
      available_grants
  in
  let validate_grants =
    Option.value
      ~default:(default_validate_grants supported_scopes)
      validate_grants
  in
  let with_tx = Option.value ~default:(default_with_tx with_db) with_tx in
  let protected_resource_metadata_path =
    Option.value
      ~default:(default_protected_resource_metadata_path ~resource_path)
      protected_resource_metadata_path
  in
  { public_base_url
  ; resource_path
  ; resource_name
  ; token_prefix
  ; refresh_token_prefix
  ; auth_code_prefix
  ; client_id_prefix
  ; client_secret_prefix
  ; supported_scopes
  ; available_grants
  ; validate_grants
  ; normalize_scope_ids
  ; is_user_active
  ; now_s
  ; with_db
  ; with_tx
  ; pending_ttl_seconds
  ; code_ttl_seconds
  ; access_token_ttl_seconds
  ; refresh_token_ttl_seconds
  ; dcr_rate_limit_per_minute
  ; cimd_allowed_test_origin
  ; on_connection_use
  ; authorization_endpoint_path
  ; token_endpoint_path
  ; registration_endpoint_path
  ; protected_resource_metadata_path }

let create (config : config) : t =
  { config
  ; schema_ready= Atomic.make false
  ; schema_eio_mu= Eio.Mutex.create ()
  ; schema_sys_mu= Mutex.create ()
  ; dcr_rate_mu= Mutex.create ()
  ; dcr_rate_table= Hashtbl.create 64
  ; dcr_rate_ops= ref 0 }

let config (provider : t) = provider.config

let ensure_schema ?with_tx provider = ensure_schema_internal ?with_tx provider

let canonical_resource ?origin provider =
  canonical_resource_of_cfg ?origin provider.config

let matches_resource ?origin provider raw =
  matches_resource_of_cfg ?origin provider.config raw

let register_client
    ?with_tx
    ?(client_ip = "direct")
    provider
    (req : register_client_request) : register_client_result =
  let now = provider.config.now_s () in
  if not (dcr_rate_allowed provider ~client_ip ~now)
  then
    Rate_limited
      (oauth_error "invalid_request" "Too many registration requests")
  else register_client_unchecked ?with_tx provider ~now req

let register_client_json ?with_tx ?(client_ip = "direct") provider raw_body :
    register_client_result =
  let now = provider.config.now_s () in
  if not (dcr_rate_allowed provider ~client_ip ~now)
  then
    Rate_limited
      (oauth_error "invalid_request" "Too many registration requests")
  else
    match parse_register_client_json_internal raw_body with
    | Error err -> Invalid err
    | Ok req -> register_client_unchecked ?with_tx provider ~now req

let prepare_authorization
    ?with_db
    ?with_tx
    ?origin
    provider
    (req : prepare_authorization_request) : prepare_authorization_result =
  let cfg = provider.config in
  let client_id = String.trim req.client_id in
  let redirect_uri = String.trim req.redirect_uri in
  let@ () =
    if client_id <> "" && redirect_uri <> ""
    then Ok ()
    else
      Error
        (Invalid_request
           (oauth_error
              "invalid_request"
              "client_id and redirect_uri are required" ) )
  in
  let@ () =
    if cfg.is_user_active ~user_id:req.user_id
    then Ok ()
    else
      Error
        (Not_allowed (oauth_error "access_denied" "User account is not active"))
  in
  let now = cfg.now_s () in
  let@ client =
    match resolve_client ?with_db ?with_tx provider ~client_id ~now with
    | Ok client -> Ok client
    | Error err -> Error (Invalid_request err)
  in
  let@ () =
    if
      Oauth_provider_uri.valid_redirect_uri redirect_uri
      && Oauth_provider_uri.redirect_uri_matches
           ~registered:client.redirect_uris
           ~requested:redirect_uri
    then Ok ()
    else
      Error
        (Invalid_request
           (oauth_error
              "invalid_redirect_uri"
              "redirect_uri is not registered for this client" ) )
  in
  let@ requested_offline_access =
    match validate_authorize_params ?origin cfg req with
    | Ok offline_access -> Ok offline_access
    | Error (code, description) ->
        Error
          (Redirect_error {redirect_uri; state= req.state; code; description})
  in
  let consent_id = Oauth_provider_crypto.random_hex 32 in
  let available_grants = List.map fst (cfg.available_grants ()) in
  let offline_access =
    requested_offline_access && List.mem "refresh_token" client.grant_types
  in
  let issue_refresh_token = offline_access in
  let pending : Oauth_provider_store.pending_auth_row =
    { consent_hash= Oauth_provider_crypto.sha256_hex consent_id
    ; owner_id= req.user_id
    ; session_id= req.session_id
    ; client_id= client.client_id
    ; client_name= client.client_name
    ; client_origin= Oauth_provider_uri.origin_of_uri redirect_uri
    ; redirect_uri
    ; code_challenge= String.trim req.code_challenge
    ; state= req.state
    ; resource= canonical_resource_of_cfg ?origin cfg
    ; available_grants
    ; offline_access
    ; issue_refresh_token
    ; expires_at= now + cfg.pending_ttl_seconds
    ; consumed_at= None }
  in
  run_write ?with_tx provider (fun db ->
      Oauth_provider_store.insert_pending_auth db ~now pending ) ;
  Prompt (prompt_of_pending cfg ~consent_id pending)

let decide_authorization ?with_tx provider (req : decide_authorization_request)
    : decide_authorization_result =
  let cfg = provider.config in
  if not (cfg.is_user_active ~user_id:req.user_id)
  then Forbidden
  else
    let consent_id = String.trim req.consent_id in
    if consent_id = ""
    then Expired
    else
      let now = cfg.now_s () in
      let consent_hash = Oauth_provider_crypto.sha256_hex consent_id in
      run_write ?with_tx provider (fun db ->
          match Oauth_provider_store.find_pending_auth db ~consent_hash with
          | None -> Expired
          | Some pending
            when pending.owner_id <> req.user_id
                 || (not (String.equal pending.session_id req.session_id))
                 || Option.is_some pending.consumed_at
                 || pending.expires_at <= now ->
              Expired
          | Some pending when not req.approve ->
              if
                Oauth_provider_store.consume_pending_auth
                  db
                  ~consent_hash
                  ~owner_id:req.user_id
                  ~session_id:req.session_id
                  ~now
              then
                let redirect_url =
                  Oauth_provider_uri.append_query_params
                    pending.redirect_uri
                    [ ("error", "access_denied")
                    ; ("error_description", "User denied access")
                    ; ("state", pending.state) ]
                in
                Redirect redirect_url
              else Expired
          | Some pending ->
              approve_pending_authorization
                cfg
                db
                ~consent_id
                ~consent_hash
                ~pending
                ~req
                ~now )

let exchange_token
    ?with_db
    ?with_tx
    ?origin
    provider
    (req : exchange_token_request) : exchange_token_result =
  let now = provider.config.now_s () in
  let client_id = String.trim req.client_id in
  match resolve_client ?with_db ?with_tx provider ~client_id ~now with
  | Error err -> Unauthorized_client err
  | Ok client -> (
    match
      verify_client_auth
        client
        ~auth_method:(String.trim req.auth_method)
        ~client_secret:req.client_secret
    with
    | Error err -> Unauthorized_client err
    | Ok () -> (
      match String.trim req.grant_type with
      | "authorization_code" ->
          exchange_authorization_code
            ?with_tx
            ?origin
            provider
            ~client
            ~req
            ~now
      | "refresh_token" ->
          exchange_refresh_token ?with_tx ?origin provider ~client ~req ~now
      | _ ->
          Token_error
            (oauth_error "unsupported_grant_type" "Unsupported grant_type") ) )

let verify_access_token ?with_db ?with_tx ?origin provider secret :
    verified_token option =
  let cfg = provider.config in
  if
    cfg.token_prefix <> ""
    && not (String.starts_with ~prefix:cfg.token_prefix secret)
  then None
  else
    let now = cfg.now_s () in
    let resource = canonical_resource_of_cfg ?origin cfg in
    let found =
      run_read ?with_db ?with_tx provider (fun db ->
          Oauth_provider_store.find_valid_access_token
            db
            ~token_hash:(Oauth_provider_crypto.sha256_hex secret)
            ~resource
            ~now )
    in
    match found with
    | Some row
      when cfg.validate_grants row.grants
           && cfg.is_user_active ~user_id:row.owner_id ->
        if use_due ~last_used_at:row.last_used_at ~now
        then
          record_connection_use
            ?with_tx
            provider
            ~connection_id:row.connection_id
            ~now ;
        Some
          { user_id= row.owner_id
          ; connection_id= row.connection_id
          ; client_id= row.client_id
          ; client_name= row.client_name
          ; grants= row.grants
          ; scope_ids= row.scope_ids }
    | _ -> None

let list_connections ?with_db ?with_tx provider ~user_id : connection list =
  let rows =
    run_read ?with_db ?with_tx provider (fun db ->
        Oauth_provider_store.list_connections db ~owner_id:user_id )
  in
  List.map connection_of_row rows

let revoke_connection ?with_tx provider ~user_id ~connection_id =
  let now = provider.config.now_s () in
  run_write ?with_tx provider (fun db ->
      Oauth_provider_store.revoke_connection_for_owner
        db
        ~connection_id
        ~owner_id:user_id
        ~now )

let revoke_user_connections ?with_tx provider ~user_id =
  let now = provider.config.now_s () in
  run_write ?with_tx provider (fun db ->
      Oauth_provider_store.revoke_user_connections db ~owner_id:user_id ~now )

let reset_all ?with_tx ?(keep_user_ids = []) provider =
  let runner = Option.value ~default:provider.config.with_tx with_tx in
  runner.run (fun db ->
      Oauth_provider_store.clear_for_reset db ~keep_owner_ids:keep_user_ids ) ;
  Mutex.protect provider.dcr_rate_mu (fun () ->
      Hashtbl.clear provider.dcr_rate_table ;
      provider.dcr_rate_ops := 0 )

let protected_resource_metadata ?origin provider : Yojson.Safe.t =
  let cfg = provider.config in
  let resolved_origin = resolve_origin ?origin cfg in
  let resource =
    Uri.canonical_resource
      ~origin:resolved_origin
      ~resource_path:cfg.resource_path
  in
  let scopes = effective_supported_scopes cfg in
  let base =
    [ ("resource", `String resource)
    ; ("authorization_servers", `List [`String resolved_origin])
    ; ("scopes_supported", `List (List.map (fun s -> `String s) scopes))
    ; ("bearer_methods_supported", `List [`String "header"]) ]
  in
  let fields =
    if String.trim cfg.resource_name = ""
    then base
    else base @ [("resource_name", `String cfg.resource_name)]
  in
  `Assoc fields

let authorization_server_metadata ?origin provider : Yojson.Safe.t =
  let cfg = provider.config in
  let resolved_origin = resolve_origin ?origin cfg in
  let scopes = effective_supported_scopes cfg in
  `Assoc
    [ ("issuer", `String resolved_origin)
    ; ( "authorization_endpoint"
      , `String (resolved_origin ^ cfg.authorization_endpoint_path) )
    ; ("token_endpoint", `String (resolved_origin ^ cfg.token_endpoint_path))
    ; ( "registration_endpoint"
      , `String (resolved_origin ^ cfg.registration_endpoint_path) )
    ; ("response_types_supported", `List [`String "code"])
    ; ("response_modes_supported", `List [`String "query"])
    ; ( "grant_types_supported"
      , `List [`String "authorization_code"; `String "refresh_token"] )
    ; ( "token_endpoint_auth_methods_supported"
      , `List
          [ `String "none"
          ; `String "client_secret_post"
          ; `String "client_secret_basic" ] )
    ; ("code_challenge_methods_supported", `List [`String "S256"])
    ; ("scopes_supported", `List (List.map (fun s -> `String s) scopes))
    ; ("client_id_metadata_document_supported", `Bool true) ]

let www_authenticate_header ?origin ?scope ~has_auth_header provider =
  let cfg = provider.config in
  let resolved_origin = resolve_origin ?origin cfg in
  let metadata_url =
    if resolved_origin = ""
    then cfg.protected_resource_metadata_path
    else resolved_origin ^ cfg.protected_resource_metadata_path
  in
  let effective_scope =
    match scope with
    | Some s when String.trim s <> "" -> Some (String.trim s)
    | _ ->
        List.find_opt
          (fun s -> not (String.equal s "offline_access"))
          cfg.supported_scopes
  in
  let params =
    (if has_auth_header then [Printf.sprintf {|error="invalid_token"|}] else [])
    @ [Printf.sprintf {|resource_metadata="%s"|} metadata_url]
    @
    match effective_scope with
    | Some s -> [Printf.sprintf {|scope="%s"|} s]
    | None -> []
  in
  "Bearer " ^ String.concat ", " params

let s256_challenge = Oauth_provider_crypto.s256_challenge

let verify_pkce_s256 = Oauth_provider_crypto.verify_pkce_s256

let valid_redirect_uri = Oauth_provider_uri.valid_redirect_uri

let valid_client_uri = Oauth_provider_uri.valid_client_uri

let redirect_uri_matches = Oauth_provider_uri.redirect_uri_matches

let is_cimd_client_id = Oauth_provider_uri.is_cimd_client_id

let valid_cimd_url ?allowed_test_origin raw =
  Option.is_some (Oauth_provider_uri.parse_cimd_url ?allowed_test_origin raw)

let ip_is_public = Oauth_provider_cimd.ip_is_public

let append_query_params = Oauth_provider_uri.append_query_params

let oauth_error_to_yojson (err : oauth_error) : Yojson.Safe.t =
  `Assoc
    [("error", `String err.code); ("error_description", `String err.description)]

let registered_client_to_yojson (c : registered_client) : Yojson.Safe.t =
  let base =
    [ ("client_id", `String c.client_id)
    ; ("client_name", `String c.client_name)
    ; ("redirect_uris", `List (List.map (fun s -> `String s) c.redirect_uris))
    ; ("grant_types", `List (List.map (fun s -> `String s) c.grant_types))
    ; ("response_types", `List (List.map (fun s -> `String s) c.response_types))
    ; ("token_endpoint_auth_method", `String c.token_endpoint_auth_method)
    ; ("client_id_issued_at", `Int c.client_id_issued_at) ]
  in
  let with_uri =
    if c.client_uri <> ""
    then base @ [("client_uri", `String c.client_uri)]
    else base
  in
  let with_secret =
    match c.client_secret with
    | Some secret -> with_uri @ [("client_secret", `String secret)]
    | None -> with_uri
  in
  let with_exp =
    match c.client_secret_expires_at with
    | Some exp -> with_secret @ [("client_secret_expires_at", `Int exp)]
    | None -> with_secret
  in
  `Assoc with_exp

let issued_token_to_yojson (issued : issued_token) : Yojson.Safe.t =
  let base =
    [ ("access_token", `String issued.access_token)
    ; ("token_type", `String issued.token_type)
    ; ("expires_in", `Int issued.expires_in)
    ; ("scope", `String issued.scope) ]
  in
  let fields =
    match issued.refresh_token with
    | Some rt -> base @ [("refresh_token", `String rt)]
    | None -> base
  in
  `Assoc fields

let parse_register_client_json = parse_register_client_json_internal

let parse_basic_auth_header = function
  | None -> Ok None
  | Some raw -> (
      let trimmed = String.trim raw in
      let lower = String.lowercase_ascii trimmed in
      if not (String.starts_with ~prefix:"basic " lower)
      then Ok None
      else
        let encoded =
          String.trim (String.sub trimmed 6 (String.length trimmed - 6))
        in
        match Base64.decode encoded with
        | Error _ -> Error "Malformed Basic Authorization header"
        | Ok decoded -> (
          match String.index_opt decoded ':' with
          | None -> Error "Malformed Basic Authorization credentials"
          | Some idx ->
              let id = Url.decode (String.sub decoded 0 idx) in
              let secret =
                Url.decode
                  (String.sub
                     decoded
                     (idx + 1)
                     (String.length decoded - idx - 1) )
              in
              Ok (Some (id, secret)) ) )

let resolve_token_client_auth ~authorization_header ~form_params =
  match parse_basic_auth_header authorization_header with
  | Error msg -> Error (oauth_error "invalid_request" msg)
  | Ok (Some (basic_id, basic_secret)) -> (
    match
      ( form_param_opt form_params "client_id"
      , form_param_opt form_params "client_secret" )
    with
    | _, Some _ ->
        Error
          (oauth_error
             "invalid_request"
             "Multiple client authentication methods provided" )
    | Some body_id, None when not (String.equal body_id basic_id) ->
        Error
          (oauth_error "invalid_request" "client_id mismatch with Basic header")
    | _, None -> Ok (basic_id, Some basic_secret, "client_secret_basic") )
  | Ok None -> (
    match
      ( form_param_opt form_params "client_id"
      , form_param_opt form_params "client_secret" )
    with
    | None, _ -> Error (oauth_error "invalid_request" "client_id is required")
    | Some id, Some secret -> Ok (id, Some secret, "client_secret_post")
    | Some id, None -> Ok (id, None, "none") )
