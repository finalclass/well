open Js_of_ocaml
open Well_web

let document = Dom_html.window##.document

let schedule delay_ms f =
  ignore
    (Js.Unsafe.meth_call Dom_html.window "setTimeout"
       [|
         Js.Unsafe.inject (Js.wrap_callback f);
         Js.Unsafe.inject delay_ms;
       |])

let report body result =
  let pre = document##createElement (Js.string "pre") in
  pre##setAttribute (Js.string "id") (Js.string "test-result");
  pre##.textContent := Js.some (Js.string result);
  Dom.appendChild body pre;
  Console.console##log (Js.string ("emit_dom_test: " ^ result))

let unicode_payload = "Shared · S1 — zażółć gęślą jaźń"

module Emitter = struct
  type state = unit
  type msg = Emit_all
  type emits = unit

  let props : msg Props.t = []

  let init ~dispatch:_ = ((), Cmd.none)

  let update () Emit_all =
    let custom_obj =
      Bridge.inject
        (Js.Unsafe.obj [| ("tag", Js.Unsafe.inject (Js.string "ok")) |])
    in
    ( (),
      Cmd.batch
        [
          Cmd.emit_dom ~name:"ev-none" ();
          Cmd.emit_dom ~name:"ev-str" ~detail:(Cmd.String unicode_payload) ();
          Cmd.emit_dom ~name:"ev-int" ~detail:(Cmd.Int 42) ();
          Cmd.emit_dom ~name:"ev-float" ~detail:(Cmd.Float 2.5) ();
          Cmd.emit_dom ~name:"ev-true" ~detail:(Cmd.Bool true) ();
          Cmd.emit_dom ~name:"ev-false" ~detail:(Cmd.Bool false) ();
          Cmd.emit_dom ~name:"ev-js" ~detail:(Cmd.Js custom_obj) ();
        ] )

  let view () _dispatch _children : msg Html.node =
    Html.element ~attrs:[ ("class", "fire") ]
      ~handlers:[ ("click", Html.Msg Emit_all) ]
      ~children:[ Html.txt "fire" ] "button" ()
end

let () =
  Well_web.component ~module_:(module Emitter) ~tag_name:"test-emit-dom" ()

let run_tests () =
  let body = document##.body in
  let host : Dom_html.element Js.t =
    Js.Unsafe.coerce (document##createElement (Js.string "test-emit-dom"))
  in
  let seen : (string, Js.Unsafe.any) Hashtbl.t = Hashtbl.create 8 in
  let listen name =
    ignore
      (Js.Unsafe.meth_call host "addEventListener"
         [|
           Js.Unsafe.inject (Js.string name);
           Js.Unsafe.inject
             (Js.wrap_callback (fun (ev : Js.Unsafe.any) ->
                Hashtbl.replace seen name (Js.Unsafe.get ev (Js.string "detail"))));
         |])
  in
  List.iter listen
    [ "ev-none"; "ev-str"; "ev-int"; "ev-float"; "ev-true"; "ev-false"; "ev-js" ];
  Dom.appendChild body host;
  schedule 40 (fun () ->
      try
        (match Js.Opt.to_option (host##querySelector (Js.string ".fire")) with
         | Some btn -> (Js.Unsafe.coerce btn : Dom_html.element Js.t)##click
         | None -> failwith "missing .fire");
        schedule 40 (fun () ->
            try
              let require name =
                match Hashtbl.find_opt seen name with
                | Some v -> v
                | None -> failwith ("missing event " ^ name)
              in
              let v_none = require "ev-none" in
              let is_null : bool =
                Js.to_bool
                  (Js.Unsafe.fun_call
                     (Js.Unsafe.js_expr "function (v) { return v === null; }")
                     [| v_none |])
              in
              if not is_null then failwith "ev-none detail is not null";
              let v_str = require "ev-str" in
              if Js.to_string (Js.typeof v_str) <> "string" then
                failwith "ev-str typeof is not string";
              let expected_js_ok : bool =
                Js.to_bool
                  (Js.Unsafe.fun_call
                     (Js.Unsafe.js_expr
                        {|function (v) {
                            return v === "Shared \u00B7 S1 \u2014 za\u017C\u00F3\u0142\u0107 g\u0119\u015Bl\u0105 ja\u017A\u0144";
                          }|})
                     [| v_str |])
              in
              if not expected_js_ok then
                failwith
                  ("ev-str JS string mismatch: "
                  ^ Js.to_string (Js.Unsafe.coerce v_str : Js.js_string Js.t));
              let roundtrip =
                Js.to_string (Js.Unsafe.coerce v_str : Js.js_string Js.t)
              in
              if roundtrip <> unicode_payload then
                failwith ("ev-str roundtrip mismatch: " ^ roundtrip);
              let v_int = require "ev-int" in
              let int_ok : bool =
                Js.to_bool
                  (Js.Unsafe.fun_call
                     (Js.Unsafe.js_expr
                        "function (v) { return typeof v === 'number' && v === 42; }")
                     [| v_int |])
              in
              if not int_ok then failwith "ev-int mismatch";
              let v_float = require "ev-float" in
              let float_ok : bool =
                Js.to_bool
                  (Js.Unsafe.fun_call
                     (Js.Unsafe.js_expr
                        "function (v) { return typeof v === 'number' && v === 2.5; }")
                     [| v_float |])
              in
              if not float_ok then failwith "ev-float mismatch";
              let v_true = require "ev-true" in
              let true_ok : bool =
                Js.to_bool
                  (Js.Unsafe.fun_call
                     (Js.Unsafe.js_expr
                        "function (v) { return v === true; }")
                     [| v_true |])
              in
              if not true_ok then failwith "ev-true mismatch";
              let v_false = require "ev-false" in
              let false_ok : bool =
                Js.to_bool
                  (Js.Unsafe.fun_call
                     (Js.Unsafe.js_expr
                        "function (v) { return v === false; }")
                     [| v_false |])
              in
              if not false_ok then failwith "ev-false mismatch";
              let v_js = require "ev-js" in
              let js_ok : bool =
                Js.to_bool
                  (Js.Unsafe.fun_call
                     (Js.Unsafe.js_expr
                        "function (v) { return v && v.tag === 'ok'; }")
                     [| v_js |])
              in
              if not js_ok then failwith "ev-js mismatch";
              report body "PASS"
            with Failure msg -> report body ("FAIL: " ^ msg))
      with Failure msg -> report body ("FAIL: " ^ msg))

let () = schedule 0 run_tests
