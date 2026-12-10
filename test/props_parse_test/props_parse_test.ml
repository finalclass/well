module P = Component_access.Props

let pass = ref 0
let fail = ref 0

let check name cond =
  if cond then incr pass
  else begin
    incr fail;
    Printf.eprintf "FAIL: %s\n%!" name
  end

let () =
  let s = P.string "label" ~on:(fun v -> v) () in
  let b = P.bool "flag" ~on:(fun v -> string_of_bool v) () in
  let i = P.int "n" ~on:(fun v -> string_of_int v) () in
  let l = P.list "items" ~eq:String.equal ~on:(fun _ -> "x") in
  let o = P.of_eq "obj" ~eq:( = ) ~on:(fun _ -> "y") in
  let a =
    P.attr_or_prop "payload"
      ~of_string:(fun s -> Some s)
      ~of_js:(fun _ -> None)
      ~eq:String.equal
      ~on:(fun v -> v)
      ()
  in
  check "string prop is observable" (P.is_observable s);
  check "bool prop is observable" (P.is_observable b);
  check "int prop is observable" (P.is_observable i);
  check "list prop is not observable" (not (P.is_observable l));
  check "complex prop is not observable" (not (P.is_observable o));
  check "attr_or_prop is observable" (P.is_observable a);
  check "string prop name" (P.name s = "label");
  check "attr_or_prop name" (P.name a = "payload");
  check "list prop kind" (P.kind l = P.List);
  check "complex prop kind" (P.kind o = P.Complex);
  check "string prop kind" (P.kind s = P.String);
  check "attr_or_prop kind" (P.kind a = P.Attr_or_prop);
  Printf.printf "props parse tests: %d passed, %d failed\n%!" !pass !fail;
  exit (if !fail > 0 then 1 else 0)
