let serve port =
  let calls = Atomic.make 0 in
  Well.max_connections 3 ;
  Well.keep_alive_timeout 45.0 ;
  Well.get "/completed" (fun _ ->
      Well.text (string_of_int (1 + Atomic.fetch_and_add calls 1)) ) ;
  Well.run ~port ~workers:2 ~disable_cap:true ()

let loopback port = `Tcp (Eio.Net.Ipaddr.V4.loopback, port)

let available_port net =
  Eio.Switch.run (fun sw ->
      let socket = Eio.Net.listen ~sw ~backlog:1 net (loopback 0) in
      match Eio.Net.listening_addr socket with
      | `Tcp (_, port) -> port
      | `Unix _ -> failwith "Expected a TCP socket" )

let request = "GET /completed HTTP/1.1\r\nHost: localhost\r\n\r\n"

let reader flow = Eio.Buf_read.of_flow ~max_size:4096 flow

let expect_ok reader ~status expected =
  if status <> "HTTP/1.1 200 OK"
  then
    failwith
      (Printf.sprintf "Expected 200 for request %s, got %s" expected status) ;
  let rec skip_headers () =
    if Eio.Buf_read.line reader <> "" then skip_headers ()
  in
  skip_headers () ;
  let body = Eio.Buf_read.take (String.length expected) reader in
  if body <> expected
  then
    failwith (Printf.sprintf "Expected handler call %s, got %s" expected body)

let expect_header_deadline clock ~request_name flow reader ~first ~next =
  let check () =
    let started = Eio.Time.Mono.now clock in
    Eio.Flow.copy_string first flow ;
    Eio.Time.Mono.sleep clock 12.0 ;
    Eio.Flow.copy_string next flow ;
    Eio.Time.Mono.sleep clock 12.0 ;
    Eio.Flow.copy_string "Accept: text/plain\r\n" flow ;
    match Eio.Buf_read.peek_char reader with
    | None ->
        let elapsed =
          Mtime.span started (Eio.Time.Mono.now clock) |> Mtime.Span.to_float_ns
        in
        if elapsed < 28e9 || elapsed > 33e9
        then
          failwith
            (Printf.sprintf
               "%s closed after %.2fs, expected about 30s"
               request_name
               (elapsed /. 1e9) )
    | Some _ -> failwith (request_name ^ " received an unexpected response")
  in
  try Eio.Time.Timeout.run_exn (Eio.Time.Timeout.seconds clock 36.0) check with
  | Eio.Time.Timeout ->
      failwith (request_name ^ " did not close by the header deadline")

let verify env ~sw port =
  let net = Eio.Stdenv.net env in
  let clock = Eio.Stdenv.mono_clock env in
  let connect () = Eio.Net.connect ~sw net (loopback port) in
  let rec connect_when_ready () =
    match connect () with
    | flow -> flow
    | exception Eio.Io (Eio.Net.E (Connection_failure _), _) ->
        Eio.Time.Mono.sleep clock 0.02 ;
        connect_when_ready ()
  in
  let timeout = Eio.Time.Timeout.seconds clock 10.0 in
  let idle, first, keep_alive, keep_alive_reader =
    Eio.Time.Timeout.run_exn timeout (fun () ->
        let idle = connect_when_ready () in
        let first = connect () in
        let keep_alive = connect () in
        let keep_alive_reader = reader keep_alive in
        Eio.Flow.copy_string (request ^ request) keep_alive ;
        expect_ok
          keep_alive_reader
          ~status:(Eio.Buf_read.line keep_alive_reader)
          "1" ;
        expect_ok
          keep_alive_reader
          ~status:(Eio.Buf_read.line keep_alive_reader)
          "2" ;
        (idle, first, keep_alive, keep_alive_reader) )
  in
  Eio.Fiber.all
    [ (fun () ->
        expect_header_deadline
          clock
          ~request_name:"First request"
          first
          (reader first)
          ~first:"GET /completed"
          ~next:" HTTP/1.1\r\nHost: localhost\r\n" )
    ; (fun () ->
        expect_header_deadline
          clock
          ~request_name:"Keep-alive request"
          keep_alive
          keep_alive_reader
          ~first:"GET /completed HTTP/1.1\r\n"
          ~next:"Host: localhost\r\n" )
    ; (fun () ->
        Eio.Time.Mono.sleep clock 32.0 ;
        Eio.Time.Timeout.run_exn timeout (fun () ->
            let reader = reader idle in
            Eio.Flow.copy_string request idle ;
            expect_ok reader ~status:(Eio.Buf_read.line reader) "3" ) ) ] ;
  let rec expect_replacement expected =
    let flow = connect () in
    let reader = reader flow in
    Eio.Flow.copy_string request flow ;
    match Eio.Buf_read.line reader with
    | status when String.starts_with ~prefix:"HTTP/1.1 503 " status ->
        Eio.Flow.close flow ;
        Eio.Time.Mono.sleep clock 0.02 ;
        expect_replacement expected
    | status -> expect_ok reader ~status expected
  in
  Eio.Time.Timeout.run_exn (Eio.Time.Timeout.seconds clock 3.0) (fun () ->
      expect_replacement "4" ;
      expect_replacement "5" )

let run () =
  Eio_main.run (fun env ->
      let directory = Filename.temp_dir "well-header-deadline" "" in
      let cwd = Eio.Path.(Eio.Stdenv.fs env / directory) in
      let executable =
        if Filename.is_relative Sys.executable_name
        then Filename.concat (Sys.getcwd ()) Sys.executable_name
        else Sys.executable_name
      in
      Fun.protect
        ~finally:(fun () -> Eio.Path.rmtree cwd)
        (fun () ->
          Eio.Switch.run (fun sw ->
              let port = available_port (Eio.Stdenv.net env) in
              let server =
                Eio.Process.spawn
                  ~sw
                  ~cwd
                  (Eio.Stdenv.process_mgr env)
                  [executable; "--server"; string_of_int port]
              in
              verify env ~sw port ;
              Eio.Process.signal server Sys.sigterm ;
              let clock = Eio.Stdenv.mono_clock env in
              Eio.Time.Timeout.run_exn
                (Eio.Time.Timeout.seconds clock 5.0)
                (fun () -> Eio.Process.await_exn server ) ) ) ;
      print_endline "HTTP request header deadline contract passed" )

let () =
  match Array.to_list Sys.argv with
  | [_; "--server"; port] -> serve (int_of_string port)
  | _ -> run ()
