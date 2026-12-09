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
      let oversized_invalid = String.make ((32 * 1024) + 1) '{' in
      ( match OAuth.parse_register_client_json oversized_invalid with
      | Error err ->
          check
            "parse_register_client_json caps raw size before JSON parsing"
            ( err.code = "invalid_client_metadata"
            && err.description = "Registration payload too large" )
      | Ok _ -> check "oversized raw JSON should be rejected" false ) ;
      let valid_dcr_json =
        {|{"client_name":"JSON Rate App","redirect_uris":["https://json-rate.example.com/cb"]}|}
      in
      ( match
          OAuth.register_client_json ~client_ip:"203.0.113.50" provider "{bad"
        with
      | OAuth.Invalid err ->
          check
            "register_client_json invalid JSON rejected"
            (err.code = "invalid_client_metadata")
      | _ -> check "register_client_json invalid JSON should fail" false ) ;
      ( match
          OAuth.register_client_json
            ~client_ip:"203.0.113.50"
            provider
            oversized_invalid
        with
      | OAuth.Invalid err ->
          check
            "register_client_json oversized JSON rejected before parse"
            ( err.code = "invalid_client_metadata"
            && err.description = "Registration payload too large" )
      | _ -> check "register_client_json oversized JSON should fail" false ) ;
      ( match
          OAuth.register_client_json
            ~client_ip:"203.0.113.50"
            provider
            valid_dcr_json
        with
      | OAuth.Registered _ ->
          check "register_client_json 3rd call succeeds" true
      | _ -> check "register_client_json 3rd call should succeed" false ) ;
      ( match
          OAuth.register_client_json
            ~client_ip:"203.0.113.50"
            provider
            valid_dcr_json
        with
      | OAuth.Rate_limited err ->
          check
            "invalid and oversized JSON count toward DCR rate limit"
            (err.code = "invalid_request")
      | _ -> check "4th call after invalid JSON should be rate limited" false ) ;
      ( match
          OAuth.register_client_json
            ~client_ip:"203.0.113.50"
            provider
            oversized_invalid
        with
      | OAuth.Rate_limited err ->
          check
            "rate limit runs before size and JSON parsing"
            (err.code = "invalid_request")
      | _ -> check "5th call should be rate limited before parsing" false ) ;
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
    "reject IPv4 loopback literal CIMD url"
    (not (OAuth.valid_cimd_url "https://127.0.0.1/client.json")) ;
  check
    "reject public IPv4 literal CIMD url"
    (not (OAuth.valid_cimd_url "https://93.184.216.34/client.json")) ;
  check
    "reject integer IPv4 literal CIMD url"
    (not (OAuth.valid_cimd_url "https://2130706433/client.json")) ;
  check
    "reject hex IPv4 literal CIMD url"
    (not (OAuth.valid_cimd_url "https://0x7f000001/client.json")) ;
  check
    "reject IPv6 loopback literal CIMD url"
    (not (OAuth.valid_cimd_url "https://[::1]/client.json")) ;
  check
    "reject public IPv6 literal CIMD url"
    (not (OAuth.valid_cimd_url "https://[2606:4700:4700::1111]/client.json")) ;
  check
    "accept matching allowed_test_origin CIMD url"
    (OAuth.valid_cimd_url
       ~allowed_test_origin:"http://127.0.0.1:4321"
       "http://127.0.0.1:4321/client.json" ) ;
  check
    "reject non-matching port with allowed_test_origin"
    (not
       (OAuth.valid_cimd_url
          ~allowed_test_origin:"http://127.0.0.1:4321"
          "http://127.0.0.1:9999/client.json" ) ) ;
  check
    "reject https IP literal even when allowed_test_origin is set"
    (not
       (OAuth.valid_cimd_url
          ~allowed_test_origin:"http://127.0.0.1:4321"
          "https://127.0.0.1:4321/client.json" ) ) ;
  check
    "reject unrelated IPv4 literal even when allowed_test_origin is set"
    (not
       (OAuth.valid_cimd_url
          ~allowed_test_origin:"http://127.0.0.1:4321"
          "https://93.184.216.34/client.json" ) ) ;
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
                      | `Oversized_headers ->
                          let buf = Buffer.create 24576 in
                          Buffer.add_string buf "HTTP/1.1 200 OK\r\n" ;
                          Buffer.add_string
                            buf
                            "Content-Type: application/json\r\n" ;
                          let pad = String.make 100 'x' in
                          for i = 0 to 199 do
                            Buffer.add_string
                              buf
                              (Printf.sprintf "X-Pad-%03d: %s\r\n" i pad)
                          done ;
                          let body =
                            Yojson.Safe.to_string
                              (`Assoc
                                 [ ("client_id", `String cid)
                                 ; ( "redirect_uris"
                                   , `List [`String "http://127.0.0.1/cb"] ) ]
                              )
                          in
                          Buffer.add_string
                            buf
                            (Printf.sprintf
                               "Content-Length: %d\r\n\
                                Connection: close\r\n\
                                \r\n\
                                %s"
                               (String.length body)
                               body ) ;
                          Buffer.contents buf
                      | `Huge_single_header ->
                          "HTTP/1.1 200 OK\r\nX-Huge: "
                          ^ String.make 24576 'h'
                          ^ "\r\nContent-Type: application/json\r\n\r\n{}"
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
              mode := `Oversized_headers ;
              ( match
                  OAuth.prepare_authorization
                    provider
                    { user_id= 1
                    ; session_id= "s-hdrs"
                    ; client_id= origin ^ "/big-headers.json"
                    ; redirect_uri= "http://127.0.0.1/cb"
                    ; response_type= "code"
                    ; scope= "mcp:read"
                    ; state= "s6a"
                    ; code_challenge= challenge
                    ; code_challenge_method= "S256"
                    ; resource= "https://app.example.com/mcp" }
                with
              | OAuth.Invalid_request err ->
                  check
                    "CIMD oversized cumulative headers rejected"
                    (err.code = "invalid_client")
              | _ -> check "CIMD oversized headers should fail" false ) ;
              mode := `Huge_single_header ;
              ( match
                  OAuth.prepare_authorization
                    provider
                    { user_id= 1
                    ; session_id= "s-hdr-single"
                    ; client_id= origin ^ "/huge-header.json"
                    ; redirect_uri= "http://127.0.0.1/cb"
                    ; response_type= "code"
                    ; scope= "mcp:read"
                    ; state= "s6b"
                    ; code_challenge= challenge
                    ; code_challenge_method= "S256"
                    ; resource= "https://app.example.com/mcp" }
                with
              | OAuth.Invalid_request err ->
                  check
                    "CIMD oversized single header line rejected"
                    (err.code = "invalid_client")
              | _ -> check "CIMD huge single header should fail" false ) ;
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
        "WWW-Authenticate without auth header uses RFC 9728 path"
        ( hdr_no_auth
        = {|Bearer resource_metadata="https://app.example.com/.well-known/oauth-protected-resource/mcp", scope="mcp:read"|}
        ) ;
      let hdr_with_auth =
        OAuth.www_authenticate_header ~has_auth_header:true provider
      in
      check
        "WWW-Authenticate with auth header uses RFC 9728 path"
        ( hdr_with_auth
        = {|Bearer error="invalid_token", resource_metadata="https://app.example.com/.well-known/oauth-protected-resource/mcp", scope="mcp:read"|}
        ) ;
      ( match
          OAuth.protected_resource_metadata
            ~origin:"https://spoofed.example.com"
            provider
        with
      | `Assoc pairs -> (
        match List.assoc_opt "resource" pairs with
        | Some (`String res) ->
            check
              "PRM ignores mismatched origin when public_base_url is configured"
              (res = "https://app.example.com/mcp") ;
            check
              "PRM resource always passes matches_resource"
              (OAuth.matches_resource provider res)
        | _ -> check "PRM resource string present" false )
      | _ -> check "PRM with spoofed origin is JSON object" false ) ;
      ( match
          OAuth.authorization_server_metadata
            ~origin:"https://spoofed.example.com"
            provider
        with
      | `Assoc pairs ->
          check
            "ASM ignores mismatched origin when public_base_url is configured"
            ( List.assoc_opt "issuer" pairs
            = Some (`String "https://app.example.com") )
      | _ -> check "ASM with spoofed origin is JSON object" false ) ;
      check
        "WWW-Authenticate ignores mismatched origin when public_base_url is set"
        ( OAuth.www_authenticate_header
            ~origin:"https://spoofed.example.com"
            ~has_auth_header:false
            provider
        = {|Bearer resource_metadata="https://app.example.com/.well-known/oauth-protected-resource/mcp", scope="mcp:read"|}
        ) ;
      let _, with_db_root = make_mem_db () in
      let root_cfg =
        OAuth.make_config
          ~public_base_url:(fun () -> "https://root.example.com")
          ~resource_path:"/"
          ~is_user_active:(fun ~user_id:_ -> true)
          ~with_db:with_db_root
          ()
      in
      check
        "root resource_path uses base protected_resource_metadata_path"
        ( root_cfg.protected_resource_metadata_path
        = "/.well-known/oauth-protected-resource" ) ;
      let empty_cfg =
        OAuth.make_config
          ~public_base_url:(fun () -> "")
          ~resource_path:""
          ~is_user_active:(fun ~user_id:_ -> true)
          ~with_db:with_db_root
          ()
      in
      let empty_provider = OAuth.create empty_cfg in
      check
        "empty resource_path uses base protected_resource_metadata_path"
        ( empty_cfg.protected_resource_metadata_path
        = "/.well-known/oauth-protected-resource" ) ;
      check
        "blank public_base_url falls back to explicit origin"
        ( OAuth.www_authenticate_header
            ~origin:"https://fallback.example.com"
            ~has_auth_header:false
            empty_provider
        = {|Bearer resource_metadata="https://fallback.example.com/.well-known/oauth-protected-resource", scope="read"|}
        ) ;
      check
        "invalid CRLF origin is dropped in WWW-Authenticate"
        ( OAuth.www_authenticate_header
            ~origin:"http://evil.example\r\nX-Injected: 1"
            ~has_auth_header:false
            empty_provider
        = {|Bearer resource_metadata="/.well-known/oauth-protected-resource", scope="read"|}
        ) ;
      check
        "quoted origin is dropped in WWW-Authenticate"
        ( OAuth.www_authenticate_header
            ~origin:{|http://evil.example",evil="1|}
            ~has_auth_header:false
            empty_provider
        = {|Bearer resource_metadata="/.well-known/oauth-protected-resource", scope="read"|}
        ) ;
      check
        "FQDN origin with trailing dot is accepted in WWW-Authenticate"
        ( OAuth.www_authenticate_header
            ~origin:"https://dg.example.com."
            ~has_auth_header:false
            empty_provider
        = {|Bearer resource_metadata="https://dg.example.com./.well-known/oauth-protected-resource", scope="read"|}
        ) ;
      check
        "FQDN origin with trailing dot and explicit default port is preserved \
         in WWW-Authenticate"
        ( OAuth.www_authenticate_header
            ~origin:"https://dg.example.com.:443"
            ~has_auth_header:false
            empty_provider
        = {|Bearer resource_metadata="https://dg.example.com.:443/.well-known/oauth-protected-resource", scope="read"|}
        ) ;
      check
        "FQDN origin with trailing dot and extra path is dropped in \
         WWW-Authenticate"
        ( OAuth.www_authenticate_header
            ~origin:"https://dg.example.com./extra"
            ~has_auth_header:false
            empty_provider
        = {|Bearer resource_metadata="/.well-known/oauth-protected-resource", scope="read"|}
        ) ;
      check
        "trailing-dot redirect URI remains rejected"
        (not (OAuth.valid_redirect_uri "https://client.example.com./callback")) ;
      check
        "trailing-dot client URI remains rejected"
        (not (OAuth.valid_client_uri "https://client.example.com./")) ;
      check
        "dot-only origin is dropped in WWW-Authenticate"
        ( OAuth.www_authenticate_header
            ~origin:"https://."
            ~has_auth_header:false
            empty_provider
        = {|Bearer resource_metadata="/.well-known/oauth-protected-resource", scope="read"|}
        ) ;
      check
        "double trailing dot origin is dropped in WWW-Authenticate"
        ( OAuth.www_authenticate_header
            ~origin:"https://dg.example.com.."
            ~has_auth_header:false
            empty_provider
        = {|Bearer resource_metadata="/.well-known/oauth-protected-resource", scope="read"|}
        ) ;
      let check_fqdn_refresh ~label ~base_url ~expected_resource =
        let fqdn_db, fqdn_with_db = make_mem_db () in
        Fun.protect
          ~finally:(fun () -> ignore (Sqlite3.db_close fqdn_db))
          (fun () ->
            let fqdn_clock = ref 1_700_000_000 in
            let fqdn_cfg =
              OAuth.make_config
                ~public_base_url:(fun () -> base_url)
                ~resource_path:"/mcp"
                ~supported_scopes:["mcp:read"; "offline_access"]
                ~available_grants:(fun () -> [("mcp:read", true)])
                ~validate_grants:(fun grants -> grants = ["mcp:read"])
                ~is_user_active:(fun ~user_id:_ -> true)
                ~now_s:(fun () -> !fqdn_clock)
                ~with_db:fqdn_with_db
                ()
            in
            let fqdn_provider = OAuth.create fqdn_cfg in
            ( match
                OAuth.register_client
                  ~client_ip:"203.0.113.20"
                  fqdn_provider
                  { client_name= Some "Trailing Dot Client"
                  ; redirect_uris= ["https://client.example.com./callback"]
                  ; grant_types= None
                  ; response_types= None
                  ; token_endpoint_auth_method= Some "none"
                  ; client_uri= None }
              with
            | OAuth.Invalid err ->
                check
                  (label ^ ": DCR rejects trailing-dot redirect URI")
                  (err.code = "invalid_redirect_uri")
            | _ ->
                check (label ^ ": DCR rejects trailing-dot redirect URI") false
            ) ;
            ( match OAuth.authorization_server_metadata fqdn_provider with
            | `Assoc pairs ->
                check
                  (label ^ ": ASM preserves trailing-dot FQDN issuer")
                  (List.assoc_opt "issuer" pairs = Some (`String base_url))
            | _ -> check (label ^ ": ASM is JSON object") false ) ;
            ( match OAuth.protected_resource_metadata fqdn_provider with
            | `Assoc pairs ->
                check
                  (label ^ ": PRM preserves trailing-dot FQDN resource")
                  ( List.assoc_opt "resource" pairs
                  = Some (`String expected_resource) )
            | _ -> check (label ^ ": PRM is JSON object") false ) ;
            let redirect_uri = "https://client.example.com/callback" in
            let client =
              register_public_client fqdn_provider ~redirect_uri ()
            in
            let _, issued =
              complete_auth_code_flow
                fqdn_provider
                ~client_id:client.client_id
                ~redirect_uri
                ~user_id:1
                ~session_id:"sess-fqdn"
                ~verifier:"verifier-fqdn-trailing-dot-0123456789abcdef012345"
                ~grants:["mcp:read"]
                ~scope_ids:None
                ~resource:expected_resource
                ()
            in
            let stored_resource = ref "" in
            let stmt =
              Sqlite3.prepare
                fqdn_db
                "SELECT resource FROM oauth_connections LIMIT 1"
            in
            ( match Sqlite3.step stmt with
            | Sqlite3.Rc.ROW ->
                stored_resource :=
                  Sqlite3.Data.to_string_exn (Sqlite3.column stmt 0)
            | _ -> () ) ;
            ignore (Sqlite3.finalize stmt) ;
            check
              (label ^ ": stored connection resource matches pre-upgrade value")
              (!stored_resource = expected_resource) ;
            let refresh_token = Option.get issued.refresh_token in
            fqdn_clock := !fqdn_clock + 60 ;
            match
              OAuth.exchange_token
                fqdn_provider
                { grant_type= "refresh_token"
                ; client_id= client.client_id
                ; client_secret= None
                ; auth_method= "none"
                ; code= None
                ; redirect_uri= None
                ; code_verifier= None
                ; refresh_token= Some refresh_token
                ; scope= None
                ; resource= None }
            with
            | OAuth.Issued refreshed ->
                check
                  (label ^ ": refresh token succeeds without origin")
                  (refreshed.access_token <> issued.access_token)
            | _ ->
                check (label ^ ": refresh token succeeds without origin") false )
      in
      check_fqdn_refresh
        ~label:"trailing-dot FQDN"
        ~base_url:"https://dg.example.com."
        ~expected_resource:"https://dg.example.com./mcp" ;
      check_fqdn_refresh
        ~label:"trailing-dot FQDN with explicit :443"
        ~base_url:"https://dg.example.com.:443"
        ~expected_resource:"https://dg.example.com.:443/mcp" )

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

let test_ssrf_ip_is_public () =
  let ip_of_string s =
    Eio_unix.Net.Ipaddr.of_unix (Unix.inet_addr_of_string s)
  in
  let non_public =
    [ "64:ff9b:1::1"
    ; "2001:db8::1"
    ; "100::1"
    ; "2002:7f00:1::1"
    ; "2002:5db8:d822::1"
    ; "2001::1"
    ; "2001:2::1"
    ; "2001:10::1"
    ; "2001:20::1"
    ; "3fff::1"
    ; "::ffff:127.0.0.1"
    ; "::ffff:10.0.0.1"
    ; "64:ff9b::10.0.0.1"
    ; "64:ff9b::169.254.169.254"
    ; "fc00::1"
    ; "fd12:3456::1"
    ; "fe80::1"
    ; "fec0::1"
    ; "ff02::1"
    ; "::"
    ; "::1"
    ; "::127.0.0.1"
    ; "127.0.0.1"
    ; "10.0.0.1"
    ; "172.16.0.1"
    ; "192.168.1.1"
    ; "169.254.169.254"
    ; "100.64.0.1"
    ; "192.88.99.1"
    ; "224.0.0.1" ]
  in
  List.iter
    (fun addr ->
      check
        ("ip_is_public rejects " ^ addr)
        (not (OAuth.ip_is_public (ip_of_string addr))) )
    non_public ;
  let public =
    [ "2606:4700:4700::1111"
    ; "2001:4860:4860::8888"
    ; "::ffff:93.184.216.34"
    ; "64:ff9b::93.184.216.34"
    ; "93.184.216.34" ]
  in
  List.iter
    (fun addr ->
      check
        ("ip_is_public accepts " ^ addr)
        (OAuth.ip_is_public (ip_of_string addr)) )
    public

let test_refresh_token_grant_types_matrix () =
  let clock = ref 1_700_000_000 in
  let db, _, provider = make_test_provider ~clock () in
  Fun.protect
    ~finally:(fun () -> ignore (Sqlite3.db_close db))
    (fun () ->
      let cases =
        [(true, true); (true, false); (false, true); (false, false)]
      in
      List.iteri
        (fun idx (client_has_refresh, scope_has_offline) ->
          let label =
            Printf.sprintf
              "grant_types=%b scope_offline=%b"
              client_has_refresh
              scope_has_offline
          in
          let grant_types =
            if client_has_refresh
            then Some ["authorization_code"; "refresh_token"]
            else Some ["authorization_code"]
          in
          let redirect_uri =
            Printf.sprintf "https://matrix-%d.example.com/cb" idx
          in
          let client =
            match
              OAuth.register_client
                provider
                { client_name= Some ("Matrix Client " ^ string_of_int idx)
                ; redirect_uris= [redirect_uri]
                ; grant_types
                ; response_types= None
                ; token_endpoint_auth_method= Some "none"
                ; client_uri= None }
            with
            | OAuth.Registered c -> c
            | _ -> failwith ("expected registration for " ^ label)
          in
          let verifier =
            Printf.sprintf
              "matrix-verifier-%d-0123456789abcdefghijklmnopqrstuvwxyz"
              idx
          in
          let challenge = OAuth.s256_challenge verifier in
          let scope =
            if scope_has_offline then "mcp:read offline_access" else "mcp:read"
          in
          let expect_offline = client_has_refresh && scope_has_offline in
          let prompt =
            match
              OAuth.prepare_authorization
                provider
                { user_id= 1
                ; session_id= "sess-m-" ^ string_of_int idx
                ; client_id= client.client_id
                ; redirect_uri
                ; response_type= "code"
                ; scope
                ; state= "st-m"
                ; code_challenge= challenge
                ; code_challenge_method= "S256"
                ; resource= "https://app.example.com/mcp" }
            with
            | OAuth.Prompt p -> p
            | _ -> failwith ("expected prompt for " ^ label)
          in
          check
            ("prompt.offline_access for " ^ label)
            (prompt.offline_access = expect_offline) ;
          let redirect_url =
            match
              OAuth.decide_authorization
                provider
                { user_id= 1
                ; session_id= "sess-m-" ^ string_of_int idx
                ; consent_id= prompt.consent_id
                ; approve= true
                ; grants= ["mcp:read"]
                ; scope_ids= None }
            with
            | OAuth.Redirect u -> u
            | _ -> failwith ("expected redirect for " ^ label)
          in
          let code = Option.get (extract_query_param redirect_url "code") in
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
            | _ -> failwith ("expected token for " ^ label)
          in
          check
            ("refresh_token presence for " ^ label)
            (Option.is_some issued.refresh_token = expect_offline) ;
          let scope_tokens = String.split_on_char ' ' issued.scope in
          check
            ("offline_access in issued scope for " ^ label)
            (List.mem "offline_access" scope_tokens = expect_offline) ;
          if not client_has_refresh
          then
            match
              OAuth.exchange_token
                provider
                { grant_type= "refresh_token"
                ; client_id= client.client_id
                ; client_secret= None
                ; auth_method= "none"
                ; code= None
                ; redirect_uri= None
                ; code_verifier= None
                ; refresh_token= Some "dgor_dummy"
                ; scope= None
                ; resource= None }
            with
            | OAuth.Token_error err ->
                check
                  ("refresh_token rejected for client without grant " ^ label)
                  (err.code = "unauthorized_client")
            | _ ->
                check
                  ("refresh_token should fail with unauthorized_client " ^ label)
                  false )
        cases ;
      let client =
        register_public_client
          provider
          ~redirect_uri:"https://downgrade.example.com/cb"
          ()
      in
      let verifier =
        "downgrade-verifier-0123456789abcdefghijklmnopqrstuvwxyz"
      in
      let _, issued =
        complete_auth_code_flow
          provider
          ~client_id:client.client_id
          ~redirect_uri:"https://downgrade.example.com/cb"
          ~user_id:1
          ~session_id:"s-down"
          ~verifier
          ~grants:["mcp:read"]
          ~scope_ids:None
          ()
      in
      let stmt =
        Sqlite3.prepare
          db
          "UPDATE oauth_clients SET grant_types='[\"authorization_code\"]' \
           WHERE client_id=?"
      in
      Fun.protect
        ~finally:(fun () -> ignore (Sqlite3.finalize stmt))
        (fun () ->
          ignore (Sqlite3.bind stmt 1 (Sqlite3.Data.TEXT client.client_id)) ;
          ignore (Sqlite3.step stmt) ) ;
      match
        OAuth.exchange_token
          provider
          { grant_type= "refresh_token"
          ; client_id= client.client_id
          ; client_secret= None
          ; auth_method= "none"
          ; code= None
          ; redirect_uri= None
          ; code_verifier= None
          ; refresh_token= issued.refresh_token
          ; scope= None
          ; resource= None }
      with
      | OAuth.Token_error err ->
          check
            "refresh rejected when client grant_types loses refresh_token"
            (err.code = "unauthorized_client")
      | _ ->
          check "refresh should be rejected after grant_types downgrade" false )

let test_refresh_replay_history_preserved_while_active () =
  let clock = ref 1_700_000_000 in
  let db, _, provider = make_test_provider ~clock () in
  Fun.protect
    ~finally:(fun () -> ignore (Sqlite3.db_close db))
    (fun () ->
      let redirect_uri = "https://longlived.example.com/cb" in
      let client = register_public_client provider ~redirect_uri () in
      let verifier =
        "longlived-verifier-0123456789abcdefghijklmnopqrstuvwxyz"
      in
      let _, tok1 =
        complete_auth_code_flow
          provider
          ~client_id:client.client_id
          ~redirect_uri
          ~user_id:1
          ~session_id:"s-long"
          ~verifier
          ~grants:["mcp:read"]
          ~scope_ids:None
          ()
      in
      let rt1 = Option.get tok1.refresh_token in
      let rotate rt =
        match
          OAuth.exchange_token
            provider
            { grant_type= "refresh_token"
            ; client_id= client.client_id
            ; client_secret= None
            ; auth_method= "none"
            ; code= None
            ; redirect_uri= None
            ; code_verifier= None
            ; refresh_token= Some rt
            ; scope= None
            ; resource= None }
        with
        | OAuth.Issued tok -> tok
        | _ -> failwith "expected refresh rotation to succeed"
      in
      clock := !clock + (20 * 86400) ;
      let tok2 = rotate rt1 in
      let rt2 = Option.get tok2.refresh_token in
      clock := !clock + (20 * 86400) ;
      let tok3 = rotate rt2 in
      let rt3 = Option.get tok3.refresh_token in
      check
        "latest access token active past original refresh token expiry"
        (Option.is_some (OAuth.verify_access_token provider tok3.access_token)) ;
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
            ; refresh_token= Some rt1
            ; scope= None
            ; resource= None }
        with
      | OAuth.Token_error err ->
          check
            "replaying expired oldest rotated token is rejected"
            (err.code = "invalid_grant")
      | _ -> check "replaying oldest rotated token should fail" false ) ;
      check
        "replay of oldest rotated token revokes latest access token"
        (OAuth.verify_access_token provider tok3.access_token = None) ;
      match
        OAuth.exchange_token
          provider
          { grant_type= "refresh_token"
          ; client_id= client.client_id
          ; client_secret= None
          ; auth_method= "none"
          ; code= None
          ; redirect_uri= None
          ; code_verifier= None
          ; refresh_token= Some rt3
          ; scope= None
          ; resource= None }
      with
      | OAuth.Token_error err ->
          check
            "replay of oldest rotated token revokes latest refresh token"
            (err.code = "invalid_grant")
      | _ -> check "latest refresh token should be revoked after replay" false )

let with_temp_sqlite_path f =
  let path =
    Printf.sprintf
      "/tmp/well_oauth_test_%d_%d.sqlite"
      (Unix.getpid ())
      (Random.int 1_000_000)
  in
  let remove_if_exists p =
    try Unix.unlink p with
    | Unix.Unix_error (Unix.ENOENT, _, _) -> ()
  in
  Fun.protect
    ~finally:(fun () ->
      remove_if_exists path ;
      remove_if_exists (path ^ "-wal") ;
      remove_if_exists (path ^ "-shm") )
    (fun () -> f path)

let open_wal_db path =
  let db = Sqlite3.db_open ~mutex:`FULL path in
  ignore (Sqlite3.exec db "PRAGMA journal_mode=WAL") ;
  Sqlite3.busy_timeout db 0 ;
  let runner : OAuth.db_runner = {run= (fun f -> f db)} in
  (db, runner)

let test_concurrent_wal_token_exchange () =
  with_temp_sqlite_path (fun path ->
      let db1, with_db1 = open_wal_db path in
      let db2, with_db2 = open_wal_db path in
      Fun.protect
        ~finally:(fun () ->
          ignore (Sqlite3.db_close db1) ;
          ignore (Sqlite3.db_close db2) )
        (fun () ->
          let clock = ref 1_700_000_000 in
          let _, _, provider1 =
            make_test_provider ~clock ~db_opt:(Some (db1, with_db1)) ()
          in
          let _, _, provider2 =
            make_test_provider ~clock ~db_opt:(Some (db2, with_db2)) ()
          in
          OAuth.ensure_schema provider1 ;
          OAuth.ensure_schema provider2 ;
          let redirect_uri = "https://wal.example.com/cb" in
          let client = register_public_client provider1 ~redirect_uri () in
          let verifier =
            "wal-concurrency-verifier-0123456789abcdefghijklmnop"
          in
          let issue_auth_code sid =
            let challenge = OAuth.s256_challenge verifier in
            let prompt =
              match
                OAuth.prepare_authorization
                  provider1
                  { user_id= 1
                  ; session_id= sid
                  ; client_id= client.client_id
                  ; redirect_uri
                  ; response_type= "code"
                  ; scope= "mcp:read offline_access"
                  ; state= "st-wal"
                  ; code_challenge= challenge
                  ; code_challenge_method= "S256"
                  ; resource= "https://app.example.com/mcp" }
              with
              | OAuth.Prompt p -> p
              | _ -> failwith "expected prompt"
            in
            let url =
              match
                OAuth.decide_authorization
                  provider1
                  { user_id= 1
                  ; session_id= sid
                  ; consent_id= prompt.consent_id
                  ; approve= true
                  ; grants= ["mcp:read"]
                  ; scope_ids= None }
              with
              | OAuth.Redirect u -> u
              | _ -> failwith "expected redirect"
            in
            Option.get (extract_query_param url "code")
          in
          let code_busy = issue_auth_code "wal-busy" in
          let lock_held = Atomic.make false in
          let holder =
            Domain.spawn (fun () ->
                assert (Sqlite3.exec db1 "BEGIN IMMEDIATE" = Sqlite3.Rc.OK) ;
                Atomic.set lock_held true ;
                Unix.sleepf 0.04 ;
                assert (Sqlite3.exec db1 "COMMIT" = Sqlite3.Rc.OK) )
          in
          while not (Atomic.get lock_held) do
            Domain.cpu_relax ()
          done ;
          let busy_res =
            OAuth.exchange_token
              provider2
              { grant_type= "authorization_code"
              ; client_id= client.client_id
              ; client_secret= None
              ; auth_method= "none"
              ; code= Some code_busy
              ; redirect_uri= Some redirect_uri
              ; code_verifier= Some verifier
              ; refresh_token= None
              ; scope= None
              ; resource= Some "https://app.example.com/mcp" }
          in
          Domain.join holder ;
          check
            "exchange_token retries cleanly on SQLITE_BUSY in WAL"
            ( match busy_res with
            | OAuth.Issued _ -> true
            | _ -> false ) ;
          let code_race = issue_auth_code "wal-race" in
          let ready = Atomic.make 0 in
          let go = Atomic.make false in
          let run_exchange prov =
            ignore (Atomic.fetch_and_add ready 1) ;
            while not (Atomic.get go) do
              Domain.cpu_relax ()
            done ;
            OAuth.exchange_token
              prov
              { grant_type= "authorization_code"
              ; client_id= client.client_id
              ; client_secret= None
              ; auth_method= "none"
              ; code= Some code_race
              ; redirect_uri= Some redirect_uri
              ; code_verifier= Some verifier
              ; refresh_token= None
              ; scope= None
              ; resource= Some "https://app.example.com/mcp" }
          in
          let d1 = Domain.spawn (fun () -> run_exchange provider1) in
          let d2 = Domain.spawn (fun () -> run_exchange provider2) in
          while Atomic.get ready < 2 do
            Domain.cpu_relax ()
          done ;
          Atomic.set go true ;
          let r1 = Domain.join d1 in
          let r2 = Domain.join d2 in
          let issued_opt, err_opt =
            match (r1, r2) with
            | OAuth.Issued tok, OAuth.Token_error err
             |OAuth.Token_error err, OAuth.Issued tok ->
                (Some tok, Some err)
            | _ -> (None, None)
          in
          check
            "concurrent auth code exchange yields exactly one Issued and one \
             invalid_grant"
            ( match (issued_opt, err_opt) with
            | Some _, Some err -> err.code = "invalid_grant"
            | _ -> false ) ;
          ( match issued_opt with
          | Some tok ->
              check
                "concurrent auth code replay revokes issued connection"
                (OAuth.verify_access_token provider1 tok.access_token = None)
          | None -> () ) ;
          let _, initial_tok =
            complete_auth_code_flow
              provider1
              ~client_id:client.client_id
              ~redirect_uri
              ~user_id:1
              ~session_id:"wal-rt"
              ~verifier
              ~grants:["mcp:read"]
              ~scope_ids:None
              ()
          in
          let rt1 = Option.get initial_tok.refresh_token in
          let rt_ready = Atomic.make 0 in
          let rt_go = Atomic.make false in
          let run_refresh prov =
            ignore (Atomic.fetch_and_add rt_ready 1) ;
            while not (Atomic.get rt_go) do
              Domain.cpu_relax ()
            done ;
            OAuth.exchange_token
              prov
              { grant_type= "refresh_token"
              ; client_id= client.client_id
              ; client_secret= None
              ; auth_method= "none"
              ; code= None
              ; redirect_uri= None
              ; code_verifier= None
              ; refresh_token= Some rt1
              ; scope= None
              ; resource= None }
          in
          let dr1 = Domain.spawn (fun () -> run_refresh provider1) in
          let dr2 = Domain.spawn (fun () -> run_refresh provider2) in
          while Atomic.get rt_ready < 2 do
            Domain.cpu_relax ()
          done ;
          Atomic.set rt_go true ;
          let rr1 = Domain.join dr1 in
          let rr2 = Domain.join dr2 in
          let rt_issued_opt, rt_err_opt =
            match (rr1, rr2) with
            | OAuth.Issued tok, OAuth.Token_error err
             |OAuth.Token_error err, OAuth.Issued tok ->
                (Some tok, Some err)
            | _ -> (None, None)
          in
          check
            "concurrent refresh rotation yields exactly one Issued and one \
             invalid_grant"
            ( match (rt_issued_opt, rt_err_opt) with
            | Some _, Some err -> err.code = "invalid_grant"
            | _ -> false ) ;
          match rt_issued_opt with
          | Some tok -> (
              check
                "concurrent refresh replay revokes new access token"
                (OAuth.verify_access_token provider1 tok.access_token = None) ;
              match
                OAuth.exchange_token
                  provider1
                  { grant_type= "refresh_token"
                  ; client_id= client.client_id
                  ; client_secret= None
                  ; auth_method= "none"
                  ; code= None
                  ; redirect_uri= None
                  ; code_verifier= None
                  ; refresh_token= tok.refresh_token
                  ; scope= None
                  ; resource= None }
              with
              | OAuth.Token_error err ->
                  check
                    "concurrent refresh replay revokes new refresh token"
                    (err.code = "invalid_grant")
              | _ -> check "new refresh token should be revoked" false )
          | None -> () ) )

let test_with_tx_uncommitted_read_consistency () =
  with_temp_sqlite_path (fun path ->
      let db_default, with_db_default = open_wal_db path in
      let db_tx, with_tx = open_wal_db path in
      Fun.protect
        ~finally:(fun () ->
          ignore (Sqlite3.exec db_tx "ROLLBACK") ;
          ignore (Sqlite3.db_close db_tx) ;
          ignore (Sqlite3.db_close db_default) )
        (fun () ->
          let _, _, provider =
            make_test_provider ~db_opt:(Some (db_default, with_db_default)) ()
          in
          OAuth.ensure_schema provider ;
          check
            "open uncommitted outer transaction on tx connection"
            (Sqlite3.exec db_tx "BEGIN IMMEDIATE" = Sqlite3.Rc.OK) ;
          let redirect_uri = "https://uncommitted.example.com/cb" in
          let client =
            match
              OAuth.register_client
                ~with_tx
                provider
                { client_name= Some "Uncommitted Client"
                ; redirect_uris= [redirect_uri]
                ; grant_types= None
                ; response_types= None
                ; token_endpoint_auth_method= Some "none"
                ; client_uri= None }
            with
            | OAuth.Registered c -> c
            | _ -> failwith "expected client registered in tx"
          in
          let verifier = "uncommitted-tx-verifier-0123456789abcdefghijklmnop" in
          let prompt =
            match
              OAuth.prepare_authorization
                ~with_tx
                provider
                { user_id= 1
                ; session_id= "s-tx"
                ; client_id= client.client_id
                ; redirect_uri
                ; response_type= "code"
                ; scope= "mcp:read offline_access"
                ; state= "st-tx"
                ; code_challenge= OAuth.s256_challenge verifier
                ; code_challenge_method= "S256"
                ; resource= "https://app.example.com/mcp" }
            with
            | OAuth.Prompt p -> p
            | _ -> failwith "expected prompt seeing uncommitted client"
          in
          check
            "prepare_authorization via ~with_tx sees uncommitted client"
            (prompt.client_id = client.client_id) ;
          let redirect_url =
            match
              OAuth.decide_authorization
                ~with_tx
                provider
                { user_id= 1
                ; session_id= "s-tx"
                ; consent_id= prompt.consent_id
                ; approve= true
                ; grants= ["mcp:read"]
                ; scope_ids= None }
            with
            | OAuth.Redirect u -> u
            | _ -> failwith "expected redirect in tx"
          in
          let code = Option.get (extract_query_param redirect_url "code") in
          let issued =
            match
              OAuth.exchange_token
                ~with_tx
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
            | _ -> failwith "expected issued token in tx"
          in
          check
            "verify_access_token via ~with_tx sees uncommitted token"
            (Option.is_some
               (OAuth.verify_access_token ~with_tx provider issued.access_token) ) ;
          check
            "list_connections via ~with_tx sees uncommitted connection"
            ( List.length (OAuth.list_connections ~with_tx provider ~user_id:1)
            = 1 ) ;
          check
            "default connection cannot see uncommitted token"
            (OAuth.verify_access_token provider issued.access_token = None) ) )

let query_int db sql params =
  let stmt = Sqlite3.prepare db sql in
  Fun.protect
    ~finally:(fun () -> ignore (Sqlite3.finalize stmt))
    (fun () ->
      List.iteri (fun i v -> ignore (Sqlite3.bind stmt (i + 1) v)) params ;
      match Sqlite3.step stmt with
      | Sqlite3.Rc.ROW -> Sqlite3.column_int stmt 0
      | _ -> failwith ("expected row for query: " ^ sql) )

let query_opt_int db sql params =
  let stmt = Sqlite3.prepare db sql in
  Fun.protect
    ~finally:(fun () -> ignore (Sqlite3.finalize stmt))
    (fun () ->
      List.iteri (fun i v -> ignore (Sqlite3.bind stmt (i + 1) v)) params ;
      match Sqlite3.step stmt with
      | Sqlite3.Rc.ROW -> (
        match Sqlite3.column stmt 0 with
        | Sqlite3.Data.NULL -> None
        | _ -> Some (Sqlite3.column_int stmt 0) )
      | _ -> failwith ("expected row for query: " ^ sql) )

let test_refresh_rejected_when_connection_offline_access_false () =
  let clock = ref 1_700_000_000 in
  let db, _, provider = make_test_provider ~clock () in
  Fun.protect
    ~finally:(fun () -> ignore (Sqlite3.db_close db))
    (fun () ->
      let redirect_uri = "https://offline-guard.example.com/cb" in
      let client = register_public_client provider ~redirect_uri () in
      let verifier = "offline-guard-verifier-0123456789abcdefghijklmnopqr" in
      let _, issued =
        complete_auth_code_flow
          provider
          ~client_id:client.client_id
          ~redirect_uri
          ~user_id:1
          ~session_id:"s-off-guard"
          ~verifier
          ~grants:["mcp:read"]
          ~scope_ids:None
          ()
      in
      let rt = Option.get issued.refresh_token in
      check
        "force offline_access=0 on connection with stored refresh token"
        ( Sqlite3.exec db "UPDATE oauth_connections SET offline_access = 0"
        = Sqlite3.Rc.OK ) ;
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
            ; refresh_token= Some rt
            ; scope= None
            ; resource= None }
        with
      | OAuth.Token_error err ->
          check
            "refresh exchange rejected with invalid_grant when offline_access \
             is false"
            (err.code = "invalid_grant")
      | _ ->
          check "refresh exchange with offline_access=false should fail" false
      ) ;
      check
        "stored refresh token was not rotated when offline_access is false"
        ( query_int
            db
            "SELECT COUNT(*) FROM oauth_refresh_tokens WHERE rotated_at IS NOT \
             NULL"
            []
        = 0 ) ;
      check
        "no replacement refresh token inserted when offline_access is false"
        (query_int db "SELECT COUNT(*) FROM oauth_refresh_tokens" [] = 1) )

let test_origin_consistency_discovery_and_validation () =
  let clock = ref 1_700_000_000 in
  let db, with_db = make_mem_db () in
  Fun.protect
    ~finally:(fun () -> ignore (Sqlite3.db_close db))
    (fun () ->
      let cfg =
        OAuth.make_config
          ~public_base_url:(fun () -> "")
          ~resource_path:"/mcp"
          ~resource_name:"Dev MCP"
          ~supported_scopes:["mcp:read"; "offline_access"]
          ~is_user_active:(fun ~user_id:_ -> true)
          ~now_s:(fun () -> !clock)
          ~with_db
          ()
      in
      let provider = OAuth.create cfg in
      let dev_origin = "https://dev.example.com" in
      let res =
        match OAuth.protected_resource_metadata ~origin:dev_origin provider with
        | `Assoc pairs -> (
          match List.assoc_opt "resource" pairs with
          | Some (`String s) -> s
          | _ -> failwith "expected resource string in PRM" )
        | _ -> failwith "expected JSON object from PRM"
      in
      check
        "PRM resource resolves from ~origin when public_base_url is blank"
        (res = "https://dev.example.com/mcp") ;
      check
        "canonical_resource ~origin matches PRM resource"
        (OAuth.canonical_resource ~origin:dev_origin provider = res) ;
      check
        "matches_resource ~origin accepts PRM resource"
        (OAuth.matches_resource ~origin:dev_origin provider res) ;
      check
        "matches_resource ~origin rejects different origin"
        (not
           (OAuth.matches_resource
              ~origin:dev_origin
              provider
              "https://other.example.com/mcp" ) ) ;
      let redirect_uri = "https://client.example.com/cb" in
      let client = register_public_client provider ~redirect_uri () in
      let verifier = "origin-dev-verifier-0123456789abcdefghijklmnopqrstuv" in
      let challenge = OAuth.s256_challenge verifier in
      let prompt =
        match
          OAuth.prepare_authorization
            ~origin:dev_origin
            provider
            { user_id= 1
            ; session_id= "s-dev"
            ; client_id= client.client_id
            ; redirect_uri
            ; response_type= "code"
            ; scope= "mcp:read offline_access"
            ; state= "st-dev"
            ; code_challenge= challenge
            ; code_challenge_method= "S256"
            ; resource= res }
        with
        | OAuth.Prompt p -> p
        | _ -> failwith "expected prompt for ~origin with blank public_base_url"
      in
      let redirect_url =
        match
          OAuth.decide_authorization
            provider
            { user_id= 1
            ; session_id= "s-dev"
            ; consent_id= prompt.consent_id
            ; approve= true
            ; grants= ["mcp:read"]
            ; scope_ids= None }
        with
        | OAuth.Redirect u -> u
        | _ -> failwith "expected redirect url"
      in
      let code = Option.get (extract_query_param redirect_url "code") in
      ( match
          OAuth.exchange_token
            ~origin:"https://other.example.com"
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
            ; resource= Some res }
        with
      | OAuth.Token_error err ->
          check
            "exchange_token rejects mismatched ~origin with invalid_target"
            (err.code = "invalid_target")
      | _ -> check "exchange_token mismatched ~origin should fail" false ) ;
      let tok1 =
        match
          OAuth.exchange_token
            ~origin:dev_origin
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
            ; resource= Some res }
        with
        | OAuth.Issued tok -> tok
        | _ -> failwith "expected issued token for matching ~origin"
      in
      check
        "verify_access_token rejects wrong ~origin"
        ( OAuth.verify_access_token
            ~origin:"https://other.example.com"
            provider
            tok1.access_token
        = None ) ;
      check
        "verify_access_token accepts matching ~origin"
        (Option.is_some
           (OAuth.verify_access_token
              ~origin:dev_origin
              provider
              tok1.access_token ) ) ;
      let tok2 =
        match
          OAuth.exchange_token
            ~origin:dev_origin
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
            ; resource= Some res }
        with
        | OAuth.Issued tok -> tok
        | _ -> failwith "expected refreshed token for matching ~origin"
      in
      check
        "refreshed access token verifies with matching ~origin"
        (Option.is_some
           (OAuth.verify_access_token
              ~origin:dev_origin
              provider
              tok2.access_token ) ) ) ;
  let db2, _, configured_provider = make_test_provider () in
  Fun.protect
    ~finally:(fun () -> ignore (Sqlite3.db_close db2))
    (fun () ->
      let spoofed = "https://spoofed.example.com" in
      check
        "configured public_base_url wins over ~origin in canonical_resource"
        ( OAuth.canonical_resource ~origin:spoofed configured_provider
        = "https://app.example.com/mcp" ) ;
      check
        "configured public_base_url wins over ~origin in matches_resource"
        (not
           (OAuth.matches_resource
              ~origin:spoofed
              configured_provider
              "https://spoofed.example.com/mcp" ) ) )

let test_eio_cooperative_busy_retry () =
  with_temp_sqlite_path (fun path ->
      let db1, with_db1 = open_wal_db path in
      let db2, with_db2 = open_wal_db path in
      Fun.protect
        ~finally:(fun () ->
          ignore (Sqlite3.exec db1 "ROLLBACK") ;
          ignore (Sqlite3.db_close db1) ;
          ignore (Sqlite3.db_close db2) )
        (fun () ->
          Eio_main.run (fun env ->
              Well.Env.set env ;
              let clock = ref 1_700_000_000 in
              let _, _, provider1 =
                make_test_provider ~clock ~db_opt:(Some (db1, with_db1)) ()
              in
              let _, _, provider2 =
                make_test_provider ~clock ~db_opt:(Some (db2, with_db2)) ()
              in
              OAuth.ensure_schema provider1 ;
              let redirect_uri = "https://eio-busy.example.com/cb" in
              let client = register_public_client provider1 ~redirect_uri () in
              let verifier =
                "eio-busy-verifier-0123456789abcdefghijklmnopqrstuv"
              in
              let challenge = OAuth.s256_challenge verifier in
              let prompt =
                match
                  OAuth.prepare_authorization
                    provider1
                    { user_id= 1
                    ; session_id= "s-eio-busy"
                    ; client_id= client.client_id
                    ; redirect_uri
                    ; response_type= "code"
                    ; scope= "mcp:read offline_access"
                    ; state= "st-eio"
                    ; code_challenge= challenge
                    ; code_challenge_method= "S256"
                    ; resource= "https://app.example.com/mcp" }
                with
                | OAuth.Prompt p -> p
                | _ -> failwith "expected prompt"
              in
              let url =
                match
                  OAuth.decide_authorization
                    provider1
                    { user_id= 1
                    ; session_id= "s-eio-busy"
                    ; consent_id= prompt.consent_id
                    ; approve= true
                    ; grants= ["mcp:read"]
                    ; scope_ids= None }
                with
                | OAuth.Redirect u -> u
                | _ -> failwith "expected redirect"
              in
              let code = Option.get (extract_query_param url "code") in
              check
                "hold write lock on db1 in same Eio domain"
                (Sqlite3.exec db1 "BEGIN IMMEDIATE" = Sqlite3.Rc.OK) ;
              let sibling_ticks = ref 0 in
              let ticks_before_release = ref 0 in
              let exchange_res = ref None in
              let cold_list_ok = ref false in
              Eio.Fiber.all
                [ (fun () ->
                    let res =
                      OAuth.exchange_token
                        provider2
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
                    in
                    exchange_res := Some res )
                ; (fun () ->
                    Well.Env.sleep 0.002 ;
                    ignore (OAuth.list_connections provider2 ~user_id:1) ;
                    cold_list_ok := true )
                ; (fun () ->
                    for _ = 1 to 4 do
                      Well.Env.sleep 0.005 ;
                      incr sibling_ticks
                    done ;
                    ticks_before_release := !sibling_ticks ;
                    check
                      "sibling fiber commits db1 to release write lock"
                      (Sqlite3.exec db1 "COMMIT" = Sqlite3.Rc.OK) ) ] ;
              check
                "cold second fiber on same provider succeeds without Mutex \
                 deadlock"
                !cold_list_ok ;
              check
                "sibling Eio fiber made progress during SQLITE_BUSY backoff"
                (!ticks_before_release = 4) ;
              check
                "exchange_token succeeded cooperatively after sibling released \
                 lock"
                ( match !exchange_res with
                | Some (OAuth.Issued _) -> true
                | _ -> false ) ) ) )

let test_rollback_journal_cancelled_schema_init () =
  let db_path = Filename.temp_file "well_oauth_rollback_init_" ".sqlite" in
  let cleanup () =
    List.iter
      (fun p ->
        if Sys.file_exists p
        then
          try Sys.remove p with
          | _ -> () )
      [db_path; db_path ^ "-journal"]
  in
  Fun.protect ~finally:cleanup (fun () ->
      Eio_main.run (fun env ->
          Well.Env.set env ;
          let db_reader = Sqlite3.db_open db_path in
          let db_shared = Sqlite3.db_open db_path in
          Fun.protect
            ~finally:(fun () ->
              ignore (Sqlite3.db_close db_shared) ;
              ignore (Sqlite3.db_close db_reader) )
            (fun () ->
              ignore (Sqlite3.exec db_reader "PRAGMA journal_mode=DELETE") ;
              ignore (Sqlite3.exec db_reader "CREATE TABLE seed (x INTEGER)") ;
              ignore (Sqlite3.exec db_shared "PRAGMA busy_timeout=0") ;
              ignore (Sqlite3.exec db_reader "BEGIN") ;
              ignore (Sqlite3.exec db_reader "SELECT * FROM seed") ;
              let with_shared : OAuth.db_runner =
                {run= (fun f -> f db_shared)}
              in
              let clock = ref 1_700_000_000 in
              let _, _, provider =
                make_test_provider
                  ~clock
                  ~db_opt:(Some (db_shared, with_shared))
                  ()
              in
              let fiber1_cancelled = ref false in
              let table_missing_after_cancel = ref false in
              let fiber2_succeeded = ref false in
              Eio.Fiber.all
                [ (fun () ->
                    try
                      Eio.Switch.run (fun sw ->
                          Eio.Fiber.fork ~sw (fun () ->
                              Well.Env.sleep 0.015 ;
                              Eio.Switch.fail sw Exit ) ;
                          OAuth.ensure_schema provider )
                    with
                    | Exit ->
                        fiber1_cancelled := true ;
                        table_missing_after_cancel :=
                          query_opt_int
                            db_reader
                            "SELECT COUNT(*) FROM sqlite_master WHERE \
                             type='table' AND name='oauth_connections'"
                            []
                          = Some 0 )
                ; (fun () ->
                    Well.Env.sleep 0.005 ;
                    ignore (OAuth.list_connections provider ~user_id:1) ;
                    fiber2_succeeded := true )
                ; (fun () ->
                    Well.Env.sleep 0.040 ;
                    ignore (Sqlite3.exec db_reader "COMMIT") ) ] ;
              check
                "rollback-journal fiber1 cancelled during COMMIT BUSY retry"
                !fiber1_cancelled ;
              check
                "schema table rolled back and absent before reader releases"
                !table_missing_after_cancel ;
              check
                "rollback-journal fiber2 serialized and initialized schema \
                 after rollback"
                !fiber2_succeeded ;
              let has_table =
                query_opt_int
                  db_shared
                  "SELECT 1 FROM sqlite_master WHERE type='table' AND \
                   name='oauth_connections'"
                  []
                = Some 1
              in
              check
                "oauth_connections table exists and committed after fiber1 \
                 rollback"
                has_table ) ) )

let test_refresh_pruning_indexed_and_legacy_migration () =
  let clock = ref 1_700_000_000 in
  let db, _, provider = make_test_provider ~clock () in
  Fun.protect
    ~finally:(fun () -> ignore (Sqlite3.db_close db))
    (fun () ->
      OAuth.ensure_schema provider ;
      let plan_lines =
        let stmt =
          Sqlite3.prepare
            db
            "EXPLAIN QUERY PLAN SELECT id FROM oauth_connections WHERE \
             refresh_expires_at IS NOT NULL AND refresh_expires_at < ? LIMIT \
             64"
        in
        Fun.protect
          ~finally:(fun () -> ignore (Sqlite3.finalize stmt))
          (fun () ->
            ignore (Sqlite3.bind stmt 1 (Sqlite3.Data.INT 1_700_000_000L)) ;
            let rec collect acc =
              match Sqlite3.step stmt with
              | Sqlite3.Rc.ROW -> collect (Sqlite3.column_text stmt 3 :: acc)
              | _ -> List.rev acc
            in
            collect [] )
      in
      let plan = String.concat "\n" plan_lines in
      let has_sub ~needle s =
        let nlen = String.length needle in
        let slen = String.length s in
        let rec loop i =
          if i + nlen > slen
          then false
          else if String.sub s i nlen = needle
          then true
          else loop (i + 1)
        in
        loop 0
      in
      check
        "refresh prune query uses oauth_connections_refresh_prune_idx"
        (has_sub ~needle:"oauth_connections_refresh_prune_idx" plan) ;
      let redirect_uri = "https://prune.example.com/cb" in
      let client = register_public_client provider ~redirect_uri () in
      let verifier = "prune-test-verifier-0123456789abcdefghijklmnopqrstuv" in
      let _, active_tok1 =
        complete_auth_code_flow
          provider
          ~client_id:client.client_id
          ~redirect_uri
          ~user_id:1
          ~session_id:"s-active"
          ~verifier
          ~grants:["mcp:read"]
          ~scope_ids:None
          ()
      in
      let _, expired_tok =
        complete_auth_code_flow
          provider
          ~client_id:client.client_id
          ~redirect_uri
          ~user_id:1
          ~session_id:"s-expired"
          ~verifier
          ~grants:["mcp:read"]
          ~scope_ids:None
          ()
      in
      let _, revoked_tok =
        complete_auth_code_flow
          provider
          ~client_id:client.client_id
          ~redirect_uri
          ~user_id:2
          ~session_id:"s-revoked"
          ~verifier
          ~grants:["mcp:read"]
          ~scope_ids:None
          ()
      in
      let revoked_conn_id =
        (List.hd (OAuth.list_connections provider ~user_id:2)).id
      in
      ignore expired_tok ;
      ignore revoked_tok ;
      check
        "revoke user 2 connection"
        (OAuth.revoke_connection
           provider
           ~user_id:2
           ~connection_id:revoked_conn_id ) ;
      let active_first_rt = Option.get active_tok1.refresh_token in
      let current_rt = ref active_first_rt in
      for _ = 1 to 6 do
        clock := !clock + (10 * 86400) ;
        match
          OAuth.exchange_token
            provider
            { grant_type= "refresh_token"
            ; client_id= client.client_id
            ; client_secret= None
            ; auth_method= "none"
            ; code= None
            ; redirect_uri= None
            ; code_verifier= None
            ; refresh_token= Some !current_rt
            ; scope= None
            ; resource= None }
        with
        | OAuth.Issued tok -> current_rt := Option.get tok.refresh_token
        | _ -> failwith "expected active family rotation to succeed"
      done ;
      let u1_conns = OAuth.list_connections provider ~user_id:1 in
      let active_conn_id, expired_conn_id =
        match u1_conns with
        | [c_expired; c_active] -> (c_active.id, c_expired.id)
        | _ -> failwith "expected 2 user 1 connections"
      in
      check
        "active family keeps all 7 refresh token rows (initial + 6 rotations)"
        ( query_int
            db
            "SELECT COUNT(*) FROM oauth_refresh_tokens WHERE connection_id = ?"
            [Sqlite3.Data.INT (Int64.of_int active_conn_id)]
        = 7 ) ;
      check
        "expired family refresh tokens pruned after grace window"
        ( query_int
            db
            "SELECT COUNT(*) FROM oauth_refresh_tokens WHERE connection_id = ?"
            [Sqlite3.Data.INT (Int64.of_int expired_conn_id)]
        = 0 ) ;
      check
        "expired family refresh_expires_at cleared to NULL after pruning"
        ( query_opt_int
            db
            "SELECT refresh_expires_at FROM oauth_connections WHERE id = ?"
            [Sqlite3.Data.INT (Int64.of_int expired_conn_id)]
        = None ) ;
      check
        "revoked family refresh tokens pruned after grace window"
        ( query_int
            db
            "SELECT COUNT(*) FROM oauth_refresh_tokens WHERE connection_id = ?"
            [Sqlite3.Data.INT (Int64.of_int revoked_conn_id)]
        = 0 ) ;
      check
        "revoked family refresh_expires_at cleared to NULL after pruning"
        ( query_opt_int
            db
            "SELECT refresh_expires_at FROM oauth_connections WHERE id = ?"
            [Sqlite3.Data.INT (Int64.of_int revoked_conn_id)]
        = None ) ;
      match
        OAuth.exchange_token
          provider
          { grant_type= "refresh_token"
          ; client_id= client.client_id
          ; client_secret= None
          ; auth_method= "none"
          ; code= None
          ; redirect_uri= None
          ; code_verifier= None
          ; refresh_token= Some active_first_rt
          ; scope= None
          ; resource= None }
      with
      | OAuth.Token_error err ->
          check
            "replaying oldest rotated token of active family still triggers \
             reuse revocation"
            (err.code = "invalid_grant")
      | _ -> check "replaying oldest rotated token should fail" false ) ;
  let db_mig, with_db_mig = make_mem_db () in
  Fun.protect
    ~finally:(fun () -> ignore (Sqlite3.db_close db_mig))
    (fun () ->
      let legacy_sql =
        {|CREATE TABLE oauth_connections (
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
          );
          CREATE TABLE oauth_refresh_tokens (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            connection_id INTEGER NOT NULL,
            token_hash TEXT UNIQUE NOT NULL,
            created_at INTEGER NOT NULL,
            expires_at INTEGER NOT NULL,
            rotated_at INTEGER,
            revoked_at INTEGER
          );
          INSERT INTO oauth_connections
            (id,owner_id,client_id,client_name,resource,grants,offline_access,created_at,last_used_at,revoked_at)
          VALUES
            (10,1,'c1','Active','https://app.example.com/mcp','["mcp:read"]',1,1000,NULL,NULL),
            (11,1,'c1','Revoked','https://app.example.com/mcp','["mcp:read"]',1,1000,NULL,1500),
            (12,1,'c1','NoRefresh','https://app.example.com/mcp','["mcp:read"]',0,1000,NULL,NULL);
          INSERT INTO oauth_refresh_tokens
            (connection_id,token_hash,created_at,expires_at,rotated_at,revoked_at)
          VALUES
            (10,'h1',1000,2000,1500,NULL),
            (10,'h2',1500,5000,NULL,NULL),
            (11,'h3',1000,5000,NULL,1500);|}
      in
      check
        "legacy tables with refresh rows created"
        (Sqlite3.exec db_mig legacy_sql = Sqlite3.Rc.OK) ;
      let _, _, mig_provider =
        make_test_provider ~db_opt:(Some (db_mig, with_db_mig)) ()
      in
      OAuth.ensure_schema mig_provider ;
      OAuth.ensure_schema mig_provider ;
      check
        "legacy migration backfills active connection refresh_expires_at to max"
        ( query_opt_int
            db_mig
            "SELECT refresh_expires_at FROM oauth_connections WHERE id = 10"
            []
        = Some 5000 ) ;
      check
        "legacy migration backfills revoked connection refresh_expires_at to \
         min(revoked_at, max_expires_at)"
        ( query_opt_int
            db_mig
            "SELECT refresh_expires_at FROM oauth_connections WHERE id = 11"
            []
        = Some 1500 ) ;
      check
        "legacy migration leaves no-refresh connection refresh_expires_at NULL"
        ( query_opt_int
            db_mig
            "SELECT refresh_expires_at FROM oauth_connections WHERE id = 12"
            []
        = None ) )

let () =
  Random.self_init () ;
  test_dcr_and_rate_limit () ;
  test_cimd_validation_and_fetch () ;
  test_ssrf_ip_is_public () ;
  test_pkce_consent_grants_scopes_and_code_replay () ;
  test_refresh_token_grant_types_matrix () ;
  test_refresh_rejected_when_connection_offline_access_false () ;
  test_refresh_rotation_reuse_and_confidential_client () ;
  test_refresh_replay_history_preserved_while_active () ;
  test_refresh_pruning_indexed_and_legacy_migration () ;
  test_inactive_user_and_connection_management () ;
  test_metadata_and_www_authenticate () ;
  test_origin_consistency_discovery_and_validation () ;
  test_scope_ids_migration_and_transactional_reset () ;
  test_concurrent_wal_token_exchange () ;
  test_eio_cooperative_busy_retry () ;
  test_rollback_journal_cancelled_schema_init () ;
  test_with_tx_uncommitted_read_consistency () ;
  Printf.printf
    "\nOAuth 2.1 Provider tests: %d passed, %d failed\n%!"
    !pass
    !fail ;
  if !fail > 0 then exit 1
