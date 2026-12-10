open Well_test

let find_http meth route rows =
  List.find_opt
    (fun (row : Well.Metrics.http_row) -> row.meth = meth && row.route = route)
    rows

let find_service rpc rows =
  List.find_opt (fun (row : Well.Metrics.service_row) -> row.rpc = rpc) rows

let cookie_of headers =
  match
    List.find_map
      (fun (k, v) ->
        if String.lowercase_ascii k = "set-cookie" then Some v else None)
      headers
  with
  | None -> None
  | Some cookie ->
      let pair =
        match String.index_opt cookie ';' with
        | Some i -> String.sub cookie 0 i
        | None -> cookie
      in
      Some (String.trim pair)

let () =
  Well.Db.memory_mode := true;
  Well.Metrics._reset ();

  describe "Metrics" (fun () ->
      describe "aggregates" (fun () ->
          it "keeps one row per route template and splits status classes" (fun () ->
              Well.Metrics._reset ();
              for _ = 1 to 100 do
                Well.Metrics.observe_http ~class_:"app" ~meth:"GET" ~route:"/users/:id"
                  ~status:200 ~us:100
              done;
              Well.Metrics.observe_http ~class_:"app" ~meth:"GET" ~route:"/users/:id"
                ~status:404 ~us:100;
              Well.Metrics.observe_http ~class_:"static" ~meth:"GET" ~route:"/assets/*"
                ~status:200 ~us:50;
              let app = Well.Metrics.http_summary ~minutes:60 in
              let users =
                List.find
                  (fun (row : Well.Metrics.http_row) -> row.route = "/users/:id")
                  app
              in
              expect users.count |> to_equal_int 101;
              expect users.c2xx |> to_equal_int 100;
              expect users.c4xx |> to_equal_int 1;
              expect users.mean_us |> to_equal_int 100;
              expect users.p95_us |> to_equal_int 1000;
              let statics =
                List.filter (fun (row : Well.Metrics.http_row) -> row.class_ = "static") app
              in
              expect (List.length statics) |> to_equal_int 1);

          it "skips a muted method until the deadline passes" (fun () ->
              Well.Metrics._reset ();
              Well.Service.register_handler "MetricsProbe"
                { dispatch = (fun rpc _ _ ->
                      if rpc = "boom" then `Assoc [("error", `String "no")]
                      else `Assoc [("ok", `Bool true)])
                ; rpcs = []
                ; kind = `Service };
              ignore (Well.Service.dispatch_by_name "MetricsProbe" "ping" `Null `Null);
              ignore (Well.Service.dispatch_by_name "MetricsProbe" "boom" `Null `Null);
              let before = Well.Metrics.service_summary ~minutes:60 in
              let ping = find_service "ping" before in
              let boom = find_service "boom" before in
              expect (match ping with Some r -> r.ok | None -> 0) |> to_equal_int 1;
              expect (match boom with Some r -> r.err | None -> 0) |> to_equal_int 1;
              Well.Metrics.mute ~service:"MetricsProbe" ~rpc:"ping"
                ~until_unix:(Unix.gettimeofday () +. 3600.);
              ignore (Well.Service.dispatch_by_name "MetricsProbe" "ping" `Null `Null);
              let during = Well.Metrics.service_summary ~minutes:60 in
              expect
                (match find_service "ping" during with Some r -> r.count | None -> 0)
                |> to_equal_int 1;
              Well.Metrics._forget_cache ();
              let restored = Well.Metrics.active_mutes () in
              expect (List.exists (fun (m : Well.Metrics.mute) -> m.rpc = "ping") restored)
                |> to_be_true;
              Well.Metrics.unmute ~service:"MetricsProbe" ~rpc:"ping";
              ignore (Well.Service.dispatch_by_name "MetricsProbe" "ping" `Null `Null);
              let after = Well.Metrics.service_summary ~minutes:60 in
              expect
                (match find_service "ping" after with Some r -> r.count | None -> 0)
                |> to_equal_int 2);

          it "leaves a disabled service unmeasured until it is enabled" (fun () ->
              Well.Metrics._reset ();
              Well.Service.register_handler "MetricsOff"
                { dispatch = (fun _ _ _ -> `Assoc [("ok", `Bool true)])
                ; rpcs = []
                ; kind = `Service };
              let count () =
                match
                  find_service "ping" (Well.Metrics.service_summary ~minutes:60)
                with
                | Some row -> row.count
                | None -> 0
              in
              ignore (Well.Service.dispatch_by_name "MetricsOff" "ping" `Null `Null);
              expect (count ()) |> to_equal_int 1;
              Well.Metrics.disable_service ~service:"MetricsOff";
              ignore (Well.Service.dispatch_by_name "MetricsOff" "ping" `Null `Null);
              expect (count ()) |> to_equal_int 1;
              Well.Metrics._forget_cache ();
              expect (Well.Metrics.service_disabled "MetricsOff") |> to_be_true;
              ignore (Well.Service.dispatch_by_name "MetricsOff" "ping" `Null `Null);
              expect (count ()) |> to_equal_int 1;
              Well.Metrics.observe_http ~class_:"app" ~meth:"GET" ~route:"/still"
                ~status:200 ~us:100;
              let http = Well.Metrics.http_summary ~minutes:60 in
              expect
                (match find_http "GET" "/still" http with Some row -> row.count | None -> 0)
                |> to_equal_int 1;
              Well.Metrics.enable_service ~service:"MetricsOff";
              ignore (Well.Service.dispatch_by_name "MetricsOff" "ping" `Null `Null);
              expect (count ()) |> to_equal_int 2);

          it "records ok and error outcomes for local service calls" (fun () ->
              Well.Metrics._reset ();
              let value =
                Well.Service.call_local ~service:"LocalProbe" ~rpc:"ok_op" (fun () -> 42)
              in
              expect value |> to_equal_int 42;
              let raised =
                try
                  ignore
                    (Well.Service.call_local ~service:"LocalProbe" ~rpc:"err_op"
                       (fun () -> failwith "boom"));
                  false
                with Failure msg -> msg = "boom"
              in
              expect raised |> to_be_true;
              let rows = Well.Metrics.service_summary ~minutes:60 in
              let ok_row = find_service "ok_op" rows in
              let err_row = find_service "err_op" rows in
              expect (match ok_row with Some r -> r.ok | None -> 0) |> to_equal_int 1;
              expect (match err_row with Some r -> r.err | None -> 0) |> to_equal_int 1));

      describe "retention and hourly rollup" (fun () ->
          let count_rows table =
            Well.Db.with_well_db (fun db ->
                let stmt = Sqlite3.prepare db ("SELECT COUNT(*) FROM " ^ table) in
                Fun.protect
                  ~finally:(fun () -> ignore (Sqlite3.finalize stmt))
                  (fun () ->
                    match Sqlite3.step stmt with
                    | Sqlite3.Rc.ROW -> (
                        match Sqlite3.column stmt 0 with
                        | Sqlite3.Data.INT n -> Int64.to_int n
                        | _ -> 0)
                    | _ -> 0))
          in
          let exec_sql sql =
            Well.Db.with_well_db (fun db ->
                match Sqlite3.exec db sql with
                | Sqlite3.Rc.OK -> ()
                | rc -> failwith (Sqlite3.Rc.to_string rc ^ ": " ^ Sqlite3.errmsg db))
          in
          let insert_http_min ~minute ~route ~count ~sum_us ~c2xx ~c4xx ~c5xx ~b_idx =
            let buckets =
              String.concat ", "
                (List.init 12 (fun i -> if i = b_idx then string_of_int count else "0"))
            in
            exec_sql
              (Printf.sprintf
                 "INSERT INTO well_http_minute (minute, class, meth, route, count, sum_us, c2xx, c4xx, c5xx, cother, b0, b1, b2, b3, b4, b5, b6, b7, b8, b9, b10, b11) VALUES (%d, 'app', 'GET', '%s', %d, %d, %d, %d, %d, 0, %s)"
                 minute route count sum_us c2xx c4xx c5xx buckets)
          in
          let insert_flow_min ~minute ~from_route ~to_route ~count =
            exec_sql
              (Printf.sprintf
                 "INSERT INTO well_http_flow_minute (minute, from_route, to_route, count) VALUES (%d, '%s', '%s', %d)"
                 minute from_route to_route count)
          in
          let insert_service_min ~minute ~service ~rpc ~count ~sum_us ~ok ~err ~b_idx =
            let buckets =
              String.concat ", "
                (List.init 12 (fun i -> if i = b_idx then string_of_int count else "0"))
            in
            exec_sql
              (Printf.sprintf
                 "INSERT INTO well_service_minute (minute, service, rpc, count, sum_us, ok, err, b0, b1, b2, b3, b4, b5, b6, b7, b8, b9, b10, b11) VALUES (%d, '%s', '%s', %d, %d, %d, %d, %s)"
                 minute service rpc count sum_us ok err buckets)
          in

          it "defaults to 14 days and rejects non-positive retention" (fun () ->
              expect (Well.Metrics.retention_days ()) |> to_equal_int 14;
              let raised =
                try
                  Well.Metrics.set_retention_days 0;
                  false
                with Invalid_argument _ -> true
              in
              expect raised |> to_be_true;
              expect (Well.Metrics.retention_days ()) |> to_equal_int 14);

          it "rolls up older minutes to hourly tables and prunes past 14 days" (fun () ->
              Well.Metrics._reset ();
              Fun.protect
                ~finally:(fun () -> Well.Metrics.set_retention_days 14)
                (fun () ->
                  let now_minute = Well.Metrics.minute_of (Unix.gettimeofday ()) in
                  let recent_min = now_minute - 30 in
                  let day3_hour = ((now_minute - (3 * 1440)) / 60) in
                  let day3_min_a = (day3_hour * 60) + 5 in
                  let day3_min_b = (day3_hour * 60) + 45 in
                  let day10_hour = ((now_minute - (10 * 1440)) / 60) in
                  let day10_min = (day10_hour * 60) + 12 in
                  let day16_hour = ((now_minute - (16 * 1440)) / 60) in
                  let day16_min = (day16_hour * 60) + 10 in
                  insert_http_min ~minute:recent_min ~route:"/r" ~count:2 ~sum_us:2000 ~c2xx:2 ~c4xx:0 ~c5xx:0 ~b_idx:1;
                  insert_http_min ~minute:day3_min_a ~route:"/r" ~count:3 ~sum_us:15000 ~c2xx:2 ~c4xx:1 ~c5xx:0 ~b_idx:2;
                  insert_http_min ~minute:day3_min_b ~route:"/r" ~count:5 ~sum_us:50000 ~c2xx:4 ~c4xx:0 ~c5xx:1 ~b_idx:3;
                  insert_http_min ~minute:day10_min ~route:"/r" ~count:7 ~sum_us:70000 ~c2xx:7 ~c4xx:0 ~c5xx:0 ~b_idx:4;
                  insert_http_min ~minute:day16_min ~route:"/r" ~count:99 ~sum_us:99000 ~c2xx:99 ~c4xx:0 ~c5xx:0 ~b_idx:0;
                  insert_flow_min ~minute:recent_min ~from_route:"(entry)" ~to_route:"GET /r" ~count:2;
                  insert_flow_min ~minute:day3_min_a ~from_route:"(entry)" ~to_route:"GET /r" ~count:3;
                  insert_flow_min ~minute:day10_min ~from_route:"(entry)" ~to_route:"GET /r" ~count:7;
                  insert_flow_min ~minute:day16_min ~from_route:"(entry)" ~to_route:"GET /r" ~count:50;
                  insert_service_min ~minute:recent_min ~service:"Svc" ~rpc:"op" ~count:2 ~sum_us:2000 ~ok:2 ~err:0 ~b_idx:1;
                  insert_service_min ~minute:day3_min_a ~service:"Svc" ~rpc:"op" ~count:4 ~sum_us:20000 ~ok:3 ~err:1 ~b_idx:2;
                  insert_service_min ~minute:day10_min ~service:"Svc" ~rpc:"op" ~count:6 ~sum_us:60000 ~ok:6 ~err:0 ~b_idx:3;
                  insert_service_min ~minute:day16_min ~service:"Svc" ~rpc:"op" ~count:88 ~sum_us:88000 ~ok:88 ~err:0 ~b_idx:0;
                  Well.Metrics.retain_at ~now_minute;
                  Well.Metrics.retain_at ~now_minute;
                  expect (count_rows "well_http_minute") |> to_equal_int 1;
                  expect (count_rows "well_http_hour") |> to_equal_int 2;
                  expect (count_rows "well_http_flow_minute") |> to_equal_int 1;
                  expect (count_rows "well_http_flow_hour") |> to_equal_int 2;
                  expect (count_rows "well_service_minute") |> to_equal_int 1;
                  expect (count_rows "well_service_hour") |> to_equal_int 2;
                  let this_week =
                    Well.Metrics.http_summary_range
                      ~from_minute:(now_minute - 10_080 + 1)
                      ~to_minute:now_minute
                  in
                  let prev_week =
                    Well.Metrics.http_summary_range
                      ~from_minute:(now_minute - 20_160 + 1)
                      ~to_minute:(now_minute - 10_080)
                  in
                  let two_weeks =
                    Well.Metrics.http_summary_range
                      ~from_minute:(now_minute - 20_160 + 1)
                      ~to_minute:now_minute
                  in
                  let r_this = Option.get (find_http "GET" "/r" this_week) in
                  let r_prev = Option.get (find_http "GET" "/r" prev_week) in
                  let r_both = Option.get (find_http "GET" "/r" two_weeks) in
                  expect r_this.count |> to_equal_int 10;
                  expect r_this.c2xx |> to_equal_int 8;
                  expect r_this.c4xx |> to_equal_int 1;
                  expect r_this.c5xx |> to_equal_int 1;
                  expect r_prev.count |> to_equal_int 7;
                  expect r_both.count |> to_equal_int (r_this.count + r_prev.count);
                  let svc_both =
                    Option.get
                      (find_service "op"
                         (Well.Metrics.service_summary_range
                            ~from_minute:(now_minute - 20_160 + 1)
                            ~to_minute:now_minute))
                  in
                  expect svc_both.count |> to_equal_int 12;
                  expect svc_both.ok |> to_equal_int 11;
                  expect svc_both.err |> to_equal_int 1;
                  let flow_both =
                    Well.Metrics.flow_summary_range
                      ~from_minute:(now_minute - 20_160 + 1)
                      ~to_minute:now_minute
                  in
                  expect (List.hd flow_both).count |> to_equal_int 12));

          it "honors custom retention_days and migrates DBs without hourly tables" (fun () ->
              Well.Metrics._reset ();
              Fun.protect
                ~finally:(fun () -> Well.Metrics.set_retention_days 14)
                (fun () ->
                  exec_sql "DROP TABLE well_http_hour";
                  exec_sql "DROP TABLE well_http_flow_hour";
                  exec_sql "DROP TABLE well_service_hour";
                  let now_minute = Well.Metrics.minute_of (Unix.gettimeofday ()) in
                  let day2_min = ((now_minute - (2 * 1440)) / 60 * 60) + 10 in
                  let day5_min = ((now_minute - (5 * 1440)) / 60 * 60) + 10 in
                  insert_http_min ~minute:day2_min ~route:"/mig" ~count:4 ~sum_us:4000 ~c2xx:4 ~c4xx:0 ~c5xx:0 ~b_idx:1;
                  insert_http_min ~minute:day5_min ~route:"/mig" ~count:9 ~sum_us:9000 ~c2xx:9 ~c4xx:0 ~c5xx:0 ~b_idx:1;
                  Well.Metrics.set_retention_days 3;
                  Well.Metrics.retain_at ~now_minute;
                  let rows = Well.Metrics.http_summary ~minutes:(14 * 1440) in
                  let mig = Option.get (find_http "GET" "/mig" rows) in
                  expect mig.count |> to_equal_int 4;
                  Well.Metrics.set_retention_days 1;
                  Well.Metrics.retain_at ~now_minute;
                  expect (count_rows "well_http_hour") |> to_equal_int 0;
                  expect (List.length (Well.Metrics.http_summary ~minutes:(14 * 1440)))
                  |> to_equal_int 0));

          it "handles WAL contention across 2 connections without losing sessions and propagates busy errors" (fun () ->
              let old_mem = !Well.Db.memory_mode in
              let old_dir = !Well.Db.data_dir in
              let tmp_dir = Filename.temp_dir "well-wal-metrics" "" in
              let rec rm_rf path =
                match Unix.lstat path with
                | { Unix.st_kind = Unix.S_DIR; _ } ->
                    Array.iter (fun e -> rm_rf (Filename.concat path e)) (Sys.readdir path);
                    Unix.rmdir path
                | _ -> Unix.unlink path
                | exception Unix.Unix_error (Unix.ENOENT, _, _) -> ()
              in
              Well.Db.close_well_db ();
              Well.Db.memory_mode := false;
              Well.Db.data_dir := tmp_dir;
              Fun.protect
                ~finally:(fun () ->
                  Well.Db.close_well_db ();
                  Well.Db.memory_mode := old_mem;
                  Well.Db.data_dir := old_dir;
                  Well.Metrics._reset ();
                  rm_rf tmp_dir)
                (fun () ->
                  Well.Metrics._reset ();
                  Well.Session.set ~session_id:"init" ~key:"k" ~value:"v";
                  let db_path = Filename.concat tmp_dir "well.sqlite" in
                  let ext_db = Sqlite3.db_open ~mutex:`FULL db_path in
                  Fun.protect
                    ~finally:(fun () -> ignore (Sqlite3.db_close ext_db))
                    (fun () ->
                      ignore (Sqlite3.exec ext_db "PRAGMA journal_mode=WAL");
                      ignore (Sqlite3.exec ext_db "PRAGMA busy_timeout=5000");
                      let lock_held = Atomic.make false in
                      let release_lock = Atomic.make false in
                      let holder =
                        Domain.spawn (fun () ->
                          match Sqlite3.exec ext_db "BEGIN IMMEDIATE" with
                          | Sqlite3.Rc.OK ->
                              ignore
                                (Sqlite3.exec ext_db
                                   "INSERT OR REPLACE INTO _well_sessions (session_id, key, value, updated_at) VALUES ('ext', 'k', '1', 0.0)");
                              Atomic.set lock_held true;
                              let deadline = Unix.gettimeofday () +. 0.08 in
                              while (not (Atomic.get release_lock)) && Unix.gettimeofday () < deadline do
                                Unix.sleepf 0.005
                              done;
                              ignore (Sqlite3.exec ext_db "COMMIT")
                          | _ -> Atomic.set lock_held true)
                      in
                      while not (Atomic.get lock_held) do
                        Unix.sleepf 0.002
                      done;
                      Well.Session.set ~session_id:"wal-sid" ~key:"user_id" ~value:"42";
                      Domain.join holder;
                      expect
                        (Well.Session.get ~session_id:"wal-sid" ~key:"user_id" = Some "42")
                      |> to_be_true;
                      let now_minute = Well.Metrics.minute_of (Unix.gettimeofday ()) in
                      let rollup_domain =
                        Domain.spawn (fun () ->
                          for i = 0 to 14 do
                            let old_m = ((now_minute - (2 * 1440)) / 60 * 60) + (i mod 50) in
                            insert_http_min ~minute:old_m
                              ~route:(Printf.sprintf "/wal/%d" i)
                              ~count:1 ~sum_us:1000 ~c2xx:1 ~c4xx:0 ~c5xx:0 ~b_idx:1;
                            Well.Metrics.retain_at ~now_minute
                          done)
                      in
                      let sess_ok = ref 0 in
                      for i = 0 to 39 do
                        let sid = Printf.sprintf "concurrent-sid-%d" i in
                        let v = Printf.sprintf "val-%d" i in
                        Well.Session.set ~session_id:sid ~key:"k" ~value:v;
                        if Well.Session.get ~session_id:sid ~key:"k" = Some v then incr sess_ok
                      done;
                      Domain.join rollup_domain;
                      expect !sess_ok |> to_equal_int 40;
                      let read_busy_timeout db =
                        let stmt = Sqlite3.prepare db "PRAGMA busy_timeout" in
                        Fun.protect
                          ~finally:(fun () -> ignore (Sqlite3.finalize stmt))
                          (fun () ->
                            match Sqlite3.step stmt with
                            | Sqlite3.Rc.ROW -> (
                                match Sqlite3.column stmt 0 with
                                | Sqlite3.Data.INT n -> Int64.to_int n
                                | _ -> -1)
                            | _ -> -1)
                      in
                      let well_bt = Well.Db.with_well_db read_busy_timeout in
                      expect well_bt |> to_equal_int 75;
                      let app_pool = Well.Db.create_pool ~filename:"app_check.sqlite" ~size:1 () in
                      let app_bt = Well.Db.with_conn app_pool read_busy_timeout in
                      Well.Db.close_pool app_pool;
                      expect app_bt |> to_equal_int 0;
                      let app_single = Well.Db.open_db ~filename:"app_single.sqlite" () in
                      let app_single_bt = read_busy_timeout app_single in
                      ignore (Sqlite3.db_close app_single);
                      expect app_single_bt |> to_equal_int 0;
                      let rc = Sqlite3.exec ext_db "BEGIN IMMEDIATE" in
                      expect (rc = Sqlite3.Rc.OK) |> to_be_true;
                      ignore
                        (Sqlite3.exec ext_db
                           "INSERT OR REPLACE INTO _well_sessions (session_id, key, value, updated_at) VALUES ('ext2', 'k', '2', 0.0)");
                      let t_busy0 = Unix.gettimeofday () in
                      let raised_on_busy =
                        try
                          Well.Session.set ~session_id:"blocked-sid" ~key:"k" ~value:"x";
                          false
                        with Well.Session.Store_busy _ -> true
                      in
                      let dt_busy = Unix.gettimeofday () -. t_busy0 in
                      ignore (Sqlite3.exec ext_db "ROLLBACK");
                      expect raised_on_busy |> to_be_true;
                      expect (dt_busy < 2.0) |> to_be_true;
                      Well.Metrics.observe_http ~class_:"app" ~meth:"GET" ~route:"/wal-read"
                        ~status:200 ~us:500;
                      Well.Metrics.flush_now ();
                      Well.Metrics.observe_http ~class_:"app" ~meth:"GET" ~route:"/wal-buffered"
                        ~status:200 ~us:500;
                      let rc2 = Sqlite3.exec ext_db "BEGIN IMMEDIATE" in
                      expect (rc2 = Sqlite3.Rc.OK) |> to_be_true;
                      ignore
                        (Sqlite3.exec ext_db
                           "INSERT OR REPLACE INTO _well_sessions (session_id, key, value, updated_at) VALUES ('ext3', 'k', '3', 0.0)");
                      let t_read0 = Unix.gettimeofday () in
                      let during_lock = Well.Metrics.http_summary ~minutes:60 in
                      let bounds_during_lock = Well.Metrics.history_bounds () in
                      let dt_read = Unix.gettimeofday () -. t_read0 in
                      ignore (Sqlite3.exec ext_db "ROLLBACK");
                      expect (dt_read < 0.2 && bounds_during_lock <> None) |> to_be_true;
                      expect
                        (match find_http "GET" "/wal-read" during_lock with
                         | Some r -> r.count >= 1
                         | None -> false)
                      |> to_be_true;
                      let after_lock = Well.Metrics.http_summary ~minutes:60 in
                      expect
                        (match find_http "GET" "/wal-buffered" after_lock with
                         | Some r -> r.count = 1
                         | None -> false)
                      |> to_be_true)));

          it "runs retention in flush_now even when pending memory aggregates are empty" (fun () ->
              Well.Metrics._reset ();
              let now_minute = Well.Metrics.minute_of (Unix.gettimeofday ()) in
              let old_min = ((now_minute - (16 * 1440)) / 60 * 60) + 5 in
              insert_http_min ~minute:old_min ~route:"/stale" ~count:3 ~sum_us:3000
                ~c2xx:3 ~c4xx:0 ~c5xx:0 ~b_idx:1;
              expect (count_rows "well_http_minute") |> to_equal_int 1;
              Well.Metrics.flush_now ();
              expect (count_rows "well_http_minute") |> to_equal_int 0;
              expect (count_rows "well_http_hour") |> to_equal_int 0);

          it "splits week-over-week on a common full-hour boundary without bleeding across weeks" (fun () ->
              Well.Metrics._reset ();
              expect (Well.Metrics.history_bounds () = None) |> to_be_true;
              let base_hour = (Well.Metrics.minute_of (Unix.gettimeofday ()) / 60) in
              let now_minute = (base_hour * 60) + 17 in
              let split_hour = base_hour - 168 in
              insert_http_min ~minute:((split_hour * 60) - 1) ~route:"/edge"
                ~count:11 ~sum_us:11000 ~c2xx:11 ~c4xx:0 ~c5xx:0 ~b_idx:1;
              insert_http_min ~minute:(split_hour * 60) ~route:"/edge"
                ~count:22 ~sum_us:22000 ~c2xx:22 ~c4xx:0 ~c5xx:0 ~b_idx:1;
              insert_http_min ~minute:((split_hour * 60) + 59) ~route:"/edge"
                ~count:33 ~sum_us:33000 ~c2xx:33 ~c4xx:0 ~c5xx:0 ~b_idx:1;
              Well.Metrics.retain_at ~now_minute;
              let pw_from, pw_to = Well.Metrics.window_bounds ~now_minute "prev_week" in
              let w_from, w_to = Well.Metrics.window_bounds ~now_minute "week" in
              let d14_from, d14_to = Well.Metrics.window_bounds ~now_minute "14d" in
              expect (pw_to + 1) |> to_equal_int w_from;
              expect (w_from mod 60) |> to_equal_int 0;
              expect (w_to - w_from + 1) |> to_equal_int (168 * 60);
              expect (pw_to - pw_from + 1) |> to_equal_int (168 * 60);
              expect (d14_to - d14_from + 1) |> to_equal_int (336 * 60);
              let sub_hour_rows =
                Well.Metrics.http_summary_range
                  ~from_minute:((split_hour * 60) + 10)
                  ~to_minute:((split_hour * 60) + 20)
              in
              expect (List.length sub_hour_rows) |> to_equal_int 0;
              let exact_hour_rows =
                Well.Metrics.http_summary_range
                  ~from_minute:(split_hour * 60)
                  ~to_minute:((split_hour * 60) + 59)
              in
              expect (Option.get (find_http "GET" "/edge" exact_hour_rows)).count
              |> to_equal_int 55;
              let prev_rows = Well.Metrics.http_summary_range ~from_minute:pw_from ~to_minute:pw_to in
              let week_rows = Well.Metrics.http_summary_range ~from_minute:w_from ~to_minute:w_to in
              let both_rows = Well.Metrics.http_summary_range ~from_minute:d14_from ~to_minute:d14_to in
              expect (Option.get (find_http "GET" "/edge" prev_rows)).count |> to_equal_int 11;
              expect (Option.get (find_http "GET" "/edge" week_rows)).count |> to_equal_int 55;
              expect (Option.get (find_http "GET" "/edge" both_rows)).count |> to_equal_int 66;
              expect
                (Well.Metrics.history_bounds () = Some ((split_hour - 1) * 60, (split_hour * 60) + 59))
              |> to_be_true)));

  let result = run ~source_file:__FILE__ () in
  if result.failed > 0 then exit 1;
  Well.Metrics._reset ();
  let dir =
    Filename.get_temp_dir_name () ^ "/well-metrics-" ^ string_of_int (Unix.getpid ())
  in
  Unix.mkdir dir 0o755;
  let oc = open_out (Filename.concat dir "a.txt") in
  output_string oc "file";
  close_out oc;
  Well.static "/m-assets" dir;
  Well.get "/m/users/:id" (fun req ->
      Well.html ("<p>" ^ Option.value (Well.param req "id") ~default:"" ^ "</p>"));
  Well.get "/m/next" (fun _ -> Well.html "<p>next</p>");
  Well.get "/m/api" (fun _ -> Well.json (`Assoc [("ok", `Bool true)]));
  (let exception Doc_done in
   try
     Well.with_test_server ~disable_cap:true ~workers:1 (fun port ->
         let fail exn =
           prerr_endline (Printexc.to_string exn);
           exit 1
         in
         try
           let url path = Printf.sprintf "http://127.0.0.1:%d%s" port path in
           let first = Well.fetch (url "/m/users/7") in
           expect first.status |> to_equal_int 200;
           let cookie =
             match cookie_of first.headers with
             | Some c -> c
             | None -> failwith "missing session cookie"
           in
           let headers = [("Cookie", cookie)] in
           let second = Well.fetch ~headers (url "/m/users/8") in
           expect second.status |> to_equal_int 200;
           let third = Well.fetch ~headers (url "/m/next") in
           expect third.status |> to_equal_int 200;
           let api = Well.fetch ~headers (url "/m/api") in
           expect api.status |> to_equal_int 200;
           let missing = Well.fetch ~headers (url "/m/missing") in
           expect missing.status |> to_equal_int 404;
           let asset = Well.fetch (url "/m-assets/a.txt") in
           expect asset.status |> to_equal_int 200;
           let http = Well.Metrics.http_summary ~minutes:60 in
           let users = find_http "GET" "/m/users/:id" http in
           expect (match users with Some r -> r.count | None -> 0) |> to_equal_int 2;
           expect (match users with Some r -> r.class_ | None -> "") |> to_equal_string "app";
           let unmatched = find_http "GET" Well.Metrics.unmatched http in
           expect (match unmatched with Some r -> r.c4xx | None -> 0) |> to_be_greater_than 0;
           let statics = find_http "GET" "/m-assets/*" http in
           expect (match statics with Some r -> r.class_ | None -> "")
             |> to_equal_string "static";
           let flow = Well.Metrics.flow_summary ~minutes:60 in
           let has from_route to_route =
             List.exists
               (fun (row : Well.Metrics.flow_row) ->
                 row.from_route = from_route && row.to_route = to_route && row.count >= 1)
               flow
           in
           expect (has Well.Metrics.entry "GET /m/users/:id") |> to_be_true;
           expect (has "GET /m/users/:id" "GET /m/next") |> to_be_true;
           expect
             (List.exists
                (fun (row : Well.Metrics.flow_row) ->
                  row.to_route = "GET /m/api" || row.from_route = "GET /m/api")
                flow)
             |> to_be_false;
           print_endline "document flow: passed";
           (try Sys.remove (Filename.concat dir "a.txt") with _ -> ());
           (try Unix.rmdir dir with _ -> ());
           raise Doc_done
         with
         | Doc_done as exn -> raise exn
         | Assertion_failed _ as exn -> fail exn
         | exn -> fail exn)
   with Doc_done -> ());
  let old_mem = !Well.Db.memory_mode in
  let old_dir = !Well.Db.data_dir in
  let login_dir = Filename.temp_dir "well-login-contention" "" in
  let rec rm_rf path =
    match Unix.lstat path with
    | { Unix.st_kind = Unix.S_DIR; _ } ->
        Array.iter (fun e -> rm_rf (Filename.concat path e)) (Sys.readdir path);
        Unix.rmdir path
    | _ -> Unix.unlink path
    | exception Unix.Unix_error (Unix.ENOENT, _, _) -> ()
  in
  Well.Db.close_well_db ();
  Well.Db.memory_mode := false;
  Well.Db.data_dir := login_dir;
  Well.use Well.Middleware.logger;
  Well.post "/auth/login" (fun req ->
    Well.Session.set ~session_id:req.session_id ~key:"user_id" ~value:"u-1";
    Well.text "logged-in");
  Well.get "/auth/me" (fun req ->
    match Well.Session.get ~session_id:req.session_id ~key:"user_id" with
    | Some uid -> Well.text uid
    | None -> Well.text "anon" |> Well.status 401);
  Well.get "/auth/me-busy" (fun _ ->
    raise (Well.Session.Store_busy "simulated read contention"));
  Well.get "/auth/public" (fun _ -> Well.text "public");
  Fun.protect
    ~finally:(fun () ->
      Well.Db.close_well_db ();
      Well.Db.memory_mode := old_mem;
      Well.Db.data_dir := old_dir;
      rm_rf login_dir)
    (fun () ->
      let exception Done in
      try
        Well.with_test_server ~disable_cap:true ~workers:2 (fun port ->
          let url path = Printf.sprintf "http://127.0.0.1:%d%s" port path in
          let now_minute = Well.Metrics.minute_of (Unix.gettimeofday ()) in
          Well.Metrics.flush_now ();
          let stop_rollup = Atomic.make false in
          let rollup_dom =
            Domain.spawn (fun () ->
              let i = ref 0 in
              while not (Atomic.get stop_rollup) do
                Well.Metrics.observe_http ~class_:"app" ~meth:"GET"
                  ~route:(Printf.sprintf "/bg/%d" (!i mod 5))
                  ~status:200 ~us:100;
                (try Well.Metrics.retain_at ~now_minute with _ -> ());
                incr i;
                Unix.sleepf 0.01
              done)
          in
          let login_ok = ref 0 in
          let me_ok = ref 0 in
          for _ = 1 to 10 do
            let r = Well.fetch ~method_:"POST" (url "/auth/login") in
            if r.status = 200 then begin
              incr login_ok;
              match cookie_of r.headers with
              | Some c ->
                  let me = Well.fetch ~headers:[("Cookie", c)] (url "/auth/me") in
                  if me.status = 200 && me.body = "u-1" then incr me_ok
              | None -> ()
            end
          done;
          Atomic.set stop_rollup true;
          Domain.join rollup_dom;
          expect !login_ok |> to_equal_int 10;
          expect !me_ok |> to_equal_int 10;
          let seed = Well.fetch ~method_:"POST" (url "/auth/login") in
          let cookie = Option.get (cookie_of seed.headers) in
          let db_path = Filename.concat login_dir "well.sqlite" in
          let ext_db = Sqlite3.db_open ~mutex:`FULL db_path in
          Fun.protect
            ~finally:(fun () ->
              ignore (Sqlite3.exec ext_db "ROLLBACK");
              ignore (Sqlite3.db_close ext_db))
            (fun () ->
              expect (Sqlite3.exec ext_db "BEGIN IMMEDIATE" = Sqlite3.Rc.OK) |> to_be_true;
              ignore
                (Sqlite3.exec ext_db
                   "INSERT OR REPLACE INTO _well_sessions (session_id, key, value, updated_at) VALUES ('lock-ext', 'k', '1', 0.0)");
              let pub = Well.fetch ~headers:[("Cookie", cookie)] (url "/auth/public") in
              expect pub.status |> to_equal_int 200;
              let me_wal = Well.fetch ~headers:[("Cookie", cookie)] (url "/auth/me") in
              expect me_wal.status |> to_equal_int 200;
              let login_busy =
                Well.fetch ~method_:"POST" ~headers:[("Cookie", cookie)] (url "/auth/login")
              in
              expect login_busy.status |> to_equal_int 503;
              let has_retry_after hdrs =
                List.exists (fun (k, _) -> String.lowercase_ascii k = "retry-after") hdrs
              in
              expect (has_retry_after login_busy.headers) |> to_be_true;
              ignore (Sqlite3.exec ext_db "ROLLBACK");
              let me_busy = Well.fetch ~headers:[("Cookie", cookie)] (url "/auth/me-busy") in
              expect me_busy.status |> to_equal_int 503;
              expect (has_retry_after me_busy.headers) |> to_be_true);
          print_endline "login under contention: passed";
          raise Done)
      with Done -> ());
  exit 0
