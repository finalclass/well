open struct
  let hex_digit n =
    if n < 10
    then Char.chr (Char.code '0' + n)
    else Char.chr (Char.code 'a' + n - 10)

  let random_bytes n =
    let ic = open_in_bin "/dev/urandom" in
    Fun.protect
      ~finally:(fun () -> close_in_noerr ic)
      (fun () -> really_input_string ic n)

  let is_base64url_char = function
    | 'A' .. 'Z'
     |'a' .. 'z'
     |'0' .. '9'
     |'-'
     |'_' ->
        true
    | _ -> false

  let is_verifier_char = function
    | 'A' .. 'Z'
     |'a' .. 'z'
     |'0' .. '9'
     |'-'
     |'.'
     |'_'
     |'~' ->
        true
    | _ -> false
end

let random_hex n =
  let raw = random_bytes n in
  let buf = Bytes.create (n * 2) in
  for i = 0 to n - 1 do
    let b = Char.code raw.[i] in
    Bytes.set buf (i * 2) (hex_digit (b lsr 4)) ;
    Bytes.set buf ((i * 2) + 1) (hex_digit (b land 0x0f))
  done ;
  Bytes.to_string buf

let sha256_hex s = Digestif.SHA256.(digest_string s |> to_hex)

let base64url s =
  let b64 = Base64.encode_exn s in
  let buf = Buffer.create (String.length b64) in
  String.iter
    (function
      | '+' -> Buffer.add_char buf '-'
      | '/' -> Buffer.add_char buf '_'
      | '=' -> ()
      | c -> Buffer.add_char buf c )
    b64 ;
  Buffer.contents buf

let constant_time_equal a b =
  let len_a = String.length a in
  let len_b = String.length b in
  if len_a <> len_b
  then false
  else
    let diff = ref 0 in
    for i = 0 to len_a - 1 do
      diff := !diff lor (Char.code a.[i] lxor Char.code b.[i])
    done ;
    !diff = 0

let valid_code_challenge challenge =
  let len = String.length challenge in
  len >= 43 && len <= 128 && String.for_all is_base64url_char challenge

let valid_code_verifier verifier =
  let len = String.length verifier in
  len >= 43 && len <= 128 && String.for_all is_verifier_char verifier

let s256_challenge verifier =
  Digestif.SHA256.digest_string verifier
  |> Digestif.SHA256.to_raw_string
  |> base64url

let verify_pkce_s256 ~verifier ~challenge =
  valid_code_verifier verifier
  && valid_code_challenge challenge
  && constant_time_equal (s256_challenge verifier) challenge
