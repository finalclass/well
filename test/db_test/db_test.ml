open Well_test

let () =
  (* Register a test table *)
  Well.Db.register_table {
    name = "test_users";
    columns = [
      { cname = "id"; sqlite_type = "INTEGER"; primary = true; nullable = false };
      { cname = "name"; sqlite_type = "TEXT"; primary = false; nullable = false };
      { cname = "email"; sqlite_type = "TEXT"; primary = false; nullable = false };
      { cname = "active"; sqlite_type = "INTEGER"; primary = false; nullable = false };
    ];
  };

  Well.Db.register_table ~database:"ledger.sqlite" {
    name = "test_ledger";
    columns = [
      { cname = "account"; sqlite_type = "TEXT"; primary = true; nullable = false };
      { cname = "period"; sqlite_type = "TEXT"; primary = true; nullable = false };
      { cname = "balance"; sqlite_type = "INTEGER"; primary = false; nullable = false };
    ];
  };

  Well.Db.register_table ~database:"rejected.sqlite" {
    name = "sqlite_reserved";
    columns = [
      { cname = "id"; sqlite_type = "INTEGER"; primary = true; nullable = false };
    ];
  };

  Well.Db.register_table ~database:"nullable_migrate.sqlite" {
    name = "nullable_items";
    columns = [
      { cname = "id"; sqlite_type = "INTEGER"; primary = true; nullable = false };
      { cname = "note"; sqlite_type = "TEXT"; primary = false; nullable = true };
      { cname = "count"; sqlite_type = "INTEGER"; primary = false; nullable = true };
      { cname = "ratio"; sqlite_type = "REAL"; primary = false; nullable = true };
      { cname = "required_tag"; sqlite_type = "TEXT"; primary = false; nullable = false };
    ];
  };

  let table_exists db name =
    let stmt = Sqlite3.prepare db
      "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?" in
    ignore (Sqlite3.bind_text stmt 1 name);
    let exists = Sqlite3.step stmt = Sqlite3.Rc.ROW in
    ignore (Sqlite3.finalize stmt);
    exists
  in

  let with_memory_pool filename f =
    let old_memory_mode = !(Well.Db.memory_mode) in
    Well.Db.memory_mode := true;
    Fun.protect
      ~finally:(fun () -> Well.Db.memory_mode := old_memory_mode)
      (fun () ->
        let pool = Well.Db.create_pool ~size:1 ~filename () in
        Fun.protect
          ~finally:(fun () -> Well.Db.close_pool pool)
          (fun () -> Well.Db.with_conn pool f))
  in

  let capture_logs f =
    let lines = ref [] in
    let old_hook = !Well.Log._hook in
    Well.Log._hook := Some (fun _ level msg _ -> lines := (level, msg) :: !lines);
    Fun.protect
      ~finally:(fun () -> Well.Log._hook := old_hook)
      (fun () -> f ());
    List.rev !lines
  in

  let run_domains count f =
    let domains = List.init count (fun i -> Domain.spawn (fun () -> f i)) in
    List.iter Domain.join domains
  in

  let expect_no_concurrent_leases with_db close =
    let active = Atomic.make 0 in
    let overlapped = Atomic.make false in
    Fun.protect
      ~finally:close
      (fun () ->
        run_domains 16 (fun domain_id ->
          for iteration = 1 to 20 do
            with_db (fun db ->
              if Atomic.fetch_and_add active 1 <> 0 then
                Atomic.set overlapped true;
              Fun.protect
                ~finally:(fun () -> ignore (Atomic.fetch_and_add active (-1)))
                (fun () ->
                  ignore (Well.Db.query db "SELECT ? + ?" [
                    Well.Db.Int domain_id;
                    Well.Db.Int iteration;
                  ] (fun row -> row.int 0));
                  Unix.sleepf 0.001))
          done);
        expect (Atomic.get overlapped) |> to_be_false)
  in

  let with_temp_data_dir f =
    let dir = Filename.temp_file "well-db-test-" "" in
    Sys.remove dir;
    Unix.mkdir dir 0o700;
    Fun.protect
      ~finally:(fun () ->
        Array.iter
          (fun name -> Sys.remove (Filename.concat dir name))
          (Sys.readdir dir);
        Unix.rmdir dir)
      (fun () -> f dir)
  in

  describe "Well.Db" (fun () ->

    describe "with_test_db" (fun () ->
      it "opens in-memory db" (fun () ->
        Well.Db.with_test_db (fun db ->
          let stmt = Sqlite3.prepare db "SELECT 1" in
          let ok = Sqlite3.step stmt = Sqlite3.Rc.ROW in
          ignore (Sqlite3.finalize stmt);
          expect ok |> to_be_true
        )
      );
      it "auto-migrates registered tables" (fun () ->
        Well.Db.with_test_db (fun db ->
          let stmt = Sqlite3.prepare db
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name='test_users'" in
          let exists = Sqlite3.step stmt = Sqlite3.Rc.ROW in
          ignore (Sqlite3.finalize stmt);
          expect exists |> to_be_true
        )
      );
      it "table has correct columns" (fun () ->
        Well.Db.with_test_db (fun db ->
          let stmt = Sqlite3.prepare db "PRAGMA table_info(test_users)" in
          let cols = ref [] in
          let rec loop () =
            match Sqlite3.step stmt with
            | Sqlite3.Rc.ROW ->
                let name = match Sqlite3.column stmt 1 with
                  | Sqlite3.Data.TEXT s -> s | _ -> "" in
                cols := name :: !cols;
                loop ()
            | _ -> ()
          in
          loop ();
          ignore (Sqlite3.finalize stmt);
          let cols = !cols in
          expect (List.mem "id" cols) |> to_be_true;
          expect (List.mem "name" cols) |> to_be_true;
          expect (List.mem "email" cols) |> to_be_true;
          expect (List.mem "active" cols) |> to_be_true
        )
      );
    );

    describe "auto_migrate" (fun () ->
      it "adds a missing column to a table whose name differs in ASCII case" (fun () ->
        let db = Sqlite3.db_open ":memory:" in
        Fun.protect
          ~finally:(fun () -> ignore (Sqlite3.db_close db))
          (fun () ->
            ignore (Well.Db.exec db
              "CREATE TABLE TEST_USERS (id INTEGER PRIMARY KEY, name TEXT NOT NULL, email TEXT NOT NULL)" []);
            ignore (Well.Db.exec db
              "INSERT INTO TEST_USERS VALUES (1, 'Alice', 'alice@example.com')" []);
            let reports_only_missing_column =
              match Well.Db.diff db with
              | [Well.Db.Add_column { table = "test_users"; column }] ->
                  column.cname = "active"
              | _ -> false
            in
            expect reports_only_missing_column |> to_be_true;
            Well.Db.auto_migrate db;
            expect (Well.Db.diff db = []) |> to_be_true;
            let users = Well.Db.query db "SELECT name, email, active FROM TEST_USERS" []
              (fun row -> row.text 0, row.text 1, row.int 2) in
            expect (users = ["Alice", "alice@example.com", 0]) |> to_be_true;
            expect (capture_logs (fun () -> Well.Db.auto_migrate db) = [])
            |> to_be_true));
      it "recognizes existing columns regardless of ASCII case" (fun () ->
        let db = Sqlite3.db_open ":memory:" in
        Fun.protect
          ~finally:(fun () -> ignore (Sqlite3.db_close db))
          (fun () ->
            ignore (Well.Db.exec db
              "CREATE TABLE test_users (ID INTEGER PRIMARY KEY, NAME TEXT NOT NULL, EMAIL TEXT NOT NULL, ACTIVE INTEGER NOT NULL)" []);
            ignore (Well.Db.exec db
              "INSERT INTO test_users VALUES (1, 'Alice', 'alice@example.com', 1)" []);
            let logs = capture_logs (fun () ->
              Well.Db.auto_migrate db;
              Well.Db.auto_migrate db) in
            expect (logs = []) |> to_be_true;
            expect (Well.Db.diff db = []) |> to_be_true;
            let names = Well.Db.query db "SELECT name FROM test_users WHERE id = 1" []
              (fun row -> row.text 0) in
            expect (names = ["Alice"]) |> to_be_true));
      it "creates a table with a compound primary key" (fun () ->
        with_memory_pool "ledger.sqlite" (fun db ->
          expect (table_exists db "test_ledger") |> to_be_true;
          ignore (Sqlite3.exec db
            "INSERT INTO test_ledger (account, period, balance) VALUES ('a', '2026-11', 1)");
          let duplicate = Sqlite3.exec db
            "INSERT INTO test_ledger (account, period, balance) VALUES ('a', '2026-11', 2)" in
          expect (duplicate = Sqlite3.Rc.CONSTRAINT) |> to_be_true)
      );
      it "creates only the tables registered for the pool's database" (fun () ->
        with_memory_pool "ledger.sqlite" (fun db ->
          expect (table_exists db "test_users") |> to_be_false);
        with_memory_pool "app.sqlite" (fun db ->
          expect (table_exists db "test_users") |> to_be_true;
          expect (table_exists db "test_ledger") |> to_be_false)
      );
      it "reports a table SQLite rejects as an error, not as created" (fun () ->
        let logs = capture_logs (fun () ->
          with_memory_pool "rejected.sqlite" (fun db ->
            expect (table_exists db "sqlite_reserved") |> to_be_false)) in
        expect (List.exists (fun (level, _) -> level = "error") logs) |> to_be_true;
        expect (List.exists (fun (_, msg) -> msg = "created table sqlite_reserved") logs)
        |> to_be_false
      );
      it "leaves newly added nullable columns NULL on existing rows" (fun () ->
        let db = Sqlite3.db_open ":memory:" in
        Fun.protect
          ~finally:(fun () -> ignore (Sqlite3.db_close db))
          (fun () ->
            ignore (Well.Db.exec db
              "CREATE TABLE nullable_items (id INTEGER PRIMARY KEY)" []);
            ignore (Well.Db.exec db
              "INSERT INTO nullable_items (id) VALUES (1)" []);
            Well.Db.auto_migrate ~database:"nullable_migrate.sqlite" db;
            ignore (Well.Db.exec db
              "INSERT INTO nullable_items (id) VALUES (2)" []);
            let rows = Well.Db.query db
              "SELECT id, note, count, ratio, required_tag FROM nullable_items ORDER BY id"
              []
              (fun row ->
                row.int 0, row.text_opt 1, row.int_opt 2, row.float_opt 3, row.text 4)
            in
            expect (rows = [
              1, None, None, None, "";
              2, None, None, None, "";
            ]) |> to_be_true));
    );

    describe "CRUD operations" (fun () ->
      it "insert and select" (fun () ->
        Well.Db.with_test_db (fun db ->
          ignore (Sqlite3.exec db
            "INSERT INTO test_users (name, email, active) VALUES ('alice', 'a@b.com', 1)");
          let stmt = Sqlite3.prepare db "SELECT name FROM test_users WHERE email='a@b.com'" in
          let _ = Sqlite3.step stmt in
          let name = Sqlite3.column_text stmt 0 in
          ignore (Sqlite3.finalize stmt);
          expect name |> to_equal_string "alice"
        )
      );
    );

    describe "diff" (fun () ->
      it "detects new table" (fun () ->
        let db = Sqlite3.db_open ":memory:" in
        (* Don't create any tables — diff should see test_users as needing creation *)
        let diffs = Well.Db.diff db in
        let has_create = List.exists (fun d ->
          match d with
          | Well.Db.Create_table t -> t.name = "test_users"
          | _ -> false
        ) diffs in
        expect has_create |> to_be_true;
        ignore (Sqlite3.db_close db)
      );
      it "considers only the tables of the given database" (fun () ->
        let db = Sqlite3.db_open ":memory:" in
        let created database =
          List.filter_map (function
            | Well.Db.Create_table t -> Some t.name
            | _ -> None) (Well.Db.diff ~database db)
        in
        expect (created "ledger.sqlite" = ["test_ledger"]) |> to_be_true;
        expect (List.mem "test_ledger" (created "app.sqlite")) |> to_be_false;
        ignore (Sqlite3.db_close db)
      );
      it "detects new column" (fun () ->
        let db = Sqlite3.db_open ":memory:" in
        (* Create table with fewer columns *)
        ignore (Sqlite3.exec db
          "CREATE TABLE test_users (id INTEGER PRIMARY KEY, name TEXT NOT NULL)");
        let diffs = Well.Db.diff db in
        let has_add = List.exists (fun d ->
          match d with
          | Well.Db.Add_column { table = "test_users"; column } ->
              column.cname = "email" || column.cname = "active"
          | _ -> false
        ) diffs in
        expect has_add |> to_be_true;
        ignore (Sqlite3.db_close db)
      );
    );

    describe "transaction" (fun () ->
      it "commits on success" (fun () ->
        Well.Db.with_test_db (fun db ->
          Well.Db.transaction db (fun db ->
            ignore (Sqlite3.exec db
              "INSERT INTO test_users (name, email, active) VALUES ('tx', 'tx@x.com', 1)")
          );
          let stmt = Sqlite3.prepare db "SELECT COUNT(*) FROM test_users WHERE name='tx'" in
          let _ = Sqlite3.step stmt in
          let count = Int64.to_int (Sqlite3.column_int64 stmt 0) in
          ignore (Sqlite3.finalize stmt);
          expect count |> to_equal_int 1
        )
      );
      it "rolls back on exception" (fun () ->
        Well.Db.with_test_db (fun db ->
          (try
            Well.Db.transaction db (fun db ->
              ignore (Sqlite3.exec db
                "INSERT INTO test_users (name, email, active) VALUES ('fail', 'f@x.com', 1)");
              failwith "boom"
            )
          with Failure _ -> ());
          let stmt = Sqlite3.prepare db "SELECT COUNT(*) FROM test_users WHERE name='fail'" in
          let _ = Sqlite3.step stmt in
          let count = Int64.to_int (Sqlite3.column_int64 stmt 0) in
          ignore (Sqlite3.finalize stmt);
          expect count |> to_equal_int 0
        )
      );
    );

    describe "transaction_result" (fun () ->
      it "commits on Ok" (fun () ->
        Well.Db.with_test_db (fun db ->
          let result = Well.Db.transaction_result db (fun db ->
            ignore (Sqlite3.exec db
              "INSERT INTO test_users (name, email, active) VALUES ('ok', 'ok@x.com', 1)");
            Ok 1
          ) in
          (match result with Ok n -> expect n |> to_equal_int 1 | Error _ -> ());
          let stmt = Sqlite3.prepare db "SELECT COUNT(*) FROM test_users WHERE name='ok'" in
          let _ = Sqlite3.step stmt in
          let count = Int64.to_int (Sqlite3.column_int64 stmt 0) in
          ignore (Sqlite3.finalize stmt);
          expect count |> to_equal_int 1
        )
      );
    );

    describe "connection pools" (fun () ->
      it "leases create_pool connections exclusively across domains" (fun () ->
        let old_memory_mode = !(Well.Db.memory_mode) in
        Well.Db.memory_mode := true;
        Fun.protect
          ~finally:(fun () -> Well.Db.memory_mode := old_memory_mode)
          (fun () ->
            let pool = Well.Db.create_pool ~size:1 ~filename:"pool_concurrency" () in
            expect_no_concurrent_leases
              (fun f -> Well.Db.with_conn pool f)
              (fun () -> Well.Db.close_pool pool))
      );

      it "returns create_pool connections when callbacks raise" (fun () ->
        let old_memory_mode = !(Well.Db.memory_mode) in
        Well.Db.memory_mode := true;
        Fun.protect
          ~finally:(fun () -> Well.Db.memory_mode := old_memory_mode)
          (fun () ->
            let pool = Well.Db.create_pool ~size:1 ~filename:"pool_raise" () in
            Fun.protect
              ~finally:(fun () -> Well.Db.close_pool pool)
              (fun () ->
                (try
                   Well.Db.with_conn pool (fun _db -> failwith "expected")
                 with Failure _ -> ());
                Well.Db.with_conn pool (fun db ->
                  let rows = Well.Db.query db "SELECT 1" [] (fun row -> row.int 0) in
                  expect (List.hd rows) |> to_equal_int 1)))
      );

      it "allows nested leases on the same domain" (fun () ->
        let old_memory_mode = !(Well.Db.memory_mode) in
        Well.Db.memory_mode := true;
        Fun.protect
          ~finally:(fun () -> Well.Db.memory_mode := old_memory_mode)
          (fun () ->
            let pool = Well.Db.create_pool ~size:1 ~filename:"pool_nested" () in
            Fun.protect
              ~finally:(fun () -> Well.Db.close_pool pool)
              (fun () ->
                Well.Db.with_conn pool (fun db_outer ->
                  ignore (Well.Db.query db_outer "SELECT 1" [] (fun row -> row.int 0));
                  Well.Db.with_conn pool (fun db_inner ->
                    let rows =
                      Well.Db.query db_inner "SELECT 2" [] (fun row -> row.int 0)
                    in
                    expect (List.hd rows) |> to_equal_int 2))))
      );

      it "leases well.sqlite connections exclusively across domains" (fun () ->
        let old_memory_mode = !(Well.Db.memory_mode) in
        Well.Db.close_well_db ();
        Well.Db.memory_mode := true;
        Fun.protect
          ~finally:(fun () ->
            Well.Db.close_well_db ();
            Well.Db.memory_mode := old_memory_mode)
          (fun () ->
            expect_no_concurrent_leases
              (fun f -> Well.Db.with_well_db f)
              Well.Db.close_well_db)
      );

      it "allows safe concurrent well.sqlite callbacks across leased connections" (fun () ->
        let old_memory_mode = !(Well.Db.memory_mode) in
        let old_data_dir = !(Well.Db.data_dir) in
        Well.Db.close_well_db ();
        Well.Db.memory_mode := false;
        Fun.protect
          ~finally:(fun () ->
            Well.Db.close_well_db ();
            Well.Db.memory_mode := old_memory_mode;
            Well.Db.data_dir := old_data_dir)
          (fun () ->
            with_temp_data_dir @@ fun dir ->
            Well.Db.data_dir := dir;
            let active = Atomic.make 0 in
            let overlapped = Atomic.make false in
            Fun.protect
              ~finally:Well.Db.close_well_db
              (fun () ->
                run_domains 16 (fun _domain_id ->
                  for _iteration = 1 to 20 do
                    Well.Db.with_well_db (fun db ->
                      if Atomic.fetch_and_add active 1 <> 0 then
                        Atomic.set overlapped true;
                      Fun.protect
                        ~finally:(fun () -> ignore (Atomic.fetch_and_add active (-1)))
                        (fun () ->
                          ignore (Well.Db.query db "SELECT 1" [] (fun row -> row.int 0));
                          Unix.sleepf 0.001))
                  done);
                expect (Atomic.get overlapped) |> to_be_true))
      );

      it "allows concurrent SQLite query helpers across app and framework pools" (fun () ->
        let old_memory_mode = !(Well.Db.memory_mode) in
        let old_data_dir = !(Well.Db.data_dir) in
        Well.Db.close_well_db ();
        Well.Db.memory_mode := false;
        Fun.protect
          ~finally:(fun () ->
            Well.Db.close_well_db ();
            Well.Db.memory_mode := old_memory_mode;
            Well.Db.data_dir := old_data_dir)
          (fun () ->
            with_temp_data_dir @@ fun dir ->
            Well.Db.data_dir := dir;
            let pool = Well.Db.create_pool ~size:4 ~filename:"app_serial.sqlite" () in
            let active = Atomic.make 0 in
            let overlapped = Atomic.make false in
            Fun.protect
              ~finally:(fun () -> Well.Db.close_pool pool; Well.Db.close_well_db ())
              (fun () ->
                run_domains 16 (fun domain_id ->
                  for iteration = 1 to 20 do
                    let with_db =
                      if (domain_id + iteration) mod 2 = 0 then
                        fun f -> Well.Db.with_conn pool f
                      else
                        fun f -> Well.Db.with_well_db f
                    in
                    with_db (fun db ->
                      ignore
                        (Well.Db.query db "SELECT 1" [] (fun row ->
                           if Atomic.fetch_and_add active 1 <> 0 then
                             Atomic.set overlapped true;
                           Fun.protect
                             ~finally:(fun () ->
                               ignore (Atomic.fetch_and_add active (-1)))
                             (fun () ->
                               Unix.sleepf 0.001;
                               row.int 0))))
                  done);
                expect (Atomic.get overlapped) |> to_be_true))
      );
      it "encodes NUL bytes in Text parameters without SQL syntax errors" (fun () ->
        Well.Db.with_test_db (fun db ->
          ignore
            (Well.Db.exec db
               "INSERT INTO test_users (id, name, email, active) VALUES (?, ?, ?, ?)"
               [ Well.Db.Int 1
               ; Well.Db.Text "approved"
               ; Well.Db.Text "a@example.test"
               ; Well.Db.Int 1 ]);
          ignore
            (Well.Db.exec db
               "INSERT INTO test_users (id, name, email, active) VALUES (?, ?, ?, ?)"
               [ Well.Db.Int 2
               ; Well.Db.Text "bad"
               ; Well.Db.Text "b@example.test"
               ; Well.Db.Int 1 ]);
          let matched =
            Well.Db.query db
              "SELECT name FROM test_users WHERE name IN (?, ?) ORDER BY id"
              [Well.Db.Text "approved"; Well.Db.Text "bad\000suffix"]
              (fun row -> row.text 0)
          in
          expect (matched = ["approved"]) |> to_be_true;
          let len =
            Well.Db.query_one db
              "SELECT length(CAST(? AS BLOB))"
              [Well.Db.Text "a'\000b\000"]
              (fun row -> row.int 0)
          in
          expect (len = Some 5) |> to_be_true;
          let exact =
            Well.Db.query_one db
              "SELECT ? = ('a''' || char(0) || 'b' || char(0))"
              [Well.Db.Text "a'\000b\000"]
              (fun row -> row.int 0)
          in
          expect (exact = Some 1) |> to_be_true;
          let eq_prefix =
            Well.Db.query_one db
              "SELECT ? = 'bad'"
              [Well.Db.Text "bad\000suffix"]
              (fun row -> row.int 0)
          in
          expect (eq_prefix = Some 0) |> to_be_true;
          let only_nul_len =
            Well.Db.query_one db
              "SELECT length(CAST(? AS BLOB))"
              [Well.Db.Text "\000"]
              (fun row -> row.int 0)
          in
          expect (only_nul_len = Some 1) |> to_be_true;
          let many_nuls = "bad" ^ String.make 2000 '\000' ^ "suffix" in
          let matched_many =
            Well.Db.query db
              "SELECT name FROM test_users WHERE name IN (?, ?) ORDER BY id"
              [Well.Db.Text "approved"; Well.Db.Text many_nuls]
              (fun row -> row.text 0)
          in
          expect (matched_many = ["approved"]) |> to_be_true;
          let many_len =
            Well.Db.query_one db
              "SELECT length(CAST(? AS BLOB))"
              [Well.Db.Text many_nuls]
              (fun row -> row.int 0)
          in
          expect (many_len = Some (String.length many_nuls)) |> to_be_true
        )
      );
    );
  );

  run ~source_file:__FILE__ () |> exit_with_result
