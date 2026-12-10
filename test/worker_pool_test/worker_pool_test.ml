let pass = ref 0
let fail = ref 0

let check name cond =
  if cond then incr pass
  else begin
    incr fail;
    Printf.eprintf "FAIL: %s\n%!" name
  end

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

let send_get flow path =
  let req =
    Printf.sprintf
      "GET %s HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: keep-alive\r\n\r\n"
      path
  in
  Eio.Flow.copy_string req flow

let read_http_response reader =
  let status_line = Eio.Buf_read.line reader in
  let status_line =
    if String.length status_line > 0
       && status_line.[String.length status_line - 1] = '\r'
    then String.sub status_line 0 (String.length status_line - 1)
    else status_line
  in
  let rec read_headers acc =
    let line = Eio.Buf_read.line reader in
    let line =
      if String.length line > 0 && line.[String.length line - 1] = '\r' then
        String.sub line 0 (String.length line - 1)
      else line
    in
    if line = "" then List.rev acc else read_headers (line :: acc)
  in
  let headers = read_headers [] in
  let head = String.concat "\n" headers in
  let len = content_length head in
  let body = if len > 0 then Eio.Buf_read.take len reader else "" in
  (status_line, body)

let await_until ~timeout cond =
  let deadline = Unix.gettimeofday () +. timeout in
  while (not (cond ())) && Unix.gettimeofday () < deadline do
    Well.Env.sleep 0.005
  done;
  cond ()

let test_invalid_config () =
  let rejected =
    try
      Well.max_concurrent_requests (-1);
      false
    with Invalid_argument _ -> true
  in
  check "negative max_concurrent_requests raises Invalid_argument" rejected

exception Test_done

let run_with_server ?workers f =
  try
    Well.with_test_server ~disable_cap:true ?workers (fun port ->
      f port;
      raise Test_done)
  with Test_done -> ()

let test_default_pool_keepalive_and_longpoll () =
  let poll_entered = Atomic.make 0 in
  let stream_entered = Atomic.make 0 in
  let poll_promise = ref None in
  let stream_promise = ref None in
  Well.max_concurrent_requests 0;
  Well.keep_alive_timeout 5.0;
  Well.get "/pool/fast" (fun _ -> Well.text "fast");
  Well.get "/pool/long-poll" (fun _ ->
    ignore (Atomic.fetch_and_add poll_entered 1);
    (match !poll_promise with
     | Some p -> Eio.Promise.await p
     | None -> ());
    Well.text "polled");
  Well.get "/pool/stream-poll" (fun _ ->
    Well.stream ~content_type:"text/plain" (fun write ->
      ignore (Atomic.fetch_and_add stream_entered 1);
      (match !stream_promise with
       | Some p -> Eio.Promise.await p
       | None -> ());
      write "streamed"));
  run_with_server ~workers:1 (fun port ->
    let poll_p, poll_r = Eio.Promise.create () in
    let stream_p, stream_r = Eio.Promise.create () in
    poll_promise := Some poll_p;
    stream_promise := Some stream_p;
    let url path = Printf.sprintf "http://127.0.0.1:%d%s" port path in
    let net = Well.Env.net () in
    let addr = `Tcp (Eio.Net.Ipaddr.V4.loopback, port) in
    Eio.Switch.run @@ fun sw ->
    let ka_conns =
      List.init 20 (fun _ ->
        let flow = Eio.Net.connect ~sw net addr in
        let reader = Eio.Buf_read.of_flow ~max_size:65536 flow in
        send_get flow "/pool/fast";
        let st, body = read_http_response reader in
        check "keep-alive priming request ok"
          (st = "HTTP/1.1 200 OK" && body = "fast");
        flow)
    in
    let silent_conns =
      List.init 10 (fun _ -> Eio.Net.connect ~sw net addr)
    in
    let t0 = Unix.gettimeofday () in
    let after_ka =
      try Some (Well.Env.with_timeout 1.5 (fun () -> Well.fetch (url "/pool/fast")))
      with Eio.Time.Timeout -> None
    in
    let dt_ka = Unix.gettimeofday () -. t0 in
    check "fast request succeeds despite 30 idle keep-alive/silent connections on 1 worker"
      (match after_ka with
       | Some r -> r.status = 200 && r.body = "fast" && dt_ka < 1.0
       | None -> false);
    let poll_results = Array.make 20 None in
    for i = 0 to 19 do
      Eio.Fiber.fork ~sw (fun () ->
        poll_results.(i) <- Some (Well.fetch (url "/pool/long-poll")))
    done;
    let stream_results = Array.make 10 None in
    for i = 0 to 9 do
      Eio.Fiber.fork ~sw (fun () ->
        stream_results.(i) <- Some (Well.fetch (url "/pool/stream-poll")))
    done;
    check "all 20 long-poll handlers entered wait"
      (await_until ~timeout:3.0 (fun () -> Atomic.get poll_entered = 20));
    check "all 10 streaming long-poll handlers entered wait"
      (await_until ~timeout:3.0 (fun () -> Atomic.get stream_entered = 10));
    let t1 = Unix.gettimeofday () in
    let during_poll =
      try Some (Well.Env.with_timeout 1.5 (fun () -> Well.fetch (url "/pool/fast")))
      with Eio.Time.Timeout -> None
    in
    let dt_poll = Unix.gettimeofday () -. t1 in
    check "fast request succeeds immediately while 20 long-poll + 10 stream + 30 idle connections wait"
      (match during_poll with
       | Some r -> r.status = 200 && r.body = "fast" && dt_poll < 1.0
       | None -> false);
    Eio.Promise.resolve poll_r ();
    Eio.Promise.resolve stream_r ();
    check "all 20 long-poll requests completed after release"
      (await_until ~timeout:3.0 (fun () ->
        Array.for_all (function Some r -> r.Well.status = 200 && r.body = "polled" | None -> false) poll_results));
    check "all 10 streaming long-poll requests completed after release"
      (await_until ~timeout:3.0 (fun () ->
        Array.for_all (function Some r -> r.Well.status = 200 && r.body = "streamed" | None -> false) stream_results));
    List.iter (fun f -> try Eio.Flow.close f with _ -> ()) ka_conns;
    List.iter (fun f -> try Eio.Flow.close f with _ -> ()) silent_conns)

let test_configurable_concurrency_limit () =
  let stream_entered = Atomic.make 0 in
  let gate_entered = Atomic.make 0 in
  let stream_promise = ref None in
  let gate_promise = ref None in
  Well.max_concurrent_requests 2;
  Well.keep_alive_timeout 5.0;
  Well.get "/limit/fast" (fun _ -> Well.text "ok");
  Well.get "/limit/stream" (fun _ ->
    Well.stream ~content_type:"text/plain" (fun write ->
      ignore (Atomic.fetch_and_add stream_entered 1);
      (match !stream_promise with
       | Some p -> Eio.Promise.await p
       | None -> ());
      write "done"));
  Well.get "/limit/gate" (fun _ ->
    ignore (Atomic.fetch_and_add gate_entered 1);
    (match !gate_promise with
     | Some p -> Eio.Promise.await p
     | None -> ());
    Well.text "gated");
  Fun.protect
    ~finally:(fun () -> Well.max_concurrent_requests 0)
    (fun () ->
      run_with_server ~workers:2 (fun port ->
        let stream_p, stream_r = Eio.Promise.create () in
        let gate_p, gate_r = Eio.Promise.create () in
        stream_promise := Some stream_p;
        gate_promise := Some gate_p;
        let url path = Printf.sprintf "http://127.0.0.1:%d%s" port path in
        let net = Well.Env.net () in
        let addr = `Tcp (Eio.Net.Ipaddr.V4.loopback, port) in
        Eio.Switch.run @@ fun sw ->
        let ka_conns =
          List.init 6 (fun _ ->
            let flow = Eio.Net.connect ~sw net addr in
            let reader = Eio.Buf_read.of_flow ~max_size:65536 flow in
            send_get flow "/limit/fast";
            ignore (read_http_response reader);
            flow)
        in
        let stream_results = Array.make 6 None in
        for i = 0 to 5 do
          Eio.Fiber.fork ~sw (fun () ->
            stream_results.(i) <- Some (Well.fetch (url "/limit/stream")))
        done;
        check "streaming connections entered under concurrency limit 2"
          (await_until ~timeout:3.0 (fun () -> Atomic.get stream_entered = 6));
        let t0 = Unix.gettimeofday () in
        let fast =
          try Some (Well.Env.with_timeout 1.5 (fun () -> Well.fetch (url "/limit/fast")))
          with Eio.Time.Timeout -> None
        in
        let dt = Unix.gettimeofday () -. t0 in
        check "fast request not blocked by 6 idle keep-alive + 6 streaming connections with limit=2"
          (match fast with
           | Some r -> r.status = 200 && r.body = "ok" && dt < 1.0
           | None -> false);
        let gate_results = Array.make 2 None in
        for i = 0 to 1 do
          Eio.Fiber.fork ~sw (fun () ->
            gate_results.(i) <- Some (Well.fetch (url "/limit/gate")))
        done;
        check "two gated requests entered active slots"
          (await_until ~timeout:3.0 (fun () -> Atomic.get gate_entered = 2));
        let third_done = Atomic.make false in
        let third_result = ref None in
        Eio.Fiber.fork ~sw (fun () ->
          let r = Well.fetch (url "/limit/fast") in
          third_result := Some r;
          Atomic.set third_done true);
        Well.Env.sleep 0.12;
        check "third active request waits while max_concurrent_requests=2 slots are busy"
          (not (Atomic.get third_done));
        Eio.Promise.resolve gate_r ();
        Eio.Promise.resolve stream_r ();
        check "third request finishes once a slot is freed"
          (await_until ~timeout:3.0 (fun () -> Atomic.get third_done));
        check "third request returned 200"
          (match !third_result with Some r -> r.status = 200 && r.body = "ok" | None -> false);
        check "gated requests completed"
          (await_until ~timeout:3.0 (fun () ->
            Array.for_all (function Some r -> r.Well.status = 200 && r.body = "gated" | None -> false) gate_results));
        check "stream requests completed"
          (await_until ~timeout:3.0 (fun () ->
            Array.for_all (function Some r -> r.Well.status = 200 && r.body = "done" | None -> false) stream_results));
        List.iter (fun f -> try Eio.Flow.close f with _ -> ()) ka_conns))

let test_fiber_isolated_request_id () =
  Well.max_concurrent_requests 0;
  Well.get "/rid/slow" (fun _ ->
    let before = Well.Middleware.current_request_id () in
    Well.Env.sleep 0.08;
    let after = Well.Middleware.current_request_id () in
    Well.text
      (Printf.sprintf "%s:%s"
         (Option.value before ~default:"none")
         (Option.value after ~default:"none")));
  Well.get "/rid/fast" (fun _ ->
    let rid = Option.value (Well.Middleware.current_request_id ()) ~default:"none" in
    Well.text rid);
  run_with_server ~workers:1 (fun port ->
    let url path = Printf.sprintf "http://127.0.0.1:%d%s" port path in
    Eio.Switch.run @@ fun sw ->
    let slow_resp = ref None in
    Eio.Fiber.fork ~sw (fun () ->
      slow_resp :=
        Some (Well.fetch ~headers:[("X-Request-ID", "rid-alpha")] (url "/rid/slow")));
    Well.Env.sleep 0.02;
    let fast_resp =
      Well.fetch ~headers:[("X-Request-ID", "rid-beta")] (url "/rid/fast")
    in
    check "fast request sees its own fiber rid"
      (fast_resp.status = 200 && fast_resp.body = "rid-beta");
    check "slow request completed"
      (await_until ~timeout:2.0 (fun () -> !slow_resp <> None));
    check "slow request rid preserved across fiber yield on single worker"
      (match !slow_resp with
       | Some r -> r.status = 200 && r.body = "rid-alpha:rid-alpha"
       | None -> false))

let () =
  test_invalid_config ();
  test_fiber_isolated_request_id ();
  test_default_pool_keepalive_and_longpoll ();
  test_configurable_concurrency_limit ();
  Printf.printf "worker pool tests: %d passed, %d failed\n%!" !pass !fail;
  exit (if !fail > 0 then 1 else 0)
