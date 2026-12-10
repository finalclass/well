(** WebSocket implementation (RFC 6455) with frame parsing, masking, keepalive, and rate limiting. *)

(** WebSocket frame opcodes. *)
module Opcode = struct
  type t =
    | Continuation
    | Text
    | Binary
    | Close
    | Ping
    | Pong
    | Unknown of int

  let of_int = function
    | 0 -> Continuation
    | 1 -> Text
    | 2 -> Binary
    | 8 -> Close
    | 9 -> Ping
    | 10 -> Pong
    | n -> Unknown n

  let to_int = function
    | Continuation -> 0
    | Text -> 1
    | Binary -> 2
    | Close -> 8
    | Ping -> 9
    | Pong -> 10
    | Unknown n -> n
end

(** A single WebSocket frame with fin bit, opcode, and payload. *)
module Frame = struct
  type t = {
    fin : bool;
    opcode : Opcode.t;
    payload : string;
  }

  let text payload = { fin = true; opcode = Text; payload }
  let close () = { fin = true; opcode = Close; payload = "" }
  let pong payload = { fin = true; opcode = Pong; payload }
  let ping payload = { fin = true; opcode = Ping; payload }
end

(** A WebSocket connection wrapping an EIO bidirectional flow. *)
type t = {
  flow : Eio.Flow.two_way_ty Eio.Resource.t;
  reader : Eio.Buf_read.t;
  mutable closed : bool;
  mutable last_pong : float;
}

(* Private helpers *)
open struct
  let ws_magic = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

  let compute_accept_key key =
    let combined = key ^ ws_magic in
    let sha1 = Digestif.SHA1.digest_string combined in
    Base64.encode_exn (Digestif.SHA1.to_raw_string sha1)

  let read_byte reader =
    try Some (Eio.Buf_read.any_char reader |> Char.code)
    with End_of_file -> None

  let read_bytes reader n =
    if n <= 65536 then Eio.Buf_read.take n reader
    else
      let rec loop rem acc =
        if rem <= 0 then String.concat "" (List.rev acc)
        else
          let step = min 65536 rem in
          loop (rem - step) (Eio.Buf_read.take step reader :: acc)
      in
      loop n []

  let write_bytes flow str =
    Eio.Flow.write flow [ Cstruct.of_string str ]

  let unmask payload mask_key =
    let len = String.length payload in
    let result = Bytes.create len in
    for i = 0 to len - 1 do
      let masked = Char.code payload.[i] in
      let key_byte = Char.code mask_key.[i mod 4] in
      Bytes.set result i (Char.chr (masked lxor key_byte))
    done;
    Bytes.to_string result

  let make_header first_byte len =
    let buf = Buffer.create 10 in
    Buffer.add_char buf (Char.chr first_byte);
    if len < 126 then
      Buffer.add_char buf (Char.chr len)
    else if len < 65536 then begin
      Buffer.add_char buf (Char.chr 126);
      Buffer.add_char buf (Char.chr ((len lsr 8) land 0xFF));
      Buffer.add_char buf (Char.chr (len land 0xFF))
    end else begin
      Buffer.add_char buf (Char.chr 127);
      Buffer.add_char buf (Char.chr 0);
      Buffer.add_char buf (Char.chr 0);
      Buffer.add_char buf (Char.chr 0);
      Buffer.add_char buf (Char.chr 0);
      Buffer.add_char buf (Char.chr ((len lsr 24) land 0xFF));
      Buffer.add_char buf (Char.chr ((len lsr 16) land 0xFF));
      Buffer.add_char buf (Char.chr ((len lsr 8) land 0xFF));
      Buffer.add_char buf (Char.chr (len land 0xFF))
    end;
    Buffer.contents buf
end

let _max_frame_size = ref (10 * 1024 * 1024)  (* 10 MB default *)

(** Raised when a received frame exceeds the maximum frame size. *)
exception Frame_too_large

(** Read a single WebSocket frame. Returns [None] on connection close. *)
let read_frame ws =
  if ws.closed then None
  else
    match read_byte ws.reader with
    | None ->
        ws.closed <- true;
        None
    | Some first_byte ->
        let fin = (first_byte land 0x80) <> 0 in
        let opcode = Opcode.of_int (first_byte land 0x0F) in
        (match read_byte ws.reader with
         | None ->
             ws.closed <- true;
             None
         | Some second_byte ->
             let masked = (second_byte land 0x80) <> 0 in
             let payload_len = second_byte land 0x7F in
             let payload_len =
               if payload_len = 126 then
                 let bytes = read_bytes ws.reader 2 in
                 (Char.code bytes.[0] lsl 8) lor Char.code bytes.[1]
               else if payload_len = 127 then
                 let bytes = read_bytes ws.reader 8 in
                 (Char.code bytes.[4] lsl 24)
                 lor (Char.code bytes.[5] lsl 16)
                 lor (Char.code bytes.[6] lsl 8)
                 lor Char.code bytes.[7]
               else payload_len
             in
             if payload_len > !_max_frame_size then begin
               ws.closed <- true;
               raise Frame_too_large
             end;
             let mask_key =
               if masked then Some (read_bytes ws.reader 4) else None
             in
             let payload =
               if payload_len > 0 then read_bytes ws.reader payload_len
               else ""
             in
             let payload =
               match mask_key with
               | Some key -> unmask payload key
               | None -> payload
             in
             Some Frame.{ fin; opcode; payload })

(** Write a WebSocket frame. No-op if the connection is closed. *)
let write_frame ws frame =
  if ws.closed then ()
  else
    let Frame.{ fin; opcode; payload } = frame in
    let len = String.length payload in
    let first_byte = (if fin then 0x80 else 0) lor Opcode.to_int opcode in
    let header = make_header first_byte len in
    write_bytes ws.flow (header ^ payload)

(** Send a text message over the WebSocket. *)
let send ws text =
  write_frame ws (Frame.text text)

(** Send a JSON value as a text message. *)
let send_json ws json =
  send ws (Yojson.Safe.to_string json)

(** Send a close frame and mark the connection as closed. *)
let close ws =
  if not ws.closed then begin
    write_frame ws (Frame.close ());
    ws.closed <- true
  end

(** Check whether the WebSocket connection is still open. *)
let is_open ws = not ws.closed

(** Receive the next text/binary message, handling ping/pong/close internally. *)
let receive ws =
  let rec loop () =
    match read_frame ws with
    | None -> None
    | Some frame ->
        (match frame.opcode with
         | Opcode.Text -> Some frame.payload
         | Opcode.Binary -> Some frame.payload
         | Opcode.Ping ->
             write_frame ws (Frame.pong frame.payload);
             loop ()
         | Opcode.Pong ->
             ws.last_pong <- Unix.gettimeofday ();
             loop ()
         | Opcode.Close ->
             close ws;
             None
         | Opcode.Continuation -> loop ()
         | Opcode.Unknown _ -> loop ())
  in
  loop ()

(** Receive and parse the next message as JSON. Returns [None] on close or parse error. *)
let receive_json ws =
  match receive ws with
  | None -> None
  | Some text ->
      (try Some (Yojson.Safe.from_string text)
       with Yojson.Json_error _ -> None)

(** Perform the WebSocket upgrade handshake. Returns [Ok ws] or [Error reason]. *)
let handshake headers flow reader =
  let find_header name =
    List.find_map
      (fun (k, v) ->
        if String.lowercase_ascii k = String.lowercase_ascii name then Some v
        else None)
      headers
  in
  match find_header "sec-websocket-key" with
  | None -> Error "Missing Sec-WebSocket-Key header"
  | Some key ->
      let accept = compute_accept_key key in
      let response =
        "HTTP/1.1 101 Switching Protocols\r\n\
         Upgrade: websocket\r\n\
         Connection: Upgrade\r\n\
         Sec-WebSocket-Accept: " ^ accept ^ "\r\n\r\n"
      in
      write_bytes flow response;
      Ok { flow; reader; closed = false; last_pong = Unix.gettimeofday () }

(* ── Rate limiting ─────────────────────────────────────────────────── *)

(** Token-bucket rate limiter for WebSocket messages. *)
type rate_limiter = {
  mutable tokens : float;
  mutable last_refill : float;
  max_tokens : float;
  refill_rate : float;  (* tokens per second *)
}

(** Create a rate limiter with configurable burst size and refill rate (tokens/sec). *)
let create_limiter ?(max_tokens = 100.0) ?(refill_rate = 100.0) () =
  { tokens = max_tokens; last_refill = Unix.gettimeofday ();
    max_tokens; refill_rate }

(** Check and consume one token. Returns [true] if allowed, [false] if rate-limited. *)
let rate_limit_allow limiter =
  let now = Unix.gettimeofday () in
  let elapsed = now -. limiter.last_refill in
  limiter.tokens <- min limiter.max_tokens (limiter.tokens +. elapsed *. limiter.refill_rate);
  limiter.last_refill <- now;
  if limiter.tokens >= 1.0 then begin
    limiter.tokens <- limiter.tokens -. 1.0;
    true
  end else
    false

(* ── Keepalive ────────────────────────────────────────────────────── *)

(** Start a keepalive fiber that sends pings and closes on pong timeout. *)
let start_keepalive ~sw ~sleep ?(interval = 30.0) ?(timeout = 10.0) ws =
  Eio.Fiber.fork ~sw (fun () ->
    let rec loop () =
      sleep interval;
      if ws.closed then ()
      else begin
        (try write_frame ws (Frame.ping "") with _ -> ());
        sleep timeout;
        if ws.closed then ()
        else if Unix.gettimeofday () -. ws.last_pong > interval +. timeout then begin
          Log.log ~level:"warn" "ws keepalive timeout — closing";
          close ws
        end else
          loop ()
      end
    in
    loop ()
  )
