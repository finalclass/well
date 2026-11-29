let pass = ref 0
let fail = ref 0

let check name cond =
  if cond then incr pass
  else begin
    incr fail;
    Printf.eprintf "FAIL: %s\n%!" name
  end

let connect port =
  let socket = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
  try
    Unix.connect socket (Unix.ADDR_INET (Unix.inet_addr_loopback, port));
    Unix.setsockopt_float socket Unix.SO_RCVTIMEO 10.0;
    Some socket
  with Unix.Unix_error _ ->
    Unix.close socket;
    None

let free_port () =
  let socket = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
  Unix.bind socket (Unix.ADDR_INET (Unix.inet_addr_loopback, 0));
  let port =
    match Unix.getsockname socket with
    | Unix.ADDR_INET (_, port) -> port
    | _ -> failwith "no port"
  in
  Unix.close socket;
  port

let start server keep_alive =
  let directory = Filename.temp_dir "well-idle-connection" "" in
  Unix.chdir directory;
  let port = free_port () in
  let log = Unix.openfile "server.log" [O_CREAT; O_WRONLY; O_TRUNC] 0o644 in
  let pid =
    Unix.create_process server
      [| server; string_of_int port; keep_alive |]
      Unix.stdin log log
  in
  Unix.close log;
  (directory, pid, port)

let await_ready port =
  let deadline = Unix.gettimeofday () +. 30.0 in
  let rec await () =
    match connect port with
    | Some socket -> Unix.close socket
    | None when Unix.gettimeofday () < deadline ->
        Unix.sleepf 0.05;
        await ()
    | None -> failwith "server did not start"
  in
  await ();
  Unix.sleepf 1.5

let rec remove_tree path =
  match Unix.lstat path with
  | { Unix.st_kind = Unix.S_DIR; _ } ->
      Array.iter
        (fun entry -> remove_tree (Filename.concat path entry))
        (Sys.readdir path);
      Unix.rmdir path
  | _ -> Unix.unlink path
  | exception Unix.Unix_error (Unix.ENOENT, _, _) -> ()

let print_server_log directory =
  match open_in_bin (Filename.concat directory "server.log") with
  | channel ->
      prerr_string (In_channel.input_all channel);
      close_in channel
  | exception Sys_error _ -> ()

let with_server server ~keep_alive scenarios =
  let origin = Sys.getcwd () in
  let failures_before = !fail in
  let directory, pid, port = start server keep_alive in
  let finish ~failed =
    (try Unix.kill pid Sys.sigterm with Unix.Unix_error _ -> ());
    (try ignore (Unix.waitpid [] pid) with Unix.Unix_error _ -> ());
    if failed then print_server_log directory;
    Unix.chdir origin;
    remove_tree directory
  in
  match
    await_ready port;
    scenarios port
  with
  | () -> finish ~failed:(!fail > failures_before)
  | exception exn ->
      finish ~failed:true;
      raise exn

let open_connection port = Option.get (connect port)

let send_get socket path =
  let request = Printf.sprintf "GET %s HTTP/1.1\r\nHost: localhost\r\n\r\n" path in
  ignore (Unix.write_substring socket request 0 (String.length request))

type reply = Response of string | No_response

let header_end text =
  let rec find i =
    if i + 4 > String.length text then None
    else if String.sub text i 4 = "\r\n\r\n" then Some (i + 4)
    else find (i + 1)
  in
  find 0

let content_length head =
  String.split_on_char '\n' head
  |> List.find_map (fun line ->
       match String.index_opt line ':' with
       | Some i
         when String.lowercase_ascii (String.trim (String.sub line 0 i))
              = "content-length" ->
           int_of_string_opt
             (String.trim (String.sub line (i + 1) (String.length line - i - 1)))
       | _ -> None)
  |> Option.value ~default:0

let read_response socket =
  let buffer = Buffer.create 256 in
  let chunk = Bytes.create 4096 in
  let complete () =
    let text = Buffer.contents buffer in
    match header_end text with
    | Some body_start ->
        String.length text - body_start
        >= content_length (String.sub text 0 body_start)
    | None -> false
  in
  let rec loop () =
    if complete () then Response (Buffer.contents buffer)
    else
      match Unix.read socket chunk 0 (Bytes.length chunk) with
      | 0 -> No_response
      | n ->
          Buffer.add_subbytes buffer chunk 0 n;
          loop ()
      | exception Unix.Unix_error _ -> No_response
  in
  loop ()

let succeeded = function
  | Response text ->
      String.length text >= 12 && String.sub text 0 12 = "HTTP/1.1 200"
  | No_response -> false

type ending = Closed_after of float | Received_data | Hung

let await_close socket =
  let started = Unix.gettimeofday () in
  let chunk = Bytes.create 1 in
  let elapsed () = Unix.gettimeofday () -. started in
  match Unix.read socket chunk 0 1 with
  | 0 -> Closed_after (elapsed ())
  | _ -> Received_data
  | exception Unix.Unix_error ((EAGAIN | EWOULDBLOCK), _, _) -> Hung
  | exception Unix.Unix_error _ -> Closed_after (elapsed ())

let closed_within seconds = function
  | Closed_after elapsed -> elapsed < seconds
  | Received_data | Hung -> false

let connection_without_request_is_closed port =
  let socket = open_connection port in
  check "a connection that never sends a request is closed after the timeout"
    (closed_within 5.0 (await_close socket));
  Unix.close socket

let connection_idle_after_response_is_closed port =
  let socket = open_connection port in
  send_get socket "/answer";
  check "the first request on a connection is answered"
    (succeeded (read_response socket));
  check "a connection idle after its response is closed after the timeout"
    (closed_within 5.0 (await_close socket));
  Unix.close socket

let next_request_within_timeout_is_answered port =
  let socket = open_connection port in
  send_get socket "/answer";
  let first = read_response socket in
  Unix.sleepf 0.3;
  send_get socket "/answer";
  let second = read_response socket in
  check "a request sent within the timeout reuses the connection"
    (succeeded first && succeeded second);
  Unix.close socket

let request_longer_than_timeout_is_answered port =
  let socket = open_connection port in
  send_get socket "/slow/2";
  check "a request handled longer than the timeout still gets its response"
    (succeeded (read_response socket));
  Unix.close socket

let new_client_is_answered_while_idle_connections_fill_the_workers port =
  let idle = List.init 10 (fun _ -> open_connection port) in
  Unix.sleepf 0.2;
  let started = Unix.gettimeofday () in
  let socket = open_connection port in
  send_get socket "/answer";
  let reply = read_response socket in
  check "a new client is answered while idle connections fill the workers"
    (succeeded reply && Unix.gettimeofday () -. started < 5.0);
  Unix.close socket;
  List.iter Unix.close idle

let first_request_shortly_after_connecting_is_answered port =
  let socket = open_connection port in
  Unix.sleepf 0.2;
  send_get socket "/answer";
  check "with a zero keep-alive timeout the first request is still answered"
    (succeeded (read_response socket));
  check "with a zero keep-alive timeout a connection idle after its response is closed"
    (closed_within 1.0 (await_close socket));
  Unix.close socket

let connection_without_request_is_closed_by_default port =
  let socket = open_connection port in
  check
    "with a zero keep-alive timeout a connection that never sends a request is closed by the default limit"
    (closed_within 8.0 (await_close socket));
  Unix.close socket

let () =
  let server =
    let path = Sys.argv.(1) in
    if Filename.is_relative path then Filename.concat (Sys.getcwd ()) path
    else path
  in
  with_server server ~keep_alive:"1.0" (fun port ->
    connection_without_request_is_closed port;
    connection_idle_after_response_is_closed port;
    next_request_within_timeout_is_answered port;
    request_longer_than_timeout_is_answered port;
    new_client_is_answered_while_idle_connections_fill_the_workers port);
  with_server server ~keep_alive:"0.0" (fun port ->
    first_request_shortly_after_connecting_is_answered port;
    connection_without_request_is_closed_by_default port);
  Printf.printf "idle connection tests: %d passed, %d failed\n%!" !pass !fail;
  exit (if !fail > 0 then 1 else 0)
