type client_row =
  { client_id: string
  ; kind: string
  ; client_name: string
  ; client_uri: string
  ; redirect_uris: string list
  ; grant_types: string list
  ; response_types: string list
  ; token_endpoint_auth_method: string
  ; secret_hash: string option
  ; metadata_hash: string option
  ; created_at: int
  ; expires_at: int option }

type pending_auth_row =
  { consent_hash: string
  ; owner_id: int
  ; session_id: string
  ; client_id: string
  ; client_name: string
  ; client_origin: string
  ; redirect_uri: string
  ; code_challenge: string
  ; state: string
  ; resource: string
  ; available_grants: string list
  ; offline_access: bool
  ; issue_refresh_token: bool
  ; expires_at: int
  ; consumed_at: int option }

type auth_code_row =
  { code_hash: string
  ; owner_id: int
  ; client_id: string
  ; client_name: string
  ; redirect_uri: string
  ; code_challenge: string
  ; resource: string
  ; grants: string list
  ; offline_access: bool
  ; issue_refresh_token: bool
  ; expires_at: int
  ; consumed_at: int option
  ; connection_id: int option
  ; scope_ids: string list option }

type connection_row =
  { id: int
  ; owner_id: int
  ; client_id: string
  ; client_name: string
  ; resource: string
  ; grants: string list
  ; offline_access: bool
  ; created_at: int
  ; last_used_at: int option
  ; revoked_at: int option
  ; scope_ids: string list option }

type access_token_lookup =
  { connection_id: int
  ; owner_id: int
  ; client_id: string
  ; client_name: string
  ; grants: string list
  ; last_used_at: int option
  ; scope_ids: string list option }

type refresh_token_lookup =
  { token_id: int
  ; connection_id: int
  ; owner_id: int
  ; client_id: string
  ; client_name: string
  ; resource: string
  ; grants: string list
  ; offline_access: bool
  ; token_expires_at: int
  ; rotated_at: int option
  ; token_revoked_at: int option
  ; connection_revoked_at: int option }

open struct
  let schema_sql =
    {|CREATE TABLE IF NOT EXISTS oauth_clients (
        client_id TEXT PRIMARY KEY NOT NULL,
        kind TEXT NOT NULL,
        client_name TEXT NOT NULL,
        client_uri TEXT NOT NULL DEFAULT '',
        redirect_uris TEXT NOT NULL,
        grant_types TEXT NOT NULL,
        response_types TEXT NOT NULL,
        token_endpoint_auth_method TEXT NOT NULL,
        secret_hash TEXT,
        metadata_hash TEXT,
        created_at INTEGER NOT NULL,
        expires_at INTEGER
      );
      CREATE INDEX IF NOT EXISTS oauth_clients_kind_expires_idx
        ON oauth_clients (kind, expires_at);
      CREATE INDEX IF NOT EXISTS oauth_clients_dcr_meta_idx
        ON oauth_clients (kind, metadata_hash);
      CREATE TABLE IF NOT EXISTS oauth_pending_authorizations (
        consent_hash TEXT PRIMARY KEY NOT NULL,
        owner_id INTEGER NOT NULL,
        session_id TEXT NOT NULL,
        client_id TEXT NOT NULL,
        client_name TEXT NOT NULL,
        client_origin TEXT NOT NULL,
        redirect_uri TEXT NOT NULL,
        code_challenge TEXT NOT NULL,
        state TEXT NOT NULL,
        resource TEXT NOT NULL,
        available_grants TEXT NOT NULL,
        offline_access INTEGER NOT NULL,
        issue_refresh_token INTEGER NOT NULL,
        created_at INTEGER NOT NULL,
        expires_at INTEGER NOT NULL,
        consumed_at INTEGER
      );
      CREATE INDEX IF NOT EXISTS oauth_pending_auth_expires_idx
        ON oauth_pending_authorizations (expires_at);
      CREATE TABLE IF NOT EXISTS oauth_authorization_codes (
        code_hash TEXT PRIMARY KEY NOT NULL,
        owner_id INTEGER NOT NULL,
        client_id TEXT NOT NULL,
        client_name TEXT NOT NULL,
        redirect_uri TEXT NOT NULL,
        code_challenge TEXT NOT NULL,
        resource TEXT NOT NULL,
        grants TEXT NOT NULL,
        offline_access INTEGER NOT NULL,
        issue_refresh_token INTEGER NOT NULL,
        created_at INTEGER NOT NULL,
        expires_at INTEGER NOT NULL,
        consumed_at INTEGER,
        connection_id INTEGER,
        scope_ids TEXT
      );
      CREATE INDEX IF NOT EXISTS oauth_auth_codes_expires_idx
        ON oauth_authorization_codes (expires_at);
      CREATE TABLE IF NOT EXISTS oauth_connections (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        owner_id INTEGER NOT NULL,
        client_id TEXT NOT NULL,
        client_name TEXT NOT NULL,
        resource TEXT NOT NULL,
        grants TEXT NOT NULL,
        offline_access INTEGER NOT NULL,
        created_at INTEGER NOT NULL,
        last_used_at INTEGER,
        revoked_at INTEGER,
        scope_ids TEXT,
        refresh_expires_at INTEGER
      );
      CREATE INDEX IF NOT EXISTS oauth_connections_owner_idx
        ON oauth_connections (owner_id, id DESC);
      CREATE INDEX IF NOT EXISTS oauth_connections_client_idx
        ON oauth_connections (client_id);
      CREATE TABLE IF NOT EXISTS oauth_access_tokens (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        connection_id INTEGER NOT NULL,
        token_hash TEXT UNIQUE NOT NULL,
        grants TEXT NOT NULL,
        created_at INTEGER NOT NULL,
        expires_at INTEGER NOT NULL
      );
      CREATE INDEX IF NOT EXISTS oauth_access_tokens_conn_idx
        ON oauth_access_tokens (connection_id);
      CREATE INDEX IF NOT EXISTS oauth_access_tokens_expires_idx
        ON oauth_access_tokens (expires_at);
      CREATE TABLE IF NOT EXISTS oauth_refresh_tokens (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        connection_id INTEGER NOT NULL,
        token_hash TEXT UNIQUE NOT NULL,
        created_at INTEGER NOT NULL,
        expires_at INTEGER NOT NULL,
        rotated_at INTEGER,
        revoked_at INTEGER
      );
      CREATE INDEX IF NOT EXISTS oauth_refresh_tokens_conn_idx
        ON oauth_refresh_tokens (connection_id);
      CREATE INDEX IF NOT EXISTS oauth_refresh_tokens_expires_idx
        ON oauth_refresh_tokens (expires_at);|}

  let savepoint_counter = Atomic.make 0

  let is_busy_rc = function
    | Sqlite3.Rc.BUSY
     |Sqlite3.Rc.LOCKED ->
        true
    | _ -> false

  let string_contains_sub ~needle haystack =
    let nlen = String.length needle in
    let hlen = String.length haystack in
    if nlen = 0
    then true
    else if nlen > hlen
    then false
    else
      let rec loop i =
        if i + nlen > hlen
        then false
        else if String.sub haystack i nlen = needle
        then true
        else loop (i + 1)
      in
      loop 0

  let is_within_transaction_error msg =
    string_contains_sub
      ~needle:"within a transaction"
      (String.lowercase_ascii msg)

  let retry_backoff_sleep attempt =
    let delay_s = float_of_int (min 50 (2 lsl min attempt 5)) /. 1000.0 in
    try Env.sleep delay_s with
    | Eio.Cancel.Cancelled _ as exn -> raise exn
    | Failure _
     |Effect.Unhandled _ -> (
      try Eio_unix.sleep delay_s with
      | Eio.Cancel.Cancelled _ as exn -> raise exn
      | Effect.Unhandled _ -> Unix.sleepf delay_s )

  let exec_with_busy_retry db sql =
    let max_attempts = 40 in
    let rec loop attempt =
      match Sqlite3.exec db sql with
      | Sqlite3.Rc.OK -> Sqlite3.Rc.OK
      | rc when is_busy_rc rc && attempt < max_attempts ->
          retry_backoff_sleep attempt ;
          loop (attempt + 1)
      | rc -> rc
    in
    loop 0

  let exec_sql db sql =
    match Sqlite3.exec db sql with
    | Sqlite3.Rc.OK -> ()
    | rc ->
        failwith
          (Printf.sprintf
             "OAuth SQLite error (%s): %s"
             (Sqlite3.Rc.to_string rc)
             (Sqlite3.errmsg db) )

  let with_statement db sql values f =
    let stmt = Sqlite3.prepare db sql in
    Fun.protect
      ~finally:(fun () -> ignore (Sqlite3.finalize stmt))
      (fun () ->
        List.iteri
          (fun index value ->
            if Sqlite3.bind stmt (index + 1) value <> Sqlite3.Rc.OK
            then failwith "OAuth database binding failed" )
          values ;
        f stmt )

  let has_column db ~table ~column =
    with_statement
      db
      (Printf.sprintf
         "SELECT 1 FROM pragma_table_info('%s') WHERE name = ? COLLATE NOCASE \
          LIMIT 1"
         table )
      [Sqlite3.Data.TEXT column]
      (fun stmt ->
        match Sqlite3.step stmt with
        | Sqlite3.Rc.ROW -> true
        | Sqlite3.Rc.DONE -> false
        | _ -> failwith "OAuth schema unavailable" )

  let exec db sql values =
    with_statement db sql values (fun stmt ->
        if Sqlite3.step stmt <> Sqlite3.Rc.DONE
        then failwith "OAuth database operation failed" )

  let encode_strings values =
    Yojson.Safe.to_string (`List (List.map (fun s -> `String s) values))

  let decode_strings_strict raw =
    try
      match Yojson.Safe.from_string raw with
      | `List items ->
          let rec collect acc = function
            | [] -> Some (List.rev acc)
            | `String s :: rest -> collect (s :: acc) rest
            | _ -> None
          in
          collect [] items
      | _ -> None
    with
    | _ -> None

  let decode_strings raw = Option.value ~default:[] (decode_strings_strict raw)

  let optional_int stmt index =
    match Sqlite3.column stmt index with
    | Sqlite3.Data.NULL -> None
    | _ -> Some (Sqlite3.column_int stmt index)

  let optional_text stmt index =
    match Sqlite3.column stmt index with
    | Sqlite3.Data.NULL -> None
    | _ -> Some (Sqlite3.column_text stmt index)

  let opt_int_param = function
    | None -> Sqlite3.Data.NULL
    | Some n -> Sqlite3.Data.INT (Int64.of_int n)

  let opt_text_param = function
    | None -> Sqlite3.Data.NULL
    | Some s -> Sqlite3.Data.TEXT s

  let optional_scope_ids stmt index =
    match Sqlite3.column stmt index with
    | Sqlite3.Data.NULL -> None
    | _ ->
        Some
          (Option.value
             ~default:[]
             (decode_strings_strict (Sqlite3.column_text stmt index)) )

  let scope_ids_param = function
    | None -> Sqlite3.Data.NULL
    | Some ids -> Sqlite3.Data.TEXT (encode_strings ids)

  let table_exists db name =
    with_statement
      db
      "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ? LIMIT 1"
      [Sqlite3.Data.TEXT name]
      (fun stmt ->
        match Sqlite3.step stmt with
        | Sqlite3.Rc.ROW -> true
        | Sqlite3.Rc.DONE -> false
        | _ -> failwith "OAuth schema unavailable" )

  let sql_in n = String.concat "," (List.init n (fun _ -> "?"))

  let client_row_of_stmt stmt =
    { client_id= Sqlite3.column_text stmt 0
    ; kind= Sqlite3.column_text stmt 1
    ; client_name= Sqlite3.column_text stmt 2
    ; client_uri= Sqlite3.column_text stmt 3
    ; redirect_uris= decode_strings (Sqlite3.column_text stmt 4)
    ; grant_types= decode_strings (Sqlite3.column_text stmt 5)
    ; response_types= decode_strings (Sqlite3.column_text stmt 6)
    ; token_endpoint_auth_method= Sqlite3.column_text stmt 7
    ; secret_hash= optional_text stmt 8
    ; metadata_hash= optional_text stmt 9
    ; created_at= Sqlite3.column_int stmt 10
    ; expires_at= optional_int stmt 11 }

  let prune_expired_refresh_families db ~cutoff =
    let stale_ids =
      with_statement
        db
        "SELECT id FROM oauth_connections WHERE refresh_expires_at IS NOT NULL \
         AND refresh_expires_at < ? LIMIT 64"
        [Sqlite3.Data.INT (Int64.of_int cutoff)]
        (fun stmt ->
          let rec collect acc =
            match Sqlite3.step stmt with
            | Sqlite3.Rc.ROW -> collect (Sqlite3.column_int stmt 0 :: acc)
            | Sqlite3.Rc.DONE -> List.rev acc
            | _ -> failwith "OAuth refresh prune lookup failed"
          in
          collect [] )
    in
    match stale_ids with
    | [] -> ()
    | ids ->
        let placeholders = sql_in (List.length ids) in
        let params =
          List.map (fun id -> Sqlite3.Data.INT (Int64.of_int id)) ids
        in
        exec
          db
          (Printf.sprintf
             "DELETE FROM oauth_refresh_tokens WHERE connection_id IN (%s)"
             placeholders )
          params ;
        exec
          db
          (Printf.sprintf
             "UPDATE oauth_connections SET refresh_expires_at = NULL WHERE id \
              IN (%s)"
             placeholders )
          params
end

let with_savepoint db f =
  let sp =
    Printf.sprintf "well_oauth_sp_%d" (Atomic.fetch_and_add savepoint_counter 1)
  in
  exec_sql db ("SAVEPOINT " ^ sp) ;
  let committed = ref false in
  Fun.protect
    ~finally:(fun () ->
      if not !committed
      then (
        ignore (Sqlite3.exec db ("ROLLBACK TO SAVEPOINT " ^ sp)) ;
        ignore (Sqlite3.exec db ("RELEASE SAVEPOINT " ^ sp)) ) )
    (fun () ->
      let result = f db in
      exec_sql db ("RELEASE SAVEPOINT " ^ sp) ;
      committed := true ;
      result )

let with_tx db f =
  match exec_with_busy_retry db "BEGIN IMMEDIATE" with
  | Sqlite3.Rc.OK ->
      let committed = ref false in
      Fun.protect
        ~finally:(fun () ->
          if not !committed then ignore (Sqlite3.exec db "ROLLBACK") )
        (fun () ->
          let result = f db in
          ( match exec_with_busy_retry db "COMMIT" with
          | Sqlite3.Rc.OK -> committed := true
          | rc ->
              failwith
                (Printf.sprintf
                   "OAuth SQLite COMMIT error (%s): %s"
                   (Sqlite3.Rc.to_string rc)
                   (Sqlite3.errmsg db) ) ) ;
          result )
  | Sqlite3.Rc.ERROR when is_within_transaction_error (Sqlite3.errmsg db) ->
      with_savepoint db f
  | rc ->
      failwith
        (Printf.sprintf
           "OAuth SQLite error (%s): %s"
           (Sqlite3.Rc.to_string rc)
           (Sqlite3.errmsg db) )

let ensure_schema_on_db db =
  exec_sql db schema_sql ;
  List.iter
    (fun table ->
      if not (has_column db ~table ~column:"scope_ids")
      then
        exec_sql
          db
          (Printf.sprintf "ALTER TABLE %s ADD COLUMN scope_ids TEXT" table) )
    ["oauth_authorization_codes"; "oauth_connections"] ;
  if not (has_column db ~table:"oauth_connections" ~column:"refresh_expires_at")
  then (
    exec_sql
      db
      "ALTER TABLE oauth_connections ADD COLUMN refresh_expires_at INTEGER" ;
    exec_sql
      db
      "UPDATE oauth_connections SET refresh_expires_at = CASE WHEN revoked_at \
       IS NOT NULL THEN (SELECT CASE WHEN MAX(r.expires_at) IS NULL THEN NULL \
       WHEN oauth_connections.revoked_at < MAX(r.expires_at) THEN \
       oauth_connections.revoked_at ELSE MAX(r.expires_at) END FROM \
       oauth_refresh_tokens r WHERE r.connection_id = oauth_connections.id) \
       ELSE (SELECT MAX(r.expires_at) FROM oauth_refresh_tokens r WHERE \
       r.connection_id = oauth_connections.id) END" ) ;
  exec_sql
    db
    "CREATE INDEX IF NOT EXISTS oauth_connections_refresh_prune_idx ON \
     oauth_connections (refresh_expires_at) WHERE refresh_expires_at IS NOT \
     NULL"

let upsert_client db ~now (row : client_row) =
  if row.kind = "cimd"
  then
    exec
      db
      "DELETE FROM oauth_clients WHERE kind='cimd' AND expires_at IS NOT NULL \
       AND expires_at < ?"
      [Sqlite3.Data.INT (Int64.of_int (now - 3600))] ;
  exec
    db
    "INSERT OR REPLACE INTO oauth_clients \
     (client_id,kind,client_name,client_uri,redirect_uris,grant_types,response_types,token_endpoint_auth_method,secret_hash,metadata_hash,created_at,expires_at) \
     VALUES (?,?,?,?,?,?,?,?,?,?,?,?)"
    Sqlite3.Data.
      [ TEXT row.client_id
      ; TEXT row.kind
      ; TEXT row.client_name
      ; TEXT row.client_uri
      ; TEXT (encode_strings row.redirect_uris)
      ; TEXT (encode_strings row.grant_types)
      ; TEXT (encode_strings row.response_types)
      ; TEXT row.token_endpoint_auth_method
      ; opt_text_param row.secret_hash
      ; opt_text_param row.metadata_hash
      ; INT (Int64.of_int row.created_at)
      ; opt_int_param row.expires_at ]

let delete_cimd_client db ~client_id =
  exec
    db
    "DELETE FROM oauth_clients WHERE client_id=? AND kind='cimd'"
    [Sqlite3.Data.TEXT client_id]

let find_client db ~client_id =
  with_statement
    db
    "SELECT \
     client_id,kind,client_name,client_uri,redirect_uris,grant_types,response_types,token_endpoint_auth_method,secret_hash,metadata_hash,created_at,expires_at \
     FROM oauth_clients WHERE client_id=?"
    [Sqlite3.Data.TEXT client_id]
    (fun stmt ->
      match Sqlite3.step stmt with
      | Sqlite3.Rc.ROW -> Some (client_row_of_stmt stmt)
      | Sqlite3.Rc.DONE -> None
      | _ -> failwith "OAuth client lookup unavailable" )

let find_dcr_by_metadata_hash db ~metadata_hash =
  with_statement
    db
    "SELECT \
     client_id,kind,client_name,client_uri,redirect_uris,grant_types,response_types,token_endpoint_auth_method,secret_hash,metadata_hash,created_at,expires_at \
     FROM oauth_clients WHERE kind='dcr' AND metadata_hash=? LIMIT 1"
    [Sqlite3.Data.TEXT metadata_hash]
    (fun stmt ->
      match Sqlite3.step stmt with
      | Sqlite3.Rc.ROW -> Some (client_row_of_stmt stmt)
      | Sqlite3.Rc.DONE -> None
      | _ -> failwith "OAuth client lookup unavailable" )

let insert_pending_auth db ~now (row : pending_auth_row) =
  exec
    db
    "DELETE FROM oauth_pending_authorizations WHERE expires_at < ?"
    [Sqlite3.Data.INT (Int64.of_int (now - 3600))] ;
  exec
    db
    "INSERT INTO oauth_pending_authorizations \
     (consent_hash,owner_id,session_id,client_id,client_name,client_origin,redirect_uri,code_challenge,state,resource,available_grants,offline_access,issue_refresh_token,created_at,expires_at,consumed_at) \
     VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,NULL)"
    Sqlite3.Data.
      [ TEXT row.consent_hash
      ; INT (Int64.of_int row.owner_id)
      ; TEXT row.session_id
      ; TEXT row.client_id
      ; TEXT row.client_name
      ; TEXT row.client_origin
      ; TEXT row.redirect_uri
      ; TEXT row.code_challenge
      ; TEXT row.state
      ; TEXT row.resource
      ; TEXT (encode_strings row.available_grants)
      ; INT (if row.offline_access then 1L else 0L)
      ; INT (if row.issue_refresh_token then 1L else 0L)
      ; INT (Int64.of_int now)
      ; INT (Int64.of_int row.expires_at) ]

let find_pending_auth db ~consent_hash =
  with_statement
    db
    "SELECT \
     consent_hash,owner_id,session_id,client_id,client_name,client_origin,redirect_uri,code_challenge,state,resource,available_grants,offline_access,issue_refresh_token,expires_at,consumed_at \
     FROM oauth_pending_authorizations WHERE consent_hash=?"
    [Sqlite3.Data.TEXT consent_hash]
    (fun stmt ->
      match Sqlite3.step stmt with
      | Sqlite3.Rc.ROW ->
          Some
            { consent_hash= Sqlite3.column_text stmt 0
            ; owner_id= Sqlite3.column_int stmt 1
            ; session_id= Sqlite3.column_text stmt 2
            ; client_id= Sqlite3.column_text stmt 3
            ; client_name= Sqlite3.column_text stmt 4
            ; client_origin= Sqlite3.column_text stmt 5
            ; redirect_uri= Sqlite3.column_text stmt 6
            ; code_challenge= Sqlite3.column_text stmt 7
            ; state= Sqlite3.column_text stmt 8
            ; resource= Sqlite3.column_text stmt 9
            ; available_grants= decode_strings (Sqlite3.column_text stmt 10)
            ; offline_access= Sqlite3.column_int stmt 11 <> 0
            ; issue_refresh_token= Sqlite3.column_int stmt 12 <> 0
            ; expires_at= Sqlite3.column_int stmt 13
            ; consumed_at= optional_int stmt 14 }
      | Sqlite3.Rc.DONE -> None
      | _ -> failwith "OAuth consent lookup unavailable" )

let consume_pending_auth db ~consent_hash ~owner_id ~session_id ~now =
  exec
    db
    "UPDATE oauth_pending_authorizations SET consumed_at=? WHERE \
     consent_hash=? AND owner_id=? AND session_id=? AND consumed_at IS NULL \
     AND expires_at>?"
    Sqlite3.Data.
      [ INT (Int64.of_int now)
      ; TEXT consent_hash
      ; INT (Int64.of_int owner_id)
      ; TEXT session_id
      ; INT (Int64.of_int now) ] ;
  Sqlite3.changes db = 1

let insert_auth_code db ~now (row : auth_code_row) =
  exec
    db
    "DELETE FROM oauth_authorization_codes WHERE expires_at < ?"
    [Sqlite3.Data.INT (Int64.of_int (now - 3600))] ;
  exec
    db
    "INSERT INTO oauth_authorization_codes \
     (code_hash,owner_id,client_id,client_name,redirect_uri,code_challenge,resource,grants,offline_access,issue_refresh_token,created_at,expires_at,consumed_at,connection_id,scope_ids) \
     VALUES (?,?,?,?,?,?,?,?,?,?,?,?,NULL,NULL,?)"
    Sqlite3.Data.
      [ TEXT row.code_hash
      ; INT (Int64.of_int row.owner_id)
      ; TEXT row.client_id
      ; TEXT row.client_name
      ; TEXT row.redirect_uri
      ; TEXT row.code_challenge
      ; TEXT row.resource
      ; TEXT (encode_strings row.grants)
      ; INT (if row.offline_access then 1L else 0L)
      ; INT (if row.issue_refresh_token then 1L else 0L)
      ; INT (Int64.of_int now)
      ; INT (Int64.of_int row.expires_at)
      ; scope_ids_param row.scope_ids ]

let find_auth_code db ~code_hash =
  with_statement
    db
    "SELECT \
     code_hash,owner_id,client_id,client_name,redirect_uri,code_challenge,resource,grants,offline_access,issue_refresh_token,expires_at,consumed_at,connection_id,scope_ids \
     FROM oauth_authorization_codes WHERE code_hash=?"
    [Sqlite3.Data.TEXT code_hash]
    (fun stmt ->
      match Sqlite3.step stmt with
      | Sqlite3.Rc.ROW ->
          Some
            { code_hash= Sqlite3.column_text stmt 0
            ; owner_id= Sqlite3.column_int stmt 1
            ; client_id= Sqlite3.column_text stmt 2
            ; client_name= Sqlite3.column_text stmt 3
            ; redirect_uri= Sqlite3.column_text stmt 4
            ; code_challenge= Sqlite3.column_text stmt 5
            ; resource= Sqlite3.column_text stmt 6
            ; grants= decode_strings (Sqlite3.column_text stmt 7)
            ; offline_access= Sqlite3.column_int stmt 8 <> 0
            ; issue_refresh_token= Sqlite3.column_int stmt 9 <> 0
            ; expires_at= Sqlite3.column_int stmt 10
            ; consumed_at= optional_int stmt 11
            ; connection_id= optional_int stmt 12
            ; scope_ids= optional_scope_ids stmt 13 }
      | Sqlite3.Rc.DONE -> None
      | _ -> failwith "OAuth code lookup unavailable" )

let mark_auth_code_consumed db ~code_hash ~connection_id ~now =
  exec
    db
    "UPDATE oauth_authorization_codes SET consumed_at=?, connection_id=? WHERE \
     code_hash=? AND consumed_at IS NULL"
    Sqlite3.Data.
      [INT (Int64.of_int now); INT (Int64.of_int connection_id); TEXT code_hash] ;
  Sqlite3.changes db = 1

let create_connection
    db
    ~owner_id
    ~client_id
    ~client_name
    ~resource
    ~grants
    ~offline_access
    ~scope_ids
    ~now =
  exec
    db
    "INSERT INTO oauth_connections \
     (owner_id,client_id,client_name,resource,grants,offline_access,created_at,last_used_at,revoked_at,scope_ids,refresh_expires_at) \
     VALUES (?,?,?,?,?,?,?,NULL,NULL,?,NULL)"
    Sqlite3.Data.
      [ INT (Int64.of_int owner_id)
      ; TEXT client_id
      ; TEXT client_name
      ; TEXT resource
      ; TEXT (encode_strings grants)
      ; INT (if offline_access then 1L else 0L)
      ; INT (Int64.of_int now)
      ; scope_ids_param scope_ids ] ;
  Int64.to_int (Sqlite3.last_insert_rowid db)

let insert_access_token db ~connection_id ~token_hash ~grants ~now ~expires_at =
  exec
    db
    "DELETE FROM oauth_access_tokens WHERE expires_at < ?"
    [Sqlite3.Data.INT (Int64.of_int (now - 3600))] ;
  exec
    db
    "INSERT INTO oauth_access_tokens \
     (connection_id,token_hash,grants,created_at,expires_at) VALUES \
     (?,?,?,?,?)"
    Sqlite3.Data.
      [ INT (Int64.of_int connection_id)
      ; TEXT token_hash
      ; TEXT (encode_strings grants)
      ; INT (Int64.of_int now)
      ; INT (Int64.of_int expires_at) ]

let insert_refresh_token db ~connection_id ~token_hash ~now ~expires_at =
  exec
    db
    "INSERT INTO oauth_refresh_tokens \
     (connection_id,token_hash,created_at,expires_at,rotated_at,revoked_at) \
     VALUES (?,?,?,?,NULL,NULL)"
    Sqlite3.Data.
      [ INT (Int64.of_int connection_id)
      ; TEXT token_hash
      ; INT (Int64.of_int now)
      ; INT (Int64.of_int expires_at) ] ;
  exec
    db
    "UPDATE oauth_connections SET refresh_expires_at = CASE WHEN \
     refresh_expires_at IS NULL OR refresh_expires_at < ? THEN ? ELSE \
     refresh_expires_at END WHERE id = ?"
    Sqlite3.Data.
      [ INT (Int64.of_int expires_at)
      ; INT (Int64.of_int expires_at)
      ; INT (Int64.of_int connection_id) ] ;
  prune_expired_refresh_families db ~cutoff:(now - 86400)

let revoke_connection_by_id db ~connection_id ~now =
  exec
    db
    "UPDATE oauth_connections SET revoked_at=COALESCE(revoked_at,?), \
     refresh_expires_at=CASE WHEN refresh_expires_at IS NOT NULL AND \
     refresh_expires_at > ? THEN ? ELSE refresh_expires_at END WHERE id=?"
    Sqlite3.Data.
      [ INT (Int64.of_int now)
      ; INT (Int64.of_int now)
      ; INT (Int64.of_int now)
      ; INT (Int64.of_int connection_id) ] ;
  exec
    db
    "UPDATE oauth_refresh_tokens SET revoked_at=COALESCE(revoked_at,?) WHERE \
     connection_id=?"
    Sqlite3.Data.[INT (Int64.of_int now); INT (Int64.of_int connection_id)]

let revoke_connection_for_owner db ~connection_id ~owner_id ~now =
  exec
    db
    "UPDATE oauth_connections SET revoked_at=COALESCE(revoked_at,?), \
     refresh_expires_at=CASE WHEN refresh_expires_at IS NOT NULL AND \
     refresh_expires_at > ? THEN ? ELSE refresh_expires_at END WHERE id=? AND \
     owner_id=?"
    Sqlite3.Data.
      [ INT (Int64.of_int now)
      ; INT (Int64.of_int now)
      ; INT (Int64.of_int now)
      ; INT (Int64.of_int connection_id)
      ; INT (Int64.of_int owner_id) ] ;
  let changed = Sqlite3.changes db > 0 in
  if changed
  then
    exec
      db
      "UPDATE oauth_refresh_tokens SET revoked_at=COALESCE(revoked_at,?) WHERE \
       connection_id=?"
      Sqlite3.Data.[INT (Int64.of_int now); INT (Int64.of_int connection_id)] ;
  changed

let revoke_user_connections db ~owner_id ~now =
  exec
    db
    "UPDATE oauth_pending_authorizations SET \
     consumed_at=COALESCE(consumed_at,?) WHERE owner_id=? AND consumed_at IS \
     NULL"
    Sqlite3.Data.[INT (Int64.of_int now); INT (Int64.of_int owner_id)] ;
  exec
    db
    "UPDATE oauth_authorization_codes SET consumed_at=COALESCE(consumed_at,?) \
     WHERE owner_id=? AND consumed_at IS NULL"
    Sqlite3.Data.[INT (Int64.of_int now); INT (Int64.of_int owner_id)] ;
  exec
    db
    "UPDATE oauth_refresh_tokens SET revoked_at=COALESCE(revoked_at,?) WHERE \
     connection_id IN (SELECT id FROM oauth_connections WHERE owner_id=?)"
    Sqlite3.Data.[INT (Int64.of_int now); INT (Int64.of_int owner_id)] ;
  exec
    db
    "UPDATE oauth_connections SET revoked_at=?, refresh_expires_at=CASE WHEN \
     refresh_expires_at IS NOT NULL AND refresh_expires_at > ? THEN ? ELSE \
     refresh_expires_at END WHERE owner_id=? AND revoked_at IS NULL"
    Sqlite3.Data.
      [ INT (Int64.of_int now)
      ; INT (Int64.of_int now)
      ; INT (Int64.of_int now)
      ; INT (Int64.of_int owner_id) ] ;
  Sqlite3.changes db

let list_connections db ~owner_id =
  with_statement
    db
    "SELECT \
     id,owner_id,client_id,client_name,resource,grants,offline_access,created_at,last_used_at,revoked_at,scope_ids \
     FROM oauth_connections WHERE owner_id=? ORDER BY id DESC"
    [Sqlite3.Data.INT (Int64.of_int owner_id)]
    (fun stmt ->
      let rec rows acc =
        match Sqlite3.step stmt with
        | Sqlite3.Rc.ROW ->
            let row =
              { id= Sqlite3.column_int stmt 0
              ; owner_id= Sqlite3.column_int stmt 1
              ; client_id= Sqlite3.column_text stmt 2
              ; client_name= Sqlite3.column_text stmt 3
              ; resource= Sqlite3.column_text stmt 4
              ; grants= decode_strings (Sqlite3.column_text stmt 5)
              ; offline_access= Sqlite3.column_int stmt 6 <> 0
              ; created_at= Sqlite3.column_int stmt 7
              ; last_used_at= optional_int stmt 8
              ; revoked_at= optional_int stmt 9
              ; scope_ids= optional_scope_ids stmt 10 }
            in
            rows (row :: acc)
        | Sqlite3.Rc.DONE -> List.rev acc
        | _ -> failwith "OAuth connection list unavailable"
      in
      rows [] )

let find_valid_access_token db ~token_hash ~resource ~now =
  with_statement
    db
    "SELECT \
     c.id,c.owner_id,c.client_id,c.client_name,t.grants,c.last_used_at,c.scope_ids \
     FROM oauth_access_tokens t JOIN oauth_connections c ON c.id = \
     t.connection_id WHERE t.token_hash=? AND t.expires_at>? AND c.revoked_at \
     IS NULL AND c.resource=?"
    Sqlite3.Data.[TEXT token_hash; INT (Int64.of_int now); TEXT resource]
    (fun stmt ->
      match Sqlite3.step stmt with
      | Sqlite3.Rc.ROW ->
          Option.map
            (fun grants ->
              { connection_id= Sqlite3.column_int stmt 0
              ; owner_id= Sqlite3.column_int stmt 1
              ; client_id= Sqlite3.column_text stmt 2
              ; client_name= Sqlite3.column_text stmt 3
              ; grants
              ; last_used_at= optional_int stmt 5
              ; scope_ids= optional_scope_ids stmt 6 } )
            (decode_strings_strict (Sqlite3.column_text stmt 4))
      | Sqlite3.Rc.DONE -> None
      | _ -> failwith "OAuth access token verification unavailable" )

let find_refresh_token db ~token_hash =
  with_statement
    db
    "SELECT \
     r.id,c.id,c.owner_id,c.client_id,c.client_name,c.resource,c.grants,c.offline_access,r.expires_at,r.rotated_at,r.revoked_at,c.revoked_at \
     FROM oauth_refresh_tokens r JOIN oauth_connections c ON c.id = \
     r.connection_id WHERE r.token_hash=?"
    [Sqlite3.Data.TEXT token_hash]
    (fun stmt ->
      match Sqlite3.step stmt with
      | Sqlite3.Rc.ROW ->
          Option.map
            (fun grants ->
              { token_id= Sqlite3.column_int stmt 0
              ; connection_id= Sqlite3.column_int stmt 1
              ; owner_id= Sqlite3.column_int stmt 2
              ; client_id= Sqlite3.column_text stmt 3
              ; client_name= Sqlite3.column_text stmt 4
              ; resource= Sqlite3.column_text stmt 5
              ; grants
              ; offline_access= Sqlite3.column_int stmt 7 <> 0
              ; token_expires_at= Sqlite3.column_int stmt 8
              ; rotated_at= optional_int stmt 9
              ; token_revoked_at= optional_int stmt 10
              ; connection_revoked_at= optional_int stmt 11 } )
            (decode_strings_strict (Sqlite3.column_text stmt 6))
      | Sqlite3.Rc.DONE -> None
      | _ -> failwith "OAuth refresh token lookup unavailable" )

let mark_refresh_token_rotated db ~token_id ~now =
  exec
    db
    "UPDATE oauth_refresh_tokens SET rotated_at=? WHERE id=? AND rotated_at IS \
     NULL AND revoked_at IS NULL"
    Sqlite3.Data.[INT (Int64.of_int now); INT (Int64.of_int token_id)] ;
  Sqlite3.changes db = 1

let touch_connection db ~connection_id ~now =
  exec
    db
    "UPDATE oauth_connections SET last_used_at=? WHERE id=?"
    Sqlite3.Data.[INT (Int64.of_int now); INT (Int64.of_int connection_id)]

let record_connection_use_best_effort db ~connection_id ~now =
  let previous_timeout =
    with_statement db "PRAGMA busy_timeout" [] (fun stmt ->
        match Sqlite3.step stmt with
        | Sqlite3.Rc.ROW -> Sqlite3.column_int stmt 0
        | _ -> 5000 )
  in
  Sqlite3.busy_timeout db 0 ;
  Fun.protect
    ~finally:(fun () -> Sqlite3.busy_timeout db previous_timeout)
    (fun () ->
      with_statement
        db
        "UPDATE oauth_connections SET last_used_at=? WHERE id=? AND \
         COALESCE(last_used_at, 0) <= ?"
        Sqlite3.Data.
          [ INT (Int64.of_int now)
          ; INT (Int64.of_int connection_id)
          ; INT (Int64.of_int (now - 60)) ]
        (fun stmt ->
          match Sqlite3.step stmt with
          | Sqlite3.Rc.DONE
           |Sqlite3.Rc.BUSY
           |Sqlite3.Rc.LOCKED ->
              ()
          | rc ->
              failwith
                ("OAuth connection use failed: " ^ Sqlite3.Rc.to_string rc) ) )

let clear_for_reset db ~keep_owner_ids =
  if table_exists db "oauth_pending_authorizations"
  then exec_sql db "DELETE FROM oauth_pending_authorizations" ;
  if table_exists db "oauth_authorization_codes"
  then exec_sql db "DELETE FROM oauth_authorization_codes" ;
  if table_exists db "oauth_connections"
  then (
    ( match keep_owner_ids with
    | [] -> exec_sql db "DELETE FROM oauth_connections"
    | ids ->
        let placeholders = sql_in (List.length ids) in
        let params =
          List.map (fun id -> Sqlite3.Data.INT (Int64.of_int id)) ids
        in
        exec
          db
          (Printf.sprintf
             "DELETE FROM oauth_connections WHERE owner_id NOT IN (%s)"
             placeholders )
          params ) ;
    if table_exists db "oauth_access_tokens"
    then
      exec_sql
        db
        "DELETE FROM oauth_access_tokens WHERE connection_id NOT IN (SELECT id \
         FROM oauth_connections)" ;
    if table_exists db "oauth_refresh_tokens"
    then
      exec_sql
        db
        "DELETE FROM oauth_refresh_tokens WHERE connection_id NOT IN (SELECT \
         id FROM oauth_connections)" ;
    if table_exists db "oauth_clients"
    then
      exec_sql
        db
        "DELETE FROM oauth_clients WHERE client_id NOT IN (SELECT client_id \
         FROM oauth_connections)" )
  else if table_exists db "oauth_clients"
  then exec_sql db "DELETE FROM oauth_clients"
