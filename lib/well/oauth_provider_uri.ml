type parsed_uri =
  { scheme: string
  ; host: string
  ; port: int option
  ; path: string
  ; query: string option }

open struct
  let max_uri_length = 2048

  let has_bad_chars s =
    String.exists
      (fun c -> Char.code c <= 32 || Char.code c >= 127 || c = '\\' || c = '"')
      s

  let split_scheme s =
    if
      String.length s > 8
      && String.lowercase_ascii (String.sub s 0 8) = "https://"
    then Some ("https", String.sub s 8 (String.length s - 8))
    else if
      String.length s > 7
      && String.lowercase_ascii (String.sub s 0 7) = "http://"
    then Some ("http", String.sub s 7 (String.length s - 7))
    else None

  let split_authority_and_rest rest =
    let len = String.length rest in
    let rec find i =
      if i = len
      then (rest, "")
      else if rest.[i] = '/' || rest.[i] = '?'
      then (String.sub rest 0 i, String.sub rest i (len - i))
      else find (i + 1)
    in
    find 0

  let split_path_and_query rest =
    match String.index_opt rest '?' with
    | None -> (rest, None)
    | Some i ->
        let path = String.sub rest 0 i in
        let query = String.sub rest (i + 1) (String.length rest - i - 1) in
        (path, Some query)

  let parse_port raw =
    match int_of_string_opt raw with
    | Some p when p >= 1 && p <= 65535 && string_of_int p = raw -> Some p
    | _ -> None

  let parse_bracketed_host auth =
    match String.index_opt auth ']' with
    | None -> None
    | Some close_idx ->
        let host = String.lowercase_ascii (String.sub auth 0 (close_idx + 1)) in
        let tail =
          String.sub auth (close_idx + 1) (String.length auth - close_idx - 1)
        in
        if tail = ""
        then Some (host, None)
        else if String.length tail > 1 && tail.[0] = ':'
        then
          Option.map
            (fun p -> (host, Some p))
            (parse_port (String.sub tail 1 (String.length tail - 1)))
        else None

  let parse_plain_host auth =
    match String.index_opt auth ':' with
    | None -> Some (String.lowercase_ascii auth, None)
    | Some i ->
        let host = String.lowercase_ascii (String.sub auth 0 i) in
        let port_str = String.sub auth (i + 1) (String.length auth - i - 1) in
        if host = "" || String.contains port_str ':'
        then None
        else Option.map (fun p -> (host, Some p)) (parse_port port_str)

  let parse_authority auth =
    if auth = "" || String.contains auth '@'
    then None
    else if auth.[0] = '['
    then parse_bracketed_host auth
    else parse_plain_host auth

  let is_loopback_host = function
    | "localhost"
     |"127.0.0.1"
     |"[::1]" ->
        true
    | _ -> false

  let has_dot_segment path =
    String.split_on_char '/' path
    |> List.exists (fun seg ->
        let decoded = Url.decode seg in
        decoded = "." || decoded = ".." )

  let valid_hostname host =
    host <> ""
    && (not (String.contains host ' '))
    && (not (String.starts_with ~prefix:"." host))
    && not (String.ends_with ~suffix:"." host)

  let valid_trailing_dot_hostname host =
    String.length host > 1
    && String.ends_with ~suffix:"." host
    && valid_hostname (String.sub host 0 (String.length host - 1))

  let is_valid_trailing_dot_origin base =
    base <> ""
    && String.length base <= max_uri_length
    && (not (has_bad_chars base))
    && (not (String.contains base '#'))
    &&
    match split_scheme base with
    | None -> false
    | Some (_, rest) -> (
        let auth, path_query = split_authority_and_rest rest in
        path_query = ""
        &&
        match parse_authority auth with
        | Some (host, _) -> valid_trailing_dot_hostname host
        | None -> false )

  let is_numeric_label s =
    let len = String.length s in
    if len = 0
    then false
    else if len > 2 && s.[0] = '0' && (s.[1] = 'x' || s.[1] = 'X')
    then
      let rec all_hex i =
        if i = len
        then true
        else
          match s.[i] with
          | '0' .. '9'
           |'a' .. 'f'
           |'A' .. 'F' ->
              all_hex (i + 1)
          | _ -> false
      in
      all_hex 2
    else String.for_all (fun c -> c >= '0' && c <= '9') s

  let is_ip_literal host =
    host = ""
    || host.[0] = '['
    || String.contains host ':'
    || ( try
           ignore (Unix.inet_addr_of_string host) ;
           true
         with
      | Failure _ -> false )
    ||
    let labels = String.split_on_char '.' host in
    List.for_all is_numeric_label labels

  let is_dns_hostname host =
    (not (is_ip_literal host))
    &&
    match Domain_name.of_string host with
    | Error _ -> false
    | Ok dn -> Result.is_ok (Domain_name.host dn)
end

let strip_trailing_slash s =
  let n = String.length s in
  if n > 0 && s.[n - 1] = '/' then String.sub s 0 (n - 1) else s

let normalize_resource_path raw =
  let trimmed = String.trim raw |> strip_trailing_slash in
  if trimmed = ""
  then ""
  else if trimmed.[0] = '/'
  then trimmed
  else "/" ^ trimmed

let parse raw =
  let s = String.trim raw in
  if
    s = ""
    || String.length s > max_uri_length
    || has_bad_chars s
    || String.contains s '#'
  then None
  else
    match split_scheme s with
    | None -> None
    | Some (scheme, rest) -> (
        let auth, path_query = split_authority_and_rest rest in
        match parse_authority auth with
        | None -> None
        | Some (host, _) when not (valid_hostname host) -> None
        | Some (host, port) ->
            let path, query = split_path_and_query path_query in
            Some {scheme; host; port; path; query} )

let format_origin (u : parsed_uri) =
  let port_part =
    match u.port with
    | None -> ""
    | Some 443 when u.scheme = "https" -> ""
    | Some 80 when u.scheme = "http" -> ""
    | Some p -> ":" ^ string_of_int p
  in
  u.scheme ^ "://" ^ u.host ^ port_part

let effective_port (u : parsed_uri) =
  match u.port with
  | Some p -> p
  | None -> if u.scheme = "https" then 443 else 80

let valid_redirect_uri raw =
  match parse raw with
  | None -> false
  | Some u ->
      if u.scheme = "https"
      then true
      else u.scheme = "http" && is_loopback_host u.host

let valid_client_uri raw =
  let s = String.trim raw in
  s = "" || valid_redirect_uri s

let loopback_redirect_matches registered requested =
  match (parse registered, parse requested) with
  | Some reg, Some req ->
      reg.scheme = "http"
      && req.scheme = "http"
      && is_loopback_host reg.host
      && reg.host = req.host
      && reg.path = req.path
      && reg.query = req.query
  | _ -> false

let redirect_uri_matches ~registered ~requested =
  List.exists
    (fun uri ->
      String.equal uri requested || loopback_redirect_matches uri requested )
    registered

let origin_of_uri raw =
  match parse raw with
  | Some u -> format_origin u
  | None -> ""

let host_of_uri raw =
  match parse raw with
  | Some u -> u.host
  | None -> ""

let normalize_origin raw =
  let base = String.trim raw |> strip_trailing_slash in
  match parse base with
  | Some u -> format_origin u
  | None when is_valid_trailing_dot_origin base -> base
  | None -> ""

let canonical_resource ~origin ~resource_path =
  let origin = normalize_origin origin in
  let path = normalize_resource_path resource_path in
  if origin = "" then if path = "" then "/" else path else origin ^ path

let matches_resource ~origin ~resource_path raw =
  let trimmed = String.trim raw in
  if trimmed = ""
  then true
  else
    let expected_origin = normalize_origin origin in
    if expected_origin = ""
    then false
    else
      let path = normalize_resource_path resource_path in
      let normalized = strip_trailing_slash trimmed in
      String.equal normalized (expected_origin ^ path)
      || String.equal normalized expected_origin

let normalize_test_cimd_origin raw =
  let trimmed = String.trim raw |> strip_trailing_slash in
  match parse trimmed with
  | Some u when u.scheme = "http" && u.host = "127.0.0.1" && u.path = "" ->
      Some (format_origin u)
  | _ -> None

let is_cimd_client_id raw =
  let s = String.trim raw in
  let lower = String.lowercase_ascii s in
  String.starts_with ~prefix:"https://" lower
  || String.starts_with ~prefix:"http://" lower

let parse_cimd_url ?allowed_test_origin raw =
  match parse raw with
  | None -> None
  | Some u ->
      let path_ok =
        u.path <> "" && u.path <> "/" && not (has_dot_segment u.path)
      in
      let is_allowed_test =
        match Option.bind allowed_test_origin normalize_test_cimd_origin with
        | Some allowed -> format_origin u = allowed
        | None -> false
      in
      let origin_ok =
        is_allowed_test || (u.scheme = "https" && is_dns_hostname u.host)
      in
      if path_ok && origin_ok && Option.is_none u.query then Some u else None

let append_query_params uri params =
  let encoded =
    params
    |> List.filter (fun (_, v) -> v <> "")
    |> List.map (fun (k, v) -> Url.encode k ^ "=" ^ Url.encode v)
    |> String.concat "&"
  in
  if encoded = ""
  then uri
  else uri ^ (if String.contains uri '?' then "&" else "?") ^ encoded
