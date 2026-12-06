type resolved_cimd =
  { client_id: string
  ; client_name: string
  ; client_uri: string
  ; redirect_uris: string list
  ; grant_types: string list
  ; response_types: string list
  ; cache_ttl_seconds: int }

open struct
  let max_body_bytes = 65536

  let max_header_bytes = 16384

  let fetch_timeout_seconds = 5.0

  let default_cache_ttl = 300

  let max_cache_ttl = 3600

  let is_private_ipv4 a b =
    a = 0
    || a = 10
    || a = 127
    || (a = 100 && b >= 64 && b <= 127)
    || (a = 169 && b = 254)
    || (a = 172 && b >= 16 && b <= 31)
    || (a = 192 && b = 168)

  let is_reserved_ipv4 a b c =
    (a = 192 && b = 0 && (c = 0 || c = 2))
    || (a = 192 && b = 88 && c = 99)
    || (a = 198 && (b = 18 || b = 19))
    || (a = 198 && b = 51 && c = 100)
    || (a = 203 && b = 0 && c = 113)
    || a >= 224

  let is_public_ipv4 a b c d =
    ignore d ;
    not (is_private_ipv4 a b || is_reserved_ipv4 a b c)

  let zero_range raw start stop =
    let rec loop i =
      if i = stop then true else Char.code raw.[i] = 0 && loop (i + 1)
    in
    loop start

  let is_v4_mapped_prefix raw =
    zero_range raw 0 10
    && Char.code raw.[10] = 0xff
    && Char.code raw.[11] = 0xff

  let is_nat64_well_known_prefix raw =
    Char.code raw.[0] = 0x00
    && Char.code raw.[1] = 0x64
    && Char.code raw.[2] = 0xff
    && Char.code raw.[3] = 0x9b
    && zero_range raw 4 12

  let is_public_ipv6 raw =
    if String.length raw <> 16
    then false
    else if is_v4_mapped_prefix raw || is_nat64_well_known_prefix raw
    then
      is_public_ipv4
        (Char.code raw.[12])
        (Char.code raw.[13])
        (Char.code raw.[14])
        (Char.code raw.[15])
    else
      let b0 = Char.code raw.[0] in
      let b1 = Char.code raw.[1] in
      let b2 = Char.code raw.[2] in
      let b3 = Char.code raw.[3] in
      let b4 = Char.code raw.[4] in
      let b5 = Char.code raw.[5] in
      let is_unspecified_loopback_or_v4_compat = zero_range raw 0 12 in
      let is_v4_translated =
        zero_range raw 0 8
        && Char.code raw.[8] = 0xff
        && Char.code raw.[9] = 0xff
        && Char.code raw.[10] = 0x00
        && Char.code raw.[11] = 0x00
      in
      let is_nat64_local_use =
        b0 = 0x00
        && b1 = 0x64
        && b2 = 0xff
        && b3 = 0x9b
        && b4 = 0x00
        && b5 = 0x01
      in
      let is_discard = b0 = 0x01 && b1 = 0x00 && zero_range raw 2 8 in
      let is_ietf_protocol = b0 = 0x20 && b1 = 0x01 && b2 land 0xfe = 0x00 in
      let is_doc = b0 = 0x20 && b1 = 0x01 && b2 = 0x0d && b3 = 0xb8 in
      let is_doc_rfc9637 = b0 = 0x3f && b1 = 0xff && b2 land 0xf0 = 0x00 in
      let is_6to4 = b0 = 0x20 && b1 = 0x02 in
      let is_ula = b0 land 0xfe = 0xfc in
      let is_link_local = b0 = 0xfe && b1 land 0xc0 = 0x80 in
      let is_site_local = b0 = 0xfe && b1 land 0xc0 = 0xc0 in
      let is_multicast = b0 = 0xff in
      let is_global_unicast = b0 land 0xe0 = 0x20 in
      is_global_unicast
      && not
           ( is_unspecified_loopback_or_v4_compat
           || is_v4_translated
           || is_nat64_local_use
           || is_discard
           || is_ietf_protocol
           || is_doc
           || is_doc_rfc9637
           || is_6to4
           || is_ula
           || is_link_local
           || is_site_local
           || is_multicast )

  let ip_is_public ip =
    let raw = (ip : Eio.Net.Ipaddr.v4v6 :> string) in
    if String.length raw = 4
    then
      is_public_ipv4
        (Char.code raw.[0])
        (Char.code raw.[1])
        (Char.code raw.[2])
        (Char.code raw.[3])
    else is_public_ipv6 raw

  let unbracket host =
    if
      String.length host >= 2
      && host.[0] = '['
      && host.[String.length host - 1] = ']'
    then String.sub host 1 (String.length host - 2)
    else host

  let is_test_origin
      ?allowed_test_origin
      (parsed : Oauth_provider_uri.parsed_uri) =
    match
      Option.bind
        allowed_test_origin
        Oauth_provider_uri.normalize_test_cimd_origin
    with
    | Some allowed -> Oauth_provider_uri.format_origin parsed = allowed
    | None -> false

  let resolve_pinned_addr
      ?allowed_test_origin
      (parsed : Oauth_provider_uri.parsed_uri) =
    let port = Oauth_provider_uri.effective_port parsed in
    let host = unbracket parsed.host in
    match
      Eio.Net.getaddrinfo_stream (Env.net ()) host ~service:(string_of_int port)
    with
    | [] -> Error "Client metadata host could not be resolved"
    | first :: _ as addrs ->
        if is_test_origin ?allowed_test_origin parsed
        then Ok first
        else
          let all_public =
            List.for_all
              (function
                | `Tcp (ip, _) -> ip_is_public ip
                | _ -> false )
              addrs
          in
          if all_public
          then Ok first
          else Error "Client metadata host resolves to a non-public address"

  module Pinned_net = struct
    type t =
      { real: [`Generic] Eio.Net.ty Eio.Resource.t
      ; allowed_addr: Eio.Net.Sockaddr.stream }

    type tag = [`Generic]

    let listen _ ~reuse_addr:_ ~reuse_port:_ ~backlog:_ ~sw:_ _ =
      invalid_arg "Pinned_net.listen unsupported"

    let connect t ~bind_to:_ ~options:_ ~sw addr =
      if addr <> t.allowed_addr
      then invalid_arg "Pinned_net: disallowed destination address"
      else
        ( Eio.Net.connect ~sw t.real t.allowed_addr
          :> [`Generic] Eio.Net.stream_socket_ty Eio.Resource.t )

    let datagram_socket _ ~reuse_addr:_ ~reuse_port:_ ~sw:_ _ =
      invalid_arg "Pinned_net.datagram_socket unsupported"

    let getaddrinfo t ~service:_ _ = [(t.allowed_addr :> Eio.Net.Sockaddr.t)]

    let getnameinfo _ _ = invalid_arg "Pinned_net.getnameinfo unsupported"
  end

  let pinned_net ~allowed_addr =
    let real = (Env.net () :> [`Generic] Eio.Net.ty Eio.Resource.t) in
    Eio.Resource.T
      ({Pinned_net.real; allowed_addr}, Eio.Net.Pi.network (module Pinned_net))

  let headers_ci headers name =
    let target = String.lowercase_ascii name in
    List.filter_map
      (fun (k, v) -> if String.lowercase_ascii k = target then Some v else None)
      headers

  let header_ci headers name =
    match headers_ci headers name with
    | first :: _ -> Some first
    | [] -> None

  let is_json_content_type headers =
    match header_ci headers "content-type" with
    | None -> false
    | Some raw -> (
      match
        String.split_on_char ';' (String.lowercase_ascii (String.trim raw))
      with
      | media :: _ ->
          let m = String.trim media in
          m = "application/json" || m = "application/oauth-client-metadata+json"
      | [] -> false )

  let parse_max_age directive =
    if String.starts_with ~prefix:"max-age=" directive
    then
      int_of_string_opt (String.sub directive 8 (String.length directive - 8))
    else None

  let parse_cache_ttl headers =
    let raw_headers = headers_ci headers "cache-control" in
    if raw_headers = []
    then default_cache_ttl
    else
      let directives =
        List.concat_map
          (fun raw ->
            String.split_on_char ',' (String.lowercase_ascii raw)
            |> List.map String.trim )
          raw_headers
      in
      if List.mem "no-store" directives || List.mem "no-cache" directives
      then 0
      else
        match List.filter_map parse_max_age directives with
        | [] -> default_cache_ttl
        | first :: rest ->
            let smallest = List.fold_left min first rest in
            max 0 (min max_cache_ttl smallest)

  exception Body_too_large

  let read_bounded_body iter =
    let buf = Buffer.create 2048 in
    try
      iter (fun chunk ->
          if Buffer.length buf + String.length chunk > max_body_bytes
          then raise Body_too_large ;
          Buffer.add_string buf chunk ) ;
      Ok (Buffer.contents buf)
    with
    | Body_too_large -> Error "Client metadata document exceeds size limit"

  let fetch_document ~allowed_addr url =
    Eio.Switch.run (fun sw ->
        let net = pinned_net ~allowed_addr in
        let status, headers, iter =
          Fetch.open_stream
            ~sw
            ~net
            ~method_:"GET"
            ~headers:
              [ ( "Accept"
                , "application/json, application/oauth-client-metadata+json" )
              ]
            ~max_header_bytes
            url
        in
        if status <> 200
        then Error "Client metadata document returned non-200 status"
        else if not (is_json_content_type headers)
        then Error "Client metadata document must be JSON"
        else
          match read_bounded_body iter with
          | Error msg -> Error msg
          | Ok body -> Ok (body, parse_cache_ttl headers) )

  let json_string_opt pairs key =
    match List.assoc_opt key pairs with
    | Some (`String s) -> Some (String.trim s)
    | _ -> None

  let json_string_list_opt pairs key =
    match List.assoc_opt key pairs with
    | None -> Ok None
    | Some (`List items) ->
        let rec collect acc = function
          | [] -> Ok (Some (List.rev acc))
          | `String s :: rest -> collect (String.trim s :: acc) rest
          | _ -> Error ("Invalid string list in " ^ key)
        in
        collect [] items
    | Some _ -> Error ("Expected array for " ^ key)

  let allowed_grant_types = ["authorization_code"; "refresh_token"]

  let validate_grant_types = function
    | None -> Ok ["authorization_code"; "refresh_token"]
    | Some grants ->
        let uniq = List.sort_uniq String.compare grants in
        if
          List.mem "authorization_code" uniq
          && List.for_all (fun g -> List.mem g allowed_grant_types) uniq
        then Ok uniq
        else Error "Unsupported grant_types in client metadata"

  let validate_response_types = function
    | None -> Ok ["code"]
    | Some types ->
        if List.sort_uniq String.compare types = ["code"]
        then Ok ["code"]
        else Error "Unsupported response_types in client metadata"

  let validate_auth_method pairs =
    match json_string_opt pairs "token_endpoint_auth_method" with
    | None
     |Some "none" ->
        Ok ()
    | Some _ ->
        Error
          "Client metadata document must use token_endpoint_auth_method none"

  let validate_redirect_uris pairs =
    match json_string_list_opt pairs "redirect_uris" with
    | Error msg -> Error msg
    | Ok None
     |Ok (Some []) ->
        Error "Client metadata document requires redirect_uris"
    | Ok (Some uris) when List.length uris > 16 ->
        Error "Client metadata document has too many redirect_uris"
    | Ok (Some uris) ->
        if List.for_all Oauth_provider_uri.valid_redirect_uri uris
        then Ok uris
        else Error "Client metadata document contains an invalid redirect_uri"

  let truncate_utf8 ~max_chars s =
    let len = String.length s in
    let rec loop idx count =
      if idx >= len || count >= max_chars
      then String.sub s 0 idx
      else
        let decoded = String.get_utf_8_uchar s idx in
        if not (Uchar.utf_decode_is_valid decoded)
        then String.sub s 0 idx
        else loop (idx + Uchar.utf_decode_length decoded) (count + 1)
    in
    String.trim (loop 0 0)

  let ( let@ ) step next =
    match step with
    | Ok value -> next value
    | Error msg -> Error msg

  let parse_json_object body =
    try
      match Yojson.Safe.from_string body with
      | `Assoc pairs -> Ok pairs
      | _ -> Error "Client metadata document must be a JSON object"
    with
    | _ -> Error "Client metadata document is not valid JSON"

  let validate_metadata ~expected_id ~cache_ttl_seconds body =
    let@ pairs = parse_json_object body in
    let@ () =
      match json_string_opt pairs "client_id" with
      | Some cid when String.equal cid expected_id -> Ok ()
      | _ -> Error "client_id in metadata document does not match URL"
    in
    let@ () = validate_auth_method pairs in
    let@ redirect_uris = validate_redirect_uris pairs in
    let@ raw_grants = json_string_list_opt pairs "grant_types" in
    let@ raw_responses = json_string_list_opt pairs "response_types" in
    let@ grant_types = validate_grant_types raw_grants in
    let@ response_types = validate_response_types raw_responses in
    let client_uri =
      Option.value ~default:"" (json_string_opt pairs "client_uri")
    in
    let@ () =
      if Oauth_provider_uri.valid_client_uri client_uri
      then Ok ()
      else Error "Invalid client_uri in client metadata"
    in
    let raw_name =
      Option.value ~default:"" (json_string_opt pairs "client_name")
    in
    let truncated_name = truncate_utf8 ~max_chars:100 raw_name in
    let client_name =
      if truncated_name <> ""
      then truncated_name
      else Oauth_provider_uri.host_of_uri expected_id
    in
    Ok
      { client_id= expected_id
      ; client_name
      ; client_uri
      ; redirect_uris
      ; grant_types
      ; response_types
      ; cache_ttl_seconds }
end

let ip_is_public = ip_is_public

let resolve ?allowed_test_origin ~client_id () =
  match Oauth_provider_uri.parse_cimd_url ?allowed_test_origin client_id with
  | None -> Error "Invalid client metadata document URL"
  | Some parsed -> (
    try
      Env.with_timeout fetch_timeout_seconds (fun () ->
          match resolve_pinned_addr ?allowed_test_origin parsed with
          | Error msg -> Error msg
          | Ok allowed_addr -> (
            match fetch_document ~allowed_addr client_id with
            | Error msg -> Error msg
            | Ok (body, cache_ttl_seconds) ->
                validate_metadata ~expected_id:client_id ~cache_ttl_seconds body
            ) )
    with
    | Eio.Cancel.Cancelled _ as exn -> raise exn
    | Eio.Time.Timeout -> Error "Client metadata document request timed out"
    | Fetch.Headers_too_large ->
        Error "Client metadata document headers exceed size limit"
    | _ -> Error "Failed to fetch client metadata document" )
