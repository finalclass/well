let () =
  Mirage_crypto_rng_unix.use_default ();
  let port = int_of_string Sys.argv.(1) in
  Well.keep_alive_timeout (float_of_string Sys.argv.(2));
  Well.get "/answer" (fun _ -> `Text "answer");
  Well.get "/slow/:seconds" (fun req ->
    Well.sleep (float_of_string (List.assoc "seconds" req.params));
    `Text "done");
  Well.run ~port ~workers:1 ()
