(** Persisted aggregates for HTTP routes, document flow, and service methods. *)

let bucket_count = 12

let bucket_bounds =
  [| 1_000
   ; 5_000
   ; 10_000
   ; 25_000
   ; 50_000
   ; 100_000
   ; 250_000
   ; 500_000
   ; 1_000_000
   ; 2_000_000
   ; 5_000_000 |]

let entry = "(entry)"
let unmatched = "(unmatched)"

let bucket_of_us us =
  let rec go i =
    if i >= Array.length bucket_bounds then bucket_count - 1
    else if us < bucket_bounds.(i) then i
    else go (i + 1)
  in
  go 0

let percentile_us ~p buckets total =
  if total <= 0 then 0
  else
    let need =
      max 1 (int_of_float (ceil (p *. float_of_int total)))
    in
    let rec go i acc =
      if i >= bucket_count then -1
      else
        let acc = acc + buckets.(i) in
        if acc >= need then
          if i >= Array.length bucket_bounds then -1 else bucket_bounds.(i)
        else go (i + 1) acc
    in
    go 0 0

type http_row = {
  class_ : string;
  meth : string;
  route : string;
  count : int;
  mean_us : int;
  p95_us : int;
  c2xx : int;
  c4xx : int;
  c5xx : int;
  cother : int;
}

type flow_row = {
  from_route : string;
  to_route : string;
  count : int;
}

type service_row = {
  service : string;
  rpc : string;
  count : int;
  mean_us : int;
  p95_us : int;
  ok : int;
  err : int;
}

type mute = {
  service : string;
  rpc : string;
  until_unix : float;
}

type agg = {
  mutable count : int;
  mutable sum_us : int;
  mutable c2xx : int;
  mutable c4xx : int;
  mutable c5xx : int;
  mutable cother : int;
  mutable ok : int;
  mutable err : int;
  buckets : int array;
}

let empty_agg () =
  { count = 0
  ; sum_us = 0
  ; c2xx = 0
  ; c4xx = 0
  ; c5xx = 0
  ; cother = 0
  ; ok = 0
  ; err = 0
  ; buckets = Array.make bucket_count 0 }

let add_agg dst src =
  dst.count <- dst.count + src.count;
  dst.sum_us <- dst.sum_us + src.sum_us;
  dst.c2xx <- dst.c2xx + src.c2xx;
  dst.c4xx <- dst.c4xx + src.c4xx;
  dst.c5xx <- dst.c5xx + src.c5xx;
  dst.cother <- dst.cother + src.cother;
  dst.ok <- dst.ok + src.ok;
  dst.err <- dst.err + src.err;
  Array.iteri (fun i n -> dst.buckets.(i) <- dst.buckets.(i) + n) src.buckets

let minute_of now = int_of_float (now /. 60.)

let default_retention_days = 14
let minute_retention_minutes = 1500
let _retention_days =
  ref
    (max 1
       (Config.get_int ~default:default_retention_days
          "well.metrics.retention_days"))

let mu = Mutex.create ()
let http_mem : (int * string * string * string, agg) Hashtbl.t = Hashtbl.create 64
let flow_mem : (int * string * string, agg) Hashtbl.t = Hashtbl.create 32
let service_mem : (int * string * string, agg) Hashtbl.t = Hashtbl.create 64
let mutes : (string * string, float) Hashtbl.t = Hashtbl.create 8
let mutes_loaded = ref false
let last_flush = ref 0.
let last_retain_minute = ref (-1)
let flushing = ref false
let bg_flusher_active = Atomic.make false

let retention_days () = !_retention_days

let set_retention_days days =
  if days < 1 then
    invalid_arg "Well.Metrics.set_retention_days: must be at least 1";
  Mutex.lock mu;
  _retention_days := days;
  last_retain_minute := -1;
  Mutex.unlock mu

let busy_deadline_s = 0.5

let busy_backoff ~deadline attempt =
  let remaining = deadline -. Unix.gettimeofday () in
  if remaining <= 0.0 then false
  else begin
    let delay = Float.min 0.05 (0.005 *. float_of_int (attempt + 1)) in
    Env.try_sleep (Float.min delay remaining);
    true
  end

let exec db sql =
  let deadline = Unix.gettimeofday () +. busy_deadline_s in
  let rec loop attempt =
    match Sqlite3.exec db sql with
    | Sqlite3.Rc.OK -> ()
    | (Sqlite3.Rc.BUSY | Sqlite3.Rc.LOCKED) as rc ->
        if busy_backoff ~deadline attempt then loop (attempt + 1)
        else
          failwith
            ("metrics: " ^ Sqlite3.Rc.to_string rc ^ ": " ^ Sqlite3.errmsg db)
    | rc ->
        failwith
          ("metrics: " ^ Sqlite3.Rc.to_string rc ^ ": " ^ Sqlite3.errmsg db)
  in
  loop 0

let with_transaction db f =
  exec db "BEGIN IMMEDIATE";
  try
    let res = f () in
    exec db "COMMIT";
    res
  with exn ->
    (try exec db "ROLLBACK" with _ -> ());
    raise exn

let bucket_ddl =
  String.concat ", "
    (List.init bucket_count (fun i -> Printf.sprintf "b%d INTEGER NOT NULL" i))

let ensure db =
  exec db
    (Printf.sprintf
       {|CREATE TABLE IF NOT EXISTS well_http_minute (
           minute INTEGER NOT NULL,
           class TEXT NOT NULL,
           meth TEXT NOT NULL,
           route TEXT NOT NULL,
           count INTEGER NOT NULL,
           sum_us INTEGER NOT NULL,
           c2xx INTEGER NOT NULL,
           c4xx INTEGER NOT NULL,
           c5xx INTEGER NOT NULL,
           cother INTEGER NOT NULL,
           %s,
           PRIMARY KEY (minute, class, meth, route)
         )|}
       bucket_ddl);
  exec db
    {|CREATE TABLE IF NOT EXISTS well_http_flow_minute (
        minute INTEGER NOT NULL,
        from_route TEXT NOT NULL,
        to_route TEXT NOT NULL,
        count INTEGER NOT NULL,
        PRIMARY KEY (minute, from_route, to_route)
      )|};
  exec db
    (Printf.sprintf
       {|CREATE TABLE IF NOT EXISTS well_service_minute (
           minute INTEGER NOT NULL,
           service TEXT NOT NULL,
           rpc TEXT NOT NULL,
           count INTEGER NOT NULL,
           sum_us INTEGER NOT NULL,
           ok INTEGER NOT NULL,
           err INTEGER NOT NULL,
           %s,
           PRIMARY KEY (minute, service, rpc)
         )|}
       bucket_ddl);
  exec db
    {|CREATE TABLE IF NOT EXISTS well_metric_mute (
        service TEXT NOT NULL,
        rpc TEXT NOT NULL,
        until_unix REAL NOT NULL,
        PRIMARY KEY (service, rpc)
      )|};
  exec db
    {|CREATE TABLE IF NOT EXISTS well_metric_service_off (
        service TEXT PRIMARY KEY
      )|};
  exec db
    (Printf.sprintf
       {|CREATE TABLE IF NOT EXISTS well_http_hour (
           hour INTEGER NOT NULL,
           class TEXT NOT NULL,
           meth TEXT NOT NULL,
           route TEXT NOT NULL,
           count INTEGER NOT NULL,
           sum_us INTEGER NOT NULL,
           c2xx INTEGER NOT NULL,
           c4xx INTEGER NOT NULL,
           c5xx INTEGER NOT NULL,
           cother INTEGER NOT NULL,
           %s,
           PRIMARY KEY (hour, class, meth, route)
         ) WITHOUT ROWID|}
       bucket_ddl);
  exec db
    {|CREATE TABLE IF NOT EXISTS well_http_flow_hour (
        hour INTEGER NOT NULL,
        from_route TEXT NOT NULL,
        to_route TEXT NOT NULL,
        count INTEGER NOT NULL,
        PRIMARY KEY (hour, from_route, to_route)
      ) WITHOUT ROWID|};
  exec db
    (Printf.sprintf
       {|CREATE TABLE IF NOT EXISTS well_service_hour (
           hour INTEGER NOT NULL,
           service TEXT NOT NULL,
           rpc TEXT NOT NULL,
           count INTEGER NOT NULL,
           sum_us INTEGER NOT NULL,
           ok INTEGER NOT NULL,
           err INTEGER NOT NULL,
           %s,
           PRIMARY KEY (hour, service, rpc)
         ) WITHOUT ROWID|}
       bucket_ddl)

let bind_int stmt i n =
  ignore (Sqlite3.bind stmt i (Sqlite3.Data.INT (Int64.of_int n)))

let bind_text stmt i s =
  ignore (Sqlite3.bind stmt i (Sqlite3.Data.TEXT s))

let finish stmt = ignore (Sqlite3.finalize stmt)

let run stmt =
  let deadline = Unix.gettimeofday () +. busy_deadline_s in
  let rec loop attempt =
    match Sqlite3.step stmt with
    | Sqlite3.Rc.DONE | Sqlite3.Rc.ROW -> ()
    | (Sqlite3.Rc.BUSY | Sqlite3.Rc.LOCKED) as rc ->
        ignore (Sqlite3.reset stmt);
        if busy_backoff ~deadline attempt then loop (attempt + 1)
        else failwith ("metrics step: " ^ Sqlite3.Rc.to_string rc)
    | rc -> failwith ("metrics step: " ^ Sqlite3.Rc.to_string rc)
  in
  loop 0

let step_row stmt =
  let deadline = Unix.gettimeofday () +. busy_deadline_s in
  let rec loop attempt =
    match Sqlite3.step stmt with
    | Sqlite3.Rc.ROW -> true
    | Sqlite3.Rc.DONE -> false
    | (Sqlite3.Rc.BUSY | Sqlite3.Rc.LOCKED) as rc ->
        if busy_backoff ~deadline attempt then loop (attempt + 1)
        else failwith ("metrics read: " ^ Sqlite3.Rc.to_string rc)
    | rc -> failwith ("metrics read: " ^ Sqlite3.Rc.to_string rc)
  in
  loop 0

let with_stmt db sql f =
  let stmt = Sqlite3.prepare db sql in
  Fun.protect ~finally:(fun () -> finish stmt) (fun () -> f stmt)

let column_int stmt i =
  match Sqlite3.column stmt i with
  | Sqlite3.Data.INT n -> Int64.to_int n
  | Sqlite3.Data.FLOAT f -> int_of_float f
  | Sqlite3.Data.TEXT s -> (try int_of_string s with _ -> 0)
  | _ -> 0

let column_float stmt i =
  match Sqlite3.column stmt i with
  | Sqlite3.Data.FLOAT f -> f
  | Sqlite3.Data.INT n -> Int64.to_float n
  | Sqlite3.Data.TEXT s -> (try float_of_string s with _ -> 0.)
  | _ -> 0.

let column_text stmt i =
  match Sqlite3.column stmt i with
  | Sqlite3.Data.TEXT s -> s
  | _ -> ""

let insert_buckets_sql prefix =
  let cols = String.concat ", " (List.init bucket_count (fun i -> Printf.sprintf "b%d" i)) in
  let marks = String.concat ", " (List.init bucket_count (fun _ -> "?")) in
  let adds =
    String.concat ", "
      (List.init bucket_count (fun i ->
           Printf.sprintf "b%d = %s.b%d + excluded.b%d" i prefix i i))
  in
  (cols, marks, adds)

let http_cols, http_marks, http_adds = insert_buckets_sql "well_http_minute"
let service_cols, service_marks, service_adds = insert_buckets_sql "well_service_minute"
let http_hour_cols, _, http_hour_adds = insert_buckets_sql "well_http_hour"
let service_hour_cols, _, service_hour_adds = insert_buckets_sql "well_service_hour"
let bucket_sums =
  String.concat ", "
    (List.init bucket_count (fun i -> Printf.sprintf "SUM(b%d)" i))

let write_http db minute class_ meth route agg =
  let sql =
    Printf.sprintf
      {|INSERT INTO well_http_minute
          (minute, class, meth, route, count, sum_us, c2xx, c4xx, c5xx, cother, %s)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, %s)
        ON CONFLICT (minute, class, meth, route) DO UPDATE SET
          count = well_http_minute.count + excluded.count,
          sum_us = well_http_minute.sum_us + excluded.sum_us,
          c2xx = well_http_minute.c2xx + excluded.c2xx,
          c4xx = well_http_minute.c4xx + excluded.c4xx,
          c5xx = well_http_minute.c5xx + excluded.c5xx,
          cother = well_http_minute.cother + excluded.cother,
          %s|}
      http_cols http_marks http_adds
  in
  with_stmt db sql (fun stmt ->
      bind_int stmt 1 minute;
      bind_text stmt 2 class_;
      bind_text stmt 3 meth;
      bind_text stmt 4 route;
      bind_int stmt 5 agg.count;
      bind_int stmt 6 agg.sum_us;
      bind_int stmt 7 agg.c2xx;
      bind_int stmt 8 agg.c4xx;
      bind_int stmt 9 agg.c5xx;
      bind_int stmt 10 agg.cother;
      Array.iteri (fun i n -> bind_int stmt (11 + i) n) agg.buckets;
      run stmt)

let write_flow db minute from_route to_route count =
  let sql =
    {|INSERT INTO well_http_flow_minute (minute, from_route, to_route, count)
      VALUES (?, ?, ?, ?)
      ON CONFLICT (minute, from_route, to_route) DO UPDATE SET
        count = well_http_flow_minute.count + excluded.count|}
  in
  with_stmt db sql (fun stmt ->
      bind_int stmt 1 minute;
      bind_text stmt 2 from_route;
      bind_text stmt 3 to_route;
      bind_int stmt 4 count;
      run stmt)

let write_service db minute service rpc agg =
  let sql =
    Printf.sprintf
      {|INSERT INTO well_service_minute
          (minute, service, rpc, count, sum_us, ok, err, %s)
        VALUES (?, ?, ?, ?, ?, ?, ?, %s)
        ON CONFLICT (minute, service, rpc) DO UPDATE SET
          count = well_service_minute.count + excluded.count,
          sum_us = well_service_minute.sum_us + excluded.sum_us,
          ok = well_service_minute.ok + excluded.ok,
          err = well_service_minute.err + excluded.err,
          %s|}
      service_cols service_marks service_adds
  in
  with_stmt db sql (fun stmt ->
      bind_int stmt 1 minute;
      bind_text stmt 2 service;
      bind_text stmt 3 rpc;
      bind_int stmt 4 agg.count;
      bind_int stmt 5 agg.sum_us;
      bind_int stmt 6 agg.ok;
      bind_int stmt 7 agg.err;
      Array.iteri (fun i n -> bind_int stmt (8 + i) n) agg.buckets;
      run stmt)

let retention_bounds ~retention_days now_minute =
  let retention_minutes = retention_days * 1440 in
  let min_keep_minute = now_minute - retention_minutes in
  let min_keep_hour = (now_minute / 60) - (retention_days * 24) in
  let minute_window = min minute_retention_minutes retention_minutes in
  let rollup_before_hour = (now_minute - minute_window) / 60 in
  let rollup_before_minute = rollup_before_hour * 60 in
  let rollup_from_minute = min_keep_hour * 60 in
  let minute_delete_before = max rollup_before_minute min_keep_minute in
  (rollup_from_minute, rollup_before_minute, minute_delete_before, min_keep_hour)

let window_bounds ~now_minute = function
  | "day" -> (now_minute - 1440 + 1, now_minute)
  | "week" ->
      let end_hour = now_minute / 60 in
      ((end_hour - 168) * 60, (end_hour * 60) - 1)
  | "prev_week" ->
      let end_hour = now_minute / 60 in
      ((end_hour - 336) * 60, ((end_hour - 168) * 60) - 1)
  | "14d" ->
      let end_hour = now_minute / 60 in
      ((end_hour - 336) * 60, (end_hour * 60) - 1)
  | _ -> (now_minute - 60 + 1, now_minute)

let rollup_http_sql =
  Printf.sprintf
    {|INSERT INTO well_http_hour
        (hour, class, meth, route, count, sum_us, c2xx, c4xx, c5xx, cother, %s)
      SELECT minute / 60, class, meth, route, SUM(count), SUM(sum_us),
             SUM(c2xx), SUM(c4xx), SUM(c5xx), SUM(cother), %s
      FROM well_http_minute
      WHERE minute >= ? AND minute < ?
      GROUP BY minute / 60, class, meth, route
      ON CONFLICT (hour, class, meth, route) DO UPDATE SET
        count = well_http_hour.count + excluded.count,
        sum_us = well_http_hour.sum_us + excluded.sum_us,
        c2xx = well_http_hour.c2xx + excluded.c2xx,
        c4xx = well_http_hour.c4xx + excluded.c4xx,
        c5xx = well_http_hour.c5xx + excluded.c5xx,
        cother = well_http_hour.cother + excluded.cother,
        %s|}
    http_hour_cols bucket_sums http_hour_adds

let rollup_flow_sql =
  {|INSERT INTO well_http_flow_hour (hour, from_route, to_route, count)
    SELECT minute / 60, from_route, to_route, SUM(count)
    FROM well_http_flow_minute
    WHERE minute >= ? AND minute < ?
    GROUP BY minute / 60, from_route, to_route
    ON CONFLICT (hour, from_route, to_route) DO UPDATE SET
      count = well_http_flow_hour.count + excluded.count|}

let rollup_service_sql =
  Printf.sprintf
    {|INSERT INTO well_service_hour
        (hour, service, rpc, count, sum_us, ok, err, %s)
      SELECT minute / 60, service, rpc, SUM(count), SUM(sum_us),
             SUM(ok), SUM(err), %s
      FROM well_service_minute
      WHERE minute >= ? AND minute < ?
      GROUP BY minute / 60, service, rpc
      ON CONFLICT (hour, service, rpc) DO UPDATE SET
        count = well_service_hour.count + excluded.count,
        sum_us = well_service_hour.sum_us + excluded.sum_us,
        ok = well_service_hour.ok + excluded.ok,
        err = well_service_hour.err + excluded.err,
        %s|}
    service_hour_cols bucket_sums service_hour_adds

let retain db now_minute =
  let rollup_from_minute, rollup_before_minute, minute_delete_before, min_keep_hour =
    retention_bounds ~retention_days:!_retention_days now_minute
  in
  if rollup_from_minute < rollup_before_minute then
    List.iter
      (fun sql ->
        with_stmt db sql (fun stmt ->
            bind_int stmt 1 rollup_from_minute;
            bind_int stmt 2 rollup_before_minute;
            run stmt))
      [ rollup_http_sql; rollup_flow_sql; rollup_service_sql ];
  List.iter
    (fun sql ->
      with_stmt db sql (fun stmt ->
          bind_int stmt 1 minute_delete_before;
          run stmt))
    [ "DELETE FROM well_http_minute WHERE minute < ?"
    ; "DELETE FROM well_http_flow_minute WHERE minute < ?"
    ; "DELETE FROM well_service_minute WHERE minute < ?" ];
  List.iter
    (fun sql ->
      with_stmt db sql (fun stmt ->
          bind_int stmt 1 min_keep_hour;
          run stmt))
    [ "DELETE FROM well_http_hour WHERE hour < ?"
    ; "DELETE FROM well_http_flow_hour WHERE hour < ?"
    ; "DELETE FROM well_service_hour WHERE hour < ?" ]

let merge_back http flow service =
  Mutex.lock mu;
  Hashtbl.iter
    (fun k src ->
      let dst =
        match Hashtbl.find_opt http_mem k with
        | Some dst -> dst
        | None ->
            let dst = empty_agg () in
            Hashtbl.add http_mem k dst;
            dst
      in
      add_agg dst src)
    http;
  Hashtbl.iter
    (fun k src ->
      let dst =
        match Hashtbl.find_opt flow_mem k with
        | Some dst -> dst
        | None ->
            let dst = empty_agg () in
            Hashtbl.add flow_mem k dst;
            dst
      in
      add_agg dst src)
    flow;
  Hashtbl.iter
    (fun k src ->
      let dst =
        match Hashtbl.find_opt service_mem k with
        | Some dst -> dst
        | None ->
            let dst = empty_agg () in
            Hashtbl.add service_mem k dst;
            dst
      in
      add_agg dst src)
    service;
  Mutex.unlock mu

let flush_now () =
  let http = Hashtbl.create 16 in
  let flow = Hashtbl.create 16 in
  let service = Hashtbl.create 16 in
  let now_minute = minute_of (Unix.gettimeofday ()) in
  Mutex.lock mu;
  Hashtbl.iter (fun k v -> Hashtbl.add http k v) http_mem;
  Hashtbl.iter (fun k v -> Hashtbl.add flow k v) flow_mem;
  Hashtbl.iter (fun k v -> Hashtbl.add service k v) service_mem;
  Hashtbl.clear http_mem;
  Hashtbl.clear flow_mem;
  Hashtbl.clear service_mem;
  let should_retain = !last_retain_minute <> now_minute in
  Mutex.unlock mu;
  let pending =
    Hashtbl.length http + Hashtbl.length flow + Hashtbl.length service
  in
  if pending = 0 && not should_retain then ()
  else
    try
      Db.with_well_db (fun db ->
          ensure db;
          with_transaction db (fun () ->
              Hashtbl.iter
                (fun (minute, class_, meth, route) agg ->
                  write_http db minute class_ meth route agg)
                http;
              Hashtbl.iter
                (fun (minute, from_route, to_route) agg ->
                  write_flow db minute from_route to_route agg.count)
                flow;
              Hashtbl.iter
                (fun (minute, service_name, rpc) agg ->
                  write_service db minute service_name rpc agg)
                service;
              if should_retain then retain db now_minute));
      if should_retain then begin
        Mutex.lock mu;
        last_retain_minute := now_minute;
        Mutex.unlock mu
      end
    with exn ->
      merge_back http flow service;
      raise exn

let retain_at ~now_minute =
  flush_now ();
  Db.with_well_db (fun db ->
      ensure db;
      with_transaction db (fun () -> retain db now_minute));
  Mutex.lock mu;
  last_retain_minute := now_minute;
  Mutex.unlock mu

let start_background_flusher ~sw ~run_in_pool =
  if not (Atomic.compare_and_set bg_flusher_active false true) then
    (fun () -> ())
  else begin
    let stop_p, stop_r = Eio.Promise.create () in
    let done_p, done_r = Eio.Promise.create () in
    let stopped = Atomic.make false in
    let signal_stop () =
      if Atomic.compare_and_set stopped false true then
        Eio.Promise.resolve stop_r ()
    in
    let stop () =
      signal_stop ();
      Eio.Promise.await done_p;
      Atomic.set bg_flusher_active false
    in
    Eio.Switch.on_release sw (fun () ->
      signal_stop ();
      Atomic.set bg_flusher_active false);
    Eio.Fiber.fork ~sw (fun () ->
      Fun.protect
        ~finally:(fun () ->
          Atomic.set bg_flusher_active false;
          Eio.Promise.resolve done_r ())
        (fun () ->
          let flush_once () =
            try run_in_pool flush_now
            with
            | Eio.Cancel.Cancelled _ as exn -> raise exn
            | exn ->
                Log.log ~level:"error" "metrics flush: %s" (Printexc.to_string exn)
          in
          let rec loop () =
            let should_stop =
              Eio.Fiber.first
                (fun () ->
                  Eio.Promise.await stop_p;
                  true)
                (fun () ->
                  Env.sleep 2.0;
                  false)
            in
            if should_stop then ()
            else
              match Drain.admit flush_once with
              | None -> ()
              | Some () ->
                  if not (Atomic.get stopped) then loop ()
          in
          loop ()));
    stop
  end

let maybe_flush () =
  if Atomic.get bg_flusher_active then ()
  else
    let now = Unix.gettimeofday () in
    Mutex.lock mu;
    let due = now -. !last_flush >= 2. && not !flushing in
    if due then flushing := true;
    Mutex.unlock mu;
    if due then
      Fun.protect
        ~finally:(fun () ->
          Mutex.lock mu;
          flushing := false;
          last_flush := Unix.gettimeofday ();
          Mutex.unlock mu)
        (fun () ->
          try flush_now ()
          with exn ->
            Log.log ~level:"error" "metrics flush: %s" (Printexc.to_string exn))

let touch_agg table key f =
  Mutex.lock mu;
  let agg =
    match Hashtbl.find_opt table key with
    | Some agg -> agg
    | None ->
        let agg = empty_agg () in
        Hashtbl.add table key agg;
        agg
  in
  f agg;
  Mutex.unlock mu

let observe_http ~class_ ~meth ~route ~status ~us =
  try
    let us = max 0 us in
    let minute = minute_of (Unix.gettimeofday ()) in
    touch_agg http_mem (minute, class_, meth, route) (fun agg ->
        agg.count <- agg.count + 1;
        agg.sum_us <- agg.sum_us + us;
        agg.buckets.(bucket_of_us us) <- agg.buckets.(bucket_of_us us) + 1;
        if status >= 200 && status < 300 then agg.c2xx <- agg.c2xx + 1
        else if status >= 400 && status < 500 then agg.c4xx <- agg.c4xx + 1
        else if status >= 500 && status < 600 then agg.c5xx <- agg.c5xx + 1
        else agg.cother <- agg.cother + 1);
    maybe_flush ()
  with exn ->
    Log.log ~level:"error" "metrics http: %s" (Printexc.to_string exn)

let observe_flow ~from_route ~to_route =
  try
    let minute = minute_of (Unix.gettimeofday ()) in
    touch_agg flow_mem (minute, from_route, to_route) (fun agg ->
        agg.count <- agg.count + 1);
    maybe_flush ()
  with exn ->
    Log.log ~level:"error" "metrics flow: %s" (Printexc.to_string exn)

let drop_expired_mutes now =
  let expired = ref [] in
  Hashtbl.iter
    (fun key until_unix -> if until_unix <= now then expired := key :: !expired)
    mutes;
  List.iter (Hashtbl.remove mutes) !expired;
  !expired

let load_mutes () =
  if !mutes_loaded then ()
  else
    let rows =
      Db.with_well_db (fun db ->
          try
            let now = Unix.gettimeofday () in
            let acc = ref [] in
            with_stmt db
              "SELECT service, rpc, until_unix FROM well_metric_mute WHERE until_unix > ?"
              (fun stmt ->
                ignore (Sqlite3.bind stmt 1 (Sqlite3.Data.FLOAT now));
                while step_row stmt do
                  acc :=
                    (column_text stmt 0, column_text stmt 1, column_float stmt 2)
                    :: !acc
                done);
            !acc
          with Sqlite3.Error _ | Sqlite3.SqliteError _ -> [])
    in
    Mutex.lock mu;
    if not !mutes_loaded then begin
      List.iter (fun (service, rpc, until_unix) -> Hashtbl.replace mutes (service, rpc) until_unix) rows;
      mutes_loaded := true
    end;
    Mutex.unlock mu

let muted ~service ~rpc =
  try
    load_mutes ();
    let now = Unix.gettimeofday () in
    Mutex.lock mu;
    let expired = drop_expired_mutes now in
    let blocked key =
      match Hashtbl.find_opt mutes key with
      | Some until_unix when until_unix > now -> true
      | _ -> false
    in
    let yes = blocked (service, rpc) || blocked (service, "") in
    Mutex.unlock mu;
    if expired <> [] then
      begin
        try
          Db.with_well_db (fun db ->
              ensure db;
              List.iter
                (fun (service, rpc) ->
                  with_stmt db
                    "DELETE FROM well_metric_mute WHERE service = ? AND rpc = ?"
                    (fun stmt ->
                      bind_text stmt 1 service;
                      bind_text stmt 2 rpc;
                      run stmt))
                expired)
        with _ -> ()
      end;
    yes
  with exn ->
    Log.log ~level:"error" "metrics mute: %s" (Printexc.to_string exn);
    false

let off_services = Atomic.make (Hashtbl.create 4 : (string, unit) Hashtbl.t)
let off_loaded = ref false
let off_mu = Mutex.create ()

let snapshot_off names =
  let table = Hashtbl.create (max 4 (List.length names * 2)) in
  List.iter (fun name -> Hashtbl.replace table name ()) names;
  table

let read_off_names () =
  Db.with_well_db (fun db ->
      try
        let acc = ref [] in
        with_stmt db "SELECT service FROM well_metric_service_off" (fun stmt ->
            while step_row stmt do
              acc := column_text stmt 0 :: !acc
            done);
        !acc
      with Sqlite3.Error _ | Sqlite3.SqliteError _ -> [])

let load_off_unlocked () =
  if not !off_loaded then begin
    let names = try read_off_names () with _ -> [] in
    Atomic.set off_services (snapshot_off names);
    off_loaded := true
  end

let load_off () =
  if !off_loaded then ()
  else begin
    Mutex.lock off_mu;
    Fun.protect ~finally:(fun () -> Mutex.unlock off_mu) load_off_unlocked
  end

let service_disabled service =
  try
    load_off ();
    Hashtbl.mem (Atomic.get off_services) service
  with _ -> false

let set_service_off ~service ~off =
  Mutex.lock off_mu;
  Fun.protect ~finally:(fun () -> Mutex.unlock off_mu) (fun () ->
      load_off_unlocked ();
      Db.with_well_db (fun db ->
          ensure db;
          if off then
            with_stmt db
              "INSERT OR IGNORE INTO well_metric_service_off (service) VALUES (?)"
              (fun stmt ->
                bind_text stmt 1 service;
                run stmt)
          else
            with_stmt db "DELETE FROM well_metric_service_off WHERE service = ?"
              (fun stmt ->
                bind_text stmt 1 service;
                run stmt));
      let next = Hashtbl.copy (Atomic.get off_services) in
      if off then Hashtbl.replace next service () else Hashtbl.remove next service;
      Atomic.set off_services next;
      off_loaded := true)

let disable_service ~service = set_service_off ~service ~off:true
let enable_service ~service = set_service_off ~service ~off:false

let observe_service ~service ~rpc ~us ~ok =
  try
    if service_disabled service || muted ~service ~rpc then ()
    else
      let us = max 0 us in
      let minute = minute_of (Unix.gettimeofday ()) in
      touch_agg service_mem (minute, service, rpc) (fun agg ->
          agg.count <- agg.count + 1;
          agg.sum_us <- agg.sum_us + us;
          agg.buckets.(bucket_of_us us) <- agg.buckets.(bucket_of_us us) + 1;
          if ok then agg.ok <- agg.ok + 1 else agg.err <- agg.err + 1);
      maybe_flush ()
  with exn ->
    Log.log ~level:"error" "metrics service: %s" (Printexc.to_string exn)

let read_buckets stmt first =
  Array.init bucket_count (fun i -> column_int stmt (first + i))

let row_times count sum_us buckets =
  let mean = if count > 0 then sum_us / count else 0 in
  let p95 = percentile_us ~p:0.95 buckets count in
  (mean, p95)

let hour_range ~from_minute ~to_minute =
  let from_hour =
    if from_minute >= 0 && from_minute mod 60 <> 0 then (from_minute / 60) + 1
    else from_minute / 60
  in
  let to_hour =
    if to_minute >= 0 && to_minute mod 60 <> 59 then (to_minute / 60) - 1
    else to_minute / 60
  in
  (from_hour, to_hour)

let merge_into tbl key f =
  let dst =
    match Hashtbl.find_opt tbl key with
    | Some a -> a
    | None ->
        let a = empty_agg () in
        Hashtbl.add tbl key a;
        a
  in
  f dst

let http_summary_range ~from_minute ~to_minute =
  if from_minute > to_minute then []
  else
    let from_hour, to_hour = hour_range ~from_minute ~to_minute in
    let merged : (string * string * string, agg) Hashtbl.t = Hashtbl.create 32 in
    Db.with_well_db (fun db ->
        let sql =
          Printf.sprintf
            {|SELECT class, meth, route, SUM(count), SUM(sum_us),
                     SUM(c2xx), SUM(c4xx), SUM(c5xx), SUM(cother), %s
              FROM (
                SELECT class, meth, route, count, sum_us,
                       c2xx, c4xx, c5xx, cother, %s
                FROM well_http_minute
                WHERE minute >= ? AND minute <= ?
                UNION ALL
                SELECT class, meth, route, count, sum_us,
                       c2xx, c4xx, c5xx, cother, %s
                FROM well_http_hour
                WHERE hour >= ? AND hour <= ?
              )
              GROUP BY class, meth, route|}
            bucket_sums http_cols http_hour_cols
        in
        try
          with_stmt db sql (fun stmt ->
              bind_int stmt 1 from_minute;
              bind_int stmt 2 to_minute;
              bind_int stmt 3 from_hour;
              bind_int stmt 4 to_hour;
              while step_row stmt do
                let key = (column_text stmt 0, column_text stmt 1, column_text stmt 2) in
                let buckets = read_buckets stmt 9 in
                merge_into merged key (fun dst ->
                    dst.count <- dst.count + column_int stmt 3;
                    dst.sum_us <- dst.sum_us + column_int stmt 4;
                    dst.c2xx <- dst.c2xx + column_int stmt 5;
                    dst.c4xx <- dst.c4xx + column_int stmt 6;
                    dst.c5xx <- dst.c5xx + column_int stmt 7;
                    dst.cother <- dst.cother + column_int stmt 8;
                    Array.iteri (fun i n -> dst.buckets.(i) <- dst.buckets.(i) + n) buckets)
              done)
        with Sqlite3.Error _ | Sqlite3.SqliteError _ -> ());
    Mutex.lock mu;
    Hashtbl.iter
      (fun (minute, class_, meth, route) src ->
        if minute >= from_minute && minute <= to_minute then
          merge_into merged (class_, meth, route) (fun dst -> add_agg dst src))
      http_mem;
    Mutex.unlock mu;
    let acc = ref [] in
    Hashtbl.iter
      (fun (class_, meth, route) agg ->
        let mean, p95 = row_times agg.count agg.sum_us agg.buckets in
        acc :=
          { class_
          ; meth
          ; route
          ; count = agg.count
          ; mean_us = mean
          ; p95_us = p95
          ; c2xx = agg.c2xx
          ; c4xx = agg.c4xx
          ; c5xx = agg.c5xx
          ; cother = agg.cother }
          :: !acc)
      merged;
    List.sort
      (fun (a : http_row) (b : http_row) ->
        match compare b.count a.count with
        | 0 -> compare (a.meth, a.route) (b.meth, b.route)
        | n -> n)
      !acc

let http_summary ~minutes =
  let now_minute = minute_of (Unix.gettimeofday ()) in
  http_summary_range ~from_minute:(now_minute - minutes + 1) ~to_minute:now_minute

let flow_summary_range ~from_minute ~to_minute =
  if from_minute > to_minute then []
  else
    let from_hour, to_hour = hour_range ~from_minute ~to_minute in
    let merged : (string * string, int) Hashtbl.t = Hashtbl.create 32 in
    let add_flow key n =
      let prev = match Hashtbl.find_opt merged key with Some c -> c | None -> 0 in
      Hashtbl.replace merged key (prev + n)
    in
    Db.with_well_db (fun db ->
        try
          with_stmt db
            {|SELECT from_route, to_route, SUM(count)
              FROM (
                SELECT from_route, to_route, count
                FROM well_http_flow_minute
                WHERE minute >= ? AND minute <= ?
                UNION ALL
                SELECT from_route, to_route, count
                FROM well_http_flow_hour
                WHERE hour >= ? AND hour <= ?
              )
              GROUP BY from_route, to_route|}
            (fun stmt ->
              bind_int stmt 1 from_minute;
              bind_int stmt 2 to_minute;
              bind_int stmt 3 from_hour;
              bind_int stmt 4 to_hour;
              while step_row stmt do
                add_flow (column_text stmt 0, column_text stmt 1) (column_int stmt 2)
              done)
        with Sqlite3.Error _ | Sqlite3.SqliteError _ -> ());
    Mutex.lock mu;
    Hashtbl.iter
      (fun (minute, from_route, to_route) src ->
        if minute >= from_minute && minute <= to_minute then
          add_flow (from_route, to_route) src.count)
      flow_mem;
    Mutex.unlock mu;
    let acc = ref [] in
    Hashtbl.iter
      (fun (from_route, to_route) count ->
        acc := { from_route; to_route; count } :: !acc)
      merged;
    List.sort
      (fun (a : flow_row) (b : flow_row) ->
        match compare b.count a.count with
        | 0 -> compare (a.from_route, a.to_route) (b.from_route, b.to_route)
        | n -> n)
      !acc

let flow_summary ~minutes =
  let now_minute = minute_of (Unix.gettimeofday ()) in
  flow_summary_range ~from_minute:(now_minute - minutes + 1) ~to_minute:now_minute

let service_summary_range ~from_minute ~to_minute =
  if from_minute > to_minute then []
  else
    let from_hour, to_hour = hour_range ~from_minute ~to_minute in
    let merged : (string * string, agg) Hashtbl.t = Hashtbl.create 32 in
    Db.with_well_db (fun db ->
        let sql =
          Printf.sprintf
            {|SELECT service, rpc, SUM(count), SUM(sum_us), SUM(ok), SUM(err), %s
              FROM (
                SELECT service, rpc, count, sum_us, ok, err, %s
                FROM well_service_minute
                WHERE minute >= ? AND minute <= ?
                UNION ALL
                SELECT service, rpc, count, sum_us, ok, err, %s
                FROM well_service_hour
                WHERE hour >= ? AND hour <= ?
              )
              GROUP BY service, rpc|}
            bucket_sums service_cols service_hour_cols
        in
        try
          with_stmt db sql (fun stmt ->
              bind_int stmt 1 from_minute;
              bind_int stmt 2 to_minute;
              bind_int stmt 3 from_hour;
              bind_int stmt 4 to_hour;
              while step_row stmt do
                let key = (column_text stmt 0, column_text stmt 1) in
                let buckets = read_buckets stmt 6 in
                merge_into merged key (fun dst ->
                    dst.count <- dst.count + column_int stmt 2;
                    dst.sum_us <- dst.sum_us + column_int stmt 3;
                    dst.ok <- dst.ok + column_int stmt 4;
                    dst.err <- dst.err + column_int stmt 5;
                    Array.iteri (fun i n -> dst.buckets.(i) <- dst.buckets.(i) + n) buckets)
              done)
        with Sqlite3.Error _ | Sqlite3.SqliteError _ -> ());
    Mutex.lock mu;
    Hashtbl.iter
      (fun (minute, service, rpc) src ->
        if minute >= from_minute && minute <= to_minute then
          merge_into merged (service, rpc) (fun dst -> add_agg dst src))
      service_mem;
    Mutex.unlock mu;
    let acc = ref [] in
    Hashtbl.iter
      (fun (service, rpc) agg ->
        let mean, p95 = row_times agg.count agg.sum_us agg.buckets in
        acc :=
          { service
          ; rpc
          ; count = agg.count
          ; mean_us = mean
          ; p95_us = p95
          ; ok = agg.ok
          ; err = agg.err }
          :: !acc)
      merged;
    List.sort
      (fun (a : service_row) (b : service_row) ->
        compare (a.service, a.rpc) (b.service, b.rpc))
      !acc

let service_summary ~minutes =
  let now_minute = minute_of (Unix.gettimeofday ()) in
  service_summary_range ~from_minute:(now_minute - minutes + 1) ~to_minute:now_minute

let history_bounds () =
  let update_min acc v =
    match acc with
    | None -> Some v
    | Some cur -> Some (min cur v)
  in
  let update_max acc v =
    match acc with
    | None -> Some v
    | Some cur -> Some (max cur v)
  in
  let oldest_db, newest_db =
    Db.with_well_db (fun db ->
        let read_opt_int sql =
          try
            with_stmt db sql (fun stmt ->
                if step_row stmt then
                  match Sqlite3.column stmt 0 with
                  | Sqlite3.Data.INT n -> Some (Int64.to_int n)
                  | _ -> None
                else None)
          with Sqlite3.Error _ | Sqlite3.SqliteError _ -> None
        in
        let min_queries =
          [ ("SELECT MIN(minute) FROM well_http_minute", fun x -> x)
          ; ("SELECT MIN(minute) FROM well_http_flow_minute", fun x -> x)
          ; ("SELECT MIN(minute) FROM well_service_minute", fun x -> x)
          ; ("SELECT MIN(hour) FROM well_http_hour", fun h -> h * 60)
          ; ("SELECT MIN(hour) FROM well_http_flow_hour", fun h -> h * 60)
          ; ("SELECT MIN(hour) FROM well_service_hour", fun h -> h * 60) ]
        in
        let max_queries =
          [ ("SELECT MAX(minute) FROM well_http_minute", fun x -> x)
          ; ("SELECT MAX(minute) FROM well_http_flow_minute", fun x -> x)
          ; ("SELECT MAX(minute) FROM well_service_minute", fun x -> x)
          ; ("SELECT MAX(hour) FROM well_http_hour", fun h -> (h * 60) + 59)
          ; ("SELECT MAX(hour) FROM well_http_flow_hour", fun h -> (h * 60) + 59)
          ; ("SELECT MAX(hour) FROM well_service_hour", fun h -> (h * 60) + 59) ]
        in
        let oldest =
          List.fold_left
            (fun acc (sql, conv) ->
              match read_opt_int sql with
              | Some v -> update_min acc (conv v)
              | None -> acc)
            None min_queries
        in
        let newest =
          List.fold_left
            (fun acc (sql, conv) ->
              match read_opt_int sql with
              | Some v -> update_max acc (conv v)
              | None -> acc)
            None max_queries
        in
        (oldest, newest))
  in
  let oldest = ref oldest_db in
  let newest = ref newest_db in
  let consider m =
    oldest := update_min !oldest m;
    newest := update_max !newest m
  in
  Mutex.lock mu;
  Hashtbl.iter (fun (m, _, _, _) _ -> consider m) http_mem;
  Hashtbl.iter (fun (m, _, _) _ -> consider m) flow_mem;
  Hashtbl.iter (fun (m, _, _) _ -> consider m) service_mem;
  Mutex.unlock mu;
  match (!oldest, !newest) with
  | Some a, Some b -> Some (a, b)
  | _ -> None

let active_mutes () =
  load_mutes ();
  let now = Unix.gettimeofday () in
  Mutex.lock mu;
  ignore (drop_expired_mutes now);
  let acc = ref [] in
  Hashtbl.iter
    (fun (service, rpc) until_unix ->
      if until_unix > now then acc := { service; rpc; until_unix } :: !acc)
    mutes;
  Mutex.unlock mu;
  List.sort (fun a b -> compare (a.service, a.rpc) (b.service, b.rpc)) !acc

let mute ~service ~rpc ~until_unix =
  Db.with_well_db (fun db ->
      ensure db;
      with_stmt db
        {|INSERT INTO well_metric_mute (service, rpc, until_unix)
          VALUES (?, ?, ?)
          ON CONFLICT (service, rpc) DO UPDATE SET until_unix = excluded.until_unix|}
        (fun stmt ->
          bind_text stmt 1 service;
          bind_text stmt 2 rpc;
          ignore (Sqlite3.bind stmt 3 (Sqlite3.Data.FLOAT until_unix));
          run stmt));
  Mutex.lock mu;
  Hashtbl.replace mutes (service, rpc) until_unix;
  mutes_loaded := true;
  Mutex.unlock mu

let unmute ~service ~rpc =
  Db.with_well_db (fun db ->
      ensure db;
      with_stmt db "DELETE FROM well_metric_mute WHERE service = ? AND rpc = ?"
        (fun stmt ->
          bind_text stmt 1 service;
          bind_text stmt 2 rpc;
          run stmt));
  Mutex.lock mu;
  Hashtbl.remove mutes (service, rpc);
  mutes_loaded := true;
  Mutex.unlock mu

let forget_off () =
  Mutex.lock off_mu;
  off_loaded := false;
  Atomic.set off_services (Hashtbl.create 4);
  Mutex.unlock off_mu

let _forget_cache () =
  Mutex.lock mu;
  Hashtbl.clear mutes;
  mutes_loaded := false;
  Mutex.unlock mu;
  forget_off ()

let _reset () =
  Mutex.lock mu;
  Hashtbl.clear http_mem;
  Hashtbl.clear flow_mem;
  Hashtbl.clear service_mem;
  Hashtbl.clear mutes;
  mutes_loaded := false;
  last_flush := 0.;
  last_retain_minute := -1;
  flushing := false;
  Mutex.unlock mu;
  forget_off ();
  Db.with_well_db (fun db ->
      ensure db;
      exec db "DELETE FROM well_http_minute";
      exec db "DELETE FROM well_http_flow_minute";
      exec db "DELETE FROM well_service_minute";
      exec db "DELETE FROM well_http_hour";
      exec db "DELETE FROM well_http_flow_hour";
      exec db "DELETE FROM well_service_hour";
      exec db "DELETE FROM well_metric_mute";
      exec db "DELETE FROM well_metric_service_off")
