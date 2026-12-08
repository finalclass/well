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
  Console.console##log (Js.string ("fragment_test: " ^ result))

let assert_eq name got expected =
  if got <> expected then
    failwith (Printf.sprintf "%s: got %S expected %S" name got expected)

let assert_true name cond =
  if not cond then failwith ("assertion failed: " ^ name)

let click_selector host sel =
  match Js.Opt.to_option (host##querySelector (Js.string sel)) with
  | Some el -> (Js.Unsafe.coerce el : Dom_html.element Js.t)##click
  | None -> failwith ("missing " ^ sel)

module Frag_form = struct
  type state = {
    secret : string;
    show_extras : bool;
    selected : string;
    items : string list;
  }

  type msg =
    | Enable_extras
    | Disable_extras
    | Show_secret
    | Dismiss_secret
    | Select of string

  type emits = unit

  let props : msg Props.t = []

  let init ~dispatch:_ =
    ( { secret = ""; show_extras = false; selected = "b"; items = [ "one" ] },
      Cmd.none )

  let update state = function
    | Enable_extras ->
      ({ state with show_extras = true }, Cmd.none)
    | Disable_extras ->
      ({ state with show_extras = false }, Cmd.none)
    | Show_secret ->
      ({ state with secret = "tok-secret"; items = [ "one"; "two" ] }, Cmd.none)
    | Dismiss_secret ->
      ({ state with secret = "" }, Cmd.none)
    | Select selected ->
      ({ state with selected }, Cmd.none)

  let view state _dispatch _children : msg Html.node =
    let open Html in
    let secret_box =
      if state.secret = "" then txt ""
      else
        element ~attrs:[ ("class", "secret-box") ]
          ~children:
            [
              element ~attrs:[ ("class", "secret-val") ]
                ~children:[ txt state.secret ] "span" ();
              element ~attrs:[ ("class", "dismiss-btn") ]
                ~handlers:[ ("click", Msg Dismiss_secret) ]
                ~children:[ txt "hide" ] "button" ();
            ]
          "div" ()
    in
    let extra_options =
      if state.show_extras then
        cat
          [
            element ~attrs:[ ("value", "e1") ] ~children:[ txt "Extra 1" ]
              "option" ();
            cat
              [
                element ~attrs:[ ("value", "e2") ] ~children:[ txt "Extra 2" ]
                  "option" ();
              ];
          ]
      else cat []
    in
    let extra_fields =
      if state.show_extras then
        cat
          [
            element ~attrs:[ ("class", "extra-1") ] ~children:[ txt "E1" ]
              "p" ();
            element ~attrs:[ ("class", "extra-2") ] ~children:[ txt "E2" ]
              "p" ();
          ]
      else txt ""
    in
    element ~attrs:[ ("class", "wrap") ]
      ~children:
        [
          secret_box;
          element
            ~attrs:[ ("class", "picker"); ("value", state.selected) ]
            ~handlers:[ ("change", On_value (fun v -> Select v)) ]
            ~children:
              [
                element ~attrs:[ ("value", "a") ] ~children:[ txt "A" ]
                  "option" ();
                extra_options;
                element ~attrs:[ ("value", "b") ] ~children:[ txt "B" ]
                  "option" ();
              ]
            "select" ();
          extra_fields;
          element ~attrs:[ ("class", "missing-picker"); ("value", "archived") ]
            ~children:
              [
                element ~attrs:[ ("value", "") ] ~children:[ txt "Choose" ]
                  "option" ();
                element ~attrs:[ ("value", "active") ] ~children:[ txt "Active" ]
                  "option" ();
              ]
            "select" ();
          element ~attrs:[ ("class", "frag-missing-picker"); ("value", "archived") ]
            ~children:
              [
                element ~attrs:[ ("value", "") ] ~children:[ txt "Choose" ]
                  "option" ();
                cat
                  [
                    element ~attrs:[ ("value", "active") ]
                      ~children:[ txt "Active" ] "option" ();
                  ];
              ]
            "select" ();
          element ~attrs:[ ("class", "enable-extras") ]
            ~handlers:[ ("click", Msg Enable_extras) ]
            ~children:[ txt "extras on" ] "button" ();
          element ~attrs:[ ("class", "disable-extras") ]
            ~handlers:[ ("click", Msg Disable_extras) ]
            ~children:[ txt "extras off" ] "button" ();
          element ~attrs:[ ("class", "show-secret") ]
            ~handlers:[ ("click", Msg Show_secret) ]
            ~children:[ txt "create" ] "button" ();
          element ~attrs:[ ("class", "items") ]
            ~children:
              (List.map
                 (fun item ->
                   element ~attrs:[ ("class", "item") ]
                     ~children:[ txt item ] "li" ())
                 state.items)
            "ul" ();
        ]
      "div" ()
end

module Root_frag = struct
  type state = int
  type msg = Bump
  type emits = unit

  let props : msg Props.t = []

  let init ~dispatch:_ = (1, Cmd.none)

  let update n Bump = (n + 1, Cmd.none)

  let view n _dispatch _children : msg Html.node =
    let open Html in
    cat
      [
        element ~attrs:[ ("class", "root-count") ]
          ~children:[ txt (string_of_int n) ] "span" ();
        element ~attrs:[ ("class", "root-bump") ]
          ~handlers:[ ("click", Msg Bump) ]
          ~children:[ txt "bump" ] "button" ();
      ]
end

let () =
  Well_web.component ~module_:(module Frag_form) ~tag_name:"test-frag-form" ();
  Well_web.component ~module_:(module Root_frag) ~tag_name:"test-root-frag" ()

let option_values (host : Dom_html.element Js.t) =
  let nodes = host##querySelectorAll (Js.string ".picker > option") in
  let len = nodes##.length in
  let rec loop i acc =
    if i < 0 then acc
    else
      match Js.Opt.to_option (nodes##item i) with
      | None -> loop (i - 1) acc
      | Some el ->
        let v =
          Js.to_string
            (Js.Unsafe.coerce (Js.Unsafe.get el (Js.string "value"))
               : Js.js_string Js.t)
        in
        loop (i - 1) (v :: acc)
  in
  loop (len - 1) []

let select_value_of (host : Dom_html.element Js.t) sel =
  match Js.Opt.to_option (host##querySelector (Js.string sel)) with
  | None -> failwith ("missing " ^ sel)
  | Some el ->
    Js.to_string
      (Js.Unsafe.coerce (Js.Unsafe.get el (Js.string "value"))
         : Js.js_string Js.t)

let select_value (host : Dom_html.element Js.t) =
  select_value_of host ".picker"

let item_count (host : Dom_html.element Js.t) =
  (host##querySelectorAll (Js.string ".item"))##.length

let has_selector (host : Dom_html.element Js.t) sel =
  Js.Opt.test (host##querySelector (Js.string sel))

let run_tests () =
  let body = document##.body in
  let host : Dom_html.element Js.t =
    Js.Unsafe.coerce (document##createElement (Js.string "test-frag-form"))
  in
  let root_host : Dom_html.element Js.t =
    Js.Unsafe.coerce (document##createElement (Js.string "test-root-frag"))
  in
  Dom.appendChild body host;
  Dom.appendChild body root_host;
  schedule 40 (fun () ->
      try
        assert_eq "initial options"
          (String.concat "," (option_values host))
          "a,b";
        assert_eq "initial select value with fragment" (select_value host) "b";
        assert_eq "missing option keeps placeholder selected"
          (select_value_of host ".missing-picker")
          "";
        assert_eq "fragment select with missing option keeps placeholder"
          (select_value_of host ".frag-missing-picker")
          "";
        assert_true "no initial secret" (not (has_selector host ".secret-box"));
        assert_true "no initial extras" (not (has_selector host ".extra-1"));
        click_selector host ".enable-extras";
        schedule 40 (fun () ->
            try
              assert_eq "expanded options"
                (String.concat "," (option_values host))
                "a,e1,e2,b";
              assert_eq "select value preserved after fragment expand"
                (select_value host) "b";
              assert_eq "missing option still keeps placeholder after sync"
                (select_value_of host ".missing-picker")
                "";
              assert_eq "fragment missing option still keeps placeholder after sync"
                (select_value_of host ".frag-missing-picker")
                "";
              assert_true "extra-1 rendered" (has_selector host ".extra-1");
              assert_true "extra-2 rendered" (has_selector host ".extra-2");
              click_selector host ".show-secret";
              schedule 40 (fun () ->
                  try
                    assert_true "secret shown"
                      (has_selector host ".secret-box");
                    assert_eq "items updated after fragment"
                      (string_of_int (item_count host))
                      "2";
                    click_selector host ".dismiss-btn";
                    schedule 40 (fun () ->
                        try
                          assert_true "secret dismissed"
                            (not (has_selector host ".secret-box"));
                          click_selector host ".disable-extras";
                          schedule 40 (fun () ->
                              try
                                assert_eq "collapsed options"
                                  (String.concat "," (option_values host))
                                  "a,b";
                                assert_true "extras removed"
                                  (not (has_selector host ".extra-1")
                                  && not (has_selector host ".extra-2"));
                                click_selector root_host ".root-bump";
                                schedule 40 (fun () ->
                                    try
                                      let count =
                                        match
                                          Js.Opt.to_option
                                            (root_host##querySelector
                                               (Js.string ".root-count"))
                                        with
                                        | Some el ->
                                          Js.Opt.case el##.textContent
                                            (fun () -> "")
                                            Js.to_string
                                        | None ->
                                          failwith "missing .root-count"
                                      in
                                      assert_eq "root frag sync" count "2";
                                      report body "PASS"
                                    with Failure msg ->
                                      report body ("FAIL: " ^ msg))
                              with Failure msg ->
                                report body ("FAIL: " ^ msg))
                        with Failure msg -> report body ("FAIL: " ^ msg))
                  with Failure msg -> report body ("FAIL: " ^ msg))
            with Failure msg -> report body ("FAIL: " ^ msg))
      with Failure msg -> report body ("FAIL: " ^ msg))

let () = schedule 0 run_tests
