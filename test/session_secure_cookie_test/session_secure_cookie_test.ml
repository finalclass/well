let checks = ref 0

let check name condition =
  incr checks ;
  if not condition then failwith name

let request headers : Well.request =
  { meth= "GET"
  ; path= "/login"
  ; headers
  ; body= ""
  ; params= []
  ; query= []
  ; session_id= ""
  ; _context= [] }

let behind_https_proxy = [("x-forwarded-proto", "https")]

let set_cookies (resolved : Well.resolved) =
  List.filter_map
    (fun (name, value) ->
      if String.lowercase_ascii name = "set-cookie" then Some value else None )
    resolved.r_headers

let secure_count value =
  String.split_on_char ';' value
  |> List.filter (fun attribute ->
         String.lowercase_ascii (String.trim attribute) = "secure" )
  |> List.length

let only_cookie name resolved =
  match set_cookies resolved with
  | [value] -> value
  | values ->
      failwith
        (Printf.sprintf "%s: expected one Set-Cookie, got %d" name
           (List.length values) )

let serve headers handler =
  Well.session_middleware handler (request headers) |> Well.resolve

let ok _req = Well.text "ok"

let respond_with_cookie cookie _req = Well.text "ok" |> Well.header "Set-Cookie" cookie

let secure_once name headers handler =
  check name (secure_count (only_cookie name (serve headers handler)) = 1)

let not_secure name headers handler =
  check name (secure_count (only_cookie name (serve headers handler)) = 0)

let () =
  Eio_main.run
  @@ fun _env ->
  Mirage_crypto_rng_unix.use_default () ;
  Well.Db.memory_mode := true ;
  not_secure "first visit over plain HTTP" [] ok ;
  secure_once "first visit behind HTTPS proxy" behind_https_proxy ok ;
  secure_once "proxy scheme is case-insensitive"
    [("x-forwarded-proto", " HTTPS ")]
    ok ;
  secure_once "first proxy in the chain decides"
    [("x-forwarded-proto", "https, http")]
    ok ;
  not_secure "proxy reporting HTTP" [("x-forwarded-proto", "http")] ok ;
  let signed_in = [("cookie", "well_session=browser")] in
  let application_cookie =
    respond_with_cookie "well_session=fresh; HttpOnly; SameSite=Lax; Path=/"
  in
  secure_once "application session cookie behind HTTPS proxy"
    (signed_in @ behind_https_proxy)
    application_cookie ;
  not_secure "application session cookie over plain HTTP" signed_in
    application_cookie ;
  secure_once "cleared session cookie behind HTTPS proxy"
    (signed_in @ behind_https_proxy)
    (respond_with_cookie
       "well_session=; HttpOnly; SameSite=Lax; Path=/; Max-Age=0" ) ;
  secure_once "already secure cookie keeps one attribute"
    (signed_in @ behind_https_proxy)
    (respond_with_cookie "well_session=fresh; Path=/; Secure") ;
  check "other cookies stay untouched"
    ( only_cookie "other cookie"
        (serve
           (signed_in @ behind_https_proxy)
           (respond_with_cookie "notice=1; Path=/") )
    = "notice=1; Path=/" ) ;
  secure_once "regenerated session behind HTTPS proxy"
    (signed_in @ behind_https_proxy)
    (fun req ->
      let _regenerated, set_cookie = Well.session_regenerate req in
      set_cookie (`Redirect "/") ) ;
  secure_once "nested response behind HTTPS proxy"
    (signed_in @ behind_https_proxy)
    (fun _req ->
      `Custom
        { Well.status= Some 302
        ; headers= []
        ; body= respond_with_cookie "well_session=fresh; Path=/" () } ) ;
  let streamed =
    Well.session_middleware
      (fun _req ->
        `Stream
          { Well.stream_status= 200
          ; stream_content_type= "text/plain"
          ; stream_headers= [("Set-Cookie", "well_session=fresh; Path=/")]
          ; stream_fn= (fun _ -> ())
          ; stream_open= None } )
      (request (signed_in @ behind_https_proxy))
  in
  ( match streamed with
  | `Stream s ->
      check "streamed session cookie behind HTTPS proxy"
        (List.map (fun (_, value) -> secure_count value) s.stream_headers = [1])
  | _ -> failwith "streamed response kept its shape" ) ;
  Printf.printf "session secure cookie: %d checks passed\n" !checks
