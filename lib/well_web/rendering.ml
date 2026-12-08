[@@@warning "-69"]

type ctrl = {
  mutable vdom : Obj.t;
  node : Bridge.element;
  mutable children : ctrl array;
  mutable unsubs : (unit -> unit) list;
  mutable dispatch : Obj.t -> unit;
  is_text : bool;
}

let is_text_node (v : 'msg Html.vdom) = v.tag = ""

let is_slot_node (v : 'msg Html.vdom) = v.tag = "#slot"

let is_frag_node (v : 'msg Html.vdom) = v.tag = "#frag"

let rec flatten_children (children : 'msg Html.node list) : 'msg Html.node list =
  List.concat_map
    (fun (`Html c as node) ->
      if is_frag_node c then flatten_children c.children else [node])
    children

let rec has_frag_node (children : 'msg Html.node list) =
  List.exists
    (fun (`Html c) -> is_frag_node c || has_frag_node c.children)
    children

let rec has_option_value (nodes : 'msg Html.node list) (target : string) =
  List.exists
    (fun (`Html (c : 'msg Html.vdom)) ->
      (c.tag = "option" && List.assoc_opt "value" c.attrs = Some target)
      || (c.tag = "optgroup" && has_option_value (flatten_children c.children) target))
    nodes

let sync_select_value node (v : 'msg Html.vdom)
    (flat_children : 'msg Html.node list) ~had_frag =
  if v.tag = "select" && (had_frag || has_frag_node v.children) then
    match List.assoc_opt "value" v.attrs with
    | Some value
      when has_option_value flat_children value
           && Bridge.get_input_value node <> value ->
      Bridge.set_value node value
    | _ -> ()

let slot_instance_id (v : 'msg Html.vdom) : string option =
  List.assoc_opt "data-well-instance" v.attrs

let attach_listener dispatch node (name, handler) =
  let cb ev =
    let msg_opt =
      match handler with
      | Html.Msg msg -> Some msg
      | Html.On_key f -> Some (f (Bridge.event_key ev))
      | Html.On_value f -> Some (f (Bridge.event_value ev))
      | Html.On_form f ->
        Bridge.event_prevent_default ev;
        Some (f (Bridge.event_form_data ev))
      | Html.On_event f -> f (Obj.repr ev)
      | Html.Ignore -> None
    in
    (match msg_opt with
     | None -> ()
     | Some msg -> dispatch (Obj.repr msg))
  in
  Bridge.add_event_listener node ~event_name:name (Bridge.fn1 cb)

let apply_bool_attrs node (bools : string list) =
  List.iter
    (fun name -> Bridge.set_bool_attribute node ~name ~enabled:true)
    bools

let sync_bool_attrs node (old_bools : string list) (new_bools : string list) =
  let old_s = List.sort String.compare old_bools in
  let new_s = List.sort String.compare new_bools in
  let rec merge a b =
    match a, b with
    | [], rest ->
      List.iter
        (fun name -> Bridge.set_bool_attribute node ~name ~enabled:true)
        rest
    | rest, [] ->
      List.iter
        (fun name -> Bridge.set_bool_attribute node ~name ~enabled:false)
        rest
    | na :: ta, nb :: tb ->
      if na = nb then merge ta tb
      else if na < nb then begin
        Bridge.set_bool_attribute node ~name:na ~enabled:false;
        merge ta b
      end else begin
        Bridge.set_bool_attribute node ~name:nb ~enabled:true;
        merge a tb
      end
  in
  merge old_s new_s

let blit_slot dispatch (v : 'msg Html.vdom) : ctrl =
  let node = Bridge.create_element "span" in
  Bridge.set_attribute node ~name:"data-well-slot" ~value:"";
  Bridge.set_attribute node ~name:"style" ~value:"display:contents";
  (match slot_instance_id v with
   | None -> ()
   | Some instance_id ->
     List.iter
       (fun child -> Bridge.append_child ~parent:node ~child)
       (Component_access.projected_nodes ~instance_id));
  {
    vdom = Obj.repr v;
    node;
    children = [||];
    unsubs = [];
    dispatch;
    is_text = false;
  }

let rec blit_frag dispatch (v : 'msg Html.vdom) : ctrl =
  let node = Bridge.create_element "span" in
  Bridge.set_attribute node ~name:"data-well-frag" ~value:"";
  Bridge.set_attribute node ~name:"style" ~value:"display:contents";
  let flat_children = flatten_children v.children in
  let children =
    Array.of_list
      (List.map (fun (`Html c) -> blit_dispatch dispatch c) flat_children)
  in
  Array.iter
    (fun child -> Bridge.append_child ~parent:node ~child:child.node)
    children;
  { vdom = Obj.repr v; node; children; unsubs = []; dispatch; is_text = false }

and blit_dispatch dispatch (v : 'msg Html.vdom) : ctrl =
  if is_text_node v then
    let text = match v.text with Some s -> s | None -> "" in
    let node = Bridge.create_text_node text in
    { vdom = Obj.repr v; node; children = [||]; unsubs = []; dispatch;
      is_text = true }
  else if is_slot_node v then blit_slot dispatch v
  else if is_frag_node v then blit_frag dispatch v
  else begin
    let node = Bridge.create_element v.tag in
    List.iter
      (fun (name, value) -> Bridge.set_attribute node ~name ~value)
      v.attrs;
    apply_bool_attrs node v.bool_attrs;
    let flat_children = flatten_children v.children in
    (match v.text, flat_children with
     | Some text, [] -> Bridge.set_text node text
     | _ -> ());
    let unsubs = List.map (attach_listener dispatch node) v.handlers in
    let children =
      Array.of_list
        (List.map (fun (`Html c) -> blit_dispatch dispatch c) flat_children)
    in
    Array.iter
      (fun child -> Bridge.append_child ~parent:node ~child:child.node)
      children;
    sync_select_value node v flat_children ~had_frag:false;
    { vdom = Obj.repr v; node; children; unsubs; dispatch; is_text = false }
  end

let blit (`Html v : 'msg Html.node) : ctrl = blit_dispatch (fun _ -> ()) v

let set_render_attribute node ~name ~value =
  Bridge.set_attribute node ~name ~value;
  if name = "value" && Bridge.get_input_value node <> value then
    Bridge.set_value node value

let sync_attrs node (old_attrs : (string * string) list)
    (new_attrs : (string * string) list) =
  let rec merge a b =
    match a, b with
    | [], rest ->
      List.iter
        (fun (name, value) -> set_render_attribute node ~name ~value)
        rest
    | rest, [] ->
      List.iter
        (fun (name, _) -> Bridge.remove_attribute node ~name)
        rest
    | (na, va) :: ta, (nb, vb) :: tb ->
      if na = nb then begin
        if va <> vb then set_render_attribute node ~name:nb ~value:vb;
        merge ta tb
      end else if na < nb then begin
        Bridge.remove_attribute node ~name:na;
        merge ta b
      end else begin
        set_render_attribute node ~name:nb ~value:vb;
        merge a tb
      end
  in
  merge (List.sort compare old_attrs) (List.sort compare new_attrs)

let sync_text ctrl (old_v : 'msg Html.vdom) (new_v : 'msg Html.vdom)
    (flat_new : 'msg Html.node list) =
  let old_empty = Array.length ctrl.children = 0 in
  match flat_new with
  | [] ->
    (match new_v.text with
     | Some text ->
       (match old_empty, old_v.text with
        | true, Some old_text when old_text = text -> ()
        | _ -> Bridge.set_text ctrl.node text)
     | None ->
       if old_empty then Bridge.set_text ctrl.node "")
  | _ :: _ ->
    if old_empty then Bridge.set_text ctrl.node ""

let detach_node ctrl =
  match Bridge.get_parent ctrl.node with
  | Some parent -> Bridge.remove_child ~parent ~child:ctrl.node
  | None -> ()

let rec unsubscribe_ctrl (c : ctrl) =
  List.iter (fun unsubscribe -> unsubscribe ()) c.unsubs;
  c.unsubs <- [];
  Array.iter unsubscribe_ctrl c.children

let sync_handlers ctrl (new_handlers : (string * _ Html.handler) list) =
  List.iter (fun unsubscribe -> unsubscribe ()) ctrl.unsubs;
  ctrl.unsubs <- List.map (attach_listener ctrl.dispatch ctrl.node) new_handlers

let rec sync (ctrl : ctrl) (v : 'msg Html.vdom) =
  let old : 'msg Html.vdom = Obj.obj ctrl.vdom in
  ctrl.vdom <- Obj.repr v;
  if ctrl.is_text then
    (match v.text with
     | Some text ->
       (match old.text with
        | Some old_text when old_text <> text ->
          Bridge.set_text ctrl.node text
        | _ -> ())
     | None -> ())
  else if is_slot_node v then ()
  else if is_frag_node v then
    sync_children ctrl (flatten_children v.children)
  else begin
    let flat_children = flatten_children v.children in
    sync_attrs ctrl.node old.attrs v.attrs;
    sync_bool_attrs ctrl.node old.bool_attrs v.bool_attrs;
    sync_handlers ctrl v.handlers;
    sync_text ctrl old v flat_children;
    sync_children ctrl flat_children;
    sync_select_value ctrl.node v flat_children
      ~had_frag:(has_frag_node old.children)
  end

and same_kind (old_ctrl : ctrl) (v : 'msg Html.vdom) =
  let old_v : 'msg Html.vdom = Obj.obj old_ctrl.vdom in
  old_ctrl.is_text = is_text_node v && old_v.tag = v.tag

and replace_child_ctrl parent (old_ctrl : ctrl) (v : 'msg Html.vdom) =
  unsubscribe_ctrl old_ctrl;
  let fresh = blit_dispatch old_ctrl.dispatch v in
  Bridge.replace_child ~parent ~old:old_ctrl.node ~new_:fresh.node;
  fresh

and sync_children ctrl (new_children : 'msg Html.node list) =
  let old_children = ctrl.children in
  let new_arr = Array.of_list new_children in
  let old_count = Array.length old_children in
  let new_count = Array.length new_arr in
  let common = min old_count new_count in
  for i = old_count - 1 downto common do
    unsubscribe_ctrl old_children.(i);
    detach_node old_children.(i)
  done;
  let result : ctrl array = Array.make new_count (Obj.magic ()) in
  for i = 0 to common - 1 do
    match new_arr.(i) with
    | `Html c ->
      let old_c = old_children.(i) in
      if same_kind old_c c then begin
        sync old_c c;
        result.(i) <- old_c
      end else
        result.(i) <- replace_child_ctrl ctrl.node old_c c
  done;
  for i = common to new_count - 1 do
    match new_arr.(i) with
    | `Html c ->
      let child = blit_dispatch ctrl.dispatch c in
      result.(i) <- child;
      Bridge.append_child ~parent:ctrl.node ~child:child.node
  done;
  ctrl.children <- result

let initialized = ref false

let table : (string, ctrl) Hashtbl.t = Hashtbl.create 64

let rec destroy_ctrl (c : ctrl) =
  List.iter (fun unsubscribe -> unsubscribe ()) c.unsubs;
  c.unsubs <- [];
  Array.iter destroy_ctrl c.children;
  c.children <- [||];
  detach_node c

let destroy_instance ~instance_id =
  match Hashtbl.find_opt table instance_id with
  | None -> ()
  | Some ctrl ->
    destroy_ctrl ctrl;
    Hashtbl.remove table instance_id

let on_vdom env =
  let instance_id = Message_bus.instance_id env in
  let (`Html v) : 'msg Html.node = Obj.obj (Message_bus.payload env) in
  let dispatch msg =
    Message_bus.publish ~topic:"msg"
      (Message_bus.create ~instance_id (Obj.obj msg))
  in
  match Hashtbl.find_opt table instance_id with
  | Some ctrl ->
    let old_v : 'msg Html.vdom = Obj.obj ctrl.vdom in
    if (is_frag_node old_v || is_frag_node v) && not (same_kind ctrl v) then begin
      let host = Component_access.dom_element ~instance_id in
      let fresh = replace_child_ctrl host ctrl v in
      Hashtbl.replace table instance_id fresh
    end else sync ctrl v
  | None ->
    let host = Component_access.dom_element ~instance_id in
    let ctrl = blit_dispatch dispatch v in
    Bridge.append_child ~parent:host ~child:ctrl.node;
    Hashtbl.add table instance_id ctrl

let init () =
  if not !initialized then begin
    initialized := true;
    ignore (Message_bus.subscribe ~topic:"vdom" on_vdom)
  end
