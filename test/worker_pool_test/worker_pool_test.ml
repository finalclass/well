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
      try Some (Well.Env.with_timeout 3.0 (fun () -> Well.fetch (url "/pool/fast")))
      with Eio.Time.Timeout -> None
    in
    let dt_ka = Unix.gettimeofday () -. t0 in
    check "fast request succeeds despite 30 idle keep-alive/silent connections on 1 worker"
      (match after_ka with
       | Some r -> r.status = 200 && r.body = "fast" && dt_ka < 2.5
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
      try Some (Well.Env.with_timeout 3.0 (fun () -> Well.fetch (url "/pool/fast")))
      with Eio.Time.Timeout -> None
    in
    let dt_poll = Unix.gettimeofday () -. t1 in
    check "fast request succeeds immediately while 20 long-poll + 10 stream + 30 idle connections wait"
      (match during_poll with
       | Some r -> r.status = 200 && r.body = "fast" && dt_poll < 2.5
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
  let poll_entered = Atomic.make 0 in
  let cpu_entered = Atomic.make 0 in
  let coop_entered = Atomic.make 0 in
  let stream_promise = ref None in
  let poll_promise = ref None in
  let cpu_release = Atomic.make false in
  let coop_stop = Atomic.make false in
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
  Well.get "/limit/poll" (fun _ ->
    ignore (Atomic.fetch_and_add poll_entered 1);
    (match !poll_promise with
     | Some p -> Eio.Promise.await p
     | None -> ());
    Well.text "polled");
  Well.get "/limit/cpu" (fun _ ->
    ignore (Atomic.fetch_and_add cpu_entered 1);
    while not (Atomic.get cpu_release) do
      Unix.sleepf 0.01
    done;
    Well.text "cpu");
  Well.get "/limit/coop-cpu" (fun _ ->
    ignore (Atomic.fetch_and_add coop_entered 1);
    while not (Atomic.get coop_stop) do
      Unix.sleepf 0.015;
      Eio.Fiber.yield ()
    done;
    Well.text "coop");
  Fun.protect
    ~finally:(fun () -> Well.max_concurrent_requests 0)
    (fun () ->
      run_with_server ~workers:2 (fun port ->
        let stream_p, stream_r = Eio.Promise.create () in
        let poll_p, poll_r = Eio.Promise.create () in
        stream_promise := Some stream_p;
        poll_promise := Some poll_p;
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
        let poll_results = Array.make 6 None in
        for i = 0 to 5 do
          Eio.Fiber.fork ~sw (fun () ->
            poll_results.(i) <- Some (Well.fetch (url "/limit/poll")))
        done;
        check "streaming connections entered under concurrency limit 2"
          (await_until ~timeout:3.0 (fun () -> Atomic.get stream_entered = 6));
        check "plain long-poll handlers entered under concurrency limit 2"
          (await_until ~timeout:3.0 (fun () -> Atomic.get poll_entered = 6));
        let t0 = Unix.gettimeofday () in
        let fast =
          try Some (Well.Env.with_timeout 3.0 (fun () -> Well.fetch (url "/limit/fast")))
          with Eio.Time.Timeout -> None
        in
        let dt = Unix.gettimeofday () -. t0 in
        check "fast request not blocked by 6 keep-alive + 6 stream + 6 plain long-poll with limit=2"
          (match fast with
           | Some r -> r.status = 200 && r.body = "ok" && dt < 2.5
           | None -> false);
        let coop_results = Array.make 2 None in
        for i = 0 to 1 do
          Eio.Fiber.fork ~sw (fun () ->
            coop_results.(i) <- Some (Well.fetch (url "/limit/coop-cpu")))
        done;
        check "two cooperative CPU jobs active across both domains"
          (await_until ~timeout:3.0 (fun () -> Atomic.get coop_entered = 2));
        let t_coop = Unix.gettimeofday () in
        let during_coop =
          try Some (Well.Env.with_timeout 3.0 (fun () -> Well.fetch (url "/limit/fast")))
          with Eio.Time.Timeout -> None
        in
        let dt_coop = Unix.gettimeofday () -. t_coop in
        check "lightweight request passes during long-poll with CPU busy on both domains"
          (match during_coop with
           | Some r -> r.status = 200 && r.body = "ok" && dt_coop < 2.0
           | None -> false);
        Atomic.set coop_stop true;
        check "cooperative CPU requests completed"
          (await_until ~timeout:3.0 (fun () ->
            Array.for_all (function Some r -> r.Well.status = 200 && r.body = "coop" | None -> false) coop_results));
        let cpu_results = Array.make 2 None in
        for i = 0 to 1 do
          Eio.Fiber.fork ~sw (fun () ->
            cpu_results.(i) <- Some (Well.fetch (url "/limit/cpu")))
        done;
        check "two synchronous CPU requests entered active CPU slots"
          (await_until ~timeout:3.0 (fun () -> Atomic.get cpu_entered = 2));
        let third_done = Atomic.make false in
        let third_result = ref None in
        Eio.Fiber.fork ~sw (fun () ->
          let r = Well.fetch (url "/limit/fast") in
          third_result := Some r;
          Atomic.set third_done true);
        Well.Env.sleep 0.12;
        check "third CPU request waits while max_concurrent_requests=2 CPU slots are busy"
          (not (Atomic.get third_done));
        Atomic.set cpu_release true;
        Eio.Promise.resolve poll_r ();
        Eio.Promise.resolve stream_r ();
        check "third request finishes once a CPU slot is freed"
          (await_until ~timeout:3.0 (fun () -> Atomic.get third_done));
        check "third request returned 200"
          (match !third_result with Some r -> r.status = 200 && r.body = "ok" | None -> false);
        check "CPU requests completed"
          (await_until ~timeout:3.0 (fun () ->
            Array.for_all (function Some r -> r.Well.status = 200 && r.body = "cpu" | None -> false) cpu_results));
        check "plain long-poll requests completed"
          (await_until ~timeout:3.0 (fun () ->
            Array.for_all (function Some r -> r.Well.status = 200 && r.body = "polled" | None -> false) poll_results));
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

let test_timeout_preserves_started_handler_and_cancels_prestart () =
  let worker_started = Atomic.make false in
  let release_worker = Atomic.make false in
  let worker_finished = Atomic.make false in
  let prestart_ran = Atomic.make false in
  Well.max_concurrent_requests 0;
  Well.request_timeout 0.15;
  Well.get "/timeout/sync" (fun _ ->
    Atomic.set worker_started true;
    while not (Atomic.get release_worker) do
      Unix.sleepf 0.01
    done;
    Atomic.set worker_finished true;
    Well.text "completed");
  Well.get "/timeout/prestart" (fun _ ->
    Atomic.set prestart_ran true;
    Well.text "ran");
  Fun.protect
    ~finally:(fun () ->
      Well.max_concurrent_requests 0;
      Well.request_timeout 30.0)
    (fun () ->
      run_with_server ~workers:1 (fun port ->
        let url path = Printf.sprintf "http://127.0.0.1:%d%s" port path in
        Eio.Switch.run @@ fun sw ->
        let sync_resp = ref None in
        Eio.Fiber.fork ~sw (fun () ->
          sync_resp := Some (Well.fetch (url "/timeout/sync")));
        check "sync handler started on single worker"
          (await_until ~timeout:2.0 (fun () -> Atomic.get worker_started));
        let queued = Well.fetch (url "/timeout/prestart") in
        check "queued request cancelled before start returns 408" (queued.status = 408);
        check "started sync handler has not produced premature 408 while still running"
          (!sync_resp = None && not (Atomic.get worker_finished));
        Atomic.set release_worker true;
        check "started sync handler finishes without premature 408"
          (await_until ~timeout:2.0 (fun () ->
            match !sync_resp with
            | Some r -> r.status = 200 && r.body = "completed"
            | None -> false));
        check "pre-start cancelled handler never executed"
          (not (Atomic.get prestart_ran))))

let test_sync_stream_producer_does_not_block_accept () =
  let stream_started = Atomic.make false in
  let release_stream = Atomic.make false in
  Well.max_concurrent_requests 0;
  Well.get "/stream/sync-block" (fun _ ->
    Well.stream ~content_type:"text/plain" (fun write ->
      Atomic.set stream_started true;
      while not (Atomic.get release_stream) do
        Unix.sleepf 0.01
      done;
      write "done"));
  Well.get "/stream/fast" (fun _ -> Well.text "fast");
  run_with_server ~workers:2 (fun port ->
    let url path = Printf.sprintf "http://127.0.0.1:%d%s" port path in
    Eio.Switch.run @@ fun sw ->
    let stream_resp = ref None in
    Eio.Fiber.fork ~sw (fun () ->
      stream_resp := Some (Well.fetch (url "/stream/sync-block")));
    check "sync stream callback started"
      (await_until ~timeout:2.0 (fun () -> Atomic.get stream_started));
    let fast =
      try Some (Well.Env.with_timeout 3.0 (fun () -> Well.fetch (url "/stream/fast")))
      with Eio.Time.Timeout -> None
    in
    let completed_before_release = not (Atomic.get release_stream) in
    check "new connection accepted and served while sync stream callback blocks a worker"
      (match fast with
       | Some r -> r.status = 200 && r.body = "fast" && completed_before_release
       | None -> false);
    Atomic.set release_stream true;
    check "sync stream completed"
      (await_until ~timeout:2.0 (fun () ->
        match !stream_resp with Some r -> r.status = 200 && r.body = "done" | None -> false)))

let post_status_and_headers ~net ~port ~path ~body =
  let addr = `Tcp (Eio.Net.Ipaddr.V4.loopback, port) in
  Eio.Switch.run @@ fun sw ->
  let flow = Eio.Net.connect ~sw net addr in
  let headers =
    Printf.sprintf
      "POST %s HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: %d\r\nConnection: close\r\n\r\n"
      path (String.length body)
  in
  (try
     Eio.Flow.copy_string headers flow;
     Eio.Flow.copy_string body flow
   with Eio.Io _ -> ());
  let reader = Eio.Buf_read.of_flow ~max_size:65536 flow in
  let read_crlf () =
    let line = Eio.Buf_read.line reader in
    let n = String.length line in
    if n > 0 && line.[n - 1] = '\r' then String.sub line 0 (n - 1) else line
  in
  let status = read_crlf () in
  let rec read_hdrs acc =
    let line = read_crlf () in
    if line = "" then acc
    else
      match String.index_opt line ':' with
      | Some i ->
          let k = String.lowercase_ascii (String.trim (String.sub line 0 i)) in
          let v = String.trim (String.sub line (i + 1) (String.length line - i - 1)) in
          read_hdrs ((k, v) :: acc)
      | None -> read_hdrs acc
  in
  let hdrs = read_hdrs [] in
  (status, hdrs)

let post_status ~net ~port ~path ~body =
  fst (post_status_and_headers ~net ~port ~path ~body)

let test_body_memory_and_pending_budgets () =
  let bad_body_mem =
    try Well.max_body_memory (-1); false with Invalid_argument _ -> true
  in
  let bad_pending =
    try Well.max_pending_requests (-1); false with Invalid_argument _ -> true
  in
  check "negative max_body_memory raises Invalid_argument" bad_body_mem;
  check "negative max_pending_requests raises Invalid_argument" bad_pending;
  let upload_entered = Atomic.make 0 in
  let upload_promise = ref None in
  let pending_entered = Atomic.make 0 in
  let pending_promise = ref None in
  Well.max_body_size (128 * 1024);
  Well.max_body_memory 0;
  Well.max_pending_requests 0;
  Well.post "/budget/upload" (fun req ->
    ignore (Atomic.fetch_and_add upload_entered 1);
    (match !upload_promise with Some p -> Eio.Promise.await p | None -> ());
    Well.text (string_of_int (String.length req.body)));
  Well.get "/budget/hold" (fun _ ->
    ignore (Atomic.fetch_and_add pending_entered 1);
    (match !pending_promise with Some p -> Eio.Promise.await p | None -> ());
    Well.text "held");
  Fun.protect
    ~finally:(fun () ->
      Well.max_body_size (10 * 1024 * 1024);
      Well.max_body_memory 0;
      Well.max_pending_requests 0)
    (fun () ->
      run_with_server ~workers:2 (fun port ->
        let url path = Printf.sprintf "http://127.0.0.1:%d%s" port path in
        let net = Well.Env.net () in
        let payload = String.make (64 * 1024) 'x' in
        let too_large = String.make (129 * 1024) 'z' in
        Eio.Switch.run @@ fun sw ->
        let default_ok =
          Array.init 3 (fun _ ->
            Eio.Fiber.fork_promise ~sw (fun () ->
              Well.fetch ~method_:"POST" ~body:payload (url "/budget/upload")))
        in
        check "default max_body_memory=0 and max_pending_requests=0 allow concurrent uploads without 503"
          (Array.for_all
             (fun p ->
               match Eio.Promise.await_exn p with
               | r -> r.Well.status = 200 && r.body = string_of_int (64 * 1024))
             default_ok);
        Atomic.set upload_entered 0;
        Well.max_body_memory (128 * 1024);
        Well.max_pending_requests 1024;
        let up_p, up_r = Eio.Promise.create () in
        let pend_p, pend_r = Eio.Promise.create () in
        upload_promise := Some up_p;
        pending_promise := Some pend_p;
        let st413 = post_status ~net ~port ~path:"/budget/upload" ~body:too_large in
        check "single oversized upload still returns 413"
          (st413 = "HTTP/1.1 413 Payload Too Large");
        let in_flight = Array.make 2 None in
        for i = 0 to 1 do
          Eio.Fiber.fork ~sw (fun () ->
            in_flight.(i) <-
              Some (Well.fetch ~method_:"POST" ~body:payload (url "/budget/upload")))
        done;
        check "two 64 KiB uploads fit in 128 KiB body memory budget"
          (await_until ~timeout:2.0 (fun () -> Atomic.get upload_entered = 2));
        let st503, hdrs503 = post_status_and_headers ~net ~port ~path:"/budget/upload" ~body:payload in
        check "third concurrent 64 KiB upload rejected with 503 + Retry-After + Connection: close"
          (st503 = "HTTP/1.1 503 Service Unavailable"
           && List.assoc_opt "retry-after" hdrs503 = Some "1"
           && List.assoc_opt "connection" hdrs503 = Some "close");
        let addr = `Tcp (Eio.Net.Ipaddr.V4.loopback, port) in
        let chunked_status =
          Eio.Switch.run @@ fun csw ->
          let flow = Eio.Net.connect ~sw:csw net addr in
          let req =
            "POST /budget/upload HTTP/1.1\r\nHost: 127.0.0.1\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n400\r\n"
            ^ String.make 1024 'a' ^ "\r\n0\r\n\r\n"
          in
          (try Eio.Flow.copy_string req flow with Eio.Io _ -> ());
          let reader = Eio.Buf_read.of_flow ~max_size:65536 flow in
          let st, _ = read_http_response reader in
          st
        in
        check "chunked upload over body budget rejected with 503"
          (chunked_status = "HTTP/1.1 503 Service Unavailable");
        Eio.Promise.resolve up_r ();
        check "first two uploads completed with 200"
          (await_until ~timeout:2.0 (fun () ->
            Array.for_all
              (function Some r -> r.Well.status = 200 && r.body = string_of_int (64 * 1024) | None -> false)
              in_flight));
        let after_release =
          Well.fetch ~method_:"POST" ~body:payload (url "/budget/upload")
        in
        check "body memory budget released after upload handlers finish"
          (after_release.status = 200);
        Well.max_pending_requests 2;
        let held = Array.make 2 None in
        for i = 0 to 1 do
          Eio.Fiber.fork ~sw (fun () ->
            held.(i) <- Some (Well.fetch (url "/budget/hold")))
        done;
        check "two pending requests entered"
          (await_until ~timeout:2.0 (fun () -> Atomic.get pending_entered = 2));
        let over_pending = Well.fetch (url "/budget/hold") in
        check "request beyond max_pending_requests returns 503"
          (over_pending.status = 503);
        Eio.Promise.resolve pend_r ();
        check "held pending requests completed"
          (await_until ~timeout:2.0 (fun () ->
            Array.for_all (function Some r -> r.Well.status = 200 | None -> false) held));
        let after_pending = Well.fetch (url "/budget/hold") in
        check "pending budget released after completion"
          (after_pending.status = 200)))

let test_large_multipart_uploads_and_incremental_budget () =
  let mib = 1024 * 1024 in
  Well.max_body_size (16 * mib);
  Well.max_body_memory (16 * mib);
  Well.max_pending_requests 1024;
  Well.post "/upload/part" (fun req ->
    Well.text (string_of_int (String.length req.body)));
  Well.ws "/upload/ws" (fun _ _ -> ());
  Fun.protect
    ~finally:(fun () ->
      Well.max_body_size (10 * mib);
      Well.max_body_memory 0;
      Well.max_pending_requests 0)
    (fun () ->
      run_with_server ~workers:2 (fun port ->
        let url path = Printf.sprintf "http://127.0.0.1:%d%s" port path in
        let net = Well.Env.net () in
        let addr = `Tcp (Eio.Net.Ipaddr.V4.loopback, port) in
        Eio.Switch.run @@ fun sw ->
        let exact_max = String.make (16 * mib) 'm' in
        let st_exact = post_status ~net ~port ~path:"/upload/part" ~body:exact_max in
        check "single request at exact max_body_memory (16 MiB) succeeds despite small-request headroom"
          (st_exact = "HTTP/1.1 200 OK");
        let slow_flow = Eio.Net.connect ~sw net addr in
        Eio.Flow.copy_string
          (Printf.sprintf
             "POST /upload/part HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s"
             (15 * mib) (String.make 1024 's'))
          slow_flow;
        Well.Env.sleep 0.03;
        let part_8m = String.make (8 * mib) 'p' in
        let st_inc = post_status ~net ~port ~path:"/upload/part" ~body:part_8m in
        check "incremental body reservation lets 8 MiB upload pass while slow 15 MiB client sent only 1 KiB"
          (st_inc = "HTTP/1.1 200 OK");
        (try Eio.Flow.close slow_flow with _ -> ());
        let ka_flow = Eio.Net.connect ~sw net addr in
        let ka_reader = Eio.Buf_read.of_flow ~max_size:65536 ka_flow in
        let ka_req =
          Printf.sprintf
            "POST /upload/part HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: %d\r\nConnection: keep-alive\r\n\r\n"
            (2 * mib)
        in
        Eio.Flow.copy_string ka_req ka_flow;
        Eio.Flow.copy_string (String.make (2 * mib) 'k') ka_flow;
        let st_ka1, b_ka1 = read_http_response ka_reader in
        send_get ka_flow "/upload/part";
        let st_ka2, _ = read_http_response ka_reader in
        check "keep-alive stays healthy after large body with bounded reader"
          (st_ka1 = "HTTP/1.1 200 OK" && b_ka1 = string_of_int (2 * mib)
           && st_ka2 = "HTTP/1.1 405 Method Not Allowed");
        let ws_over_flow = Eio.Net.connect ~sw net addr in
        let ws_req =
          Printf.sprintf
            "GET /upload/ws HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\nContent-Length: %d\r\n\r\n"
            (17 * mib)
        in
        (try Eio.Flow.copy_string ws_req ws_over_flow with Eio.Io _ -> ());
        let ws_reader = Eio.Buf_read.of_flow ~max_size:65536 ws_over_flow in
        let st_ws, _ = read_http_response ws_reader in
        check "WebSocket upgrade enforces body size/memory budget before 101"
          (st_ws = "HTTP/1.1 413 Payload Too Large");
        let uploaded_bytes = Atomic.make 0 in
        let saw_503 = Atomic.make 0 in
        let unexpected = Atomic.make 0 in
        let workers_done = Atomic.make 0 in
        let parts_per_file = 13 in
        let num_files = 3 in
        let upload_one_part () =
          let rec attempt tries =
            let st, hdrs =
              post_status_and_headers ~net ~port ~path:"/upload/part" ~body:part_8m
            in
            if st = "HTTP/1.1 200 OK" then
              ignore (Atomic.fetch_and_add uploaded_bytes (8 * mib))
            else if st = "HTTP/1.1 503 Service Unavailable" && tries < 40 then begin
              if List.assoc_opt "retry-after" hdrs = None then
                ignore (Atomic.fetch_and_add unexpected 1);
              ignore (Atomic.fetch_and_add saw_503 1);
              Well.Env.sleep 0.01;
              attempt (tries + 1)
            end else
              ignore (Atomic.fetch_and_add unexpected 1)
          in
          attempt 0
        in
        for _ = 1 to num_files do
          Eio.Fiber.fork ~sw (fun () ->
            for _ = 1 to parts_per_file do
              upload_one_part ()
            done;
            ignore (Atomic.fetch_and_add workers_done 1))
        done;
        check "3 parallel 104 MiB uploads in 8 MiB parts completed cleanly"
          (await_until ~timeout:20.0 (fun () -> Atomic.get workers_done = num_files));
        check "all 312 MiB uploaded with zero RST/unexpected statuses"
          (Atomic.get uploaded_bytes = num_files * parts_per_file * 8 * mib
           && Atomic.get unexpected = 0);
        Gc.full_major ();
        let live_bytes = (Gc.stat ()).live_words * (Sys.word_size / 8) in
        check "live heap stays bounded after 312 MiB parallel uploads"
          (live_bytes < 128 * mib);
        let probe = Well.fetch ~method_:"POST" ~body:"ok" (url "/upload/part") in
        check "small request succeeds cleanly after parallel 100+ MiB uploads"
          (probe.status = 200 && probe.body = "2")))

let unix_get port path =
  let sock = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
  Fun.protect
    ~finally:(fun () -> try Unix.close sock with _ -> ())
    (fun () ->
      Unix.setsockopt_float sock Unix.SO_RCVTIMEO 5.0;
      Unix.connect sock (Unix.ADDR_INET (Unix.inet_addr_loopback, port));
      let req =
        Printf.sprintf
          "GET %s HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n" path
      in
      ignore (Unix.write_substring sock req 0 (String.length req));
      let buf = Buffer.create 256 in
      let chunk = Bytes.create 1024 in
      let rec loop () =
        match Unix.read sock chunk 0 1024 with
        | 0 -> Buffer.contents buf
        | n ->
            Buffer.add_subbytes buf chunk 0 n;
            loop ()
      in
      loop ())

type _ Effect.t += Dummy_unhandled : unit Effect.t

let test_every_and_main_domain_cpu_do_not_block_http () =
  let main_dom = Domain.self () in
  let default_every_dom = Atomic.make None in
  let pool_every_dom = Atomic.make None in
  let tick_entered = Atomic.make false in
  let stop_tick = Atomic.make false in
  let calls = ref 0 in
  let unhandled_propagated =
    try
      Well.Middleware.with_request_id "rid-once" (fun () ->
        incr calls;
        Effect.perform Dummy_unhandled);
      false
    with Effect.Unhandled _ -> true
  in
  check "with_request_id outside Eio propagates Effect.Unhandled without re-running f"
    (unhandled_propagated && !calls = 1);
  Well.max_concurrent_requests 0;
  Well.get "/io/fast" (fun _ -> Well.text "fast");
  Well.every ~name:"main-dom-every" ~sleep:0.05 (fun () ->
    Atomic.set default_every_dom (Some (Domain.self ()));
    if not (Atomic.get stop_tick) then begin
      Atomic.set tick_entered true;
      let deadline = Unix.gettimeofday () +. 0.8 in
      while (not (Atomic.get stop_tick)) && Unix.gettimeofday () < deadline do
        Unix.sleepf 0.01
      done
    end);
  Well.every ~in_pool:true ~name:"pool-dom-every" ~sleep:0.05 (fun () ->
    Atomic.set pool_every_dom (Some (Domain.self ())));
  run_with_server ~workers:2 (fun port ->
    let eio_calls = ref 0 in
    let eio_unhandled =
      try
        Well.Middleware.with_request_id "rid-eio-once" (fun () ->
          incr eio_calls;
          Effect.perform Dummy_unhandled);
        false
      with Effect.Unhandled _ -> true
    in
    check "with_request_id inside Eio propagates Effect.Unhandled without re-running f"
      (eio_unhandled && !eio_calls = 1);
    let client_res = ref None in
    let client =
      Domain.spawn (fun () ->
        let deadline = Unix.gettimeofday () +. 3.0 in
        while (not (Atomic.get tick_entered)) && Unix.gettimeofday () < deadline do
          Unix.sleepf 0.005
        done;
        let t1 = Unix.gettimeofday () in
        let raw = unix_get port "/io/fast" in
        let dt = Unix.gettimeofday () -. t1 in
        let during_every = not (Atomic.get stop_tick) in
        client_res := Some (raw, dt, during_every))
    in
    Eio.Fiber.yield ();
    Domain.join client;
    Atomic.set stop_tick true;
    check "default Well.every runs on main domain"
      (match Atomic.get default_every_dom with
       | Some d -> d = main_dom
       | None -> false);
    check "opt-in Well.every ~in_pool:true runs on worker domain"
      (await_until ~timeout:3.0 (fun () ->
        match Atomic.get pool_every_dom with
        | Some d -> d <> main_dom
        | None -> false));
    check "HTTP accept and request stay responsive on I/O domain while main-domain Well.every blocks CPU"
      (match !client_res with
       | Some (raw, dt, during_every) ->
           String.starts_with ~prefix:"HTTP/1.1 200 OK" raw && during_every && dt < 0.6
       | None -> false))

let test_yielding_sleep_fiber_both_and_stream_slots () =
  let yield_entered = Atomic.make false in
  let release_yield = Atomic.make false in
  let sleep_entered = Atomic.make 0 in
  let both_entered = Atomic.make false in
  let release_both = Atomic.make false in
  let stream_entered = Atomic.make false in
  let release_stream = Atomic.make false in
  Well.max_concurrent_requests 1;
  Well.get "/slot/yield" (fun _ ->
    Well.yielding (fun () ->
      Well.Env.sleep 0.02;
      Atomic.set yield_entered true;
      while not (Atomic.get release_yield) do
        Unix.sleepf 0.01
      done);
    Well.text "yielded");
  Well.get "/slot/both" (fun _ ->
    let child_done = ref false in
    Eio.Fiber.both
      (fun () ->
        Well.yielding (fun () -> Well.Env.sleep 0.02);
        child_done := true)
      (fun () ->
        Well.yielding (fun () ->
          Atomic.set both_entered true;
          while not (Atomic.get release_both) do
            Unix.sleepf 0.01
          done));
    Well.text (if !child_done then "both-ok" else "both-bad"));
  Well.get "/slot/stream" (fun _ ->
    Well.stream ~content_type:"text/plain" (fun write ->
      Atomic.set stream_entered true;
      while not (Atomic.get release_stream) do
        Unix.sleepf 0.01
      done;
      write "stream-ok"));
  Well.get "/slot/sleep" (fun _ ->
    ignore (Atomic.fetch_and_add sleep_entered 1);
    Well.Env.sleep 2.0;
    Well.text "slept");
  Well.get "/slot/fast" (fun _ -> Well.text "fast");
  Fun.protect
    ~finally:(fun () -> Well.max_concurrent_requests 0)
    (fun () ->
      run_with_server ~workers:2 (fun port ->
        let url path = Printf.sprintf "http://127.0.0.1:%d%s" port path in
        Eio.Switch.run @@ fun sw ->
        let wait_resp = ref None in
        Eio.Fiber.fork ~sw (fun () ->
          wait_resp := Some (Well.fetch (url "/slot/yield")));
        check "Well.yielding handler entered wait after inner Env.sleep"
          (await_until ~timeout:3.0 (fun () -> Atomic.get yield_entered));
        let fast1 =
          try Some (Well.Env.with_timeout 2.0 (fun () -> Well.fetch (url "/slot/fast")))
          with Eio.Time.Timeout -> None
        in
        check "Well.yielding keeps CPU slot free across internal Eio.Time.sleep until section ends"
          (match fast1 with
           | Some r -> r.status = 200 && r.body = "fast" && not (Atomic.get release_yield)
           | None -> false);
        Atomic.set release_yield true;
        check "Well.yielding handler completed after release"
          (await_until ~timeout:3.0 (fun () ->
            match !wait_resp with Some r -> r.status = 200 && r.body = "yielded" | None -> false));
        let both_resp = ref None in
        Eio.Fiber.fork ~sw (fun () ->
          both_resp := Some (Well.fetch (url "/slot/both")));
        check "Fiber.both handler entered wait"
          (await_until ~timeout:3.0 (fun () -> Atomic.get both_entered));
        let fast2 =
          try Some (Well.Env.with_timeout 2.0 (fun () -> Well.fetch (url "/slot/fast")))
          with Eio.Time.Timeout -> None
        in
        check "Fiber.both child fiber does not corrupt parent CPU slot"
          (match fast2 with
           | Some r -> r.status = 200 && r.body = "fast" && not (Atomic.get release_both)
           | None -> false);
        Atomic.set release_both true;
        check "Fiber.both handler completed cleanly"
          (await_until ~timeout:3.0 (fun () ->
            match !both_resp with Some r -> r.status = 200 && r.body = "both-ok" | None -> false));
        let stream_resp = ref None in
        Eio.Fiber.fork ~sw (fun () ->
          stream_resp := Some (Well.fetch (url "/slot/stream")));
        check "stream producer started"
          (await_until ~timeout:3.0 (fun () -> Atomic.get stream_entered));
        let fast3 =
          try Some (Well.Env.with_timeout 2.0 (fun () -> Well.fetch (url "/slot/fast")))
          with Eio.Time.Timeout -> None
        in
        check "stream write runs outside CPU slot when limit=1"
          (match fast3 with
           | Some r -> r.status = 200 && r.body = "fast" && not (Atomic.get release_stream)
           | None -> false);
        Atomic.set release_stream true;
        check "stream response finished cleanly"
          (await_until ~timeout:3.0 (fun () ->
            match !stream_resp with Some r -> r.status = 200 && r.body = "stream-ok" | None -> false)));
      Well.max_concurrent_requests 2;
      run_with_server ~workers:2 (fun port ->
        let url path = Printf.sprintf "http://127.0.0.1:%d%s" port path in
        Eio.Switch.run @@ fun sw ->
        let sleep_resps = Array.make 3 None in
        for i = 0 to 2 do
          Eio.Fiber.fork ~sw (fun () ->
            sleep_resps.(i) <- Some (Well.fetch (url "/slot/sleep")))
        done;
        check "3 handlers entered Well.Env.sleep 2.0 under limit=2"
          (await_until ~timeout:3.0 (fun () -> Atomic.get sleep_entered = 3));
        let t0 = Unix.gettimeofday () in
        let fast4 =
          try Some (Well.Env.with_timeout 1.5 (fun () -> Well.fetch (url "/slot/fast")))
          with Eio.Time.Timeout -> None
        in
        let dt = Unix.gettimeofday () -. t0 in
        check "3x Well.Env.sleep 2.0 under limit=2 do not block fast request"
          (match fast4 with
           | Some r -> r.status = 200 && r.body = "fast" && dt < 1.0
           | None -> false);
        check "all 3 sleeping handlers completed"
          (await_until ~timeout:4.0 (fun () ->
            Array.for_all
              (function Some r -> r.Well.status = 200 && r.body = "slept" | None -> false)
              sleep_resps))))

let test_request_timeout_cancels_cooperative_handler () =
  let entered = Atomic.make false in
  let cancelled = Atomic.make false in
  let never_promise = ref None in
  Well.max_concurrent_requests 1;
  Well.request_timeout 0.15;
  Well.get "/cancel/coop" (fun _ ->
    Atomic.set entered true;
    Fun.protect
      ~finally:(fun () -> Atomic.set cancelled true)
      (fun () ->
        (match !never_promise with
         | Some p -> Eio.Promise.await p
         | None -> ());
        Well.text "never"));
  Well.get "/cancel/after" (fun _ -> Well.text "after");
  Fun.protect
    ~finally:(fun () ->
      Well.max_concurrent_requests 0;
      Well.request_timeout 30.0)
    (fun () ->
      run_with_server ~workers:2 (fun port ->
        let p, _r = Eio.Promise.create () in
        never_promise := Some p;
        let url path = Printf.sprintf "http://127.0.0.1:%d%s" port path in
        let timed = Well.fetch (url "/cancel/coop") in
        check "cooperative timeout returns 408" (timed.status = 408);
        check "cooperative handler entered before timeout" (Atomic.get entered);
        check "request_timeout cancels cooperative handler fiber on worker"
          (await_until ~timeout:3.0 (fun () -> Atomic.get cancelled));
        let after = Well.fetch (url "/cancel/after") in
        check "subsequent request succeeds after cooperative timeout cancellation"
          (after.status = 200 && after.body = "after")))

let test_exception_and_cancelled_release_resources () =
  Well.max_concurrent_requests 1;
  Well.max_pending_requests 1;
  Well.max_body_memory (64 * 1024);
  Well.post "/err/fail" (fun _ -> failwith "handler-boom");
  Well.post "/err/cancel" (fun _ -> raise (Eio.Cancel.Cancelled Exit));
  Well.post "/err/ok" (fun req -> Well.text (string_of_int (String.length req.body)));
  Fun.protect
    ~finally:(fun () ->
      Well.max_concurrent_requests 0;
      Well.max_pending_requests 0;
      Well.max_body_memory 0)
    (fun () ->
      run_with_server ~workers:2 (fun port ->
        let url path = Printf.sprintf "http://127.0.0.1:%d%s" port path in
        let body = String.make (32 * 1024) 'b' in
        let r500 = Well.fetch ~method_:"POST" ~body (url "/err/fail") in
        check "exception in handler returns 500" (r500.status = 500);
        let cancel_closed =
          try
            let r = Well.fetch ~method_:"POST" ~body (url "/err/cancel") in
            r.status <> 500
          with _ -> true
        in
        check "Cancelled escaping pipeline is not turned into 500" cancel_closed;
        let ok = Well.fetch ~method_:"POST" ~body (url "/err/ok") in
        check "CPU slot, pending limit, and body memory released after exception and Cancelled"
          (ok.status = 200 && ok.body = string_of_int (32 * 1024))))

let test_dg_heavy_cpu_alongside_fast_on_two_domains () =
  let heavy_entered = Atomic.make false in
  let release_heavy = Atomic.make false in
  let poll_entered = Atomic.make 0 in
  let poll_promise = ref None in
  Well.max_concurrent_requests 0;
  Well.keep_alive_timeout 5.0;
  Well.get "/dg/heavy" (fun _ ->
    Atomic.set heavy_entered true;
    while not (Atomic.get release_heavy) do
      Unix.sleepf 0.01
    done;
    Well.text "heavy-done");
  Well.get "/dg/poll" (fun _ ->
    ignore (Atomic.fetch_and_add poll_entered 1);
    (match !poll_promise with Some p -> Eio.Promise.await p | None -> ());
    Well.text "poll-done");
  Well.get "/dg/fast" (fun _ -> Well.text "fast-done");
  Fun.protect
    ~finally:(fun () -> Well.max_concurrent_requests 0)
    (fun () ->
      run_with_server ~workers:2 (fun port ->
        let poll_p, poll_r = Eio.Promise.create () in
        poll_promise := Some poll_p;
        let url path = Printf.sprintf "http://127.0.0.1:%d%s" port path in
        let net = Well.Env.net () in
        let addr = `Tcp (Eio.Net.Ipaddr.V4.loopback, port) in
        Eio.Switch.run @@ fun sw ->
        let ka_conns =
          List.init 10 (fun _ ->
            let flow = Eio.Net.connect ~sw net addr in
            let reader = Eio.Buf_read.of_flow ~max_size:65536 flow in
            send_get flow "/dg/fast";
            ignore (read_http_response reader);
            flow)
        in
        let poll_results = Array.make 10 None in
        for i = 0 to 9 do
          Eio.Fiber.fork ~sw (fun () ->
            poll_results.(i) <- Some (Well.fetch (url "/dg/poll")))
        done;
        check "DG scenario: 10 long-polls waiting"
          (await_until ~timeout:3.0 (fun () -> Atomic.get poll_entered = 10));
        let heavy_result = ref None in
        Eio.Fiber.fork ~sw (fun () ->
          heavy_result := Some (Well.fetch (url "/dg/heavy")));
        check "DG scenario: heavy CPU handler running on domain 1"
          (await_until ~timeout:3.0 (fun () -> Atomic.get heavy_entered));
        let fast_ok = ref 0 in
        for _ = 1 to 10 do
          let r =
            Well.Env.with_timeout 3.0 (fun () -> Well.fetch (url "/dg/fast"))
          in
          if r.status = 200 && r.body = "fast-done" then incr fast_ok
        done;
        let completed_while_heavy_running = not (Atomic.get release_heavy) in
        check "DG scenario: 10 fast requests finish on domain 2 while heavy CPU grinds domain 1"
          (!fast_ok = 10 && completed_while_heavy_running);
        Atomic.set release_heavy true;
        Eio.Promise.resolve poll_r ();
        check "DG scenario: heavy CPU request completed"
          (await_until ~timeout:3.0 (fun () ->
            match !heavy_result with
            | Some r -> r.status = 200 && r.body = "heavy-done"
            | None -> false));
        check "DG scenario: all 10 long-polls completed"
          (await_until ~timeout:3.0 (fun () ->
            Array.for_all
              (function Some r -> r.Well.status = 200 && r.body = "poll-done" | None -> false)
              poll_results));
        List.iter (fun f -> try Eio.Flow.close f with _ -> ()) ka_conns))

let test_write_timeout_and_oversized_header_431 () =
  let big_reply = String.make (16 * 1024 * 1024) 'R' in
  let big_handler_entered = Atomic.make false in
  Well.request_timeout 0.25;
  Well.get "/reg/ok" (fun _ -> Well.text "ok");
  Well.get "/reg/big-reply" (fun _ ->
    Atomic.set big_handler_entered true;
    Well.text big_reply);
  Fun.protect
    ~finally:(fun () -> Well.request_timeout 30.0)
    (fun () ->
      run_with_server ~workers:2 (fun port ->
        let net = Well.Env.net () in
        let addr = `Tcp (Eio.Net.Ipaddr.V4.loopback, port) in
        let raw_status req =
          Eio.Switch.run @@ fun sw ->
          let flow = Eio.Net.connect ~sw net addr in
          (try Eio.Flow.copy_string req flow with Eio.Io _ -> ());
          let reader = Eio.Buf_read.of_flow ~max_size:65536 flow in
          let line = Eio.Buf_read.line reader in
          let n = String.length line in
          if n > 0 && line.[n - 1] = '\r' then String.sub line 0 (n - 1) else line
        in
        let long_req_line =
          Printf.sprintf "GET /%s HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
            (String.make (150 * 1024) 'a')
        in
        check "request line > 128 KiB returns 431 instead of closing abruptly"
          (raw_status long_req_line = "HTTP/1.1 431 Request Header Fields Too Large");
        let long_header =
          Printf.sprintf "GET /reg/ok HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Huge: %s\r\n\r\n"
            (String.make (150 * 1024) 'b')
        in
        check "single header line > 128 KiB returns 431 instead of closing abruptly"
          (raw_status long_header = "HTTP/1.1 431 Request Header Fields Too Large");
        let sock = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
        Fun.protect
          ~finally:(fun () -> try Unix.close sock with _ -> ())
          (fun () ->
            Unix.setsockopt_int sock Unix.SO_RCVBUF 4096;
            Unix.connect sock (Unix.ADDR_INET (Unix.inet_addr_loopback, port));
            let req = "GET /reg/big-reply HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n" in
            ignore (Unix.write_substring sock req 0 (String.length req));
            check "stalled connection accepted and big-reply handler started (active_connections > 0)"
              (await_until ~timeout:2.0 (fun () ->
                Atomic.get big_handler_entered
                && Atomic.get Well.Telemetry.active_connections > 0));
            let t_write = Unix.gettimeofday () in
            let closed =
              await_until ~timeout:2.0 (fun () ->
                Atomic.get Well.Telemetry.active_connections = 0)
            in
            let dt = Unix.gettimeofday () -. t_write in
            check "server closes stalled buffered response write after request_timeout"
              (closed && dt >= 0.15 && dt < 2.0))))

let () =
  test_invalid_config ();
  test_yielding_sleep_fiber_both_and_stream_slots ();
  test_fiber_isolated_request_id ();
  test_every_and_main_domain_cpu_do_not_block_http ();
  test_default_pool_keepalive_and_longpoll ();
  test_configurable_concurrency_limit ();
  test_timeout_preserves_started_handler_and_cancels_prestart ();
  test_request_timeout_cancels_cooperative_handler ();
  test_exception_and_cancelled_release_resources ();
  test_sync_stream_producer_does_not_block_accept ();
  test_dg_heavy_cpu_alongside_fast_on_two_domains ();
  test_body_memory_and_pending_budgets ();
  test_large_multipart_uploads_and_incremental_budget ();
  test_write_timeout_and_oversized_header_431 ();
  Printf.printf "worker pool tests: %d passed, %d failed\n%!" !pass !fail;
  exit (if !fail > 0 then 1 else 0)
