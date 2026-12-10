exception Store_busy of string

let busy_deadline_s = 0.5

let busy_backoff ~deadline attempt =
  let remaining = deadline -. Unix.gettimeofday () in
  if remaining <= 0.0 then false
  else begin
    let delay = Float.min 0.05 (0.005 *. float_of_int (attempt + 1)) in
    Env.try_sleep (Float.min delay remaining);
    true
  end

let exec_ok db sql =
  let deadline = Unix.gettimeofday () +. busy_deadline_s in
  let rec loop attempt =
    match Sqlite3.exec db sql with
    | Sqlite3.Rc.OK -> ()
    | (Sqlite3.Rc.BUSY | Sqlite3.Rc.LOCKED) as rc ->
        if busy_backoff ~deadline attempt then loop (attempt + 1)
        else
          raise
            (Store_busy
               ("Well.Session_store: " ^ Sqlite3.Rc.to_string rc ^ ": "
              ^ Sqlite3.errmsg db))
    | rc ->
        failwith
          ("Well.Session_store: " ^ Sqlite3.Rc.to_string rc ^ ": "
         ^ Sqlite3.errmsg db)
  in
  loop 0

let with_stmt db sql f =
  let stmt = Sqlite3.prepare db sql in
  Fun.protect ~finally:(fun () -> ignore (Sqlite3.finalize stmt)) (fun () -> f stmt)

let step_done db stmt =
  let deadline = Unix.gettimeofday () +. busy_deadline_s in
  let rec loop attempt =
    match Sqlite3.step stmt with
    | Sqlite3.Rc.DONE | Sqlite3.Rc.ROW -> ()
    | (Sqlite3.Rc.BUSY | Sqlite3.Rc.LOCKED) as rc ->
        ignore (Sqlite3.reset stmt);
        if busy_backoff ~deadline attempt then loop (attempt + 1)
        else
          raise
            (Store_busy
               ("Well.Session_store: " ^ Sqlite3.Rc.to_string rc ^ ": "
              ^ Sqlite3.errmsg db))
    | rc ->
        failwith
          ("Well.Session_store: " ^ Sqlite3.Rc.to_string rc ^ ": "
         ^ Sqlite3.errmsg db)
  in
  loop 0

let step_row db stmt =
  let deadline = Unix.gettimeofday () +. busy_deadline_s in
  let rec loop attempt =
    match Sqlite3.step stmt with
    | Sqlite3.Rc.ROW -> true
    | Sqlite3.Rc.DONE -> false
    | (Sqlite3.Rc.BUSY | Sqlite3.Rc.LOCKED) as rc ->
        if busy_backoff ~deadline attempt then loop (attempt + 1)
        else
          raise
            (Store_busy
               ("Well.Session_store: " ^ Sqlite3.Rc.to_string rc ^ ": "
              ^ Sqlite3.errmsg db))
    | rc ->
        failwith
          ("Well.Session_store: " ^ Sqlite3.Rc.to_string rc ^ ": "
         ^ Sqlite3.errmsg db)
  in
  loop 0

let ensure_table, _reset_tables =
  Db.once_resettable (fun db ->
    exec_ok db
      {|CREATE TABLE IF NOT EXISTS _well_sessions (
          session_id TEXT NOT NULL,
          key TEXT NOT NULL,
          value TEXT NOT NULL,
          updated_at REAL NOT NULL,
          PRIMARY KEY (session_id, key)
        )|})

let get ~session_id ~key =
  Db.with_well_db @@ fun db ->
  ensure_table db;
  let sql = "SELECT value FROM _well_sessions WHERE session_id = ? AND key = ?" in
  with_stmt db sql (fun stmt ->
    ignore (Sqlite3.bind stmt 1 (Sqlite3.Data.TEXT session_id));
    ignore (Sqlite3.bind stmt 2 (Sqlite3.Data.TEXT key));
    if step_row db stmt then Some (Sqlite3.column_text stmt 0) else None)

let set ~session_id ~key ~value =
  Db.with_well_db @@ fun db ->
  ensure_table db;
  let sql =
    {|INSERT OR REPLACE INTO _well_sessions (session_id, key, value, updated_at)
      VALUES (?, ?, ?, ?)|}
  in
  with_stmt db sql (fun stmt ->
    ignore (Sqlite3.bind stmt 1 (Sqlite3.Data.TEXT session_id));
    ignore (Sqlite3.bind stmt 2 (Sqlite3.Data.TEXT key));
    ignore (Sqlite3.bind stmt 3 (Sqlite3.Data.TEXT value));
    ignore (Sqlite3.bind stmt 4 (Sqlite3.Data.FLOAT (Unix.gettimeofday ())));
    step_done db stmt)

let delete ~session_id ~key =
  Db.with_well_db @@ fun db ->
  ensure_table db;
  let sql = "DELETE FROM _well_sessions WHERE session_id = ? AND key = ?" in
  with_stmt db sql (fun stmt ->
    ignore (Sqlite3.bind stmt 1 (Sqlite3.Data.TEXT session_id));
    ignore (Sqlite3.bind stmt 2 (Sqlite3.Data.TEXT key));
    step_done db stmt)

let clear ~session_id =
  Db.with_well_db @@ fun db ->
  ensure_table db;
  let sql = "DELETE FROM _well_sessions WHERE session_id = ?" in
  with_stmt db sql (fun stmt ->
    ignore (Sqlite3.bind stmt 1 (Sqlite3.Data.TEXT session_id));
    step_done db stmt)

let get_all_with_prefix ~session_id ~prefix =
  Db.with_well_db @@ fun db ->
  ensure_table db;
  let sql =
    "SELECT key, value FROM _well_sessions WHERE session_id = ? AND key LIKE ?"
  in
  with_stmt db sql (fun stmt ->
    ignore (Sqlite3.bind stmt 1 (Sqlite3.Data.TEXT session_id));
    ignore (Sqlite3.bind stmt 2 (Sqlite3.Data.TEXT (prefix ^ "%")));
    let results = ref [] in
    while step_row db stmt do
      let key = Sqlite3.column_text stmt 0 in
      let value = Sqlite3.column_text stmt 1 in
      results := (key, value) :: !results
    done;
    List.rev !results)

let delete_all_with_prefix ~session_id ~prefix =
  Db.with_well_db @@ fun db ->
  ensure_table db;
  let sql = "DELETE FROM _well_sessions WHERE session_id = ? AND key LIKE ?" in
  with_stmt db sql (fun stmt ->
    ignore (Sqlite3.bind stmt 1 (Sqlite3.Data.TEXT session_id));
    ignore (Sqlite3.bind stmt 2 (Sqlite3.Data.TEXT (prefix ^ "%")));
    step_done db stmt)

let copy_and_delete ~old_session_id ~new_session_id =
  Db.with_well_db @@ fun db ->
  ensure_table db;
  exec_ok db "BEGIN IMMEDIATE";
  try
    let sql = "INSERT INTO _well_sessions (session_id, key, value, updated_at) \
               SELECT ?, key, value, ? FROM _well_sessions WHERE session_id = ?" in
    with_stmt db sql (fun stmt ->
      ignore (Sqlite3.bind stmt 1 (Sqlite3.Data.TEXT new_session_id));
      ignore (Sqlite3.bind stmt 2 (Sqlite3.Data.FLOAT (Unix.gettimeofday ())));
      ignore (Sqlite3.bind stmt 3 (Sqlite3.Data.TEXT old_session_id));
      step_done db stmt);
    with_stmt db "DELETE FROM _well_sessions WHERE session_id = ?" (fun del ->
      ignore (Sqlite3.bind del 1 (Sqlite3.Data.TEXT old_session_id));
      step_done db del);
    exec_ok db "COMMIT"
  with exn ->
    (try ignore (Sqlite3.exec db "ROLLBACK") with _ -> ());
    raise exn

let get_all ~session_id =
  Db.with_well_db @@ fun db ->
  ensure_table db;
  let sql = "SELECT key, value FROM _well_sessions WHERE session_id = ?" in
  with_stmt db sql (fun stmt ->
    ignore (Sqlite3.bind stmt 1 (Sqlite3.Data.TEXT session_id));
    let results = ref [] in
    while step_row db stmt do
      let key = Sqlite3.column_text stmt 0 in
      let value = Sqlite3.column_text stmt 1 in
      results := (key, value) :: !results
    done;
    List.rev !results)

let find_sessions ~key ~value =
  Db.with_well_db @@ fun db ->
  ensure_table db;
  let sql = "SELECT DISTINCT session_id FROM _well_sessions WHERE key = ? AND value = ?" in
  with_stmt db sql (fun stmt ->
    ignore (Sqlite3.bind stmt 1 (Sqlite3.Data.TEXT key));
    ignore (Sqlite3.bind stmt 2 (Sqlite3.Data.TEXT value));
    let results = ref [] in
    while step_row db stmt do
      results := Sqlite3.column_text stmt 0 :: !results
    done;
    List.rev !results)

let delete_by_value ~key ~value =
  let sids = find_sessions ~key ~value in
  List.iter (fun session_id -> clear ~session_id) sids

let check () =
  try
    Db.with_well_db @@ fun db ->
    ensure_table db;
    with_stmt db "SELECT 1" (fun stmt -> step_row db stmt)
  with _ -> false

let cleanup ?(max_age_days = 30) () =
  Db.with_well_db @@ fun db ->
  ensure_table db;
  let cutoff =
    Unix.gettimeofday () -. (float_of_int max_age_days *. 86400.0)
  in
  let sql = "DELETE FROM _well_sessions WHERE updated_at < ?" in
  with_stmt db sql (fun stmt ->
    ignore (Sqlite3.bind stmt 1 (Sqlite3.Data.FLOAT cutoff));
    step_done db stmt)

let close () =
  _reset_tables ()

let () = Db.on_well_db_close _reset_tables

let get_persisted = get
let get_all_persisted = get_all
let set_persisted = set
let delete_persisted = delete
let clear_persisted = clear

let get ~session_id ~key =
  match Api_token.session_data session_id with
  | Some data -> List.assoc_opt key data
  | None -> get_persisted ~session_id ~key

let get_all ~session_id =
  match Api_token.session_data session_id with
  | Some data -> data
  | None -> get_all_persisted ~session_id

let set ~session_id ~key ~value =
  Api_token.protect_mutation session_id;
  set_persisted ~session_id ~key ~value

let delete ~session_id ~key =
  Api_token.protect_mutation session_id;
  delete_persisted ~session_id ~key

let clear ~session_id =
  Api_token.protect_mutation session_id;
  clear_persisted ~session_id
