(** HTTP/1.1 request parsing and response writing. *)

open Types

(* ── Exceptions ──────────────────────────────────────────────────── *)

exception Body_too_large
exception Body_budget_exceeded
exception Headers_too_large
exception Invalid_header of string

(* ── Request parsing ─────────────────────────────────────────────── *)

let read_line_crlf reader =
  let line = Eio.Buf_read.line reader in
  if String.length line > 0 && line.[String.length line - 1] = '\r' then
    String.sub line 0 (String.length line - 1)
  else line

let parse_request_line reader =
  let line =
    try read_line_crlf reader
    with Eio.Buf_read.Buffer_limit_exceeded -> raise Headers_too_large
  in
  match String.split_on_char ' ' line with
  | [ meth; path; _version ] -> (meth, path)
  | _ -> ("GET", "/")

let _max_header_count = 100
let _max_header_bytes = 64 * 1024

let parse_headers reader =
  let rec go acc count total_bytes =
    let line =
      try read_line_crlf reader
      with Eio.Buf_read.Buffer_limit_exceeded -> raise Headers_too_large
    in
    if line = "" then List.rev acc
    else
      let total_bytes = total_bytes + String.length line + 2 in
      let count = count + 1 in
      if count > _max_header_count || total_bytes > _max_header_bytes then
        raise Headers_too_large
      else
        match String.index_opt line ':' with
        | None -> go acc count total_bytes
        | Some i ->
            let name = String.sub line 0 i |> String.lowercase_ascii in
            let value =
              String.sub line (i + 1) (String.length line - i - 1)
              |> String.trim
            in
            go ((name, value) :: acc) count total_bytes
  in
  go [] 0 0

let body_chunk_size = 65536

let read_exact_incremental ?on_reserve reader len =
  if len <= 0 then ""
  else if len <= body_chunk_size then begin
    (match on_reserve with Some f -> f len | None -> ());
    Eio.Buf_read.take len reader
  end else
    let rec loop rem acc =
      if rem <= 0 then String.concat "" (List.rev acc)
      else
        let step = min body_chunk_size rem in
        (match on_reserve with Some f -> f step | None -> ());
        let chunk = Eio.Buf_read.take step reader in
        loop (rem - step) (chunk :: acc)
    in
    loop len []

let read_chunked_body ~max_body_size ?on_reserve reader =
  let total = ref 0 in
  let rec read_chunk_slices rem acc =
    if rem <= 0 then acc
    else
      let step = min body_chunk_size rem in
      (match on_reserve with Some f -> f step | None -> ());
      let slice = Eio.Buf_read.take step reader in
      read_chunk_slices (rem - step) (slice :: acc)
  in
  let rec loop acc =
    let line = read_line_crlf reader in
    let size_str =
      match String.index_opt line ';' with
      | Some i -> String.sub line 0 i
      | None -> line
    in
    match int_of_string_opt ("0x" ^ String.trim size_str) with
    | None | Some 0 -> String.concat "" (List.rev acc)
    | Some n ->
        if n < 0 then String.concat "" (List.rev acc)
        else begin
          total := !total + n;
          if !total > max_body_size then raise Body_too_large;
          let acc = read_chunk_slices n acc in
          (try ignore (read_line_crlf reader) with _ -> ());
          loop acc
        end
  in
  loop []

let read_body ~max_body_size ?on_reserve reader headers =
  let is_chunked =
    match List.assoc_opt "transfer-encoding" headers with
    | Some v -> String.lowercase_ascii (String.trim v) = "chunked"
    | None -> false
  in
  if is_chunked then read_chunked_body ~max_body_size ?on_reserve reader
  else
    match List.assoc_opt "content-length" headers with
    | None -> ""
    | Some len_str -> (
        match int_of_string_opt len_str with
        | None -> ""
        | Some len ->
            if len <= 0 then ""
            else if len > max_body_size then raise Body_too_large
            else read_exact_incremental ?on_reserve reader len)

(* ── Response writing ────────────────────────────────────────────── *)

let status_text = function
  | 200 -> "OK"
  | 201 -> "Created"
  | 204 -> "No Content"
  | 206 -> "Partial Content"
  | 301 -> "Moved Permanently"
  | 302 -> "Found"
  | 304 -> "Not Modified"
  | 400 -> "Bad Request"
  | 401 -> "Unauthorized"
  | 403 -> "Forbidden"
  | 404 -> "Not Found"
  | 405 -> "Method Not Allowed"
  | 408 -> "Request Timeout"
  | 413 -> "Payload Too Large"
  | 415 -> "Unsupported Media Type"
  | 416 -> "Range Not Satisfiable"
  | 429 -> "Too Many Requests"
  | 431 -> "Request Header Fields Too Large"
  | 500 -> "Internal Server Error"
  | 502 -> "Bad Gateway"
  | 503 -> "Service Unavailable"
  | code -> string_of_int code

let has_header name headers =
  List.exists (fun (k, _) -> String.lowercase_ascii k = name) headers

let is_tchar = function
  | '0' .. '9'
  | 'a' .. 'z'
  | 'A' .. 'Z'
  | '!' | '#' | '$' | '%' | '&' | '\'' | '*' | '+' | '-' | '.' | '^' | '_'
  | '`' | '|' | '~' ->
      true
  | _ -> false

let is_valid_header_name name =
  String.length name > 0 && String.for_all is_tchar name

let is_valid_header_value value =
  not (String.exists (fun c -> c = '\r' || c = '\n' || c = '\000') value)

let validate_header name value =
  if not (is_valid_header_name name) then
    raise (Invalid_header (Printf.sprintf "invalid header name: %S" name));
  if not (is_valid_header_value value) then
    raise (Invalid_header (Printf.sprintf "invalid header value for %s" name))

let write_all flow data =
  if String.length data > 0 then
    Eio.Flow.write flow [ Cstruct.of_string data ]

let write_response ?(keep_alive=false) ?(head=false) flow resolved =
  let buf =
    Buffer.create (256 + if head then 0 else String.length resolved.r_body)
  in
  Buffer.add_string buf
    (Printf.sprintf "HTTP/1.1 %d %s\r\n" resolved.r_status
       (status_text resolved.r_status));
  List.iter
    (fun (k, v) ->
      validate_header k v;
      Buffer.add_string buf (Printf.sprintf "%s: %s\r\n" k v))
    resolved.r_headers;
  if not (head && has_header "content-length" resolved.r_headers) then
    Buffer.add_string buf
      (Printf.sprintf "Content-Length: %d\r\n"
         (String.length resolved.r_body));
  if keep_alive then
    Buffer.add_string buf "Connection: keep-alive\r\n"
  else
    Buffer.add_string buf "Connection: close\r\n";
  Buffer.add_string buf "\r\n";
  if not head then Buffer.add_string buf resolved.r_body;
  write_all flow (Buffer.contents buf)

let write_stream_body ?(head=false) flow cfg extra_headers =
  let all_headers = cfg.stream_headers @ extra_headers in
  let fixed_length = has_header "content-length" all_headers in
  let buf = Buffer.create 256 in
  Buffer.add_string buf
    (Printf.sprintf "HTTP/1.1 %d %s\r\n" cfg.stream_status
       (status_text cfg.stream_status));
  if not (has_header "content-type" all_headers) then begin
    validate_header "Content-Type" cfg.stream_content_type;
    Buffer.add_string buf
      (Printf.sprintf "Content-Type: %s\r\n" cfg.stream_content_type)
  end;
  if (not fixed_length) && not head then
    Buffer.add_string buf "Transfer-Encoding: chunked\r\n";
  List.iter
    (fun (k, v) ->
      validate_header k v;
      Buffer.add_string buf (Printf.sprintf "%s: %s\r\n" k v))
    all_headers;
  Buffer.add_string buf "Connection: close\r\n";
  Buffer.add_string buf "\r\n";
  write_all flow (Buffer.contents buf);
  if not head then begin
    if fixed_length then
      cfg.stream_fn (fun data -> write_all flow data)
    else begin
      let write_chunk data =
        if String.length data > 0 then begin
          let chunk =
            Printf.sprintf "%x\r\n%s\r\n" (String.length data) data
          in
          write_all flow chunk
        end
      in
      match
        try
          cfg.stream_fn write_chunk;
          `Ok
        with exn -> `Fail exn
      with
      | `Ok -> write_all flow "0\r\n\r\n"
      | `Fail exn -> raise exn
    end
  end

let write_stream_response ?(head=false) flow cfg extra_headers =
  match cfg.stream_open with
  | None -> write_stream_body ~head flow cfg extra_headers
  | Some open_fn ->
      Eio.Switch.run @@ fun sw ->
        match open_fn sw with
        | Stream_reject resp ->
            write_response ~keep_alive:false ~head flow (resolve resp)
        | Stream_accept accepted ->
            write_stream_body ~head flow
              { stream_status = accepted.accept_status;
                stream_content_type = accepted.accept_content_type;
                stream_headers = accepted.accept_headers;
                stream_fn = accepted.accept_iter;
                stream_open = None }
              extra_headers
