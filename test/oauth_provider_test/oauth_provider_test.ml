module OAuth = Well_auth.OAuthProvider

let pass = ref 0

let fail = ref 0

let check name cond =
  if cond
  then incr pass
  else (
    incr fail ;
    Printf.eprintf "FAIL: %s\n%!" name )

let make_mem_db () =
  let db = Sqlite3.db_open ":memory:" in
  let runner : OAuth.db_runner = {run= (fun f -> f db)} in
  (db, runner)

let make_test_provider
    ?(clock = ref 1_700_000_000)
    ?(active_users = ref [1; 2])
    ?(dcr_rate_limit_per_minute = 60)
    ?(cimd_allowed_test_origin = fun () -> None)
    ?(db_opt = None)
    () =
  let db, with_db =
    match db_opt with
    | Some pair -> pair
    | None -> make_mem_db ()
  in
  let cfg =
    OAuth.make_config
      ~public_base_url:(fun () -> "https://app.example.com/")
      ~resource_path:"/mcp"
      ~resource_name:"Test MCP"
      ~token_prefix:"dgoa_"
      ~refresh_token_prefix:"dgor_"
      ~auth_code_prefix:"dgac_"
      ~client_id_prefix:"dgcl_"
      ~client_secret_prefix:"dgcs_"
      ~supported_scopes:["mcp:read"; "mcp:write"; "offline_access"]
      ~available_grants:(fun () -> [("mcp:read", true); ("mcp:write", false)])
      ~validate_grants:(fun grants ->
        grants <> []
        && List.for_all (fun g -> g = "mcp:read" || g = "mcp:write") grants )
      ~normalize_scope_ids:(fun ~user_id:_ -> function
        | None -> Ok None
        | Some [] -> Error "At least one area is required"
        | Some ids ->
            let cleaned = List.map String.trim ids in
            if List.exists (fun s -> s = "" || s = "forbidden") cleaned
            then Error "Invalid area id"
            else Ok (Some (List.sort_uniq String.compare cleaned)) )
      ~is_user_active:(fun ~user_id -> List.mem user_id !active_users)
      ~now_s:(fun () -> !clock)
      ~with_db
      ~dcr_rate_limit_per_minute
      ~cimd_allowed_test_origin
      ()
  in
  (db, with_db, OAuth.create cfg)

let extract_query_param url key =
  match String.index_opt url '?' with
  | None -> None
  | Some idx ->
      let qs = String.sub url (idx + 1) (String.length url - idx - 1) in
      String.split_on_char '&' qs
      |> List.find_map (fun pair ->
          match String.index_opt pair '=' with
          | None -> None
          | Some eq ->
              let k = Well.url_decode (String.sub pair 0 eq) in
              let v =
                Well.url_decode
                  (String.sub pair (eq + 1) (String.length pair - eq - 1))
              in
              if k = key then Some v else None )

let register_public_client provider ~redirect_uri ?(client_ip = "10.0.0.1") () =
  match
    OAuth.register_client
      ~client_ip
      provider
      { client_name= Some "Test Client"
      ; redirect_uris= [redirect_uri]
      ; grant_types= None
      ; response_types= None
      ; token_endpoint_auth_method= Some "none"
      ; client_uri= Some "https://client.example.com" }
  with
  | OAuth.Registered client -> client
  | _ -> failwith "expected registered public client"

let complete_auth_code_flow
    provider
    ~client_id
    ?(client_secret = None)
    ?(auth_method = "none")
    ~redirect_uri
    ~user_id
    ~session_id
    ~verifier
    ~grants
    ~scope_ids
    ?(scope = "mcp:read offline_access")
    ?(resource = "https://app.example.com/mcp")
    () =
  let challenge = OAuth.s256_challenge verifier in
  let prompt =
    match
      OAuth.prepare_authorization
        provider
        { user_id
        ; session_id
        ; client_id
        ; redirect_uri
        ; response_type= "code"
        ; scope
        ; state= "state-xyz"
        ; code_challenge= challenge
        ; code_challenge_method= "S256"
        ; resource }
    with
    | OAuth.Prompt p -> p
    | _ -> failwith "expected authorization prompt"
  in
  let redirect_url =
    match
      OAuth.decide_authorization
        provider
        { user_id
        ; session_id
        ; consent_id= prompt.consent_id
        ; approve= true
        ; grants
        ; scope_ids }
    with
    | OAuth.Redirect url -> url
    | _ -> failwith "expected redirect url"
  in
  let code =
    match extract_query_param redirect_url "code" with
    | Some c -> c
    | None -> failwith "expected code in redirect url"
  in
  let issued =
    match
      OAuth.exchange_token
        provider
        { grant_type= "authorization_code"
        ; client_id
        ; client_secret
        ; auth_method
        ; code= Some code
        ; redirect_uri= Some redirect_uri
        ; code_verifier= Some verifier
        ; refresh_token= None
        ; scope= None
        ; resource= Some resource }
    with
    | OAuth.Issued tok -> tok
    | _ -> failwith "expected issued token"
  in
  (code, issued)

let test_dcr_and_rate_limit () =
  let clock = ref 1_700_000_000 in
  let db, _, provider =
    make_test_provider ~clock ~dcr_rate_limit_per_minute:3 ()
  in
  Fun.protect
    ~finally:(fun () -> ignore (Sqlite3.db_close db))
    (fun () ->
      let req : OAuth.register_client_request =
        { client_name= Some "CLI Tool"
        ; redirect_uris= ["http://127.0.0.1/callback"]
        ; grant_types= None
        ; response_types= None
        ; token_endpoint_auth_method= Some "none"
        ; client_uri= Some "https://cli.example.com" }
      in
      let c1 =
        match OAuth.register_client ~client_ip:"203.0.113.10" provider req with
        | OAuth.Registered c -> c
        | _ -> failwith "expected registration 1"
      in
      check
        "public client id has configured prefix"
        (String.starts_with ~prefix:"dgcl_" c1.client_id) ;
      check "public client has no secret" (c1.client_secret = None) ;
      let c2 =
        match OAuth.register_client ~client_ip:"203.0.113.10" provider req with
        | OAuth.Registered c -> c
        | _ -> failwith "expected registration 2"
      in
      check "public DCR deduplicates by metadata" (c1.client_id = c2.client_id) ;
      let conf =
        match
          OAuth.register_client
            ~client_ip:"203.0.113.10"
            provider
            { req with
              client_name= Some "Confidential App"
            ; token_endpoint_auth_method= Some "client_secret_basic" }
        with
        | OAuth.Registered c -> c
        | _ -> failwith "expected confidential registration"
      in
      check
        "confidential client gets secret with prefix"
        ( match conf.client_secret with
        | Some s -> String.starts_with ~prefix:"dgcs_" s
        | None -> false ) ;
      check
        "confidential client secret_expires_at is 0"
        (conf.client_secret_expires_at = Some 0) ;
      ( match OAuth.register_client ~client_ip:"203.0.113.10" provider req with
      | OAuth.Rate_limited err ->
          check
            "4th request in minute is rate limited"
            (err.code = "invalid_request")
      | _ -> check "4th request should be rate limited" false ) ;
      ( match OAuth.register_client ~client_ip:"203.0.113.11" provider req with
      | OAuth.Registered _ -> check "different IP is not rate limited" true
      | _ -> check "different IP should succeed" false ) ;
      clock := !clock + 60 ;
      ( match OAuth.register_client ~client_ip:"203.0.113.10" provider req with
      | OAuth.Registered _ -> check "quota resets after 60s" true
      | _ -> check "quota should reset after 60s" false ) ;
      ( match
          OAuth.register_client
            ~client_ip:"203.0.113.12"
            provider
            {req with redirect_uris= ["http://evil.example.com/cb"]}
        with
      | OAuth.Invalid err ->
          check
            "non-loopback http redirect rejected"
            (err.code = "invalid_redirect_uri")
      | _ -> check "non-loopback http redirect should fail" false ) ;
      ( match
          OAuth.register_client
            ~client_ip:"203.0.113.12"
            provider
            {req with redirect_uris= ["https://ok.example.com/cb#frag"]}
        with
      | OAuth.Invalid err ->
          check "fragment redirect rejected" (err.code = "invalid_redirect_uri")
      | _ -> check "fragment redirect should fail" false ) ;
      ( match
          OAuth.register_client
            ~client_ip:"203.0.113.12"
            provider
            {req with grant_types= Some ["client_credentials"]}
        with
      | OAuth.Invalid err ->
          check
            "unsupported grant_type rejected"
            (err.code = "invalid_client_metadata")
      | _ -> check "unsupported grant_type should fail" false ) ;
      let parsed_ok =
        OAuth.parse_register_client_json
          {|{"client_name":"JSON App","redirect_uris":["https://json.example.com/cb"]}|}
      in
      check "parse_register_client_json valid" (Result.is_ok parsed_ok) ;
      let client_json = OAuth.registered_client_to_yojson conf in
      check
        "registered_client_to_yojson includes client_secret"
        ( match client_json with
        | `Assoc pairs -> List.mem_assoc "client_secret" pairs
        | _ -> false ) ;
      let basic =
        "Basic "
        ^ Base64.encode_exn
            (conf.client_id ^ ":" ^ Option.get conf.client_secret)
      in
      ( match
          OAuth.resolve_token_client_auth
            ~authorization_header:(Some basic)
            ~form_params:[]
        with
      | Ok (cid, Some sec, meth) ->
          check
            "resolve_token_client_auth parses basic auth"
            ( cid = conf.client_id
            && sec = Option.get conf.client_secret
            && meth = "client_secret_basic" )
      | _ -> check "resolve_token_client_auth basic should succeed" false ) ;
      match
        OAuth.resolve_token_client_auth
          ~authorization_header:(Some basic)
          ~form_params:[("client_secret", "dup")]
      with
      | Error err ->
          check
            "multiple client auth methods rejected"
            (err.code = "invalid_request")
      | Ok _ -> check "multiple client auth methods should fail" false )

let test_cimd_validation_and_fetch () =
  check
    "valid HTTPS CIMD url"
    (OAuth.valid_cimd_url "https://client.example.com/oauth/client.json") ;
  check
    "reject HTTP CIMD url without test origin"
    (not (OAuth.valid_cimd_url "http://client.example.com/oauth/client.json")) ;
  check
    "reject CIMD root path"
    (not (OAuth.valid_cimd_url "https://client.example.com/")) ;
  check
    "reject CIMD dot segment"
    (not (OAuth.valid_cimd_url "https://client.example.com/a/../client.json")) ;
  check
    "reject CIMD encoded dot segment"
    (not
       (OAuth.valid_cimd_url "https://client.example.com/%2e%2e/client.json") ) ;
  check
    "reject CIMD query string"
    (not (OAuth.valid_cimd_url "https://client.example.com/client.json?a=1")) ;
  check
    "reject CIMD fragment"
    (not (OAuth.valid_cimd_url "https://client.example.com/client.json#frag")) ;
  check
    "reject CIMD userinfo"
    (not (OAuth.valid_cimd_url "https://user@client.example.com/client.json")) ;
  check
    "is_cimd_client_id detects https"
    (OAuth.is_cimd_client_id "https://client.example.com/meta.json") ;
  check
    "is_cimd_client_id false for DCR id"
    (not (OAuth.is_cimd_client_id "dgcl_1234")) ;
  Eio_main.run (fun env ->
      Well.Env.set env ;
      let net = Eio.Stdenv.net env in
      Eio.Switch.run (fun sw ->
          let socket =
            Eio.Net.listen
              net
              ~sw
              ~backlog:16
              ~reuse_addr:true
              (`Tcp (Eio.Net.Ipaddr.V4.loopback, 0))
          in
          let port =
            match Eio.Net.listening_addr socket with
            | `Tcp (_, p) -> p
            | _ -> failwith "expected tcp port"
          in
          let origin = Printf.sprintf "http://127.0.0.1:%d" port in
          let fetch_count = ref 0 in
          let mode = ref `Valid in
          Eio.Fiber.fork_daemon ~sw (fun () ->
              let rec serve () =
                Eio.Net.accept_fork
                  socket
                  ~sw
                  ~on_error:(fun _ -> ())
                  (fun flow _addr ->
                    let reader = Eio.Buf_read.of_flow ~max_size:4096 flow in
                    let req_line = Eio.Buf_read.line reader in
                    let rec drain_headers () =
                      let line = Eio.Buf_read.line reader in
                      if line = "" || line = "\r" then () else drain_headers ()
                    in
                    drain_headers () ;
                    incr fetch_count ;
                    let path =
                      match String.split_on_char ' ' req_line with
                      | _ :: p :: _ -> p
                      | _ -> "/"
                    in
                    let cid = origin ^ path in
                    let response =
                      match !mode with
                      | `Valid ->
                          let body =
                            Yojson.Safe.to_string
                              (`Assoc
                                 [ ("client_id", `String cid)
                                 ; ("client_name", `String "CIMD Test Client")
                                 ; ( "redirect_uris"
                                   , `List [`String "http://127.0.0.1/cb"] )
                                 ; ("token_endpoint_auth_method", `String "none")
                                 ] )
                          in
                          Printf.sprintf
                            "HTTP/1.1 200 OK\r\n\
                             Content-Type: \
                             application/oauth-client-metadata+json\r\n\
                             Cache-Control: max-age=300\r\n\
                             Content-Length: %d\r\n\
                             Connection: close\r\n\
                             \r\n\
                             %s"
                            (String.length body)
                            body
                      | `No_store ->
                          let body =
                            Yojson.Safe.to_string
                              (`Assoc
                                 [ ("client_id", `String cid)
                                 ; ("client_name", `String "NoStore Client")
                                 ; ( "redirect_uris"
                                   , `List [`String "http://127.0.0.1/cb"] ) ]
                              )
                          in
                          Printf.sprintf
                            "HTTP/1.1 200 OK\r\n\
                             Content-Type: application/json\r\n\
                             Cache-Control: no-store\r\n\
                             Content-Length: %d\r\n\
                             Connection: close\r\n\
                             \r\n\
                             %s"
                            (String.length body)
                            body
                      | `Redirect ->
                          "HTTP/1.1 302 Found\r\n\
                           Location: http://127.0.0.1/other\r\n\
                           Content-Length: 0\r\n\
                           Connection: close\r\n\
                           \r\n"
                      | `Wrong_type ->
                          "HTTP/1.1 200 OK\r\n\
                           Content-Type: text/html\r\n\
                           Content-Length: 2\r\n\
                           Connection: close\r\n\
                           \r\n\
                           {}"
                      | `Mismatch_id ->
                          let body =
                            {|{"client_id":"https://other.example.com/c.json","redirect_uris":["http://127.0.0.1/cb"]}|}
                          in
                          Printf.sprintf
                            "HTTP/1.1 200 OK\r\n\
                             Content-Type: application/json\r\n\
                             Content-Length: %d\r\n\
                             Connection: close\r\n\
                             \r\n\
                             %s"
                            (String.length body)
                            body
                      | `Too_large ->
                          let body = String.make 70000 'a' in
                          Printf.sprintf
                            "HTTP/1.1 200 OK\r\n\
                             Content-Type: application/json\r\n\
                             Content-Length: %d\r\n\
                             Connection: close\r\n\
                             \r\n\
                             %s"
                            (String.length body)
                            body
                    in
                    Eio.Flow.copy_string response flow ) ;
                serve ()
              in
              serve () ) ;
          let db, _, provider =
            make_test_provider
              ~cimd_allowed_test_origin:(fun () -> Some origin)
              ()
          in
          Fun.protect
            ~finally:(fun () -> ignore (Sqlite3.db_close db))
            (fun () ->
              let verifier =
                "cimd-verifier-123456789012345678901234567890123456"
              in
              let challenge = OAuth.s256_challenge verifier in
              ( match
                  OAuth.prepare_authorization
                    provider
                    { user_id= 1
                    ; session_id= "s-ssrf"
                    ; client_id= "https://127.0.0.1/client.json"
                    ; redirect_uri= "http://127.0.0.1/cb"
                    ; response_type= "code"
                    ; scope= "mcp:read"
                    ; state= "s1"
                    ; code_challenge= challenge
                    ; code_challenge_method= "S256"
                    ; resource= "https://app.example.com/mcp" }
                with
              | OAuth.Invalid_request err ->
                  check
                    "SSRF loopback HTTPS CIMD rejected"
                    (err.code = "invalid_client")
              | _ -> check "SSRF loopback HTTPS CIMD should fail" false ) ;
              ( match
                  OAuth.prepare_authorization
                    provider
                    { user_id= 1
                    ; session_id= "s-ssrf2"
                    ; client_id= "https://169.254.169.254/latest/meta-data"
                    ; redirect_uri= "http://127.0.0.1/cb"
                    ; response_type= "code"
                    ; scope= "mcp:read"
                    ; state= "s2"
                    ; code_challenge= challenge
                    ; code_challenge_method= "S256"
                    ; resource= "https://app.example.com/mcp" }
                with
              | OAuth.Invalid_request err ->
                  check
                    "SSRF link-local CIMD rejected"
                    (err.code = "invalid_client")
              | _ -> check "SSRF link-local CIMD should fail" false ) ;
              let cimd_id = origin ^ "/oauth/client.json" in
              let _, issued =
                complete_auth_code_flow
                  provider
                  ~client_id:cimd_id
                  ~redirect_uri:"http://127.0.0.1:44444/cb"
                  ~user_id:1
                  ~session_id:"s-cimd"
                  ~verifier
                  ~grants:["mcp:read"]
                  ~scope_ids:None
                  ()
              in
              check
                "CIMD fetched once and cached for exchange"
                (!fetch_count = 1) ;
              ( match OAuth.verify_access_token provider issued.access_token with
              | Some verified ->
                  check
                    "CIMD token verifies with client_name"
                    ( verified.client_id = cimd_id
                    && verified.client_name = "CIMD Test Client" )
              | None -> check "CIMD token should verify" false ) ;
              mode := `Redirect ;
              ( match
                  OAuth.prepare_authorization
                    provider
                    { user_id= 1
                    ; session_id= "s-redir"
                    ; client_id= origin ^ "/redirect.json"
                    ; redirect_uri= "http://127.0.0.1/cb"
                    ; response_type= "code"
                    ; scope= "mcp:read"
                    ; state= "s3"
                    ; code_challenge= challenge
                    ; code_challenge_method= "S256"
                    ; resource= "https://app.example.com/mcp" }
                with
              | OAuth.Invalid_request err ->
                  check
                    "CIMD 302 redirect rejected"
                    (err.code = "invalid_client")
              | _ -> check "CIMD 302 redirect should fail" false ) ;
              mode := `Wrong_type ;
              ( match
                  OAuth.prepare_authorization
                    provider
                    { user_id= 1
                    ; session_id= "s-ct"
                    ; client_id= origin ^ "/html.json"
                    ; redirect_uri= "http://127.0.0.1/cb"
                    ; response_type= "code"
                    ; scope= "mcp:read"
                    ; state= "s4"
                    ; code_challenge= challenge
                    ; code_challenge_method= "S256"
                    ; resource= "https://app.example.com/mcp" }
                with
              | OAuth.Invalid_request err ->
                  check "CIMD non-JSON rejected" (err.code = "invalid_client")
              | _ -> check "CIMD non-JSON should fail" false ) ;
              mode := `Mismatch_id ;
              ( match
                  OAuth.prepare_authorization
                    provider
                    { user_id= 1
                    ; session_id= "s-mid"
                    ; client_id= origin ^ "/mismatch.json"
                    ; redirect_uri= "http://127.0.0.1/cb"
                    ; response_type= "code"
                    ; scope= "mcp:read"
                    ; state= "s5"
                    ; code_challenge= challenge
                    ; code_challenge_method= "S256"
                    ; resource= "https://app.example.com/mcp" }
                with
              | OAuth.Invalid_request err ->
                  check
                    "CIMD mismatched client_id rejected"
                    (err.code = "invalid_client")
              | _ -> check "CIMD mismatched client_id should fail" false ) ;
              mode := `Too_large ;
              ( match
                  OAuth.prepare_authorization
                    provider
                    { user_id= 1
                    ; session_id= "s-big"
                    ; client_id= origin ^ "/big.json"
                    ; redirect_uri= "http://127.0.0.1/cb"
                    ; response_type= "code"
                    ; scope= "mcp:read"
                    ; state= "s6"
                    ; code_challenge= challenge
                    ; code_challenge_method= "S256"
                    ; resource= "https://app.example.com/mcp" }
                with
              | OAuth.Invalid_request err ->
                  check
                    "CIMD oversized body rejected"
                    (err.code = "invalid_client")
              | _ -> check "CIMD oversized body should fail" false ) ;
              mode := `No_store ;
              let before = !fetch_count in
              let ns_id = origin ^ "/nostore.json" in
              let _ =
                OAuth.prepare_authorization
                  provider
                  { user_id= 1
                  ; session_id= "s-ns1"
                  ; client_id= ns_id
                  ; redirect_uri= "http://127.0.0.1/cb"
                  ; response_type= "code"
                  ; scope= "mcp:read"
                  ; state= "s7"
                  ; code_challenge= challenge
                  ; code_challenge_method= "S256"
                  ; resource= "https://app.example.com/mcp" }
              in
              let _ =
                OAuth.prepare_authorization
                  provider
                  { user_id= 1
                  ; session_id= "s-ns2"
                  ; client_id= ns_id
                  ; redirect_uri= "http://127.0.0.1/cb"
                  ; response_type= "code"
                  ; scope= "mcp:read"
                  ; state= "s8"
                  ; code_challenge= challenge
                  ; code_challenge_method= "S256"
                  ; resource= "https://app.example.com/mcp" }
              in
              check "CIMD no-store is not cached" (!fetch_count = before + 2) ) ) )

let test_pkce_consent_grants_scopes_and_code_replay () =
  let clock = ref 1_700_000_000 in
  let db, _, provider = make_test_provider ~clock () in
  Fun.protect
    ~finally:(fun () -> ignore (Sqlite3.db_close db))
    (fun () ->
      let redirect_uri = "https://client.example.com/callback" in
      let client = register_public_client provider ~redirect_uri () in
      let verifier = "pkce-verifier-0123456789abcdefghijklmnopqrstuvwxyz" in
      let challenge = OAuth.s256_challenge verifier in
      check
        "PKCE S256 verify valid"
        (OAuth.verify_pkce_s256 ~verifier ~challenge) ;
      check
        "PKCE S256 verify mismatch"
        (not (OAuth.verify_pkce_s256 ~verifier:(verifier ^ "x") ~challenge)) ;
      ( match
          OAuth.prepare_authorization
            provider
            { user_id= 1
            ; session_id= "sess-1"
            ; client_id= client.client_id
            ; redirect_uri= "https://client.example.com/callback/evil"
            ; response_type= "code"
            ; scope= "mcp:read"
            ; state= "st1"
            ; code_challenge= challenge
            ; code_challenge_method= "S256"
            ; resource= "https://app.example.com/mcp" }
        with
      | OAuth.Invalid_request err ->
          check
            "HTTPS redirect_uri prefix attack rejected without redirect"
            (err.code = "invalid_redirect_uri")
      | _ -> check "HTTPS prefix attack should be Invalid_request" false ) ;
      ( match
          OAuth.prepare_authorization
            provider
            { user_id= 1
            ; session_id= "sess-1"
            ; client_id= client.client_id
            ; redirect_uri
            ; response_type= "code"
            ; scope= "mcp:read"
            ; state= "st2"
            ; code_challenge= challenge
            ; code_challenge_method= "plain"
            ; resource= "https://app.example.com/mcp" }
        with
      | OAuth.Redirect_error err ->
          check
            "plain PKCE method rejected via redirect error"
            (err.code = "invalid_request" && err.state = "st2")
      | _ -> check "plain PKCE method should return Redirect_error" false ) ;
      ( match
          OAuth.prepare_authorization
            provider
            { user_id= 1
            ; session_id= "sess-1"
            ; client_id= client.client_id
            ; redirect_uri
            ; response_type= "code"
            ; scope= "mcp:read"
            ; state= "st3"
            ; code_challenge= challenge
            ; code_challenge_method= "S256"
            ; resource= "https://other.example.com/mcp" }
        with
      | OAuth.Redirect_error err ->
          check
            "mismatched resource rejected with invalid_target"
            (err.code = "invalid_target")
      | _ -> check "mismatched resource should fail" false ) ;
      let prompt =
        match
          OAuth.prepare_authorization
            provider
            { user_id= 1
            ; session_id= "sess-1"
            ; client_id= client.client_id
            ; redirect_uri
            ; response_type= "code"
            ; scope= "mcp:read mcp:write offline_access"
            ; state= "st-ok"
            ; code_challenge= challenge
            ; code_challenge_method= "S256"
            ; resource= "https://app.example.com/mcp/" }
        with
        | OAuth.Prompt p -> p
        | _ -> failwith "expected prompt"
      in
      check "prompt exposes offline_access" prompt.offline_access ;
      check
        "prompt default grants match config"
        ( prompt.available_grants
        = [ {OAuth.grant= "mcp:read"; selected_by_default= true}
          ; {OAuth.grant= "mcp:write"; selected_by_default= false} ] ) ;
      ( match
          OAuth.decide_authorization
            provider
            { user_id= 1
            ; session_id= "wrong-sess"
            ; consent_id= prompt.consent_id
            ; approve= true
            ; grants= ["mcp:read"]
            ; scope_ids= None }
        with
      | OAuth.Expired -> check "wrong session cannot decide consent" true
      | _ -> check "wrong session should return Expired" false ) ;
      ( match
          OAuth.decide_authorization
            provider
            { user_id= 1
            ; session_id= "sess-1"
            ; consent_id= prompt.consent_id
            ; approve= true
            ; grants= ["mcp:read"]
            ; scope_ids= Some [] }
        with
      | OAuth.Invalid_selection {reason; _} ->
          check "empty scope_ids list returns Invalid_selection" (reason <> "")
      | _ -> check "empty scope_ids should return Invalid_selection" false ) ;
      ( match
          OAuth.decide_authorization
            provider
            { user_id= 1
            ; session_id= "sess-1"
            ; consent_id= prompt.consent_id
            ; approve= true
            ; grants= ["unknown:grant"]
            ; scope_ids= None }
        with
      | OAuth.Invalid_selection _ ->
          check "invalid grant returns Invalid_selection" true
      | _ -> check "invalid grant should return Invalid_selection" false ) ;
      let redirect_url =
        match
          OAuth.decide_authorization
            provider
            { user_id= 1
            ; session_id= "sess-1"
            ; consent_id= prompt.consent_id
            ; approve= true
            ; grants= ["mcp:write"; "mcp:read"]
            ; scope_ids= Some ["area-2"; "area-1"; "area-2"] }
        with
        | OAuth.Redirect url -> url
        | _ -> failwith "expected redirect after retry"
      in
      check
        "state preserved on approve redirect"
        (extract_query_param redirect_url "state" = Some "st-ok") ;
      let code = Option.get (extract_query_param redirect_url "code") in
      check
        "auth code has configured prefix"
        (String.starts_with ~prefix:"dgac_" code) ;
      ( match
          OAuth.exchange_token
            provider
            { grant_type= "authorization_code"
            ; client_id= client.client_id
            ; client_secret= None
            ; auth_method= "none"
            ; code= Some code
            ; redirect_uri= Some redirect_uri
            ; code_verifier=
                Some "wrong-verifier-0123456789abcdefghijklmnopqrstuvwxyz"
            ; refresh_token= None
            ; scope= None
            ; resource= Some "https://app.example.com/mcp" }
        with
      | OAuth.Token_error err ->
          check "PKCE mismatch rejected" (err.code = "invalid_grant")
      | _ -> check "PKCE mismatch should fail" false ) ;
      let issued =
        match
          OAuth.exchange_token
            provider
            { grant_type= "authorization_code"
            ; client_id= client.client_id
            ; client_secret= None
            ; auth_method= "none"
            ; code= Some code
            ; redirect_uri= Some redirect_uri
            ; code_verifier= Some verifier
            ; refresh_token= None
            ; scope= None
            ; resource= Some "https://app.example.com/mcp" }
        with
        | OAuth.Issued tok -> tok
        | _ -> failwith "expected issued tokens"
      in
      check
        "access token has configured prefix"
        (String.starts_with ~prefix:"dgoa_" issued.access_token) ;
      check
        "refresh token has configured prefix"
        ( match issued.refresh_token with
        | Some rt -> String.starts_with ~prefix:"dgor_" rt
        | None -> false ) ;
      ( match OAuth.verify_access_token provider issued.access_token with
      | Some verified ->
          check "verified user_id" (verified.user_id = 1) ;
          check "verified client_id" (verified.client_id = client.client_id) ;
          check "verified grants" (verified.grants = ["mcp:read"; "mcp:write"]) ;
          check
            "verified normalized scope_ids"
            (verified.scope_ids = Some ["area-1"; "area-2"])
      | None -> check "valid access token should verify" false ) ;
      check
        "wrong prefix token rejected"
        (OAuth.verify_access_token provider "other_1234" = None) ;
      ( match
          OAuth.exchange_token
            provider
            { grant_type= "authorization_code"
            ; client_id= client.client_id
            ; client_secret= None
            ; auth_method= "none"
            ; code= Some code
            ; redirect_uri= Some redirect_uri
            ; code_verifier= Some verifier
            ; refresh_token= None
            ; scope= None
            ; resource= Some "https://app.example.com/mcp" }
        with
      | OAuth.Token_error err ->
          check "reused auth code rejected" (err.code = "invalid_grant")
      | _ -> check "reused auth code should fail" false ) ;
      check
        "auth code replay revokes issued connection"
        (OAuth.verify_access_token provider issued.access_token = None) ;
      let deny_prompt =
        match
          OAuth.prepare_authorization
            provider
            { user_id= 1
            ; session_id= "sess-deny"
            ; client_id= client.client_id
            ; redirect_uri
            ; response_type= "code"
            ; scope= "mcp:read"
            ; state= "st-deny"
            ; code_challenge= challenge
            ; code_challenge_method= "S256"
            ; resource= "" }
        with
        | OAuth.Prompt p -> p
        | _ -> failwith "expected deny prompt"
      in
      match
        OAuth.decide_authorization
          provider
          { user_id= 1
          ; session_id= "sess-deny"
          ; consent_id= deny_prompt.consent_id
          ; approve= false
          ; grants= []
          ; scope_ids= None }
      with
      | OAuth.Redirect url ->
          check
            "user deny redirects with access_denied"
            ( extract_query_param url "error" = Some "access_denied"
            && extract_query_param url "state" = Some "st-deny" )
      | _ -> check "user deny should redirect" false )

let test_refresh_rotation_reuse_and_confidential_client () =
  let clock = ref 1_700_000_000 in
  let db, _, provider = make_test_provider ~clock () in
  Fun.protect
    ~finally:(fun () -> ignore (Sqlite3.db_close db))
    (fun () ->
      let redirect_uri = "https://conf.example.com/cb" in
      let client =
        match
          OAuth.register_client
            provider
            { client_name= Some "Confidential"
            ; redirect_uris= [redirect_uri]
            ; grant_types= None
            ; response_types= None
            ; token_endpoint_auth_method= Some "client_secret_post"
            ; client_uri= None }
        with
        | OAuth.Registered c -> c
        | _ -> failwith "expected confidential client"
      in
      let secret = Option.get client.client_secret in
      let verifier = "refresh-verifier-0123456789abcdefghijklmnopqrstuvwxyz" in
      let _, tok1 =
        complete_auth_code_flow
          provider
          ~client_id:client.client_id
          ~client_secret:(Some secret)
          ~auth_method:"client_secret_post"
          ~redirect_uri
          ~user_id:1
          ~session_id:"sess-r"
          ~verifier
          ~grants:["mcp:read"; "mcp:write"]
          ~scope_ids:(Some ["area-1"])
          ()
      in
      let rt1 = Option.get tok1.refresh_token in
      ( match
          OAuth.exchange_token
            provider
            { grant_type= "refresh_token"
            ; client_id= client.client_id
            ; client_secret= Some "wrong-secret"
            ; auth_method= "client_secret_post"
            ; code= None
            ; redirect_uri= None
            ; code_verifier= None
            ; refresh_token= Some rt1
            ; scope= None
            ; resource= None }
        with
      | OAuth.Unauthorized_client err ->
          check "wrong client secret rejected" (err.code = "invalid_client")
      | _ -> check "wrong client secret should fail" false ) ;
      ( match
          OAuth.exchange_token
            provider
            { grant_type= "refresh_token"
            ; client_id= client.client_id
            ; client_secret= Some secret
            ; auth_method= "client_secret_post"
            ; code= None
            ; redirect_uri= None
            ; code_verifier= None
            ; refresh_token= Some rt1
            ; scope= Some "mcp:read admin:all"
            ; resource= None }
        with
      | OAuth.Token_error err ->
          check "refresh scope escalation rejected" (err.code = "invalid_scope")
      | _ -> check "refresh scope escalation should fail" false ) ;
      clock := !clock + 120 ;
      let tok2 =
        match
          OAuth.exchange_token
            provider
            { grant_type= "refresh_token"
            ; client_id= client.client_id
            ; client_secret= Some secret
            ; auth_method= "client_secret_post"
            ; code= None
            ; redirect_uri= None
            ; code_verifier= None
            ; refresh_token= Some rt1
            ; scope= Some "mcp:read offline_access"
            ; resource= Some "https://app.example.com/mcp" }
        with
        | OAuth.Issued tok -> tok
        | _ -> failwith "expected rotated refresh token"
      in
      let rt2 = Option.get tok2.refresh_token in
      check "refresh token rotated" (rt2 <> rt1) ;
      ( match OAuth.verify_access_token provider tok2.access_token with
      | Some v ->
          check "narrowed grant on refreshed token" (v.grants = ["mcp:read"]) ;
          check
            "scope_ids preserved across refresh"
            (v.scope_ids = Some ["area-1"])
      | None -> check "refreshed access token should verify" false ) ;
      ( match
          OAuth.exchange_token
            provider
            { grant_type= "refresh_token"
            ; client_id= client.client_id
            ; client_secret= Some secret
            ; auth_method= "client_secret_post"
            ; code= None
            ; redirect_uri= None
            ; code_verifier= None
            ; refresh_token= Some rt1
            ; scope= None
            ; resource= None }
        with
      | OAuth.Token_error err ->
          check "reused old refresh token rejected" (err.code = "invalid_grant")
      | _ -> check "reused old refresh token should fail" false ) ;
      check
        "refresh token reuse revokes new access token"
        (OAuth.verify_access_token provider tok2.access_token = None) ;
      match
        OAuth.exchange_token
          provider
          { grant_type= "refresh_token"
          ; client_id= client.client_id
          ; client_secret= Some secret
          ; auth_method= "client_secret_post"
          ; code= None
          ; redirect_uri= None
          ; code_verifier= None
          ; refresh_token= Some rt2
          ; scope= None
          ; resource= None }
      with
      | OAuth.Token_error err ->
          check
            "refresh token reuse revokes rotated refresh token"
            (err.code = "invalid_grant")
      | _ -> check "rotated refresh token should be revoked after reuse" false )

let test_inactive_user_and_connection_management () =
  let clock = ref 1_700_000_000 in
  let active_users = ref [1; 2] in
  let db, _, provider = make_test_provider ~clock ~active_users () in
  Fun.protect
    ~finally:(fun () -> ignore (Sqlite3.db_close db))
    (fun () ->
      let redirect_uri = "http://localhost/callback" in
      let client = register_public_client provider ~redirect_uri () in
      let verifier =
        "user-mgmt-verifier-0123456789abcdefghijklmnopqrstuvwxyz"
      in
      let _, tok1 =
        complete_auth_code_flow
          provider
          ~client_id:client.client_id
          ~redirect_uri:"http://localhost:50001/callback"
          ~user_id:1
          ~session_id:"s1"
          ~verifier
          ~grants:["mcp:read"]
          ~scope_ids:(Some ["area-x"])
          ()
      in
      let _, tok2 =
        complete_auth_code_flow
          provider
          ~client_id:client.client_id
          ~redirect_uri:"http://localhost:50002/callback"
          ~user_id:2
          ~session_id:"s2"
          ~verifier
          ~grants:["mcp:read"]
          ~scope_ids:None
          ()
      in
      let u1_conns = OAuth.list_connections provider ~user_id:1 in
      check "user 1 has 1 connection" (List.length u1_conns = 1) ;
      let conn1 = List.hd u1_conns in
      check "connection has scope_ids" (conn1.scope_ids = Some ["area-x"]) ;
      check
        "wrong user cannot revoke connection"
        (not
           (OAuth.revoke_connection provider ~user_id:2 ~connection_id:conn1.id) ) ;
      active_users := [2] ;
      check
        "inactive user access token rejected immediately"
        (OAuth.verify_access_token provider tok1.access_token = None) ;
      ( match
          OAuth.exchange_token
            provider
            { grant_type= "refresh_token"
            ; client_id= client.client_id
            ; client_secret= None
            ; auth_method= "none"
            ; code= None
            ; redirect_uri= None
            ; code_verifier= None
            ; refresh_token= tok1.refresh_token
            ; scope= None
            ; resource= None }
        with
      | OAuth.Token_error err ->
          check "inactive user refresh rejected" (err.code = "invalid_grant")
      | _ -> check "inactive user refresh should fail" false ) ;
      ( match
          OAuth.prepare_authorization
            provider
            { user_id= 1
            ; session_id= "s1-new"
            ; client_id= client.client_id
            ; redirect_uri
            ; response_type= "code"
            ; scope= "mcp:read"
            ; state= "s"
            ; code_challenge= OAuth.s256_challenge verifier
            ; code_challenge_method= "S256"
            ; resource= "" }
        with
      | OAuth.Not_allowed err ->
          check "inactive user prepare rejected" (err.code = "access_denied")
      | _ -> check "inactive user prepare should return Not_allowed" false ) ;
      ( match
          OAuth.decide_authorization
            provider
            { user_id= 1
            ; session_id= "s1"
            ; consent_id= "any"
            ; approve= true
            ; grants= ["mcp:read"]
            ; scope_ids= None }
        with
      | OAuth.Forbidden -> check "inactive user decide rejected" true
      | _ -> check "inactive user decide should return Forbidden" false ) ;
      active_users := [1; 2] ;
      check
        "reactivated user token verifies again"
        (Option.is_some (OAuth.verify_access_token provider tok1.access_token)) ;
      check
        "owner can revoke own connection"
        (OAuth.revoke_connection provider ~user_id:1 ~connection_id:conn1.id) ;
      check
        "revoked connection token rejected"
        (OAuth.verify_access_token provider tok1.access_token = None) ;
      let revoked_count = OAuth.revoke_user_connections provider ~user_id:2 in
      check "revoke_user_connections returns revoked count" (revoked_count = 1) ;
      check
        "user 2 token rejected after revoke_user_connections"
        (OAuth.verify_access_token provider tok2.access_token = None) ;
      clock := !clock + 4000 ;
      let _, tok3 =
        complete_auth_code_flow
          provider
          ~client_id:client.client_id
          ~redirect_uri:"http://localhost:50003/callback"
          ~user_id:2
          ~session_id:"s3"
          ~verifier
          ~grants:["mcp:read"]
          ~scope_ids:None
          ()
      in
      clock := !clock + 3601 ;
      check
        "expired access token rejected"
        (OAuth.verify_access_token provider tok3.access_token = None) )

let test_metadata_and_www_authenticate () =
  let db, _, provider = make_test_provider () in
  Fun.protect
    ~finally:(fun () -> ignore (Sqlite3.db_close db))
    (fun () ->
      let prm = OAuth.protected_resource_metadata provider in
      ( match prm with
      | `Assoc pairs ->
          check
            "PRM resource"
            ( List.assoc_opt "resource" pairs
            = Some (`String "https://app.example.com/mcp") ) ;
          check
            "PRM authorization_servers"
            ( List.assoc_opt "authorization_servers" pairs
            = Some (`List [`String "https://app.example.com"]) ) ;
          check
            "PRM resource_name"
            (List.assoc_opt "resource_name" pairs = Some (`String "Test MCP"))
      | _ -> check "PRM is JSON object" false ) ;
      let asm = OAuth.authorization_server_metadata provider in
      ( match asm with
      | `Assoc pairs ->
          check
            "ASM issuer"
            ( List.assoc_opt "issuer" pairs
            = Some (`String "https://app.example.com") ) ;
          check
            "ASM registration_endpoint"
            ( List.assoc_opt "registration_endpoint" pairs
            = Some (`String "https://app.example.com/oauth/register") ) ;
          check
            "ASM code_challenge_methods_supported is S256"
            ( List.assoc_opt "code_challenge_methods_supported" pairs
            = Some (`List [`String "S256"]) ) ;
          check
            "ASM client_id_metadata_document_supported is true"
            ( List.assoc_opt "client_id_metadata_document_supported" pairs
            = Some (`Bool true) ) ;
          check
            "ASM scopes_supported includes offline_access"
            ( match List.assoc_opt "scopes_supported" pairs with
            | Some (`List items) -> List.mem (`String "offline_access") items
            | _ -> false )
      | _ -> check "ASM is JSON object" false ) ;
      let hdr_no_auth =
        OAuth.www_authenticate_header ~has_auth_header:false provider
      in
      check
        "WWW-Authenticate without auth header"
        ( hdr_no_auth
        = {|Bearer resource_metadata="https://app.example.com/.well-known/oauth-protected-resource", scope="mcp:read"|}
        ) ;
      let hdr_with_auth =
        OAuth.www_authenticate_header ~has_auth_header:true provider
      in
      check
        "WWW-Authenticate with auth header"
        ( hdr_with_auth
        = {|Bearer error="invalid_token", resource_metadata="https://app.example.com/.well-known/oauth-protected-resource", scope="mcp:read"|}
        ) )

let test_scope_ids_migration_and_transactional_reset () =
  let db, with_db = make_mem_db () in
  Fun.protect
    ~finally:(fun () -> ignore (Sqlite3.db_close db))
    (fun () ->
      let legacy_sql =
        {|CREATE TABLE oauth_authorization_codes (
            code_hash TEXT PRIMARY KEY NOT NULL,
            owner_id INTEGER NOT NULL,
            client_id TEXT NOT NULL,
            client_name TEXT NOT NULL,
            redirect_uri TEXT NOT NULL,
            code_challenge TEXT NOT NULL,
            resource TEXT NOT NULL,
            grants TEXT NOT NULL,
            offline_access INTEGER NOT NULL,
            issue_refresh_token INTEGER NOT NULL,
            created_at INTEGER NOT NULL,
            expires_at INTEGER NOT NULL,
            consumed_at INTEGER,
            connection_id INTEGER
          );
          CREATE TABLE oauth_connections (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            owner_id INTEGER NOT NULL,
            client_id TEXT NOT NULL,
            client_name TEXT NOT NULL,
            resource TEXT NOT NULL,
            grants TEXT NOT NULL,
            offline_access INTEGER NOT NULL,
            created_at INTEGER NOT NULL,
            last_used_at INTEGER,
            revoked_at INTEGER
          );|}
      in
      check "legacy tables created" (Sqlite3.exec db legacy_sql = Sqlite3.Rc.OK) ;
      let _, _, provider = make_test_provider ~db_opt:(Some (db, with_db)) () in
      let redirect_uri = "https://mig.example.com/cb" in
      let client = register_public_client provider ~redirect_uri () in
      let verifier =
        "migration-verifier-0123456789abcdefghijklmnopqrstuvwxyz"
      in
      let _, tok1 =
        complete_auth_code_flow
          provider
          ~client_id:client.client_id
          ~redirect_uri
          ~user_id:1
          ~session_id:"sm1"
          ~verifier
          ~grants:["mcp:read"]
          ~scope_ids:(Some ["migrated-area"])
          ()
      in
      let _, tok2 =
        complete_auth_code_flow
          provider
          ~client_id:client.client_id
          ~redirect_uri
          ~user_id:2
          ~session_id:"sm2"
          ~verifier
          ~grants:["mcp:read"]
          ~scope_ids:None
          ()
      in
      ( match OAuth.verify_access_token provider tok1.access_token with
      | Some v ->
          check
            "scope_ids migration works end-to-end"
            (v.scope_ids = Some ["migrated-area"])
      | None -> check "migrated token should verify" false ) ;
      check "outer BEGIN succeeds" (Sqlite3.exec db "BEGIN" = Sqlite3.Rc.OK) ;
      OAuth.reset_all ~keep_user_ids:[1] provider ;
      check
        "outer COMMIT succeeds after transactional reset_all"
        (Sqlite3.exec db "COMMIT" = Sqlite3.Rc.OK) ;
      check
        "kept user 1 token survives reset_all"
        (Option.is_some (OAuth.verify_access_token provider tok1.access_token)) ;
      check
        "non-kept user 2 token cleared by reset_all"
        (OAuth.verify_access_token provider tok2.access_token = None) ;
      OAuth.reset_all provider ;
      check
        "full reset_all clears all connections"
        (OAuth.list_connections provider ~user_id:1 = []) )

let () =
  test_dcr_and_rate_limit () ;
  test_cimd_validation_and_fetch () ;
  test_pkce_consent_grants_scopes_and_code_replay () ;
  test_refresh_rotation_reuse_and_confidential_client () ;
  test_inactive_user_and_connection_management () ;
  test_metadata_and_www_authenticate () ;
  test_scope_ids_migration_and_transactional_reset () ;
  Printf.printf
    "\nOAuth 2.1 Provider tests: %d passed, %d failed\n%!"
    !pass
    !fail ;
  if !fail > 0 then exit 1
