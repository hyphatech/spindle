(* What the client does between a call and its answer: where it connects,
   which redirects it follows and what it takes along, the cookies it keeps,
   what it decodes, and the words it has for each way that fails. Hosts here
   are functions on virtual time, so a wait is the test's to say and a socket
   left open is counted; what rests on a kernel's sockets runs on loopback. *)

module Head = Spindle_http.Private.Head
module Field = Spindle_http.Field
module Status = Spindle_http.Status

let check_int = Alcotest.(check int)
let check_string = Alcotest.(check string)
let check_bool = Alcotest.(check bool)
let ms n = Mtime.Span.(n * ms)

let instant s =
  match Ptime.of_rfc3339 s with
  | Ok (t, _, _) -> t
  | Error _ -> Alcotest.failf "no instant: %s" s

(* ------------------------------------------------------------------ *)
(* A network of hosts *)

type request = {
  host : string;  (** the name looked up for it *)
  port : int;
  meth : string;
  target : string;
  headers : (string * string) list;
  body : string;
}

type peer = [ `Generic ] Eio.Net.stream_socket_ty Eio.Resource.t

(* What an address does with an attempt to connect to it. *)
type answering =
  | Says of (request -> string)  (** the whole answer, then closes *)
  | Plays of (request -> peer -> unit)
  | Holds of (peer -> unit)
      (** given the connection, before a byte is read of it *)
  | Refuses
  | Raises of exn
  | Never  (** no answer to a connection at all *)
  | After of Mtime.Span.t * answering  (** connects only then *)

type host = {
  name : string;
  addresses : (Eio.Net.Ipaddr.v4v6 * answering) list;
}

type network = {
  hosts : host list;
  clock : Eio.Time.Mono.ty Eio.Resource.t;
  sw : Eio.Switch.t;
  mutable asked : request list;  (** newest first *)
  mutable attempts : string list;  (** each address tried, newest first *)
  mutable opened : int;
  mutable closed : int;  (** whose switch, and so its socket, has ended *)
}

let v4 n = Eio.Net.Ipaddr.of_raw (Printf.sprintf "\010\000\000%c" (Char.chr n))

let v6 n =
  Eio.Net.Ipaddr.of_raw
    ("\x20\x01\x0d\xb8" ^ String.make 11 '\000' ^ String.make 1 (Char.chr n))

let written ip = Format.asprintf "%a" Eio.Net.Ipaddr.pp ip
let unnumbered = v4 0
let host name answering = { name; addresses = [ (unnumbered, answering) ] }

(* Each host made by {!host}, given an address of its own. *)
let numbered hosts =
  List.mapi
    (fun i h ->
      match h.addresses with
      | [ (at, answering) ] when String.equal (written at) (written unnumbered)
        ->
          { h with addresses = [ (v4 (i + 1), answering) ] }
      | _ -> h)
    hosts

let read_request ~host ~port flow =
  let ic = Eio.Buf_read.of_flow flow ~max_size:1_048_576 in
  match Head.Request.read ~max:65_536 ic with
  | Error _ -> None
  | Ok head ->
      Some
        {
          host;
          port;
          meth = Spindle_http.Meth.to_string head.meth;
          target = head.target;
          headers = head.headers;
          body = Stub_server.body_of ic head;
        }

let rec answer net ~host ~port answering flow =
  let asked f =
    match read_request ~host ~port flow with
    | None -> ()
    | Some request ->
        net.asked <- request :: net.asked;
        f request
  in
  (* A client that went is one of the things a test does. *)
  let quietly f = try f () with Eio.Io _ | End_of_file -> () in
  match answering with
  | Says respond ->
      asked (fun request ->
          quietly (fun () ->
              Eio.Flow.copy_string (respond request) flow;
              Eio.Flow.shutdown flow `Send))
  | Plays play ->
      asked (fun request ->
          quietly (fun () ->
              play request flow;
              Eio.Flow.shutdown flow `Send))
  | Holds hold -> quietly (fun () -> hold flow)
  | After (_, answering) -> answer net ~host ~port answering flow
  | Refuses | Raises _ | Never -> ()

module Hosts = struct
  type t = network
  type tag = [ `Generic ]

  let listen _ ~reuse_addr:_ ~reuse_port:_ ~backlog:_ ~sw:_ _ =
    Alcotest.fail "a client listens on nothing"

  let datagram_socket _ ~reuse_addr:_ ~reuse_port:_ ~sw:_ _ =
    Alcotest.fail "a client sends no datagrams"

  let getaddrinfo _ ~service:_ _ =
    Alcotest.fail "a client looks names up by its lookup"

  let getnameinfo _ _ = Alcotest.fail "a client names no address"

  let connect net ~bind_to:_ ~options:_ ~sw addr =
    let ip, port =
      match addr with
      | `Tcp (ip, port) -> (ip, port)
      | `Unix _ -> Alcotest.fail "no Unix socket is reached here"
    in
    let text = written ip in
    net.attempts <- text :: net.attempts;
    let found =
      List.find_map
        (fun h ->
          List.find_map
            (fun (at, answering) ->
              if String.equal (written at) text then Some (h.name, answering)
              else None)
            h.addresses)
        net.hosts
    in
    let rec connected host = function
      | Never -> Eio.Fiber.await_cancel ()
      | Refuses ->
          raise
            (Eio.Net.err (Connection_failure (Refused In_memory.Peer_closed)))
      | Raises ex -> raise ex
      | After (wait, answering) ->
          Eio.Time.Mono.sleep_span net.clock wait;
          connected host answering
      | (Says _ | Plays _ | Holds _) as answering ->
          let listening, connect = In_memory.listen () in
          let ours = connect ~sw in
          net.opened <- net.opened + 1;
          (* A switch of the connection's own, as the client gives each. *)
          Eio.Switch.on_release sw (fun () -> net.closed <- net.closed + 1);
          Eio.Fiber.fork_daemon ~sw:net.sw (fun () ->
              let flow, _ = Eio.Net.accept ~sw:net.sw listening in
              answer net ~host ~port answering flow;
              `Stop_daemon);
          ours
    in
    match found with
    | Some (host, answering) -> connected host answering
    | None -> Alcotest.failf "nobody is at %s" text
end

let lookup net name ~port =
  match List.find_opt (fun h -> String.equal h.name name) net.hosts with
  | Some h -> Ok (List.map (fun (ip, _) -> `Tcp (ip, port)) h.addresses)
  | None -> Error "no such host"

(* TLS on virtual time trusts whoever answers, unless the row is about who
   is trusted. *)
let trusting : X509.Authenticator.t = fun ?ip:_ ~host:_ _ -> Ok None

(* None of these sockets can be kept, so none outlives its call. *)
let check_closed net =
  Eio.Time.Mono.sleep_span net.clock (ms 1);
  check_int "every socket opened is closed" net.opened net.closed

(* [f] given the network, every socket of which is then closed. *)
let on_hosts hosts f =
  In_memory.run @@ fun env ->
  Eio.Switch.run @@ fun sw ->
  let net =
    {
      hosts = numbered hosts;
      clock = (Eio.Stdenv.mono_clock env :> Eio.Time.Mono.ty Eio.Resource.t);
      sw;
      asked = [];
      attempts = [];
      opened = 0;
      closed = 0;
    }
  in
  f net;
  check_closed net

let client ~sw ?timeout ?connect_timeout ?redirects ?user_agent ?max_body
    ?(authenticator = trusting) ?certificates ?(lookup_by = lookup) net =
  Spindle_client.create ~sw
    ~net:(Eio.Resource.T (net, Eio.Net.Pi.network (module Hosts)))
    ~mono_clock:net.clock ?timeout ?connect_timeout ?redirects ?user_agent
    ?max_body ~authenticator ?certificates ~lookup:(lookup_by net) ()

let with_client ?timeout ?connect_timeout ?redirects ?user_agent ?max_body
    ?authenticator ?certificates ?lookup_by hosts f =
  on_hosts hosts @@ fun net ->
  Eio.Switch.run @@ fun sw ->
  f net
    (client ~sw ?timeout ?connect_timeout ?redirects ?user_agent ?max_body
       ?authenticator ?certificates ?lookup_by net);
  check_closed net

(* A host that speaks TLS before [answering], as an https URL's does. *)
let over_tls ?(config = fst (Tls_front.certificate Name_only)) respond =
  Holds
    (fun flow ->
      match Tls_eio.server_of_flow config flow with
      | exception (Tls_eio.Tls_failure _ | Tls_eio.Tls_alert _) -> ()
      | tls -> (
          match read_request ~host:"" ~port:443 tls with
          | None -> ()
          | Some request ->
              Eio.Flow.copy_string (respond request) tls;
              Eio.Flow.shutdown tls `Send))

let reply ?(headers = []) status body =
  Printf.sprintf "HTTP/1.1 %d X\r\n%sContent-Length: %d\r\n\r\n%s" status
    (String.concat ""
       (List.map (fun (k, v) -> Printf.sprintf "%s: %s\r\n" k v) headers))
    (String.length body) body

let redirect ?(status = 302) ?(headers = []) location =
  reply status ~headers:(("Location", location) :: headers) ""

let reason_name : Spindle_client.reason -> string = function
  | `Address -> "address"
  | `Lookup -> "lookup"
  | `Connect -> "connect"
  | `Certificate -> "certificate"
  | `Tls -> "tls"
  | `Timeout -> "timeout"
  | `Closed -> "closed"
  | `Unreadable -> "unreadable"

let outcome = function
  | Ok (r : _ Spindle_client.response) ->
      Printf.sprintf "answered %d" (Status.to_int r.status)
  | Error (`Unsent (reason, _)) -> "unsent: " ^ reason_name reason
  | Error (`Lost (reason, _)) -> "lost: " ^ reason_name reason
  | Error (`Unwritable _) -> "unwritable"
  | Error (`Too_large _) -> "too large"
  | Error (`Redirect _) -> "redirect"

let body_of = function
  | Ok (r : string Spindle_client.response) -> r.body
  | Error e -> Alcotest.fail (Spindle_client.error_to_string e)

let url_of = function
  | Ok (r : _ Spindle_client.response) -> r.url
  | Error e -> Alcotest.fail (Spindle_client.error_to_string e)

let after net f =
  let started = Eio.Time.Mono.now net.clock in
  let v = f () in
  (v, Mtime.span started (Eio.Time.Mono.now net.clock))

let check_span says expected got =
  Alcotest.(check string)
    says
    (Format.asprintf "%a" Mtime.Span.pp expected)
    (Format.asprintf "%a" Mtime.Span.pp got)

(* ------------------------------------------------------------------ *)
(* Errors *)

(* Who signs certificates, and its own. *)
type authority = {
  key : X509.Private_key.t;
  name : X509.Distinguished_name.t;
  certificate : X509.Certificate.t;
}

let signed ~by:(key, name) ~until ~extensions request =
  match
    X509.Signing_request.sign request ~valid_from:Ptime.epoch ~valid_until:until
      ~extensions key name
  with
  | Ok c -> c
  | Error e -> Alcotest.failf "%a" X509.Validation.pp_signature_error e

let request key name =
  match X509.Signing_request.create name key with
  | Ok request -> request
  | Error (`Msg m) -> Alcotest.fail m

let common name =
  X509.Distinguished_name.
    [ Relative_distinguished_name.singleton (CN (Common_name.v name)) ]

let authority name =
  Mirage_crypto_rng_unix.use_default ();
  let key = X509.Private_key.generate `P256 and name = common name in
  let extensions =
    X509.Extension.(
      singleton Basic_constraints (true, (true, None))
      |> add Key_usage (true, [ `Key_cert_sign ]))
  in
  let certificate =
    signed ~by:(key, name) ~until:Ptime.max ~extensions (request key name)
  in
  { key; name; certificate }

(* A server's half, for [host] until [until]. *)
let certified ~by ~host ~until =
  let key = X509.Private_key.generate `P256 in
  let extensions =
    X509.Extension.singleton Subject_alt_name
      (false, X509.General_name.singleton DNS [ host ])
  in
  let certificate =
    signed ~by:(by.key, by.name) ~until ~extensions (request key (common host))
  in
  match Tls.Config.server ~certificates:(`Single ([ certificate ], key)) () with
  | Ok config -> config
  | Error (`Msg m) -> Alcotest.fail m

let now = instant "2026-12-15T12:00:00Z"
let later = instant "2030-01-01T00:00:00Z"

let test_each_failure_has_its_reason () =
  let trusted = authority "trusted" in
  let good = certified ~by:trusted ~host:"good.test" ~until:later
  and expired =
    certified ~by:trusted ~host:"expired.test"
      ~until:(instant "2026-01-01T00:00:00Z")
  and stranger =
    certified ~by:(authority "stranger") ~host:"stranger.test" ~until:later
  in
  let authenticator =
    X509.Authenticator.chain_of_trust
      ~time:(fun () -> Some now)
      [ trusted.certificate ]
  in
  let ok _ = reply 200 "ok" in
  let hosts =
    [
      host "ok.test" (Says ok);
      host "refuses.test" Refuses;
      host "never.test" Never;
      host "silent.test" (Plays (fun _ _ -> Eio.Fiber.await_cancel ()));
      host "closes.test" (Says (fun _ -> ""));
      host "cuts-a-head.test" (Says (fun _ -> "HTTP/1.1 200 OK\r\nX-"));
      host "cuts-a-body.test"
        (Says (fun _ -> "HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\nabc"));
      host "nonsense.test" (Says (fun _ -> "two hundred\r\n\r\n"));
      host "unframed.test"
        (Says
           (fun _ ->
             "HTTP/1.1 200 OK\r\nContent-Length: 1\r\nContent-Length: 2\r\n\r\n"));
      host "long.test" (Says (fun _ -> reply 200 (String.make 2000 'x')));
      host "long-unsaid.test"
        (Says (fun _ -> "HTTP/1.1 200 OK\r\n\r\n" ^ String.make 2000 'x'));
      host "good.test" (over_tls ~config:good ok);
      host "expired.test" (over_tls ~config:expired ok);
      host "stranger.test" (over_tls ~config:stranger ok);
      host "misnamed.test" (over_tls ~config:good ok);
      host "no-tls.test"
        (Holds (fun flow -> Eio.Flow.copy_string "HTTP/1.1 400 X\r\n\r\n" flow));
      host "hangs-up.test" (Holds (fun flow -> Eio.Flow.shutdown flow `All));
      host "loops.test" (Says (fun _ -> redirect "/"));
      host "sends-away.test" (Says (fun r -> redirect ("http:/" ^ r.target)));
    ]
  in
  with_client ~max_body:1000 ~authenticator
    ~timeout:Mtime.Span.(10 * s)
    ~connect_timeout:Mtime.Span.(2 * s)
    hosts
  @@ fun _ client ->
  List.iter
    (fun (url, headers, expected) ->
      check_string url expected
        (outcome (Spindle_client.call client ~headers `GET url));
      check_string (url ^ ", streamed") expected
        (outcome
           (Result.join
              (Spindle_client.stream client ~headers `GET url (fun r ->
                   let rec read length =
                     if length > 1000 then
                       Error (`Too_large "past the test's own limit")
                     else
                       match Spindle_client.Body.read r.body with
                       | Ok `End -> Ok { r with body = "" }
                       | Ok (`Data s) -> read (length + String.length s)
                       | Error e -> Error e
                   in
                   read 0)))))
    [
      ("ftp://ok.test/", [], "unsent: address");
      ("http:///path", [], "unsent: address");
      ("https://not%20a%20name/", [], "unsent: address");
      ("http://ok.test/a b", [], "unwritable");
      ("http://ok.test/", [ ("Content-Length", "1") ], "unwritable");
      ("http://ok.test/", [ ("X-A", "a\r\nb") ], "unwritable");
      ("http://nowhere.test/", [], "unsent: lookup");
      ("http://refuses.test/", [], "unsent: connect");
      ("http://never.test/", [], "unsent: timeout");
      ("https://expired.test/", [], "unsent: certificate");
      ("https://stranger.test/", [], "unsent: certificate");
      ("https://misnamed.test/", [], "unsent: certificate");
      ("https://no-tls.test/", [], "unsent: tls");
      ("https://hangs-up.test/", [], "unsent: tls");
      ("http://silent.test/", [], "lost: timeout");
      ("http://closes.test/", [], "lost: closed");
      ("http://cuts-a-head.test/", [], "lost: closed");
      ("http://cuts-a-body.test/", [], "lost: closed");
      ("http://nonsense.test/", [], "lost: unreadable");
      ("http://unframed.test/", [], "lost: unreadable");
      ("http://long.test/", [], "too large");
      ("http://long-unsaid.test/", [], "too large");
      ("http://loops.test/", [], "redirect");
      (* The first request went out, so what stops the second is a loss. *)
      ("http://sends-away.test/nowhere.test/", [], "lost: lookup");
      ("http://sends-away.test/refuses.test/", [], "lost: connect");
      ("http://sends-away.test/never.test/", [], "lost: timeout");
      ("http://ok.test/", [], "answered 200");
      ("https://good.test/", [], "answered 200");
    ]

(* A server that asks who is calling: it is told by the certificate the client
   was given, and by a client given none, nothing. *)
let test_a_server_is_shown_the_clients_certificate () =
  let signer = authority "signer" in
  let leaf ?(extensions = X509.Extension.empty) name =
    let key = X509.Private_key.generate `P256 in
    let certificate =
      signed ~by:(signer.key, signer.name) ~until:later ~extensions
        (request key (common name))
    in
    ([ certificate ], key)
  in
  let ours = leaf "client" and shown = ref [] in
  let config =
    let asks_and_accepts : X509.Authenticator.t =
     fun ?ip:_ ~host:_ chain ->
      shown := chain :: !shown;
      Ok None
    in
    let its =
      leaf "asks.test"
        ~extensions:
          (X509.Extension.singleton Subject_alt_name
             (false, X509.General_name.singleton DNS [ "asks.test" ]))
    in
    match
      Tls.Config.server ~authenticator:asks_and_accepts
        ~certificates:(`Single its) ()
    with
    | Ok config -> config
    | Error (`Msg m) -> Alcotest.fail m
  in
  let shows ?certificates words expected =
    shown := [];
    with_client ?certificates
      [ host "asks.test" (over_tls ~config (fun _ -> reply 200 "ok")) ]
    @@ fun _ client ->
    check_string words "answered 200"
      (outcome (Spindle_client.call client `GET "https://asks.test/"));
    Alcotest.(check (list (list string)))
      words expected
      (List.map (List.map X509.Certificate.encode_der) !shown)
  in
  shows "its own" ~certificates:(`Single ours)
    [ List.map X509.Certificate.encode_der (fst ours) ];
  shows "none" [ [] ]

(* A line of a log, not the certificate printed whole. *)
let test_a_certificate_is_refused_in_a_line () =
  let trusted = authority "trusted" in
  let expired =
    certified ~by:trusted ~host:"a.test" ~until:(instant "2026-01-01T00:00:00Z")
  in
  let authenticator =
    X509.Authenticator.chain_of_trust
      ~time:(fun () -> Some now)
      [ trusted.certificate ]
  in
  with_client ~authenticator
    [ host "a.test" (over_tls ~config:expired (fun _ -> reply 200 "")) ]
  @@ fun _ client ->
  check_string "its words"
    "a.test: its certificate is valid from 1970-01-01T00:00:00Z to \
     2026-01-01T00:00:00Z alone"
    (match Spindle_client.call client `GET "https://a.test/" with
    | Ok _ -> "answered"
    | Error e -> Spindle_client.error_to_string e)

(* What a person is shown, never Eio's own words for its exceptions. *)
let test_a_failure_to_connect_is_said_in_a_line () =
  let says words url answering =
    with_client [ host "a.test" answering ] @@ fun _ client ->
    check_string words words
      (match Spindle_client.call client `GET url with
      | Ok _ -> "answered"
      | Error e -> Spindle_client.error_to_string e)
  in
  let failed code = Raises (Eio_unix.Err.v code "connect" "") in
  says "cannot reach a.test: connection refused" "http://a.test/" Refuses;
  says "cannot reach a.test:8080: connection refused" "http://a.test:8080/"
    (failed Unix.ECONNREFUSED);
  says
    ("cannot reach a.test: " ^ Unix.error_message Unix.EHOSTUNREACH)
    "http://a.test/" (failed Unix.EHOSTUNREACH);
  says
    ("cannot reach a.test: " ^ Unix.error_message Unix.EAFNOSUPPORT)
    "http://a.test/"
    (Raises (Unix.Unix_error (Unix.EAFNOSUPPORT, "socket", "")));
  says "a.test: the connection ended during the TLS handshake" "https://a.test/"
    (Holds (fun flow -> Eio.Flow.shutdown flow `Send))

(* A call's failure, a statement's and a socket's, under one [let*]: it
   compiles only while every Hypha library gives them one shape. *)
type any =
  [ Spindle_client.error | Spindle_client.websocket_error | Rowtype.error ]

let test_one_handler_meets_every_library's_failures () =
  let ( let* ) = Result.bind in
  let called : (unit, Spindle_client.error) result = Ok ()
  and stored : (unit, Rowtype.error) result = Ok ()
  and heard : (unit, Spindle_client.websocket_error) result =
    Error (`Lost (`Closed, "gone"))
  in
  let handled : (unit, any) result =
    let* () = (called :> (unit, any) result) in
    let* () = (stored :> (unit, any) result) in
    (heard :> (unit, any) result)
  in
  check_string "told by its reason" "closed"
    (match handled with
    | Error (`Unsent (reason, _) | `Lost (reason, _)) -> reason_name reason
    | Error _ | Ok () -> "another")

(* ------------------------------------------------------------------ *)
(* Connecting *)

let ok = Says (fun _ -> reply 200 "ok")

let check_race says addresses ~tried ~takes =
  with_client [ { name = "t.test"; addresses } ] @@ fun net client ->
  let got, took =
    after net (fun () -> Spindle_client.call client `GET "http://t.test/")
  in
  check_string (says ^ ": answered") "ok" (body_of got);
  check_span (says ^ ": in") takes took;
  Alcotest.(check (list string))
    (says ^ ": tried") tried (List.rev net.attempts)

let test_addresses_are_raced () =
  let first = "2001:db8::1" and second = "10.0.0.2" in
  check_race "the first answers"
    [ (v6 1, ok); (v4 2, ok) ]
    ~tried:[ first ] ~takes:Mtime.Span.zero;
  check_race "RFC 8305 §5: the first never answers"
    [ (v6 1, Never); (v4 2, ok) ]
    ~tried:[ first; second ] ~takes:(ms 250);
  check_race "RFC 8305 §5: the first fails at once"
    [ (v6 1, Refuses); (v4 2, ok) ]
    ~tried:[ first; second ] ~takes:Mtime.Span.zero;
  check_race "a system with no IPv6"
    [
      (v6 1, Raises (Unix.Unix_error (Unix.EAFNOSUPPORT, "socket", "")));
      (v4 2, ok);
    ]
    ~tried:[ first; second ] ~takes:Mtime.Span.zero;
  check_race "a slow first beats a dead second"
    [ (v6 1, After (ms 400, ok)); (v4 2, Never) ]
    ~tried:[ first; second ] ~takes:(ms 400);
  check_race "two that connect in one instant"
    [ (v6 1, After (ms 300, ok)); (v4 2, After (ms 50, ok)) ]
    ~tried:[ first; second ] ~takes:(ms 300);
  check_race "RFC 8305 §4: the families take turns"
    [ (v6 1, Refuses); (v6 2, Refuses); (v6 3, Refuses); (v4 1, ok) ]
    ~tried:[ first; "10.0.0.1" ] ~takes:Mtime.Span.zero

let test_every_address_failing_is_unsent () =
  with_client
    [ { name = "t.test"; addresses = [ (v6 1, Refuses); (v4 2, Refuses) ] } ]
  @@ fun net client ->
  check_string "connect" "unsent: connect"
    (outcome (Spindle_client.call client `GET "http://t.test/"));
  check_int "each tried" 2 (List.length net.attempts)

(* It bounds the lookup, the connection and the handshake together, and the
   answer not at all. *)
let test_connecting_has_a_limit_of_its_own () =
  let lookup_by net name ~port =
    if String.equal name "lookup.test" then Eio.Fiber.await_cancel ()
    else lookup net name ~port
  in
  with_client ~lookup_by ~connect_timeout:(ms 700)
    [
      host "connect.test" Never;
      host "handshake.test" (Holds (fun _ -> Eio.Fiber.await_cancel ()));
      host "answer.test" (After (ms 600, ok));
    ]
  @@ fun net client ->
  List.iter
    (fun url ->
      let got, took =
        after net (fun () -> Spindle_client.call client `GET url)
      in
      check_string url "unsent: timeout" (outcome got);
      check_span url (ms 700) took)
    [ "http://lookup.test/"; "http://connect.test/"; "https://handshake.test/" ];
  let call ?connect_timeout () =
    outcome
      (Spindle_client.call client ?connect_timeout `GET "http://answer.test/")
  in
  check_string "within it" "answered 200" (call ());
  check_string "a call's own wins" "unsent: timeout"
    (call ~connect_timeout:(ms 100) ())

let test_an_address_is_not_looked_up () =
  let lookup_by _ name ~port:_ = Alcotest.failf "%s was looked up" name in
  with_client ~lookup_by [ { name = "ten"; addresses = [ (v4 7, ok) ] } ]
  @@ fun _ client ->
  check_string "answered" "ok"
    (body_of (Spindle_client.call client `GET "http://10.0.0.7/"))

(* The system's own lookup, in its thread. *)
let test_a_name_is_looked_up_by_the_system () =
  Eio_main.run @@ fun env ->
  Eio.Switch.run @@ fun sw ->
  let port =
    Stub_server.serve ~sw ~net:(Eio.Stdenv.net env) (fun _ ->
        Stub_server.reply `OK "ok")
  in
  Spindle_client.run env @@ fun client ->
  check_string "localhost" "ok"
    (body_of
       (Spindle_client.call client `GET
          (Printf.sprintf "http://localhost:%d/" port)))

(* Each wait a call can be in, cancelled a second in: the client's switch
   ends in that instant, and [on_hosts] counts its sockets. *)
let test_cancelling_waits_for_nothing () =
  let lookup_by net name ~port =
    if String.equal name "lookup.test" then Eio.Fiber.await_cancel ()
    else lookup net name ~port
  in
  let hang = Holds (fun _ -> Eio.Fiber.await_cancel ()) in
  let half _ flow =
    Eio.Flow.copy_string "HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\nabc" flow;
    Eio.Fiber.await_cancel ()
  in
  List.iter
    (fun (says, url, body) ->
      on_hosts
        [
          host "connect.test" Never;
          host "hangs.test" hang;
          host "half.test" (Plays half);
          {
            name = "race.test";
            addresses = [ (v6 1, Never); (v4 9, Never); (v6 2, Never) ];
          };
        ]
      @@ fun net ->
      let cancelled run =
        let (), took =
          after net (fun () ->
              Eio.Fiber.first
                (fun () -> Eio.Time.Mono.sleep_span net.clock (ms 1000))
                (fun () ->
                  Eio.Switch.run @@ fun sw -> run (client ~sw ~lookup_by net)))
        in
        check_span says (ms 1000) took;
        (* And where the client lives on, its call alone given up. *)
        Eio.Switch.run @@ fun sw ->
        let client = client ~sw ~lookup_by net in
        Eio.Fiber.first
          (fun () -> Eio.Time.Mono.sleep_span net.clock (ms 1000))
          (fun () -> run client);
        check_closed net
      in
      cancelled (fun client ->
          ignore (outcome (Spindle_client.call client ?body `POST url) : string));
      cancelled (fun client ->
          match
            Spindle_client.stream client ?body `POST url (fun r ->
                let rec read () =
                  match Spindle_client.Body.read r.body with
                  | Ok (`Data _) -> read ()
                  | Ok `End | Error _ -> ()
                in
                read ())
          with
          | Ok () | Error _ -> ()))
    [
      ("the lookup", "http://lookup.test/", None);
      ("the connection", "http://connect.test/", None);
      ("a race", "http://race.test/", None);
      ("the handshake", "https://hangs.test/", None);
      ("the answer", "http://hangs.test/", None);
      ( "an upload nobody reads",
        "http://hangs.test/",
        Some (String.make 1_000_000 'x') );
      ("the body", "http://half.test/", None);
    ]

let test_a_user_agent_goes_with_every_request () =
  let hosts =
    [
      host "a.test"
        (Says
           (fun r ->
             if String.equal r.target "/" then redirect "/next"
             else reply 200 "ok"));
    ]
  in
  let sent net =
    List.rev_map (fun r -> Field.all r.headers "user-agent") net.asked
  in
  let check = Alcotest.(check (list (list string))) in
  with_client hosts (fun net client ->
      ignore
        (body_of (Spindle_client.call client `GET "http://a.test/") : string);
      check "none without it" [ []; [] ] (sent net));
  with_client ~user_agent:"Player/1" hosts (fun net client ->
      ignore
        (body_of (Spindle_client.call client `GET "http://a.test/") : string);
      check "on a redirect's too" [ [ "Player/1" ]; [ "Player/1" ] ] (sent net));
  with_client ~user_agent:"Player/1" hosts (fun net client ->
      ignore
        (body_of
           (Spindle_client.call client
              ~headers:[ ("user-agent", "Own/2") ]
              `GET "http://a.test/next")
          : string);
      check "the call's own wins" [ [ "Own/2" ] ] (sent net))

(* ------------------------------------------------------------------ *)
(* Redirects *)

let show_request r =
  Printf.sprintf "%s %S%s" r.meth r.body
    (match Field.find r.headers "content-type" with
    | Some t -> " " ^ t
    | None -> "")

let test_a_redirect's_method_and_body () =
  let kept meth = meth ^ {| "hi" text/plain|} in
  List.iter
    (fun (rfc, status, meth, expected) ->
      with_client
        [
          host "a.test"
            (Says
               (fun r ->
                 if String.equal r.target "/" then redirect ~status "/next"
                 else if String.equal r.meth "HEAD" then
                   "HTTP/1.1 200 OK\r\n\r\n"
                 else reply 200 ""));
        ]
      @@ fun net client ->
      let says =
        Printf.sprintf "%s: %d after %s" rfc status
          (Spindle_http.Meth.to_string meth)
      in
      let got =
        Spindle_client.call client
          ~headers:[ ("Content-Type", "text/plain") ]
          ~body:"hi" meth "http://a.test/"
      in
      check_string says "answered 200" (outcome got);
      check_string (says ^ ", its URL") "http://a.test/next" (url_of got);
      check_string says expected
        (match net.asked with r :: _ -> show_request r | [] -> "nothing"))
    [
      ("RFC 9110 §15.4.2", 301, `GET, kept "GET");
      ("RFC 9110 §15.4.2", 301, `POST, {|GET ""|});
      ("RFC 9110 §15.4.2", 301, `PUT, kept "PUT");
      ("RFC 9110 §15.4.3", 302, `POST, {|GET ""|});
      ("RFC 9110 §15.4.3", 302, `DELETE, kept "DELETE");
      ("RFC 9110 §15.4.4", 303, `POST, {|GET ""|});
      ("RFC 9110 §15.4.4", 303, `PUT, {|GET ""|});
      ("RFC 9110 §15.4.4", 303, `HEAD, kept "HEAD");
      ("RFC 9110 §15.4.8", 307, `POST, kept "POST");
      ("RFC 9110 §15.4.9", 308, `POST, kept "POST");
      ("RFC 9110 §15.4.9", 308, `PATCH, kept "PATCH");
    ]

let test_what_is_no_redirect_is_the_answer () =
  with_client
    [
      host "a.test"
        (Says
           (fun r ->
             match r.target with
             | "/304" -> "HTTP/1.1 304 X\r\nLocation: /x\r\n\r\n"
             | "/300" -> redirect ~status:300 "/x"
             | "/nowhere" -> reply 302 "where?"
             | _ -> redirect "/x"));
    ]
  @@ fun net client ->
  List.iter
    (fun (redirects, target, expected) ->
      check_string target expected
        (outcome
           (Spindle_client.call client ?redirects `GET ("http://a.test" ^ target))))
    [
      (None, "/300", "answered 300");
      (None, "/304", "answered 304");
      (None, "/nowhere", "answered 302");
      (Some 0, "/", "answered 302");
    ];
  check_int "one request each" 4 (List.length net.asked)

(* RFC 3986 §5.4's two tables, each reference a [Location] met at their base
   and read back as the answer's URL. *)
let test_a_location_is_resolved () =
  let base = "http://a/b/c/d;p?q" in
  let next = ref "" in
  let first = ref true in
  let answer =
    Says
      (fun _ ->
        if !first then begin
          first := false;
          redirect !next
        end
        else reply 200 "")
  in
  with_client [ host "a" answer; host "g" answer ] @@ fun _ client ->
  List.iter
    (fun (location, expected) ->
      next := location;
      first := true;
      check_string
        (Printf.sprintf "%S" location)
        expected
        (match Spindle_client.call client `GET base with
        | Ok r -> r.url
        | Error (`Redirect _) -> "not followed"
        | Error e -> Spindle_client.error_to_string e))
    [
      ("g:h", "not followed");
      ("g", "http://a/b/c/g");
      ("./g", "http://a/b/c/g");
      ("g/", "http://a/b/c/g/");
      ("/g", "http://a/g");
      ("//g", "http://g");
      ("?y", "http://a/b/c/d;p?y");
      ("g?y", "http://a/b/c/g?y");
      ("#s", "http://a/b/c/d;p?q#s");
      ("g#s", "http://a/b/c/g#s");
      ("g?y#s", "http://a/b/c/g?y#s");
      (";x", "http://a/b/c/;x");
      ("g;x", "http://a/b/c/g;x");
      ("g;x?y#s", "http://a/b/c/g;x?y#s");
      ("", "http://a/b/c/d;p?q");
      (".", "http://a/b/c/");
      ("./", "http://a/b/c/");
      ("..", "http://a/b/");
      ("../", "http://a/b/");
      ("../g", "http://a/b/g");
      ("../..", "http://a/");
      ("../../", "http://a/");
      ("../../g", "http://a/g");
      ("../../../g", "http://a/g");
      ("../../../../g", "http://a/g");
      ("/./g", "http://a/g");
      ("/../g", "http://a/g");
      ("g.", "http://a/b/c/g.");
      (".g", "http://a/b/c/.g");
      ("g..", "http://a/b/c/g..");
      ("..g", "http://a/b/c/..g");
      ("./../g", "http://a/b/g");
      ("./g/.", "http://a/b/c/g/");
      ("g/./h", "http://a/b/c/g/h");
      ("g/../h", "http://a/b/c/h");
      ("g;x=1/./y", "http://a/b/c/g;x=1/y");
      ("g;x=1/../y", "http://a/b/c/y");
      ("g?y/./x", "http://a/b/c/g?y/./x");
      ("g?y/../x", "http://a/b/c/g?y/../x");
      ("g#s/./x", "http://a/b/c/g#s/./x");
      ("g#s/../x", "http://a/b/c/g#s/../x");
      ("http://g/A%2fb?sig=a+b%3D&x=%7e", "http://g/A%2fb?sig=a+b%3D&x=%7e");
    ]

let test_a_fragment_is_inherited () =
  let there = ref "" in
  with_client
    [
      host "a.test"
        (Says
           (fun r ->
             if String.equal r.target "/" then redirect !there else reply 200 ""));
    ]
  @@ fun _ client ->
  let ends location =
    there := location;
    url_of (Spindle_client.call client `GET "http://a.test/#part")
  in
  check_string "RFC 9110 §10.2.2: the one called with" "http://a.test/x#part"
    (ends "/x");
  check_string "but for one of its own" "http://a.test/x#other"
    (ends "/x#other")

let test_redirects_have_a_limit () =
  let counting =
    Says
      (fun r ->
        match
          int_of_string_opt (String.sub r.target 1 (String.length r.target - 1))
        with
        | Some 0 | None -> reply 200 "ok"
        | Some n -> redirect (Printf.sprintf "/%d" (n - 1)))
  in
  let check ?redirects ?per_call n expected =
    with_client ?redirects [ host "a.test" counting ] @@ fun _ client ->
    check_string
      (Printf.sprintf "%d of them" n)
      expected
      (outcome
         (Spindle_client.call client ?redirects:per_call `GET
            (Printf.sprintf "http://a.test/%d" n)))
  in
  check 10 "answered 200";
  check 11 "redirect";
  check ~redirects:2 3 "redirect";
  check ~redirects:2 ~per_call:3 3 "answered 200"

(* Where a server may send a client. *)
let test_a_redirect_goes_only_where_it_may () =
  with_client
    [
      host "http.test"
        (Says
           (fun r ->
             redirect
               (Uri.pct_decode
                  (String.sub r.target 1 (String.length r.target - 1)))));
      host "https.test"
        (over_tls (fun r ->
             if String.equal r.target "/down" then redirect "http://ok.test/"
             else redirect "https://secure.test/"));
      host "ok.test" ok;
      host "secure.test" (over_tls (fun _ -> reply 200 "ok"));
    ]
  @@ fun _ client ->
  let sent url = outcome (Spindle_client.call client `GET url) in
  let to_ location =
    sent ("http://http.test/" ^ Uri.pct_encode ~component:`Userinfo location)
  in
  check_string "http to http" "answered 200" (to_ "http://ok.test/");
  check_string "http to https" "answered 200" (to_ "https://secure.test/");
  check_string "https to https" "answered 200" (sent "https://https.test/up");
  check_string "https to http" "redirect" (sent "https://https.test/down");
  check_string "to a Unix socket" "redirect" (to_ "http+unix://%2Ftmp%2Fx/");
  check_string "to a file" "redirect" (to_ "file:///etc/passwd");
  check_string "to what is no URL" "redirect" (to_ "/a b")

let test_credentials_stay_with_their_origin () =
  let credentials r =
    ( r.host ^ ":" ^ string_of_int r.port,
      Field.all r.headers "authorization",
      Field.all r.headers "cookie",
      Field.all r.headers "x-mine" )
  in
  let secure = ref [] in
  let check says ~from chain expected =
    let hops = ref chain in
    let next (_ : request) =
      match !hops with
      | [] -> reply 200 ""
      | location :: rest ->
          hops := rest;
          redirect location
    in
    secure := [];
    with_client
      [
        host "a.test" (Says next);
        host "b.test" (Says next);
        host "s.test"
          (over_tls (fun r ->
               secure := { r with host = "s.test" } :: !secure;
               next r));
      ]
    @@ fun net client ->
    check_string says "answered 200"
      (outcome
         (Spindle_client.call client
            ~headers:
              [
                ("Authorization", "Bearer x"); ("cookie", "a=b"); ("X-Mine", "1");
              ]
            `GET from));
    let last =
      match !secure @ net.asked with
      | r :: _ -> credentials r
      | [] -> Alcotest.fail "nothing asked"
    in
    Alcotest.(
      check
        (pair string (pair (list string) (pair (list string) (list string)))))
      says expected
      (let at, auth, cookie, mine = last in
       (at, (auth, (cookie, mine))))
  in
  let kept = ([ "Bearer x" ], ([ "a=b" ], [ "1" ])) in
  let dropped = ([], ([], [ "1" ])) in
  check "the same origin" ~from:"http://a.test/" [ "/next" ] ("a.test:80", kept);
  check "the same, its port written out" ~from:"http://a.test/"
    [ "http://A.test:80/next" ]
    ("a.test:80", kept);
  check "another host" ~from:"http://a.test/" [ "http://b.test/" ]
    ("b.test:80", dropped);
  check "another port" ~from:"http://a.test/" [ "http://a.test:8080/" ]
    ("a.test:8080", dropped);
  check "another scheme" ~from:"http://a.test/" [ "https://s.test/" ]
    ("s.test:443", dropped);
  check "back where it came from" ~from:"http://a.test/"
    [ "http://b.test/"; "http://a.test/" ]
    ("a.test:80", dropped)

(* The deadline is the chain's, not each hop's. *)
let test_a_deadline_covers_the_chain () =
  let hop =
    Plays
      (fun _ flow ->
        Eio.Fiber.yield ();
        Eio.Flow.copy_string (redirect "/") flow)
  in
  with_client ~timeout:(ms 1000) [ host "a.test" (After (ms 400, hop)) ]
  @@ fun net client ->
  let got, took =
    after net (fun () -> Spindle_client.call client `GET "http://a.test/")
  in
  check_string "given up" "lost: timeout" (outcome got);
  check_span "at the deadline" (ms 1000) took

(* Sockets of the kernel's, since only those are kept. *)
let test_a_redirect_keeps_its_connection () =
  Eio_main.run @@ fun env ->
  Eio.Switch.run @@ fun sw ->
  let net = Eio.Stdenv.net env in
  let accepted = ref 0 in
  let socket =
    Eio.Net.listen net ~sw ~backlog:8 ~reuse_addr:true
      (`Tcp (Eio.Net.Ipaddr.V4.loopback, 0))
  in
  let port =
    match Eio.Net.listening_addr socket with
    | `Tcp (_, port) -> port
    | `Unix _ -> Alcotest.fail "expected a TCP socket"
  in
  Eio.Fiber.fork_daemon ~sw (fun () ->
      Eio.Net.run_server socket ~on_error:ignore (fun flow _ ->
          incr accepted;
          let ic = Eio.Buf_read.of_flow flow ~max_size:65_536 in
          let rec next () =
            match Head.Request.read ~max:65_536 ic with
            | Error _ -> ()
            | Ok head ->
                let passed_over =
                  match head.target with
                  | "/small" -> Some 1000
                  | "/large" -> Some 1_000_000
                  | _ -> None
                in
                Eio.Flow.copy_string
                  (match passed_over with
                  | Some n ->
                      reply 302
                        ~headers:[ ("Location", "/") ]
                        (String.make n 'x')
                  | None -> reply 200 "ok")
                  flow;
                next ()
          in
          next ()));
  let connections target =
    Eio.Switch.run @@ fun sw ->
    let client =
      Spindle_client.create ~sw ~net ~mono_clock:(Eio.Stdenv.mono_clock env) ()
    in
    accepted := 0;
    check_string target "ok"
      (body_of
         (Spindle_client.call client `GET
            (Printf.sprintf "http://127.0.0.1:%d%s" port target)));
    !accepted
  in
  check_int "an answer passed over is read to its end" 1 (connections "/small");
  check_int "but for one too long" 2 (connections "/large")

let test_a_stream_follows () =
  with_client
    [
      host "a.test"
        (Says
           (fun r ->
             if String.equal r.target "/" then redirect "/next"
             else
               reply 206
                 ~headers:[ ("Content-Type", "text/event-stream") ]
                 "data: 1\n\n"));
    ]
  @@ fun net client ->
  check_string "a stream's URL, and its range kept" "http://a.test/next 206"
    (match
       Spindle_client.stream client
         ~headers:[ ("Range", "bytes=0-8") ]
         `GET "http://a.test/"
         (fun r -> Printf.sprintf "%s %d" r.url (Status.to_int r.status))
     with
    | Ok s -> s
    | Error e -> Spindle_client.error_to_string e);
  Alcotest.(check (list (list string)))
    "the range asked of both"
    [ [ "bytes=0-8" ]; [ "bytes=0-8" ] ]
    (List.map (fun r -> Field.all r.headers "range") net.asked)

(* Its [POST] would become a [GET], or its token reach a host its server
   chose. *)
let test_spindle's_own_calls_follow_none () =
  with_client
    [
      host "a.test" (Says (fun _ -> redirect ~status:307 "http://b.test/"));
      host "b.test" ok;
    ]
  @@ fun net client ->
  (match
     Spindle_mcp_client.tools
       (Spindle_mcp_client.create client ~url:"http://a.test/mcp")
   with
  | Ok _ -> Alcotest.fail "answered"
  | Error _ -> ());
  Alcotest.(check (list string))
    "the host called, and no other" [ "a.test" ]
    (List.map (fun r -> r.host) net.asked)

(* ------------------------------------------------------------------ *)
(* Cookies *)

(* What a store sends to [asks] after [sets] was answered with [fields]. *)
let cookie_after ?(at = now) ?(sets = "http://www.a.test/dir/page")
    ?(asks = sets) fields =
  let wall = ref now in
  let got = ref None in
  let setting = ref true in
  let answer (r : request) =
    if !setting then
      reply 200 ~headers:(List.map (fun f -> ("Set-Cookie", f)) fields) ""
    else begin
      got := Field.find r.headers "cookie";
      reply 200 ""
    end
  in
  let names =
    [ "www.a.test"; "a.test"; "x.www.a.test"; "b.test"; "xa.test"; "local" ]
  in
  (* One address serves a host over TLS on 443 and plainly elsewhere. *)
  let both =
    Holds
      (fun flow ->
        match read_request ~host:"" ~port:80 flow with
        | None -> ()
        | Some r -> Eio.Flow.copy_string (answer r) flow)
  in
  let hosts scheme_tls =
    List.map
      (fun n -> host n (if scheme_tls then over_tls answer else both))
      names
    @ [ { name = "10.0.0.99"; addresses = [ (v4 99, both) ] } ]
  in
  let cookies = Spindle_client.Cookies.create ~now:(fun () -> !wall) () in
  let call url =
    with_client (hosts (String.starts_with ~prefix:"https:" url))
    @@ fun _ client ->
    check_string url "answered 200"
      (outcome (Spindle_client.call client ~cookies `GET url))
  in
  call sets;
  setting := false;
  wall := at;
  call asks;
  Option.value !got ~default:"none"

let test_cookies_follow_rfc_6265 () =
  let soon = instant "2026-12-15T12:01:00Z" in
  let row ?at ?sets ?asks rfc says fields expected =
    check_string
      (Printf.sprintf "RFC 6265 %s: %s" rfc says)
      expected
      (cookie_after ?at ?sets ?asks fields)
  in
  row "§5.4" "sent back" [ "a=1" ] "a=1";
  row "§5.2" "its spaces trimmed" [ "  a =  1  ; Secured" ] "a=1";
  row "§5.2" "the first = divides" [ "a=1=2" ] "a=1=2";
  row "§5.2" "an empty value" [ "a=" ] "a=";
  row "§5.2" "quotes are the value's" [ {|a="1"|} ] {|a="1"|};
  row "§5.2" "no name is no cookie" [ "=1" ] "none";
  row "§5.2" "no = is no cookie" [ "a" ] "none";
  row "§5.3" "the same name replaces" [ "a=1"; "a=2" ] "a=2";
  row "§5.4" "in the order set" [ "b=1"; "a=2" ] "b=1; a=2";
  row "§5.3" "a replaced one keeps its place" [ "b=1"; "a=2"; "b=3" ] "b=3; a=2";
  row "§5.4" "longer paths first" [ "a=1; Path=/"; "b=2; Path=/dir" ] "b=2; a=1";
  (* Domain *)
  row "§5.3" "host-only without a Domain" [ "a=1" ]
    ~asks:"http://x.www.a.test/dir/page" "none";
  row "§5.3" "its subdomains with one"
    [ "a=1; Domain=www.a.test" ]
    ~asks:"http://x.www.a.test/dir/page" "a=1";
  row "§5.2.3" "a leading dot ignored, its case too" [ "a=1; Domain=.A.Test" ]
    ~asks:"http://a.test/dir/page" "a=1";
  row "§5.3" "a parent may be named" [ "a=1; Domain=a.test" ]
    ~asks:"http://a.test/dir/page" "a=1";
  row "§5.3" "another's domain refused" [ "a=1; Domain=b.test" ]
    ~asks:"http://b.test/dir/page" "none";
  row "§5.3" "a subdomain's refused"
    [ "a=1; Domain=x.www.a.test" ]
    ~asks:"http://x.www.a.test/dir/page" "none";
  row "§5.3" "one label refused" [ "a=1; Domain=test" ] "none";
  row "§5.3" "but for the host's own name" [ "a=1; Domain=local" ]
    ~sets:"http://local/dir/page" "a=1";
  row "§5.1.3" "a suffix is of whole labels" [ "a=1; Domain=a.test" ]
    ~asks:"http://xa.test/dir/page" "none";
  row "§5.1.3" "an address matches itself alone" [ "a=1; Domain=0.0.99" ]
    ~sets:"http://10.0.0.99/dir/page" "none";
  row "§8.5" "any port" [ "a=1" ] ~asks:"http://www.a.test:8080/dir/page" "a=1";
  (* Path *)
  row "§5.1.4" "the default is the directory" [ "a=1" ]
    ~asks:"http://www.a.test/dir/other" "a=1";
  row "§5.1.4" "and not above it" [ "a=1" ] ~asks:"http://www.a.test/" "none";
  row "§5.1.4" "a path under it" [ "a=1; Path=/dir" ]
    ~asks:"http://www.a.test/dir/x/y" "a=1";
  row "§5.1.4" "a prefix is of whole segments" [ "a=1; Path=/dir" ]
    ~asks:"http://www.a.test/dirt" "none";
  row "§5.2.4" "a Path that is none is the default" [ "a=1; Path=x" ] "a=1";
  row "§5.1.4" "a query is no path" [ "a=1; Path=/dir/page" ]
    ~asks:"http://www.a.test/dir/page?x=/" "a=1";
  (* Secure *)
  row "§5.4" "Secure over http" [ "a=1; secure" ] ~sets:"https://www.a.test/"
    ~asks:"http://www.a.test/" "none";
  row "§5.4" "Secure over https" [ "a=1; Secure" ] ~sets:"https://www.a.test/"
    "a=1";
  (* Expiry *)
  row "§5.2.2" "within Max-Age" ~at:soon [ "a=1; Max-Age=61" ] "a=1";
  row "§5.2.2" "past it" ~at:soon [ "a=1; Max-Age=60" ] "none";
  row "§5.2.2" "zero deletes" [ "a=1"; "a=1; Max-Age=0" ] "none";
  row "§5.2.2" "negative deletes" [ "a=1"; "a=1; Max-Age=-5" ] "none";
  row "§5.2.2" "one that is no number ignored" [ "a=1; Max-Age=5x" ] "a=1";
  row "§5.2.2" "one past any int" [ "a=1; Max-Age=99999999999999999999" ] "a=1";
  row "§5.3" "Max-Age over Expires" ~at:soon
    [ "a=1; Max-Age=90; Expires=Thu, 01 Jan 1970 00:00:00 GMT" ]
    "a=1";
  row "§5.3" "the last of a name wins" [ "a=1; Max-Age=0; Max-Age=90" ] "a=1";
  List.iter
    (fun date -> row "§5.1.1" date ~at:soon [ "a=1; Expires=" ^ date ] "none")
    [
      "Tue, 15 Dec 2026 12:00:30 GMT";
      "Tuesday, 15-Dec-26 12:00:30 GMT";
      "Tue Dec 15 12:00:30 2026";
      "15 december 2026 12:0:30";
      "12:00:30 2026 dec 15th";
    ];
  List.iter
    (fun (says, date) -> row "§5.1.1" says [ "a=1; Expires=" ^ date ] "a=1")
    [
      ( "two digits past 69 are the last century's",
        "Fri, 15-Dec-70 12:00:30 X; Max-Age=9" );
      ("still to come", "Tue, 15 Dec 2026 12:00:30 GMT");
      ("no date at all", "soon");
      ("a day no month has", "Tue, 31 Feb 2020 12:00:30 GMT");
      ("an hour no day has", "Tue, 15 Dec 2020 24:00:30 GMT");
      ("a year before any", "Tue, 15 Dec 1600 12:00:30 GMT");
    ];
  row "§6.1" "one past 4 KiB" [ "a=" ^ String.make 4096 'x' ] "none"

let test_a_store_holds_so_many () =
  let cookies = Spindle_client.Cookies.create ~now:(fun () -> now) () in
  let set = ref [] and seen = ref [] in
  with_client
    [
      host "a.test"
        (Says
           (fun r ->
             (seen :=
                match Field.find r.headers "cookie" with
                | Some c -> String.split_on_char ' ' c
                | None -> []);
             reply 200 ~headers:(List.map (fun f -> ("Set-Cookie", f)) !set) ""));
    ]
  @@ fun _ client ->
  let ask ?(path = "/") fields =
    set := fields;
    ignore
      (body_of
         (Spindle_client.call client ~cookies `GET ("http://a.test" ^ path))
        : string);
    !seen
  in
  let numbered from upto =
    List.init
      (upto - from + 1)
      (fun i -> Printf.sprintf "c%d=x; Path=/%d" (from + i) (from + i))
  in
  ignore (ask (numbered 1 50) : string list);
  (* Sent, so no longer the least recently used. *)
  Alcotest.(check (list string))
    "the first, used" [ "c1=x" ] (ask ~path:"/1" []);
  ignore (ask (numbered 51 51) : string list);
  Alcotest.(check (list string)) "kept" [ "c1=x" ] (ask ~path:"/1" []);
  Alcotest.(check (list string)) "the least used gone" [] (ask ~path:"/2" []);
  Alcotest.(check (list string)) "the next kept" [ "c3=x" ] (ask ~path:"/3" []);
  Spindle_client.Cookies.clear cookies;
  Alcotest.(check (list string)) "and none once cleared" [] (ask ~path:"/1" [])

(* Scenario 4, and a store read and written at each hop. *)
let test_a_store_spans_redirects_and_only_its_calls () =
  let cookies = Spindle_client.Cookies.create ~now:(fun () -> now) () in
  with_client
    [
      host "a.test"
        (Says
           (fun r ->
             match r.target with
             | "/sign-in" ->
                 redirect "/playlist" ~headers:[ ("Set-Cookie", "s=1; Path=/") ]
             | "/away" ->
                 redirect "http://b.test/"
                   ~headers:[ ("Set-Cookie", "t=2; Path=/") ]
             | _ -> reply 200 ""));
      host "b.test" (Says (fun _ -> reply 200 ""));
    ]
  @@ fun net client ->
  let sent ?cookies ?headers url =
    ignore
      (body_of (Spindle_client.call client ?cookies ?headers `GET url) : string);
    match net.asked with
    | r :: _ -> String.concat " | " (Field.all r.headers "cookie")
    | [] -> "nothing asked"
  in
  check_string "from one hop to the next" "s=1"
    (sent ~cookies "http://a.test/sign-in");
  check_string "the caller's own first, in one field" "mine=0; s=1"
    (sent ~cookies ~headers:[ ("Cookie", "mine=0") ] "http://a.test/playlist");
  check_string "never to another host" "" (sent ~cookies "http://a.test/away");
  check_string "a call without the store" "" (sent "http://a.test/playlist");
  check_string "a stream's, too" "s=1; t=2"
    (match
       Spindle_client.stream client ~cookies `GET "http://a.test/playlist"
         (fun _ -> ())
     with
    | Error e -> Spindle_client.error_to_string e
    | Ok () -> (
        match net.asked with
        | r :: _ -> String.concat " | " (Field.all r.headers "cookie")
        | [] -> "nothing asked"))

(* ------------------------------------------------------------------ *)
(* Compressed answers *)

let text = "hello, hello, hello"

(* Python's zlib wrote these: every optional field of a gzip header, the
   zlib format, and deflate with neither around it. *)
let gzip_with_every_field =
  "\x1f\x8b\x08\x1f\x00\x00\x00\x00\x00\xff\x05\x00\x61\x62\x01\x00\x7a\x6e\x61\x6d\x65\x00\x63\x6f\x6d\x6d\x65\x6e\x74\x00\x78\xc7\xcb\x48\xcd\xc9\xc9\xd7\x51\xc8\x40\xa2\x00\x9f\xa1\xca\x09\x13\x00\x00\x00"

let zlib_text =
  "\x78\x9c\xcb\x48\xcd\xc9\xc9\xd7\x51\xc8\x40\xa2\x00\x44\x28\x06\xd5"

let raw_text = "\xcb\x48\xcd\xc9\xc9\xd7\x51\xc8\x40\xa2\x00"

(* As decompress writes them. *)
let compressed coding s =
  let i = De.bigstring_create De.io_buffer_size
  and o = De.bigstring_create De.io_buffer_size in
  let w = De.Lz77.make_window ~bits:15 and q = De.Queue.create 4096 in
  let out = Buffer.create 256 and at = ref 0 in
  let refill buf =
    let n = Int.min (String.length s - !at) (De.bigstring_length buf) in
    for k = 0 to n - 1 do
      Bigarray.Array1.set buf k s.[!at + k]
    done;
    at := !at + n;
    n
  and flush buf n =
    for k = 0 to n - 1 do
      Buffer.add_char out (Bigarray.Array1.get buf k)
    done
  in
  (match coding with
  | `Gzip ->
      Gz.Higher.compress ~w ~q ~level:4 ~refill ~flush ()
        (Gz.Higher.configuration Gz.Unix (fun () -> 0l))
        i o
  | `Deflate -> Zl.Higher.compress ~level:4 ~w ~q ~refill ~flush i o);
  Buffer.contents out

let coded ?(headers = []) coding body =
  Says
    (fun _ -> reply 200 ~headers:(("Content-Encoding", coding) :: headers) body)

(* The body whole, and streamed as the server sends it a byte at a time:
   one reading of both. *)
let decoded ?max_body ?(decompress = true) ?(headers = []) coding body =
  let show = function
    | Ok (r : string Spindle_client.response) -> r.body
    | Error e -> outcome (Error e : (string Spindle_client.response, _) result)
  in
  let bytewise r flow =
    match coded coding body with
    | Says respond ->
        String.iter
          (fun c -> Eio.Flow.copy_string (String.make 1 c) flow)
          (respond r)
    | Plays _ | Holds _ | Refuses | Raises _ | Never | After _ -> ()
  in
  let whole = ref "" and parts = ref "" in
  with_client ?max_body
    [ host "a.test" (coded coding body); host "b.test" (Plays bytewise) ]
    (fun _ client ->
      whole :=
        show
          (Spindle_client.call client ~decompress ~headers `GET "http://a.test/");
      parts :=
        show
          (Result.join
             (Spindle_client.stream client ~decompress ~headers `GET
                "http://b.test/" (fun r ->
                  let out = Buffer.create 256 in
                  let rec read () =
                    match Spindle_client.Body.read r.body with
                    | Ok `End -> Ok { r with body = Buffer.contents out }
                    | Ok (`Data s) ->
                        Buffer.add_string out s;
                        read ()
                    | Error e -> Error e
                  in
                  read ()))));
  if Option.is_none max_body then
    check_string "whole, and a byte at a time" !whole !parts;
  !whole

let test_a_compressed_answer_is_decoded () =
  let check says expected coding body =
    check_string says expected (decoded coding body)
  in
  let cut s n = String.sub s 0 (String.length s - n) in
  let gzip = compressed `Gzip text in
  check "gzip" text "gzip" gzip;
  check "its name in any case" text "GZip" gzip;
  check "x-gzip" text "x-gzip" gzip;
  check "every field of its header" text "gzip" gzip_with_every_field;
  check "RFC 1952 §2.2: two members" (text ^ text) "gzip"
    (gzip ^ gzip_with_every_field);
  check "deflate is zlib's" text "deflate" zlib_text;
  check "and decompress's" text "deflate" (compressed `Deflate text);
  check "nothing in it" "" "gzip" (compressed `Gzip "");
  check "no body at all" "" "gzip" "";
  let refused = "lost: unreadable" in
  check "deflate with nothing around it" refused "deflate" raw_text;
  check "what is no gzip" refused "gzip" text;
  List.iter
    (fun n ->
      check (Printf.sprintf "cut %d short" n) refused "gzip" (cut gzip n))
    [ 1; 8; 9; String.length gzip - 5 ];
  check "deflate cut short" refused "deflate" (cut zlib_text 1);
  check "bytes after it" refused "gzip" (gzip ^ "more");
  check "bytes after deflate" refused "deflate" (zlib_text ^ "x");
  check "a checksum that is not its own" refused "gzip"
    (cut gzip 8 ^ String.make 8 '\000');
  check "a coding this does not read" "as it came" "br" "as it came";
  check "two codings" gzip "gzip, gzip" gzip

let test_the_limit_is_on_what_is_decoded () =
  let zeros = compressed `Gzip (String.make 1_000_000 '\000') in
  check_bool "small on the wire" true (String.length zeros < 5000);
  check_string "past it" "too large" (decoded ~max_body:5000 "gzip" zeros);
  check_int "within it" 1_000_000
    (String.length (decoded ~max_body:1_000_000 "gzip" zeros))

let test_when_an_answer_is_not_decoded () =
  let gzip = compressed `Gzip text in
  let check says expected ?decompress ?headers coding =
    check_string says expected (decoded ?decompress ?headers coding gzip)
  in
  check "not asked" gzip ~decompress:false "gzip";
  check "a range's bytes" gzip ~headers:[ ("Range", "bytes=0-") ] "gzip";
  check "a coding the caller asked for itself" gzip
    ~headers:[ ("Accept-Encoding", "gzip") ]
    "gzip";
  with_client
    [
      host "a.test"
        (Says
           (fun _ ->
             reply 200 ~headers:[ ("Content-Type", "application/gzip") ] gzip));
      host "b.test" (coded ~headers:[ ("X-A", "1") ] "gzip" gzip);
    ]
  @@ fun net client ->
  let call ?decompress url =
    match Spindle_client.call client ?decompress `GET url with
    | Ok r -> r
    | Error e -> Alcotest.fail (Spindle_client.error_to_string e)
  in
  check_string "a .gz file is itself" gzip
    (call ~decompress:true "http://a.test/a.gz").body;
  Alcotest.(check (list (pair string string)))
    "the fields of the coded bytes go with them"
    [ ("x-a", "1") ]
    (call ~decompress:true "http://b.test/").headers;
  check_bool "and stay where they are true" true
    (List.mem_assoc "content-encoding" (call "http://b.test/").headers);
  Alcotest.(check (list (list string)))
    "asked for only where they are read"
    [ [ "gzip, deflate" ]; [ "gzip, deflate" ]; [] ]
    (List.rev_map (fun r -> Field.all r.headers "accept-encoding") net.asked)

let what_is_compressed_reads_back =
  QCheck.Test.make ~count:100 ~name:"what decompress writes reads back"
    QCheck.(pair bool (string_size Gen.(0 -- 200_000)))
    (fun (gzip, s) ->
      let coding, name =
        if gzip then (`Gzip, "gzip") else (`Deflate, "deflate")
      in
      let got = ref "" in
      with_client
        [ host "a.test" (coded name (compressed coding s)) ]
        (fun _ client ->
          got :=
            body_of
              (Spindle_client.call client ~decompress:true `GET "http://a.test/"));
      String.equal s !got)

let test_a_stream_has_a_limit_on_the_whole () =
  on_hosts
    [
      host "a.test"
        (Plays
           (fun _ flow ->
             Eio.Flow.copy_string "HTTP/1.1 200 OK\r\n\r\nx" flow;
             Eio.Fiber.await_cancel ()));
    ]
  @@ fun net ->
  Eio.Switch.run @@ fun sw ->
  let client = client ~sw net in
  let listen ?total_timeout ?(pause = Mtime.Span.zero) () =
    after net (fun () ->
        match
          Spindle_client.stream client ?total_timeout
            ~read_timeout:Mtime.Span.(20 * s)
            `GET "http://a.test/"
            (fun r ->
              let first = Spindle_client.Body.read r.body in
              Eio.Time.Mono.sleep_span net.clock pause;
              let second = Spindle_client.Body.read r.body in
              (first, second))
        with
        | Ok (Ok (`Data first), Error (`Lost (`Timeout, _))) -> first
        | Ok _ -> "another end"
        | Error e -> Spindle_client.error_to_string e)
  in
  let check says expected (got, took) =
    check_string says "x" got;
    check_span says expected took
  in
  check "a read that waits" (ms 5000)
    (listen ~total_timeout:Mtime.Span.(5 * s) ());
  check "the next, where the caller was busy" (ms 7000)
    (listen ~total_timeout:Mtime.Span.(5 * s) ~pause:(ms 7000) ());
  check "a read's own limit, where it is sooner" (ms 20_000)
    (listen ~total_timeout:Mtime.Span.(60 * s) ());
  check "and alone" (ms 20_000) (listen ())

(* Each piece costs a system call, a yield and a timeout, so a body already
   there is not handed over a page at a time. *)
let test_a_long_body_comes_in_long_pieces () =
  let body = String.make 1_000_000 'x' in
  with_client [ host "a.test" (Says (fun _ -> reply 200 body)) ]
  @@ fun _ client ->
  let rec pieces b read =
    match Spindle_client.Body.read b with
    | Ok `End -> Ok (List.rev read)
    | Ok (`Data s) -> pieces b (String.length s :: read)
    | Error e -> Error e
  in
  match
    Result.join
      (Spindle_client.stream client `GET "http://a.test/" (fun r ->
           pieces r.body []))
  with
  | Error e -> Alcotest.fail (Spindle_client.error_to_string e)
  | Ok read ->
      check_int "all of it" (String.length body) (List.fold_left ( + ) 0 read);
      check_bool "in tens of pieces, not hundreds" true (List.length read < 100)

let test_a_limit_on_the_whole_covers_the_head () =
  with_client [ host "a.test" Never ] @@ fun net client ->
  let got, took =
    after net (fun () ->
        Spindle_client.stream client ~total_timeout:(ms 500) `GET
          "http://a.test/" (fun r -> r))
  in
  check_string "lost" "lost: timeout" (outcome got);
  check_span "at it" (ms 500) took

let () =
  let case name f = Alcotest.test_case name `Quick f in
  Alcotest.run "spindle-client"
    [
      ( "errors",
        [
          case "each failure has its reason" test_each_failure_has_its_reason;
          case "a server is shown the client's certificate"
            test_a_server_is_shown_the_clients_certificate;
          case "a certificate is refused in a line"
            test_a_certificate_is_refused_in_a_line;
          case "a failure to connect is said in a line"
            test_a_failure_to_connect_is_said_in_a_line;
          case "one handler meets every library's failures"
            test_one_handler_meets_every_library's_failures;
        ] );
      ( "connecting",
        [
          case "addresses are raced" test_addresses_are_raced;
          case "every address failing is unsent"
            test_every_address_failing_is_unsent;
          case "connecting has a limit of its own"
            test_connecting_has_a_limit_of_its_own;
          case "an address is not looked up" test_an_address_is_not_looked_up;
          case "a name is looked up by the system"
            test_a_name_is_looked_up_by_the_system;
          case "cancelling waits for nothing" test_cancelling_waits_for_nothing;
          case "a User-Agent goes with every request"
            test_a_user_agent_goes_with_every_request;
        ] );
      ( "redirects",
        [
          case "a redirect's method and body" test_a_redirect's_method_and_body;
          case "what is no redirect is the answer"
            test_what_is_no_redirect_is_the_answer;
          case "RFC 3986 §5.4: a Location is resolved"
            test_a_location_is_resolved;
          case "a fragment is inherited" test_a_fragment_is_inherited;
          case "redirects have a limit" test_redirects_have_a_limit;
          case "a redirect goes only where it may"
            test_a_redirect_goes_only_where_it_may;
          case "credentials stay with their origin"
            test_credentials_stay_with_their_origin;
          case "a deadline covers the chain" test_a_deadline_covers_the_chain;
          case "a redirect keeps its connection"
            test_a_redirect_keeps_its_connection;
          case "Spindle's own calls follow none"
            test_spindle's_own_calls_follow_none;
          case "a stream follows, and keeps its range" test_a_stream_follows;
        ] );
      ( "cookies",
        [
          case "RFC 6265 §5" test_cookies_follow_rfc_6265;
          case "a store holds so many" test_a_store_holds_so_many;
          case "a store spans redirects, and only its calls"
            test_a_store_spans_redirects_and_only_its_calls;
        ] );
      ( "compressed answers",
        [
          case "gzip and deflate are decoded"
            test_a_compressed_answer_is_decoded;
          case "the limit is on what is decoded"
            test_the_limit_is_on_what_is_decoded;
          case "when an answer is not decoded"
            test_when_an_answer_is_not_decoded;
          QCheck_alcotest.to_alcotest what_is_compressed_reads_back;
        ] );
      ( "streaming",
        [
          case "a stream has a limit on the whole"
            test_a_stream_has_a_limit_on_the_whole;
          case "which covers the head" test_a_limit_on_the_whole_covers_the_head;
          case "a long body comes in long pieces"
            test_a_long_body_comes_in_long_pieces;
        ] );
    ]
