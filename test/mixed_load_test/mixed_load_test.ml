let pass = ref 0
let fail = ref 0

let check name cond =
  if cond then incr pass
  else begin
    incr fail;
    Printf.eprintf "FAIL: %s\n%!" name
  end

let rec rm_rf path =
  match Unix.lstat path with
  | { Unix.st_kind = Unix.S_DIR; _ } ->
      Array.iter (fun e -> rm_rf (Filename.concat path e)) (Sys.readdir path);
      Unix.rmdir path
  | _ -> Unix.unlink path
  | exception Unix.Unix_error (Unix.ENOENT, _, _) -> ()

let contains ~needle haystack =
  let n = String.length needle and h = String.length haystack in
  let rec loop i =
    if i + n > h then false
    else if String.sub haystack i n = needle then true
    else loop (i + 1)
  in
  loop 0

let await_until ~timeout cond =
  let deadline = Unix.gettimeofday () +. timeout in
  while (not (cond ())) && Unix.gettimeofday () < deadline do
    Well.Env.sleep 0.005
  done;
  cond ()

let post_status ~net ~port ~path ~body =
  let addr = `Tcp (Eio.Net.Ipaddr.V4.loopback, port) in
  Eio.Switch.run @@ fun sw ->
  let flow = Eio.Net.connect ~sw net addr in
  let headers =
    Printf.sprintf
      "POST %s HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: %d\r\nConnection: close\r\n\r\n"
      path (String.length body)
  in
  Eio.Flow.copy_string headers flow;
  (try Eio.Flow.copy_string body flow with Eio.Io _ -> ());
  let reader = Eio.Buf_read.of_flow ~max_size:65536 flow in
  let line = Eio.Buf_read.line reader in
  let line =
    if String.length line > 0 && line.[String.length line - 1] = '\r' then
      String.sub line 0 (String.length line - 1)
    else line
  in
  line

let cookie_of headers =
  List.find_map
    (fun (k, v) ->
      if String.lowercase_ascii k = "set-cookie" then
        let pair =
          match String.index_opt v ';' with
          | Some i -> String.sub v 0 i
          | None -> v
        in
        let pair = String.trim pair in
        if String.starts_with ~prefix:"well_session=" pair then Some pair
        else None
      else None)
    headers

let extract_csrf html =
  let needle = "name=\"_csrf_token\" value=\"" in
  let n = String.length needle and h = String.length html in
  let rec find i =
    if i + n > h then None
    else if String.sub html i n = needle then
      let start = i + n in
      match String.index_from_opt html start '"' with
      | Some stop -> Some (String.sub html start (stop - start))
      | None -> None
    else find (i + 1)
  in
  find 0

exception Done

let percentile sorted p =
  let n = Array.length sorted in
  if n = 0 then 0.0
  else
    let idx = min (n - 1) (max 0 (int_of_float (ceil (p *. float_of_int n)) - 1)) in
    sorted.(idx)

let () =
  ignore Well_cap.init;
  let tmp_dir = Filename.temp_dir "well-mixed-load" "" in
  Well.Db.memory_mode := false;
  Well.Db.data_dir := tmp_dir;
  Well.max_concurrent_requests 2;
  Well.max_body_size (2 * 1024 * 1024);
  Well.max_body_memory (4 * 1024 * 1024);
  Well.keep_alive_timeout 5.0;
  let poll_entered = Atomic.make 0 in
  let poll_promise = ref None in
  Well.Service.register_handler "MixedRpc"
    { dispatch = (fun rpc _ctx _payload ->
          if rpc = "ping" then `Assoc [("pong", `Bool true)]
          else `Assoc [("error", `String "unknown")])
    ; rpcs = [{ rname = "ping"; params = []; returns = []; returns_name = "Pong" }]
    ; kind = `Service };
  Well.post "/rpc/MixedRpc/ping" (fun req ->
    Well.Session.set ~session_id:req.session_id ~key:"last_rpc" ~value:"ping";
    let res = Well.Service.dispatch_by_name "MixedRpc" "ping" `Null `Null in
    Well.json res);
  Well.get "/mixed/long-poll" (fun _ ->
    ignore (Atomic.fetch_and_add poll_entered 1);
    (match !poll_promise with Some p -> Eio.Promise.await p | None -> ());
    Well.text "polled");
  Well.post "/mixed/upload" (fun req ->
    Well.Env.sleep 0.06;
    Well.text (string_of_int (String.length req.body)));
  Well.get "/mixed/stream" (fun _ ->
    Well.stream ~content_type:"text/plain" (fun write ->
      Unix.sleepf 0.01;
      write "chunk-1";
      Well.Env.sleep 0.01;
      write "chunk-2"));
  Fun.protect
    ~finally:(fun () ->
      Well.Db.close_well_db ();
      Well.max_concurrent_requests 0;
      rm_rf tmp_dir)
    (fun () ->
      try
        Well.with_test_server ~disable_cap:false ~workers:2 (fun port ->
          let poll_p, poll_r = Eio.Promise.create () in
          poll_promise := Some poll_p;
          let url path = Printf.sprintf "http://127.0.0.1:%d%s" port path in
          let net = Well.Env.net () in
          let addr = `Tcp (Eio.Net.Ipaddr.V4.loopback, port) in
          let login_get = Well.fetch (url "/_cap/login") in
          let init_cookie = Option.get (cookie_of login_get.headers) in
          let csrf = Option.get (extract_csrf login_get.body) in
          let login_body =
            Printf.sprintf "email=cap&password=admin&_csrf_token=%s"
              (Well.url_encode csrf)
          in
          let login_post =
            Well.fetch ~method_:"POST"
              ~headers:
                [ ("Cookie", init_cookie)
                ; ("Content-Type", "application/x-www-form-urlencoded") ]
              ~body:login_body (url "/_cap/login")
          in
          check "CAP login succeeded" (login_post.status = 302 || login_post.status = 303);
          let cap_cookie =
            match cookie_of login_post.headers with
            | Some c -> c
            | None -> init_cookie
          in
          let cap_headers = [("Cookie", cap_cookie)] in
          Eio.Switch.run @@ fun sw ->
          let ka_conns =
            List.init 10 (fun _ -> Eio.Net.connect ~sw net addr)
          in
          let poll_results = Array.make 16 None in
          for i = 0 to 15 do
            Eio.Fiber.fork ~sw (fun () ->
              poll_results.(i) <- Some (Well.fetch (url "/mixed/long-poll")))
          done;
          check "all 16 long-polls active under max_concurrent_requests=2"
            (await_until ~timeout:3.0 (fun () -> Atomic.get poll_entered = 16));
          let stop_bg = Atomic.make false in
          let upload_200 = Atomic.make 0 in
          let upload_503 = Atomic.make 0 in
          let upload_other = Atomic.make 0 in
          let upload_payload = String.make (1024 * 1024) 'u' in
          for _ = 1 to 8 do
            Eio.Fiber.fork ~sw (fun () ->
              let rec loop () =
                if not (Atomic.get stop_bg) then begin
                  let st =
                    post_status ~net ~port ~path:"/mixed/upload" ~body:upload_payload
                  in
                  if st = "HTTP/1.1 200 OK" then ignore (Atomic.fetch_and_add upload_200 1)
                  else if st = "HTTP/1.1 503 Service Unavailable" then begin
                    ignore (Atomic.fetch_and_add upload_503 1);
                    Well.Env.sleep 0.005
                  end
                  else ignore (Atomic.fetch_and_add upload_other 1);
                  loop ()
                end
              in
              loop ())
          done;
          let stream_ok = Atomic.make 0 in
          for _ = 1 to 2 do
            Eio.Fiber.fork ~sw (fun () ->
              let rec loop () =
                if not (Atomic.get stop_bg) then begin
                  let r = Well.fetch (url "/mixed/stream") in
                  if r.status = 200 && r.body = "chunk-1chunk-2" then
                    ignore (Atomic.fetch_and_add stream_ok 1);
                  loop ()
                end
              in
              loop ())
          done;
          let rollups = Atomic.make 0 in
          let now_minute = Well.Metrics.minute_of (Unix.gettimeofday ()) in
          let rollup_domain =
            Domain.spawn (fun () ->
              let rec loop n =
                if not (Atomic.get stop_bg) then begin
                  let old_m = ((now_minute - (3 * 1440)) / 60 * 60) + (n mod 50) in
                  Well.Db.with_well_db (fun db ->
                    let sql =
                      Printf.sprintf
                        "INSERT OR REPLACE INTO well_http_minute (minute, class, meth, route, count, sum_us, c2xx, c4xx, c5xx, cother, b0, b1, b2, b3, b4, b5, b6, b7, b8, b9, b10, b11) VALUES (%d, 'app', 'GET', '/hist', 1, 1000, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)"
                        old_m
                    in
                    ignore (Sqlite3.exec db sql));
                  Well.Metrics.retain_at ~now_minute;
                  ignore (Atomic.fetch_and_add rollups 1);
                  Unix.sleepf 0.02;
                  loop (n + 1)
                end
              in
              loop 0)
          in
          Well.Env.sleep 0.05;
          let rpc_count = 40 in
          let latencies_ms = Array.make rpc_count 0.0 in
          let rpc_ok = ref 0 in
          for i = 0 to rpc_count - 1 do
            let t0 = Unix.gettimeofday () in
            let r =
              Well.fetch ~method_:"POST" ~headers:cap_headers ~body:"{}"
                (url "/rpc/MixedRpc/ping")
            in
            let dt_ms = (Unix.gettimeofday () -. t0) *. 1000.0 in
            latencies_ms.(i) <- dt_ms;
            if r.status = 200 && contains ~needle:"pong" r.body then incr rpc_ok
          done;
          let cap_week = Well.fetch ~headers:cap_headers (url "/_cap/metrics?window=week") in
          let cap_prev = Well.fetch ~headers:cap_headers (url "/_cap/metrics?window=prev_week") in
          Atomic.set stop_bg true;
          Domain.join rollup_domain;
          Eio.Promise.resolve poll_r ();
          Array.sort Float.compare latencies_ms;
          let min_ms = latencies_ms.(0) in
          let p50_ms = percentile latencies_ms 0.50 in
          let p95_ms = percentile latencies_ms 0.95 in
          let max_ms = latencies_ms.(rpc_count - 1) in
          Printf.printf
            "mixed load RPC latencies (%d calls): min=%.2fms p50=%.2fms p95=%.2fms max=%.2fms (uploads: 200=%d 503=%d other=%d, streams=%d, rollups=%d)\n%!"
            rpc_count min_ms p50_ms p95_ms max_ms
            (Atomic.get upload_200) (Atomic.get upload_503) (Atomic.get upload_other)
            (Atomic.get stream_ok) (Atomic.get rollups);
          check "all 40 lightweight RPC calls returned 200 under mixed load" (!rpc_ok = rpc_count);
          check "lightweight RPC p95 latency stays under 150ms under mixed load" (p95_ms < 150.0);
          check "uploads respected 4 MiB body budget (both 200 and 503 observed, no unexpected errors)"
            (Atomic.get upload_200 > 0 && Atomic.get upload_503 > 0 && Atomic.get upload_other = 0);
          check "streaming downloads succeeded concurrently" (Atomic.get stream_ok > 0);
          check "metrics rollups ran concurrently without errors" (Atomic.get rollups > 0);
          check "CAP metrics week page renders history range and MixedRpc"
            (cap_week.status = 200
             && contains ~needle:"Available history:" cap_week.body
             && contains ~needle:"MixedRpc" cap_week.body);
          check "CAP metrics prev_week page renders cleanly"
            (cap_prev.status = 200 && contains ~needle:"Available history:" cap_prev.body);
          check "all 16 long-poll requests completed cleanly after release"
            (await_until ~timeout:3.0 (fun () ->
              Array.for_all
                (function Some r -> r.Well.status = 200 && r.body = "polled" | None -> false)
                poll_results));
          List.iter (fun f -> try Eio.Flow.close f with _ -> ()) ka_conns;
          raise Done)
      with Done -> ());
  Printf.printf "mixed load tests: %d passed, %d failed\n%!" !pass !fail;
  exit (if !fail > 0 then 1 else 0)
