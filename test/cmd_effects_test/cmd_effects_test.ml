module C = Component_access.Cmd

let pass = ref 0
let fail = ref 0

let check name cond =
  if cond then incr pass
  else begin
    incr fail;
    Printf.eprintf "FAIL: %s\n%!" name
  end

let () =
  check "is_none for none" (C.is_none C.none);
  check "is_none for empty batch" (C.is_none (C.batch []));
  check "is_none for nested batch of nones"
    (C.is_none (C.batch [ C.none; C.batch [ C.none ] ]));
  check "is_none false for msg" (not (C.is_none (C.msg 1)));
  check "is_none false for batch with msg"
    (not (C.is_none (C.batch [ C.none; C.msg 2 ])));

  let acc = ref [] in
  let cmd =
    C.batch
      [
        C.msg 1;
        C.batch [ C.msg 2; C.msg 3 ];
        C.none;
        C.emit "e";
        C.focus "#x";
        C.emit_dom ~name:"want-remind" ();
        C.send ~addr:"project-docs" 7;
      ]
  in
  C.iter cmd
    ~none:(fun () -> acc := "none" :: !acc)
    ~msg:(fun m -> acc := ("msg:" ^ string_of_int m) :: !acc)
    ~emit:(fun e -> acc := ("emit:" ^ e) :: !acc)
    ~emit_dom:(fun ~name ~detail:_ -> acc := ("dom:" ^ name) :: !acc)
    ~focus:(fun s -> acc := ("focus:" ^ s) :: !acc)
    ~perform:(fun _ -> acc := "perform" :: !acc)
    ~send:(fun ~addr packed ->
      acc := ("send:" ^ addr ^ ":" ^ string_of_int (Obj.obj packed)) :: !acc);
  let got = String.concat "," (List.rev !acc) in
  check "iter walks batch in order"
    (got = "msg:1,msg:2,msg:3,none,emit:e,focus:#x,dom:want-remind,send:project-docs:7");

  let hit = ref false in
  let perf_cmd =
    C.perform (fun ~dispatch ->
      hit := true;
      dispatch 42)
  in
  check "perform is not is_none" (not (C.is_none perf_cmd));
  let perf_got = ref 0 in
  C.iter perf_cmd
    ~none:(fun () -> ())
    ~msg:(fun _ -> ())
    ~emit:(fun _ -> ())
    ~emit_dom:(fun ~name:_ ~detail:_ -> ())
    ~focus:(fun _ -> ())
    ~perform:(fun f -> f ~dispatch:(fun m -> perf_got := m))
    ~send:(fun ~addr:_ _ -> ());
  check "perform invokes run" !hit;
  check "perform dispatches message" (!perf_got = 42);

  check "send is not is_none" (not (C.is_none (C.send ~addr:"loop-a" 1)));
  let got_addr = ref "" in
  let got_n = ref 0 in
  C.iter
    (C.send ~addr:"loop-a" 9)
    ~none:(fun () -> ())
    ~msg:(fun _ -> ())
    ~emit:(fun _ -> ())
    ~emit_dom:(fun ~name:_ ~detail:_ -> ())
    ~focus:(fun _ -> ())
    ~perform:(fun _ -> ())
    ~send:(fun ~addr packed ->
      got_addr := addr;
      got_n := Obj.obj packed);
  check "send yields addr" (!got_addr = "loop-a");
  check "send yields packed payload" (!got_n = 9);

  let dom_acc = ref [] in
  let dom_cmd =
    C.batch
      [
        C.emit_dom ~name:"empty" ();
        C.emit_dom ~name:"query" ~detail:(C.String "Shared · S1") ();
        C.emit_dom ~name:"loaded" ~detail:(C.Int 12) ();
        C.emit_dom ~name:"ratio" ~detail:(C.Float 1.5) ();
        C.emit_dom ~name:"submitting" ~detail:(C.Bool true) ();
      ]
  in
  C.iter dom_cmd
    ~none:(fun () -> ())
    ~msg:(fun _ -> ())
    ~emit:(fun _ -> ())
    ~emit_dom:(fun ~name ~detail ->
      let tag =
        match detail with
        | None -> "none"
        | Some (C.String s) -> "string:" ^ s
        | Some (C.Int i) -> "int:" ^ string_of_int i
        | Some (C.Float f) -> Printf.sprintf "float:%.1f" f
        | Some (C.Bool b) -> "bool:" ^ string_of_bool b
        | Some (C.Js _) -> "js"
      in
      dom_acc := (name ^ "=" ^ tag) :: !dom_acc)
    ~focus:(fun _ -> ())
    ~perform:(fun _ -> ())
    ~send:(fun ~addr:_ _ -> ());
  let dom_got = String.concat ";" (List.rev !dom_acc) in
  check "emit_dom carries typed dom_detail values"
    (dom_got
     = "empty=none;query=string:Shared · S1;loaded=int:12;ratio=float:1.5;submitting=bool:true");

  Printf.printf "cmd effects tests: %d passed, %d failed\n%!" !pass !fail;
  exit (if !fail > 0 then 1 else 0)
