(* Requests written and responses read by the same spindle_http code the
   server uses, so the framework has one account of where a message ends. *)

module Head = Spindle_http.Private.Head
module Framing = Spindle_http.Private.Framing
module Write = Spindle_http.Private.Write
module Io_error = Spindle_http.Private.Io_error
module Field = Spindle_http.Field
module Status = Spindle_http.Status
module Trace = Spindle_http.Trace
module Websocket = Spindle_http.Websocket
module Cookies = Cookies

let src = Logs.Src.create "spindle-client" ~doc:"Calls to other servers"

module L = (val Logs.src_log src : Logs.LOG)

(* What a TLS connection's reader reads through, noting whether its last
   read came back full. tls-eio decrypts all that has arrived, hands over as
   much as the buffer it is given holds, and keeps the rest where neither the
   socket nor the reader shows it; a read that came back short left nothing
   there, so only a full one can have. *)
module Filled = struct
  type t = {
    flow : Eio.Flow.source_ty Eio.Resource.t;
    mutable last_full : bool;
  }

  let read_methods = []

  let single_read t buf =
    let n = Eio.Flow.single_read t.flow buf in
    t.last_full <- n = Cstruct.length buf;
    n
end

type flow = [ Eio.Flow.two_way_ty | Eio.Resource.close_ty ] Eio.Resource.t

(* A connection kept for the next call. [flow] is [socket] itself or TLS
   over it, and [tls_reads] what its reader reads through when it is TLS.
   [switch] is the connection's own, which its watch runs on, and resolving
   [release] ends it. Borrowing it resolves [stop_watch], which ends its
   watch without retiring it. *)
type connection = {
  socket : flow;
  switch : Eio.Switch.t;
  release : unit Eio.Promise.u;
  flow : flow;
  secure : bool;
  tls_reads : Filled.t option;
  reader : Eio.Buf_read.t;
  mutable stop_watch : unit Eio.Promise.u option;
  mutable closed : bool;
}

type lookup =
  string -> port:int -> (Eio.Net.Sockaddr.stream list, string) result

(* [net]'s own cannot be cancelled on every backend, so one fiber on the
   client's switch takes lookups from any domain and runs each in a daemon:
   a call abandons its wait, and the lookup ends in the background. *)
let net_lookup ~sw net =
  let asked = Eio.Stream.create max_int in
  let look_up host ~port =
    match Eio.Net.getaddrinfo_stream net host ~service:(string_of_int port) with
    | addresses -> Ok addresses
    | exception (Eio.Io _ as ex) -> Error (Io_error.to_string ex)
  in
  Eio.Fiber.fork_daemon ~sw (fun () ->
      let rec serve () =
        let host, port, answer = Eio.Stream.take asked in
        Eio.Fiber.fork_daemon ~sw (fun () ->
            Eio.Promise.resolve answer (look_up host ~port);
            `Stop_daemon);
        serve ()
      in
      serve ());
  fun host ~port ->
    let found, answer = Eio.Promise.create () in
    Eio.Stream.add asked (host, port, answer);
    Eio.Promise.await found

(* In a thread of its own that nothing waits for: no system cancels a
   lookup, and Eio's own holds its switch open until the resolver gives up,
   so a program closing its client would wait out a dead network. *)
let system_lookup host ~port =
  let answer, resolve = Eio.Promise.create () in
  let look_up () =
    Unix.getaddrinfo host (string_of_int port)
      [ Unix.AI_SOCKTYPE Unix.SOCK_STREAM ]
    |> List.filter_map (fun (found : Unix.addr_info) ->
        match found.ai_addr with
        | Unix.ADDR_INET (ip, port) ->
            Some (`Tcp (Eio_unix.Net.Ipaddr.of_unix ip, port))
        | Unix.ADDR_UNIX _ -> None)
  in
  match
    Thread.create
      (fun () ->
        Eio.Promise.resolve resolve
          (match look_up () with
          | [] -> Error "no address"
          | addresses -> Ok addresses
          | exception Unix.Unix_error (code, _, _) ->
              Error (Unix.error_message code)))
      ()
  with
  | (_ : Thread.t) -> Eio.Promise.await answer
  | exception (Failure m | Sys_error m) -> Error m

type t = {
  sw : Eio.Switch.t;
  net : [ `Generic ] Eio.Net.ty Eio.Resource.t;
  lookup : lookup;
  tls : (Tls.Config.client, string) result;
      (** [Error] without a usable trust store; carried rather than raised, so
          {!create} is total and the failure arrives from {!call} like any other
      *)
  clock : Eio.Time.Mono.ty Eio.Resource.t;
  timeout : Mtime.Span.t;
  connect_timeout : Mtime.Span.t option;
  redirects : int;
  user_agent : string option;
  max_body : int;
  per_host : int;
  idle_timeout : Mtime.Span.t;
  domain : Domain.id;  (** [sw]'s *)
  idle : (string, connection list) Hashtbl.t Domain.DLS.key;
      (** by scheme, host and port, one table per domain, so a call borrows only
          its own domain's and no lock is needed *)
}

type 'body response = {
  url : string;
  status : Status.t;
  headers : (string * string) list;
  body : 'body;
}

type reason = Spindle_http.Failure.reason

type error =
  [ `Unsent of reason * string
  | `Lost of reason * string
  | `Unwritable of string
  | `Too_large of string
  | `Redirect of string ]

let error_to_string : [< error ] -> string = function
  | `Unsent (_, m) | `Lost (_, m) | `Too_large m | `Redirect m -> m
  | `Unwritable m -> "could not be written: " ^ m

(* Open where it is answered, so a caller's own failures join it under one
   [let*]; inside, a failure is exactly one of these. *)
let opened : ('a, error) result -> ('a, [> error ]) result = function
  | Ok v -> Ok v
  | Error (#error as e) -> Error e

(* Whether the request went out or not, a deadline that passed may have
   been after it did. *)
let timed_out span =
  `Lost (`Timeout, Format.asprintf "no answer within %a" Mtime.Span.pp span)

(* Four times what the server allows a request's head. *)
let max_head = 65_536

let tls ~authenticator ~certificates =
  (* TLS needs a seeded generator and says so only at run time. Idempotent. *)
  Mirage_crypto_rng_unix.use_default ();
  match
    match authenticator with
    | Some a -> Ok a
    | None -> Ca_certs.authenticator ()
  with
  | Error (`Msg m) -> Error ("no usable certificate store: " ^ m)
  | Ok authenticator -> (
      match Tls.Config.client ~authenticator ?certificates () with
      | Error (`Msg m) -> Error ("cannot configure TLS: " ^ m)
      | Ok config -> Ok config)

(* What failed before the request went out, so the server cannot have
   acted on it, and what failed after: a caller retries only the first. *)
exception Cannot_send of reason * string
exception Failed of reason * string

(* A request that is none, and an answer past its limit. *)
exception Cannot_write of string
exception Over_limit of string

(* A redirect that is not followed. *)
exception Not_followed of string

let cannot_send reason fmt =
  Printf.ksprintf (fun m -> raise (Cannot_send (reason, m))) fmt

let fail reason fmt = Printf.ksprintf (fun m -> raise (Failed (reason, m))) fmt
let cannot_write fmt = Printf.ksprintf (fun m -> raise (Cannot_write m)) fmt
let over_limit fmt = Printf.ksprintf (fun m -> raise (Over_limit m)) fmt
let not_followed fmt = Printf.ksprintf (fun m -> raise (Not_followed m)) fmt

let create ~sw ~net ~mono_clock:clock ?(timeout = Mtime.Span.(30 * s))
    ?connect_timeout ?(redirects = 10) ?user_agent ?lookup
    ?(max_body = 16_777_216) ?(per_host = 4)
    ?(idle_timeout = Mtime.Span.(15 * s)) ?authenticator ?certificates () =
  {
    sw;
    net :> [ `Generic ] Eio.Net.ty Eio.Resource.t;
    lookup =
      (match lookup with Some lookup -> lookup | None -> net_lookup ~sw net);
    tls = tls ~authenticator ~certificates;
    clock :> Eio.Time.Mono.ty Eio.Resource.t;
    timeout;
    connect_timeout;
    redirects;
    user_agent;
    max_body;
    per_host;
    idle_timeout;
    domain = Domain.self ();
    idle = Domain.DLS.new_key (fun () -> Hashtbl.create 8);
  }

(* A connection is held by a daemon, so nothing idle holds the switch open;
   ending it closes what was kept. *)
let run ?timeout ?connect_timeout ?redirects ?user_agent
    ?(lookup = system_lookup) ?max_body ?per_host ?idle_timeout ?authenticator
    ?certificates env f =
  Eio.Switch.run @@ fun sw ->
  f
    (create ~sw ~net:(Eio.Stdenv.net env)
       ~mono_clock:(Eio.Stdenv.mono_clock env)
       ?timeout ?connect_timeout ?redirects ?user_agent ~lookup ?max_body
       ?per_host ?idle_timeout ?authenticator ?certificates ())

let idle_connections t = Domain.DLS.get t.idle

(* The domain's own switch where Spindle runs it, or the client's on the
   domain that made it. Elsewhere Eio cannot fork a watch, so a connection is
   closed after its call. *)
let local_switch t =
  match Spindle_http.Local.switch () with
  | Some sw -> Some sw
  | None when Int.equal (t.domain :> int) (Domain.self () :> int) -> Some t.sw
  | None -> None

(* The switch a call's connection lives on: its domain's, where it may be
   kept, or else one of the call's own, since it is closed after it. *)
let with_owner t f =
  match local_switch t with Some sw -> f sw | None -> Eio.Switch.run f

(* A request on a reused connection may be sent again if it never left, or,
   for an idempotent method, if no byte of an answer arrived. *)
exception Write_failed of string
exception Closed_unanswered

(* [authority] is without userinfo (RFC 9110 §7.2); [path] is the request
   target, its path and query. *)
type target = {
  url : string;  (** as the caller, or a redirect, wrote it *)
  https : bool;
  host : string;
  port : int;
  unix : string option;
      (** the path of the Unix socket it is reached through, in place of [host]
          and [port] *)
  authority : string;
  path : string;
}

let target_of_host ~url uri =
  let https =
    match Uri.scheme uri with
    | Some "https" -> true
    | Some "http" | None -> false
    | Some s -> cannot_send `Address "a scheme this client does not speak: %s" s
  in
  let host =
    match Uri.host uri with
    | Some h when not (String.equal h "") -> h
    | Some _ | None -> cannot_send `Address "a URL with no host"
  in
  let bracketed = if String.contains host ':' then "[" ^ host ^ "]" else host in
  let default = if https then 443 else 80 in
  {
    url;
    https;
    host;
    port = Option.value (Uri.port uri) ~default;
    unix = None;
    authority =
      (match Uri.port uri with
      | Some p -> bracketed ^ ":" ^ string_of_int p
      | None -> bracketed);
    path = Location.request_target url;
  }

(* [http+unix://<path, percent-encoded>/<target>], as Docker's SDK names a
   socket; [Uri] decodes the host back to the path. The request is for
   [localhost], since RFC 9112 §3.2 asks every one for a [Host] and the
   socket has no name. *)
let target_of url =
  let uri = Uri.of_string url in
  match Uri.scheme uri with
  | Some "http+unix" -> (
      match Uri.host uri with
      | Some path when not (String.equal path "") ->
          {
            url;
            https = false;
            host = "localhost";
            port = 80;
            unix = Some path;
            authority = "localhost";
            path = Location.request_target url;
          }
      | Some _ | None -> cannot_send `Address "a URL with no socket")
  | _ -> target_of_host ~url uri

let pool_key target =
  match target.unix with
  | Some path -> "unix:" ^ path
  | None ->
      Printf.sprintf "%s://%s:%d"
        (if target.https then "https" else "http")
        target.host target.port

(* ------------------------------------------------------------------ *)
(* Connections, and the ones kept *)

(* TLS ends with its closure alert (RFC 9112 §9.8), so the server can tell an
   end from a truncation. Protected, so a cancelled call still closes; closed
   here rather than by its switch ending, so it is closed when this returns. *)
let close_connection c =
  if not c.closed then begin
    c.closed <- true;
    Eio.Cancel.protect @@ fun () ->
    (if c.secure then try Eio.Flow.shutdown c.flow `All with Eio.Io _ -> ());
    (try Eio.Resource.close c.flow with Eio.Io _ -> ());
    ignore (Eio.Promise.try_resolve c.release () : bool)
  end

(* The name or address a certificate is checked against; with neither it
   would be checked against nothing. Decided before a socket opens. *)
let tls_identity t target =
  if not target.https then None
  else
    match t.tls with
    | Error m -> cannot_send `Tls "%s" m
    | Ok config -> (
        match
          Result.bind (Domain_name.of_string target.host) Domain_name.host
        with
        | Ok host -> Some (config, `Host host)
        | Error _ -> (
            match Ipaddr.of_string target.host with
            | Ok ip -> Some (config, `Ip ip)
            | Error (`Msg _) ->
                cannot_send `Address
                  "a host that is neither a name nor an address: %s" target.host
            ))

(* A socket [open_socket] connects, on a switch of its own that a fiber on
   [sw] holds until the returned promise is resolved, or [sw] ends: the
   socket is attached to its switch before it connects, so one that fails is
   closed as its attempt ends rather than kept until [sw] does -- a domain's
   switch, the server's lifetime. The fiber is a daemon, so nothing idle
   holds [sw] open. What fails once the socket is handed over is the
   fiber's, and fails [sw] as any fiber's does. *)
let connect_with ~sw open_socket =
  Eio.Switch.check sw;
  let opened, open_ = Eio.Promise.create () in
  let released, release = Eio.Promise.create () in
  Eio.Fiber.fork_daemon ~sw (fun () ->
      (match
         Eio.Switch.run (fun sw ->
             Eio.Fiber.first
               (fun () ->
                 let socket = open_socket sw in
                 Eio.Promise.resolve open_ (Ok (socket, sw));
                 Eio.Fiber.await_cancel ())
               (fun () -> Eio.Promise.await released))
       with
      | () -> ()
      | exception ex -> (
          let bt = Printexc.get_raw_backtrace () in
          if not (Eio.Promise.try_resolve open_ (Error (ex, bt))) then
            Printexc.raise_with_backtrace ex bt;
          match ex with Eio.Cancel.Cancelled _ -> raise ex | _ -> ()));
      `Stop_daemon);
  match Eio.Promise.await opened with
  | Ok (socket, switch) -> (socket, switch, release)
  | Error (ex, bt) -> Printexc.raise_with_backtrace ex bt
  | exception (Eio.Cancel.Cancelled _ as ex) ->
      Eio.Promise.resolve release ();
      raise ex

let connect_to ~sw net addr =
  connect_with ~sw (fun sw -> (Eio.Net.connect ~sw net addr :> flow))

(* A Unix socket is connected through [Unix] itself, the same calls on every
   system, and handed to Eio connected: every failure is then [Unix]'s error,
   raised here -- a path too long as its address is made -- where a backend's
   own connect may raise one outside the calling fiber. Non-blocking, as a
   socket Eio reads must be; a connect that cannot finish at once is waited
   on until writable, then asked how it ended. *)
let connect_unix ~sw path =
  connect_with ~sw (fun sw ->
      let fd = Unix.socket ~cloexec:true Unix.PF_UNIX Unix.SOCK_STREAM 0 in
      let socket = Eio_unix.Net.import_socket_stream ~sw ~close_unix:true fd in
      Unix.set_nonblock fd;
      (match Unix.connect fd (Unix.ADDR_UNIX path) with
      | () -> ()
      | exception Unix.Unix_error (Unix.EINPROGRESS, _, _) -> (
          Eio_unix.await_writable fd;
          match Unix.getsockopt_error fd with
          | None -> ()
          | Some code -> raise (Unix.Unix_error (code, "connect", path))));
      (socket :> flow))

(* RFC 8305 §4: the families take turns, the resolver's first going first,
   so that one family with no route costs one attempt and not all of them. *)
let interleaved addresses =
  let is_v6 = function
    | `Tcp (ip, _) ->
        Eio.Net.Ipaddr.fold ip ~v4:(fun _ -> false) ~v6:(fun _ -> true)
    | `Unix _ -> false
  in
  let rec alternate a b =
    match a with [] -> b | first :: rest -> first :: alternate b rest
  in
  match addresses with
  | [] -> []
  | first :: _ ->
      let same, other =
        List.partition (fun a -> Bool.equal (is_v6 a) (is_v6 first)) addresses
      in
      alternate same other

(* RFC 8305 §5's Connection Attempt Delay, as recommended. *)
let attempt_delay = Mtime.Span.(250 * ms)

(* The first address to connect, the others given up: an attempt starts
   [attempt_delay] after the one before it, or as soon as one has failed.
   [held] is told of the winner before anything can be cancelled, and one
   that connected beside it is closed. *)
let race ~sw ~held t target addresses =
  let ended = Eio.Stream.create max_int in
  let attempt addr () =
    Eio.Stream.add ended
      (match connect_to ~sw t.net addr with
      | opened -> `Opened opened
      (* Eio opens the socket outside what it wraps, so a system with no IPv6
         says so in [Unix]'s own words. *)
      | exception ((Eio.Io _ | Unix.Unix_error _) as ex) ->
          L.debug (fun m ->
              m "%a: %s" Eio.Net.Sockaddr.pp addr (Printexc.to_string ex));
          `Refused (Io_error.to_string ex));
    `Stop_daemon
  in
  let close (socket, _, release) =
    Eio.Cancel.protect (fun () ->
        (try Eio.Resource.close socket with Eio.Io _ -> ());
        ignore (Eio.Promise.try_resolve release () : bool))
  in
  let rec close_losers () =
    match Eio.Stream.take_nonblocking ended with
    | Some (`Opened opened) ->
        close opened;
        close_losers ()
    | Some (`Refused _) -> close_losers ()
    | None -> ()
  in
  Fun.protect ~finally:close_losers @@ fun () ->
  Eio.Switch.run @@ fun attempts ->
  let start addr = Eio.Fiber.fork_daemon ~sw:attempts (attempt addr) in
  let rec next ~running ~why = function
    | [] when running = 0 ->
        cannot_send `Connect "cannot reach %s: %s" target.authority why
    | waiting -> (
        let heard () =
          match Eio.Stream.take ended with
          | `Opened opened ->
              (held := fun () -> close opened);
              `Opened opened
          | `Refused why -> `Refused why
        in
        match
          match waiting with
          | [] -> heard ()
          | _ :: _ ->
              Eio.Fiber.first
                ~combine:(fun heard due ->
                  match heard with `Due -> due | _ -> heard)
                heard
                (fun () ->
                  Eio.Time.Mono.sleep_span t.clock attempt_delay;
                  `Due)
        with
        | `Opened opened -> opened
        | `Refused why -> start_next ~running:(running - 1) ~why waiting
        | `Due -> start_next ~running ~why waiting)
  and start_next ~running ~why = function
    | [] -> next ~running ~why []
    | addr :: rest ->
        start addr;
        next ~running:(running + 1) ~why rest
  in
  start_next ~running:0 ~why:"no address" addresses

(* The wait given up at [limit], but an answer that came as it passed taken:
   dropping it would leave its connection open with nobody to close it. *)
let within_limit t limit ~passed f =
  match limit with
  | None -> f ()
  | Some limit -> (
      let answer_if_any first second =
        match (first, second) with
        | (Ok _ as answer), _ | _, (Ok _ as answer) -> answer
        | Error `Timeout, Error `Timeout -> first
      in
      match
        Eio.Fiber.first ~combine:answer_if_any
          (fun () ->
            Eio.Time.Mono.sleep_span t.clock limit;
            Error `Timeout)
          (fun () -> Ok (f ()))
      with
      | Ok v -> v
      | Error `Timeout -> passed limit)

let addresses t target =
  match Ipaddr.of_string target.host with
  | Ok ip ->
      let raw =
        match ip with
        | Ipaddr.V4 ip -> Ipaddr.V4.to_octets ip
        | Ipaddr.V6 ip -> Ipaddr.V6.to_octets ip
      in
      [ `Tcp (Eio.Net.Ipaddr.of_raw raw, target.port) ]
  | Error (`Msg _) -> (
      match t.lookup target.host ~port:target.port with
      | Ok [] -> cannot_send `Lookup "no address for %s" target.host
      | Ok addresses -> interleaved addresses
      | Error m -> cannot_send `Lookup "%s: %s" target.host m)

(* X509's own words print the whole certificate. Its validation errors have the
   chain's among them from 1.3 on, and before it [`InvalidChain] for them all. *)
let certificate_error_to_string :
    [< X509.Validation.validation_error | X509.Validation.chain_error ] ->
    string =
  let valid_alone c =
    let from, until = X509.Certificate.validity c in
    Format.asprintf "is valid from %a to %a alone"
      (Ptime.pp_rfc3339 ~tz_offset_s:0 ())
      from
      (Ptime.pp_rfc3339 ~tz_offset_s:0 ())
      until
  in
  function
  | `LeafCertificateExpired (c, _) -> "its certificate " ^ valid_alone c
  | `IntermediateCertificateExpired (c, _) ->
      "the certificate that signs its own " ^ valid_alone c
  | `LeafInvalidName _ | `LeafInvalidIP _ -> "its certificate is another host's"
  | `InvalidChain | `EmptyCertificateChain | `NoTrustAnchor _
  | `ChainIssuerSubjectMismatch _ | `ChainAuthorityKeyIdSubjectKeyIdMismatch _
  | `ChainInvalidPathlen _ | `IntermediateInvalidVersion _
  | `IntermediateInvalidExtensions _ ->
      "its certificate is signed by no authority trusted here"
  | `Revoked _ -> "its certificate was revoked"
  | `InvalidFingerprint _ -> "its certificate is not the one trusted here"
  | `LeafInvalidVersion _ | `LeafInvalidExtensions _ ->
      "its certificate is none a server may use"
  | #X509.Validation.signature_error as e ->
      Format.asprintf "its certificate's signature: %a"
        X509.Validation.pp_signature_error e

(* Never on a caller's switch, since a kept connection outlives its call:
   [sw] is the call's owner ({!with_owner}), and a WebSocket's its bracket's,
   as it is never kept. [held] is how to close what this opened, for a call
   that ends between here and where the connection is kept or closed. *)
let connect ~sw ~held ~connect_timeout t target =
  let identity = tls_identity t target in
  within_limit t connect_timeout ~passed:(fun limit ->
      cannot_send `Timeout "%s"
        (Format.asprintf "not connected within %a" Mtime.Span.pp limit))
  @@ fun () ->
  let socket, switch, release =
    match target.unix with
    | Some path -> (
        match connect_unix ~sw path with
        | opened -> opened
        | exception Unix.Unix_error (code, _, _) ->
            cannot_send `Connect "cannot reach the socket %s: %s" path
              (Unix.error_message code))
    | None -> race ~sw ~held t target (addresses t target)
  in
  let flow, secure =
    match identity with
    | None -> (socket, false)
    | Some (config, who) -> (
        let host, ip =
          match who with `Host h -> (Some h, None) | `Ip ip -> (None, Some ip)
        in
        match Tls_eio.client_of_flow config ?host ?ip socket with
        | tls -> ((tls :> flow), true)
        | exception ex -> (
            Eio.Cancel.protect (fun () ->
                (try Eio.Resource.close socket with Eio.Io _ -> ());
                ignore (Eio.Promise.try_resolve release () : bool));
            held := ignore;
            match ex with
            | Tls_eio.Tls_failure (`Error (`AuthenticationFailure why)) ->
                cannot_send `Certificate "%s: %s" target.host
                  (certificate_error_to_string why)
            | End_of_file ->
                cannot_send `Tls
                  "%s: the connection ended during the TLS handshake"
                  target.host
            | Eio.Io _ | Tls_eio.Tls_alert _ | Tls_eio.Tls_failure _ ->
                cannot_send `Tls "%s: %s" target.host (Io_error.to_string ex)
            | _ -> raise ex))
  in
  let tls_reads : Filled.t option =
    if secure then
      Some { flow :> Eio.Flow.source_ty Eio.Resource.t; last_full = false }
    else None
  in
  let source =
    match tls_reads with
    | Some reads -> Eio.Resource.T (reads, Eio.Flow.Pi.source (module Filled))
    | None -> (flow :> Eio.Flow.source_ty Eio.Resource.t)
  in
  {
    socket;
    switch;
    release;
    flow;
    secure;
    tls_reads;
    (* All of it from the start: every read costs a system call and a yield,
       and at [of_flow]'s 4 KiB a long body over plain HTTP took eight times
       the processor time. *)
    reader =
      Eio.Buf_read.of_flow source ~initial_size:max_head ~max_size:max_head;
    stop_watch = None;
    closed = false;
  }

let remove_idle t k c =
  let idle = idle_connections t in
  match Hashtbl.find_opt idle k with
  | Some kept -> (
      match List.filter (fun x -> x != c) kept with
      | [] -> Hashtbl.remove idle k
      | rest -> Hashtbl.replace idle k rest)
  | None -> ()

(* Returns once the server closes or sends anything. It only asks whether
   the socket is readable: a TLS flow keeps a cancelled read's exception and
   raises it at the next use. *)
let await_server_activity fd =
  Eio_unix.Fd.use fd Eio_unix.await_readable ~if_closed:Fun.id

(* Watched while idle (RFC 9112 §9.5): the server closing it or sending
   anything retires it, so one the server gave up on is never lent, and so
   does waiting past [idle_for]. The watch runs on the connection's own
   switch, so it ends before the socket closes with it, and is a daemon
   there. Kept only on a domain with a switch ({!with_owner}): elsewhere the
   connection's ends with its call. One with no descriptor to watch -- a mock
   network's -- is closed instead: nothing would tell the client the server
   had left it. *)
let keep_idle t k c ~idle_for =
  let idle = idle_connections t in
  let kept = Option.value (Hashtbl.find_opt idle k) ~default:[] in
  match (local_switch t, Eio_unix.Resource.fd_opt c.socket) with
  | None, _ | _, None -> close_connection c
  | Some _, Some _ when List.length kept >= t.per_host -> close_connection c
  | Some _, Some fd ->
      Hashtbl.replace idle k (c :: kept);
      let stopped, stop_watch = Eio.Promise.create () in
      c.stop_watch <- Some stop_watch;
      Eio.Fiber.fork_daemon ~sw:c.switch (fun () ->
          let retire =
            Eio.Fiber.first
              (fun () ->
                await_server_activity fd;
                true)
              (fun () ->
                Eio.Fiber.first
                  (fun () ->
                    Eio.Time.Mono.sleep_span t.clock idle_for;
                    true)
                  (fun () ->
                    Eio.Promise.await stopped;
                    false))
          in
          (* One borrowed in the same instant is borrowed. *)
          let waiting =
            List.exists
              (fun x -> x == c)
              (Option.value (Hashtbl.find_opt idle k) ~default:[])
          in
          if retire && waiting then (
            remove_idle t k c;
            close_connection c);
          `Stop_daemon)

(* Whether the server has said anything on a kept connection -- bytes, or
   its end -- asked now, without waiting: of the reader, of what TLS may be
   holding back, and of the socket. The watch learns it only once its fiber
   runs, and a call made before that would be sent on a connection the
   server had already left, or read what it said as the answer. poll(2)
   rather than select(2), which no descriptor past FD_SETSIZE can be given
   to. A connection with no descriptor is never kept, and would be one the
   server may have left. *)
let server_spoke c =
  Eio.Buf_read.buffered_bytes c.reader > 0
  || (match c.tls_reads with Some reads -> reads.last_full | None -> false)
  ||
  match Eio_unix.Resource.fd_opt c.socket with
  | None -> true
  | Some fd ->
      Eio_unix.Fd.use fd
        ~if_closed:(fun () -> true)
        (fun fd ->
          let poll = Iomux.Poll.create ~maxfds:1 () in
          Iomux.Poll.set_index poll 0 fd Iomux.Poll.Flags.pollin;
          Iomux.Poll.poll poll 1 Nowait > 0)

(* A kept connection the server has said nothing on since. *)
let rec borrow_idle t k =
  match Hashtbl.find_opt (idle_connections t) k with
  | Some (c :: _) ->
      remove_idle t k c;
      Option.iter (fun stop -> Eio.Promise.resolve stop ()) c.stop_watch;
      c.stop_watch <- None;
      if server_spoke c then (
        close_connection c;
        borrow_idle t k)
      else Some c
  | Some [] | None -> None

(* ------------------------------------------------------------------ *)
(* One exchange on one connection *)

(* RFC 9110 §8.6: a length for a body, and for a method that means one even
   when empty. *)
let length_header meth body =
  match (body, meth) with
  | Some b, _ -> [ ("Content-Length", string_of_int (String.length b)) ]
  | None, (`POST | `PUT | `PATCH) -> [ ("Content-Length", "0") ]
  | None, (`GET | `HEAD | `DELETE | `OPTIONS | `CONNECT | `TRACE | `Other _) ->
      []

(* RFC 9110 §9.2.2. *)
let is_idempotent = function
  | `GET | `HEAD | `PUT | `DELETE | `OPTIONS | `TRACE -> true
  | `POST | `PATCH | `CONNECT | `Other _ -> false

(* Passes the trace on: [tracestate] only beside its [traceparent], and
   neither where the caller wrote its own. *)
let send_request t c meth target ~headers ~body =
  let headers =
    match t.user_agent with
    | Some agent when Option.is_none (Field.find headers "user-agent") ->
        ("User-Agent", agent) :: headers
    | Some _ | None -> headers
  in
  let headers =
    match Spindle_http.Log.traceparent () with
    | Some v when Option.is_none (Field.find headers "traceparent") -> (
        headers
        @ [ ("traceparent", v) ]
        @
        match Spindle_http.Log.tracestate () with
        | Some state when Option.is_none (Field.find headers "tracestate") ->
            [ ("tracestate", state) ]
        | Some _ | None -> [])
    | Some _ | None -> headers
  in
  let fields =
    (("Host", target.authority) :: headers) @ length_header meth body
  in
  match
    Eio.Buf_write.with_flow c.flow (fun oc ->
        (match Write.request_head oc meth ~target:target.path fields with
        | Ok () -> ()
        | Error (`Field name) -> cannot_write "the request field %s" name
        | Error `Target -> cannot_write "the request target");
        Option.iter (Eio.Buf_write.string oc) body)
  with
  | () -> ()
  | exception (Eio.Io _ as ex) -> raise (Write_failed (Io_error.to_string ex))

(* Every 1xx before the final head is dropped (RFC 9110 §15.2), but a 101
   where the request asked to switch is the answer. Ending before a byte is
   [Closed_unanswered], after which a request may be sent again. *)
let rec read_final_head ?(switching = false) c ~first =
  match Head.Response.read ~max:max_head c.reader with
  | Error Head.Response.Closed when first -> raise Closed_unanswered
  | Error (Head.Response.Closed | Head.Response.Cut) ->
      fail `Closed "the server closed the connection mid-answer"
  | Error (Head.Response.Malformed m) ->
      fail `Unreadable "a response that could not be read: %s" m
  | Ok head when switching && Status.to_int head.status = 101 -> head
  | Ok head when Status.to_int head.status < 200 ->
      read_final_head ~switching c ~first:false
  | Ok head -> head

(* Keep-Alive's elements are [token [ "=" ( token / quoted-string ) ]], as
   Cache-Control's directives are, and its timeout delta-seconds, so it is
   read by that reader. A value it cannot read says no timeout. *)
let keep_alive_timeout headers =
  match Field.all headers "keep-alive" with
  | [] -> None
  | values -> (
      match Spindle_http.Cache_control.parse (String.concat ", " values) with
      | Ok elements ->
          Spindle_http.Cache_control.delta_seconds elements "timeout"
      | Error _ -> None)

(* [None] where either side said close or the body ended with the connection
   (RFC 9112 §9.3). A second short of the server's timeout, and not at all
   where that is a second or less: one lent as the server closes it would
   lose a POST, which is never sent twice. *)
let keep_idle_for t (head : Head.Response.t) framing ~caller_closes =
  match framing with
  | Framing.Until_close -> None
  | Framing.No_body | Framing.Fixed _ | Framing.Chunked -> (
      if caller_closes || not (Head.Response.keep_alive head) then None
      else
        match keep_alive_timeout head.headers with
        | Some seconds when seconds <= 1 -> None
        | Some seconds ->
            let before_server = Mtime.Span.((seconds - 1) * s) in
            Some
              (if Mtime.Span.is_shorter before_server ~than:t.idle_timeout then
                 before_server
               else t.idle_timeout)
        | None -> Some t.idle_timeout)

(* ------------------------------------------------------------------ *)
(* A body, and what decodes it *)

let lower_cased = List.map (fun (k, v) -> (String.lowercase_ascii k, v))

(* Only where the call asked and the answer is in one coding this reads; the
   fields that describe the coded bytes then go, since nobody is given them.
   *)
let coding_of ~decompress (head : Head.Response.t) =
  if not decompress then None
  else
    match
      List.concat_map Field.elements (Field.all head.headers "content-encoding")
      |> List.map String.lowercase_ascii
    with
    | [ ("gzip" | "x-gzip") ] -> Some Inflate.Gzip
    | [ "deflate" ] -> Some Inflate.Deflate
    | _ -> None

let decoded_headers coding headers =
  match coding with
  | None -> headers
  | Some _ ->
      List.filter
        (fun (n, _) ->
          not (List.mem n [ "content-encoding"; "content-length" ]))
        headers

(* The next piece of a body, decoded where it is coded. *)
let rec next_piece ~max reader decoder =
  let raw () =
    match Framing.read_some reader ~max ~reserve:(fun _ -> true) with
    | Ok piece -> piece
    | Error `Too_large -> over_limit "a response longer than %d bytes" max
    | Error (`Cut m) -> fail `Closed "a response cut short: %s" m
    | Error (`Unreadable m) -> fail `Unreadable "a response cut short: %s" m
    | Error `Over_budget -> over_limit "a response that could not be held"
  in
  match decoder with
  | None -> raw ()
  | Some inflate -> (
      match Inflate.step inflate with
      | Error m -> fail `Unreadable "a compressed response: %s" m
      | Ok (Inflate.Data piece) -> `Data piece
      | Ok Inflate.Hungry -> (
          match raw () with
          | `Data piece ->
              Inflate.feed inflate piece;
              next_piece ~max reader decoder
          | `End -> (
              match Inflate.finish inflate with
              | Ok () -> `End
              | Error m -> fail `Unreadable "%s" m)))

(* The limit is on what the caller is given, and on what is read for it. *)
let read_whole ~max reader decoder =
  let rec collect pieces length =
    match next_piece ~max reader decoder with
    | `End -> String.concat "" (List.rev pieces)
    | `Data piece ->
        let length = length + String.length piece in
        if length > max then over_limit "a response longer than %d bytes" max
        else collect (piece :: pieces) length
  in
  collect [] 0

(* ------------------------------------------------------------------ *)
(* A call *)

(* A caller's own beside one of these is a request a reader can take two
   ways. *)
let client_fields = [ "host"; "content-length"; "transfer-encoding" ]

let check_fields ?(also = []) headers =
  match
    List.find_opt
      (fun (n, _) -> List.mem (String.lowercase_ascii n) (client_fields @ also))
      headers
  with
  | Some (n, _) ->
      cannot_write "the request field %s, which the client writes itself" n
  | None -> ()

(* One request of a call, which a redirect follows with another. *)
type request = {
  meth : Spindle_http.Meth.t;
  target : target;
  headers : (string * string) list;
  body : string option;
}

(* What a call asked of every request it sends. *)
type asked = {
  connect_limit : Mtime.Span.t option;
  follow : int;
  cookies : Cookies.t option;
}

(* RFC 6265 §5.4 has one [Cookie] field, so a caller's own is joined. *)
let with_cookies asked { target; headers; _ } =
  match (asked.cookies, target.unix) with
  | None, _ | _, Some _ -> headers
  | Some store, None -> (
      match
        Cookies.header store ~https:target.https ~host:target.host
          ~path:(Location.path target.url)
      with
      | None -> headers
      | Some stored ->
          let own, others =
            List.partition
              (fun (n, _) -> String.equal (String.lowercase_ascii n) "cookie")
              headers
          in
          others
          @ [ ("Cookie", String.concat "; " (List.map snd own @ [ stored ])) ])

let keep_cookies asked { target; _ } (head : Head.Response.t) =
  match (asked.cookies, target.unix) with
  | None, _ | _, Some _ -> ()
  | Some store, None ->
      Cookies.receive store ~host:target.host ~path:(Location.path target.url)
        (Field.all head.headers "set-cookie")

(* A connection with the answer's head read off it: a kept one first, and a
   request that met its end sent once more where that is safe (RFC 9112
   §9.3.2). [held] closes it until it is kept or closed. *)
let open_answer ~sw ~held t asked request ~reused =
  let { meth; target; body; _ } = request in
  let headers = with_cookies asked request in
  let rec attempt ~fresh =
    let c, was_kept =
      match if fresh then None else borrow_idle t (pool_key target) with
      | Some c -> (c, true)
      | None ->
          ( connect ~sw ~held ~connect_timeout:asked.connect_limit t target,
            false )
    in
    (held := fun () -> close_connection c);
    reused := was_kept;
    match
      send_request t c meth target ~headers ~body;
      read_final_head c ~first:true
    with
    | head -> (c, head)
    | exception Write_failed _ when was_kept ->
        close_connection c;
        attempt ~fresh:true
    | exception Closed_unanswered when was_kept && is_idempotent meth ->
        close_connection c;
        attempt ~fresh:true
  in
  attempt ~fresh:false

let keep_or_close ~held t target c = function
  | Some idle_for ->
      held := ignore;
      keep_idle t (pool_key target) c ~idle_for
  | None -> close_connection c

(* A body passed over to keep its connection, at most. *)
let max_passed_over = 65_536

let pass_over ~held t request c head =
  let caller_closes = Field.has_element request.headers "connection" "close" in
  match Framing.of_response ~request_meth:request.meth head with
  | Error _ | Ok Framing.Until_close -> close_connection c
  | Ok ((Framing.No_body | Framing.Fixed _ | Framing.Chunked) as framing) ->
      let reader = Framing.reader framing c.reader ~max_trailer:max_head in
      keep_or_close ~held t request.target c
        (if Framing.discard reader ~limit:max_passed_over then
           keep_idle_for t head framing ~caller_closes
         else None)

let same_origin a b =
  Bool.equal a.https b.https
  && String.equal
       (String.lowercase_ascii a.host)
       (String.lowercase_ascii b.host)
  && Int.equal a.port b.port
  && Option.equal String.equal a.unix b.unix

(* The server chooses where a redirect goes, so it is held to where a server
   may send a client: the web, never down from https, and a Unix socket only
   where the call was to that one already. *)
let redirected_target ~from location =
  if not (String.for_all (fun c -> c > ' ' && c < '\x7f') location) then
    not_followed "a redirect to what is no URL";
  let target =
    match target_of (Location.resolve ~base:from.url location) with
    | target -> target
    | exception Cannot_send (_, m) -> not_followed "a redirect to %s" m
  in
  if
    Option.is_some target.unix
    && not (Option.equal String.equal target.unix from.unix)
  then not_followed "a redirect to a Unix socket"
  else if from.https && not target.https then
    not_followed "a redirect from https to http"
  else target

(* RFC 9110 §15.4. A field about the body goes with it. *)
let redirected request ~status location =
  let target = redirected_target ~from:request.target location in
  let without drop =
    List.filter (fun (n, _) -> not (drop (String.lowercase_ascii n)))
  in
  let headers =
    if same_origin request.target target then request.headers
    else
      without
        (fun n -> List.mem n [ "authorization"; "cookie" ])
        request.headers
  in
  match (status, request.meth) with
  | 303, `HEAD | (307 | 308), _ -> { request with target; headers }
  | 303, _ | (301 | 302), `POST ->
      {
        meth = `GET;
        target;
        headers = without (String.starts_with ~prefix:"content-") headers;
        body = None;
      }
  | _ -> { request with target; headers }

(* The last answer of a chain, with the request it answers. Once a request
   has gone out, whatever stops the next one is the call's loss: the server
   may have acted on the first. *)
let follow ~sw ~held t asked request ~reused =
  let rec ask request ~left ~first =
    let c, head =
      match open_answer ~sw ~held t asked request ~reused with
      | opened -> opened
      | exception Cannot_send (reason, m) when not first ->
          raise (Failed (reason, m))
      | exception Cannot_write m when not first ->
          not_followed "a redirect whose request could not be written: %s" m
      | exception Write_failed m when not first ->
          raise (Failed (`Closed, "the request could not be written: " ^ m))
    in
    keep_cookies asked request head;
    let status = Status.to_int head.status in
    match Field.find head.headers "location" with
    | Some location
      when asked.follow > 0 && List.mem status [ 301; 302; 303; 307; 308 ] ->
        if left = 0 then not_followed "more than %d redirects" asked.follow;
        let next = redirected request ~status location in
        pass_over ~held t request c head;
        ask next ~left:(left - 1) ~first:false
    | Some _ | None -> (request, c, head)
  in
  ask request ~left:asked.follow ~first:true

(* [f] given where to say how to close the connection it holds, which is
   done however it fails. *)
let holding f =
  let held = ref ignore in
  match f held with
  | v -> v
  | exception ex ->
      let bt = Printexc.get_raw_backtrace () in
      !held ();
      Printexc.raise_with_backtrace ex bt

(* A range is a part of the coded bytes, which no decoder reads alone. *)
let asks_for_coding ~decompress headers =
  decompress
  && Option.is_none (Field.find headers "range")
  && Option.is_none (Field.find headers "accept-encoding")

(* The first request of a call, and whether its answer is to be decoded. *)
let first_request ~headers ~body ~decompress meth url =
  check_fields headers;
  let decompress = asks_for_coding ~decompress headers in
  let headers =
    if decompress then ("Accept-Encoding", "gzip, deflate") :: headers
    else headers
  in
  ({ meth; target = target_of url; headers; body }, decompress)

let asked t ~connect_timeout ~redirects ~cookies =
  {
    connect_limit =
      (match connect_timeout with
      | Some _ as own -> own
      | None -> t.connect_timeout);
    follow = Option.value redirects ~default:t.redirects;
    cookies;
  }

(* The body's reader and its decoder, and the fields the caller is shown. *)
let open_body ~decompress request c head =
  match Framing.of_response ~request_meth:request.meth head with
  | Error m -> fail `Unreadable "a response whose length cannot be told: %s" m
  | Ok framing ->
      let coding =
        match framing with
        | Framing.No_body -> None
        | Framing.Fixed _ | Framing.Chunked | Framing.Until_close ->
            coding_of ~decompress head
      in
      ( framing,
        Framing.reader framing c.reader ~max_trailer:max_head,
        Option.map Inflate.create coding,
        decoded_headers coding (lower_cased head.headers) )

let error_of_exn = function
  | Cannot_send (reason, m) -> Some (`Unsent (reason, m))
  | Cannot_write m -> Some (`Unwritable m)
  | Write_failed m ->
      Some (`Unsent (`Closed, "the request could not be written: " ^ m))
  | Failed (reason, m) -> Some (`Lost (reason, m))
  | Closed_unanswered ->
      Some
        (`Lost (`Closed, "the server closed the connection without answering"))
  | (Eio.Io _ | End_of_file) as ex ->
      Some (`Lost (`Closed, Io_error.to_string ex))
  | (Tls_eio.Tls_alert _ | Tls_eio.Tls_failure _) as ex ->
      Some (`Lost (`Tls, Printexc.to_string ex))
  | _ -> None

let call_error_of_exn = function
  | Over_limit m -> Some (`Too_large m)
  | Not_followed m -> Some (`Redirect m)
  | ex -> error_of_exn ex

(* Named by method, as OpenTelemetry names a client span, [HTTP] for any
   other so a name is never a caller's string; described by where it went,
   never its query, which may carry a credential. A 4xx or 5xx fails it. *)
let within_client_span meth uri f =
  let name =
    match meth with
    | ( `GET | `HEAD | `POST | `PUT | `DELETE | `OPTIONS | `PATCH | `CONNECT
      | `TRACE ) as m ->
        Spindle_http.Meth.to_string m
    | `Other _ -> "HTTP"
  in
  Trace.within ~kind:Trace.Client
    ~attributes:
      ([
         ("http.request.method", `String (Spindle_http.Meth.to_string meth));
         ("server.address", `String (Option.value (Uri.host uri) ~default:""));
       ]
      @ (match Uri.port uri with
        | Some p -> [ ("server.port", `Int p) ]
        | None -> [])
      @ [
          ("url.scheme", `String (Option.value (Uri.scheme uri) ~default:""));
          ("url.path", `String (Uri.path uri));
        ])
    name
    (fun span ->
      let answered status =
        let status = Status.to_int status in
        Trace.add span [ ("http.response.status_code", `Int status) ];
        if status >= 400 then Trace.fail span (string_of_int status)
      and failed : error -> unit = function
        | `Unsent _ -> Trace.fail span "unsent"
        | `Lost _ -> Trace.fail span "lost"
        | `Unwritable _ -> Trace.fail span "unwritable"
        | `Too_large _ -> Trace.fail span "too_large"
        | `Redirect _ -> Trace.fail span "redirect"
      in
      f ~answered ~failed)

let call t ?timeout ?connect_timeout ?redirects ?(decompress = false) ?cookies
    ?(headers = []) ?body meth url =
  let uri = Uri.of_string url in
  within_client_span meth uri @@ fun ~answered ~failed ->
  let deadline = Option.value timeout ~default:t.timeout in
  let started = Eio.Time.Mono.now t.clock in
  let reused = ref false in
  let result =
    match
      Eio.Time.Timeout.run (Eio.Time.Timeout.v t.clock deadline) (fun () ->
          with_owner t @@ fun sw ->
          holding @@ fun held ->
          let request, decompress =
            first_request ~headers ~body ~decompress meth url
          in
          let request, c, head =
            follow ~sw ~held t
              (asked t ~connect_timeout ~redirects ~cookies)
              request ~reused
          in
          let framing, reader, decoder, shown =
            open_body ~decompress request c head
          in
          let body = read_whole ~max:t.max_body reader decoder in
          let caller_closes = Field.has_element headers "connection" "close" in
          keep_or_close ~held t request.target c
            (keep_idle_for t head framing ~caller_closes);
          Ok
            {
              url = request.target.url;
              status = head.status;
              headers = shown;
              body;
            })
    with
    | Ok answer -> Ok answer
    | Error `Timeout -> Error (timed_out deadline)
    | exception (Eio.Cancel.Cancelled _ as ex) -> raise ex
    | exception ex -> (
        match call_error_of_exn ex with Some e -> Error e | None -> raise ex)
  in
  L.debug (fun m ->
      m "%s %s: %s on a %s connection  (%a)"
        (Spindle_http.Meth.to_string meth)
        (Option.value (Uri.host uri) ~default:"?")
        (match result with
        | Ok r -> string_of_int (Status.to_int r.status)
        | Error e -> error_to_string e)
        (if !reused then "reused" else "new")
        Mtime.Span.pp
        (Mtime.span started (Eio.Time.Mono.now t.clock)));
  (match result with Ok r -> answered r.status | Error e -> failed e);
  opened result

(* ------------------------------------------------------------------ *)
(* An answer read as it arrives *)

module Body = struct
  type t = {
    reader : Framing.reader;
    decoder : Inflate.t option;
    clock : Eio.Time.Mono.ty Eio.Resource.t;
    wait : Mtime.Span.t;
    whole : (Mtime.Span.t * Mtime.t) option;
        (** the limit on the whole stream, and the instant it passes *)
    mutable state : state;
    mutable function_returned : bool;
  }

  (* A failed read is answered again: one cut off by its wait leaves a TLS
     connection unreadable, which would raise that cancellation at the next
     read, since a record half read cannot be resumed. *)
  and state = Reading | Ended | Failed of error

  (* The wait a read has, and the limit it is told of when that passes. *)
  let bound b =
    match b.whole with
    | None -> (b.wait, b.wait)
    | Some (limit, passes) ->
        let now = Eio.Time.Mono.now b.clock in
        let left =
          if Mtime.is_earlier now ~than:passes then Mtime.span now passes
          else Mtime.Span.zero
        in
        if Mtime.Span.is_shorter left ~than:b.wait then (left, limit)
        else (b.wait, b.wait)

  (* After its function returns the connection is kept or closed, so a read
     reads nothing. *)
  let read b =
    let failed e =
      b.state <- Failed e;
      Error e
    in
    if b.function_returned then Ok `End
    else
      match b.state with
      | Ended -> Ok `End
      | Failed e -> Error e
      | Reading -> (
          let wait, limit = bound b in
          if Mtime.Span.equal wait Mtime.Span.zero then failed (timed_out limit)
          else
            match
              Eio.Time.Timeout.run (Eio.Time.Timeout.v b.clock wait) (fun () ->
                  Ok (next_piece ~max:max_int b.reader b.decoder))
            with
            | Error `Timeout -> failed (timed_out limit)
            | Ok (`Data s) -> Ok (`Data s)
            | Ok `End ->
                b.state <- Ended;
                Ok `End
            | exception (Eio.Cancel.Cancelled _ as ex) -> raise ex
            | exception ex -> (
                match call_error_of_exn ex with
                | Some e -> failed e
                | None -> raise ex))

  let read b = opened (read b)
end

exception Head_late of Mtime.Span.t

(* The span includes the reading: a stream's length is its cost. *)
let stream t ?timeout ?connect_timeout ?read_timeout ?total_timeout ?redirects
    ?(decompress = false) ?cookies ?(headers = []) ?body meth url f =
  let uri = Uri.of_string url in
  opened
  @@ within_client_span meth uri
  @@ fun ~answered ~failed ->
  let deadline = Option.value timeout ~default:t.timeout in
  let wait = Option.value read_timeout ~default:deadline in
  let whole =
    Option.map
      (fun limit ->
        ( limit,
          Option.value ~default:Mtime.max_stamp
            (Mtime.add_span (Eio.Time.Mono.now t.clock) limit) ))
      total_timeout
  in
  let head_limit =
    match total_timeout with
    | Some total when Mtime.Span.is_shorter total ~than:deadline -> total
    | Some _ | None -> deadline
  in
  with_owner t @@ fun sw ->
  match
    holding @@ fun held ->
    let request, c, head, body =
      within_limit t (Some head_limit)
        ~passed:(fun limit -> raise (Head_late limit))
        (fun () ->
          let request, decompress =
            first_request ~headers ~body ~decompress meth url
          in
          let request, c, head =
            follow ~sw ~held t
              (asked t ~connect_timeout ~redirects ~cookies)
              request ~reused:(ref false)
          in
          (request, c, head, open_body ~decompress request c head))
    in
    held := ignore;
    (request, c, head, body)
  with
  | exception Head_late limit ->
      let e = timed_out limit in
      failed e;
      Error e
  | exception (Eio.Cancel.Cancelled _ as ex) -> raise ex
  | exception ex -> (
      match call_error_of_exn ex with
      | Some e ->
          failed e;
          Error e
      | None -> raise ex)
  | request, c, head, (framing, reader, decoder, shown) ->
      answered head.status;
      let b =
        {
          Body.reader;
          decoder;
          clock = t.clock;
          wait;
          whole;
          state = Reading;
          function_returned = false;
        }
      in
      (* Kept only when read to the end and neither side said close: an
         unread body is the next answer's first bytes. *)
      let finally () =
        b.function_returned <- true;
        keep_or_close ~held:(ref ignore) t request.target c
          (match b.state with
          | Ended ->
              keep_idle_for t head framing
                ~caller_closes:(Field.has_element headers "connection" "close")
          | Reading | Failed _ -> None)
      in
      Ok
        (Fun.protect ~finally (fun () ->
             f
               {
                 url = request.target.url;
                 status = head.status;
                 headers = shown;
                 body = b;
               }))

type events_end =
  | Finished of string option
  | Stopped of string option
  | Answered of string response

let is_event_stream headers =
  match
    Option.map Spindle_http.Media_type.parse (Field.find headers "content-type")
  with
  | Some (Ok { type_ = "text"; subtype = "event-stream"; _ }) -> true
  | Some (Ok _ | Error _) | None -> false

let events t ?timeout ?read_timeout ?(headers = []) ?last_event_id url on_event
    =
  let headers =
    [ ("Accept", "text/event-stream"); ("Cache-Control", "no-cache") ]
    @ (match last_event_id with
      | Some id -> [ ("Last-Event-ID", id) ]
      | None -> [])
    @ headers
  in
  Result.join
    (stream t ?timeout ?read_timeout ~headers `GET url (fun a ->
         if not (Status.equal a.status `OK && is_event_stream a.headers) then
           (* Not a stream: the answer, read whole as a call's is. *)
           let b = Buffer.create 256 in
           let rec whole () =
             match Body.read a.body with
             | Ok (`Data s) ->
                 Buffer.add_string b s;
                 if Buffer.length b > t.max_body then
                   Error
                     (`Too_large
                        (Printf.sprintf "a response longer than %d bytes"
                           t.max_body))
                 else whole ()
             | Ok `End ->
                 Ok
                   (Answered
                      {
                        url = a.url;
                        status = a.status;
                        headers = a.headers;
                        body = Buffer.contents b;
                      })
             | Error e -> Error e
           in
           whole ()
         else
           (* An event is bounded as an answer is. *)
           let r =
             Spindle_http.Event_stream.reader ?last_id:last_event_id
               ~max_event:t.max_body ()
           in
           let rec next () =
             match Body.read a.body with
             | Error e -> Error e
             | Ok `End -> Ok (Finished (Spindle_http.Event_stream.last_id r))
             | Ok (`Data s) -> (
                 let rec each = function
                   | [] -> next ()
                   | e :: rest -> (
                       match on_event e with
                       | `Continue -> each rest
                       | `Stop ->
                           Ok (Stopped (Spindle_http.Event_stream.last_id r)))
                 in
                 match Spindle_http.Event_stream.feed r s with
                 | Ok events -> each events
                 | Error m -> Error (`Too_large m))
           in
           next ()))

(* ------------------------------------------------------------------ *)
(* A WebSocket *)

type websocket_error =
  [ `Unsent of reason * string
  | `Not_upgraded of string response
  | Websocket.error ]

let websocket_error_to_string : [< websocket_error ] -> string = function
  | `Unsent (_, m) -> m
  | `Not_upgraded r ->
      Printf.sprintf "answered %d, which opens no socket"
        (Status.to_int r.status)
  | #Websocket.error as e -> Websocket.error_to_string e

(* A caller's own beside one of these would be a second answer. *)
let handshake_fields =
  [
    "upgrade";
    "connection";
    "sec-websocket-key";
    "sec-websocket-version";
    "sec-websocket-protocol";
    "sec-websocket-extensions";
  ]

(* Its scheme alone is another: the rest goes as the URL wrote it. *)
let http_url_of_ws url =
  let over scheme =
    match String.index_opt url ':' with
    | Some i -> scheme ^ String.sub url i (String.length url - i)
    | None -> url
  in
  match Uri.scheme (Uri.of_string url) with
  | Some "ws" -> over "http"
  | Some "wss" -> over "https"
  | Some "ws+unix" -> over "http+unix"
  | Some s ->
      cannot_send `Address "a scheme a WebSocket is not opened over: %s" s
  | None -> cannot_send `Address "a URL with no scheme"

(* RFC 6455 §4.1: a 101 that names websocket, answers this key, and speaks
   the protocol asked for, or none where none was. *)
let check_upgrade ~key protocol (head : Head.Response.t) =
  let fields = head.headers in
  let chosen = Field.find fields "sec-websocket-protocol" in
  if not (Field.has_element fields "upgrade" "websocket") then
    Error "a 101 that does not name websocket"
  else if not (Field.has_element fields "connection" "upgrade") then
    Error "a 101 without Connection: upgrade"
  else if
    not
      (Option.equal String.equal
         (Field.find fields "sec-websocket-accept")
         (Some (Spindle_http.Private.Websocket.accept_key key)))
  then Error "a 101 whose Sec-WebSocket-Accept is not for this key"
  else if Option.is_some (Field.find fields "sec-websocket-extensions") then
    Error "an extension this client never offered"
  else if
    not (Option.equal String.equal chosen (Websocket.subprotocol protocol))
  then Error "a 101 speaking another protocol than the one asked for"
  else Ok ()

(* Read whole, so the refusal's sentence reaches the caller; a body that
   cannot be read leaves the status to speak alone. *)
let refusal_body t c (head : Head.Response.t) =
  match Framing.of_response ~request_meth:`GET head with
  | Error _ -> ""
  | Ok framing -> (
      let reader = Framing.reader framing c.reader ~max_trailer:max_head in
      (match Framing.read reader ~max:t.max_body ~reserve:(fun _ -> true) with
      | Ok body -> body
      | Error _ -> ""
      | exception (Eio.Cancel.Cancelled _ as ex) -> raise ex
      | exception _ -> "")
      [@litany.allow
        "suspicious-catch-all-handler: the refusal stands whatever ended its \
         body, and cancellation is raised again above"])

(* A socket's own writer rather than [Buf_write.with_flow], which waits for
   everything written to go: to a server that stopped reading, a wait with
   no end. What is left once [f] returns has [send_timeout] for the server
   to take anything, again after every byte it takes, and is then dropped
   with the connection. A write the socket refuses aborts the buffer, so the
   send waiting on it answers rather than raising. *)
let with_socket_writer t ~send_timeout c f =
  Eio.Switch.run @@ fun sw ->
  let writer = Eio.Buf_write.create ~sw 4096 in
  let taken = ref 0 in
  let copied, all_copied = Eio.Promise.create () in
  Eio.Fiber.fork_daemon ~sw (fun () ->
      let rec copy () =
        match Eio.Buf_write.await_batch writer with
        | iovecs -> (
            match Eio.Flow.single_write c.flow iovecs with
            | n ->
                taken := !taken + n;
                Eio.Buf_write.shift writer n;
                copy ()
            | exception Eio.Io _ -> Eio.Buf_write.abort writer)
        | exception End_of_file -> ()
      in
      copy ();
      Eio.Promise.resolve all_copied ();
      `Stop_daemon);
  let v = f writer in
  Eio.Buf_write.close writer;
  let rec drain () =
    let before = !taken in
    match
      Eio.Time.Timeout.run (Eio.Time.Timeout.v t.clock send_timeout) (fun () ->
          Ok (Eio.Promise.await copied))
    with
    | Ok () -> ()
    | Error `Timeout -> if !taken > before then drain ()
  in
  drain ();
  v

let open_websocket t ?timeout ?(headers = []) ?keep_alive ?max_message protocol
    url f =
  let deadline = Option.value timeout ~default:t.timeout in
  let key = Base64.encode_string (Mirage_crypto_rng.generate 16) in
  Eio.Switch.run @@ fun sw ->
  let opened =
    match
      Eio.Time.Timeout.run (Eio.Time.Timeout.v t.clock deadline) (fun () ->
          check_fields ~also:handshake_fields headers;
          let target = target_of (http_url_of_ws url) in
          let c =
            connect ~sw ~held:(ref ignore) ~connect_timeout:t.connect_timeout t
              target
          in
          let handshake =
            [
              ("Upgrade", "websocket");
              ("Connection", "Upgrade");
              ("Sec-WebSocket-Key", key);
              ("Sec-WebSocket-Version", "13");
            ]
            @
            match Websocket.subprotocol protocol with
            | Some n -> [ ("Sec-WebSocket-Protocol", n) ]
            | None -> []
          in
          match
            send_request t c `GET target ~headers:(headers @ handshake)
              ~body:None;
            read_final_head ~switching:true c ~first:true
          with
          | head when Status.to_int head.status <> 101 ->
              Fun.protect
                ~finally:(fun () -> close_connection c)
                (fun () -> Ok (`Refused (head, refusal_body t c head)))
          | head -> Ok (`Switching (c, head))
          | exception ex ->
              let bt = Printexc.get_raw_backtrace () in
              close_connection c;
              Printexc.raise_with_backtrace ex bt)
    with
    | Ok opened -> Ok opened
    | Error `Timeout -> Error (timed_out deadline)
    | exception (Eio.Cancel.Cancelled _ as ex) -> raise ex
    | exception ex -> (
        match error_of_exn ex with Some e -> Error e | None -> raise ex)
  in
  match opened with
  | Error _ as e -> e
  | Ok (`Refused (head, body)) ->
      Error
        (`Not_upgraded
           {
             url;
             status = head.status;
             headers = lower_cased head.headers;
             body;
           })
  | Ok (`Switching (c, head)) -> (
      match check_upgrade ~key protocol head with
      | Error m ->
          close_connection c;
          Error (`Lost (`Unreadable, m))
      | Ok () ->
          let ended =
            with_socket_writer t ~send_timeout:deadline c (fun writer ->
                Spindle_http.Private.Websocket.run_client ?keep_alive
                  ?max_message
                  ~mask:(fun () -> Mirage_crypto_rng.generate 4)
                  protocol
                  {
                    Spindle_http.Connection.reader = c.reader;
                    writer;
                    clock = t.clock;
                    send_timeout = deadline;
                    stopping = fst (Eio.Promise.create ());
                  }
                  f)
          in
          close_connection c;
          ended)

(* One line when it ends: a warning when it never opened or did not end
   cleanly, and an error, with what was raised, when its handler raised.
   Never the query, which may carry a credential. *)
let websocket t ?timeout ?headers ?keep_alive ?max_message protocol url f =
  let started = Eio.Time.Mono.now t.clock in
  let uri = Uri.of_string url in
  let host = Option.value (Uri.host uri) ~default:"?" in
  let log_end level ?(raised = []) how =
    L.msg level (fun m ->
        m "socket to %s%s ended: %s" host (Uri.path uri) how
          ~tags:
            (Spindle_http.Log.tags
               ([
                  ("server.address", `String host);
                  ("url.path", `String (Uri.path uri));
                  ( "duration",
                    `Int
                      (Int64.to_int
                         (Mtime.Span.to_uint64_ns
                            (Mtime.span started (Eio.Time.Mono.now t.clock))))
                  );
                  ("spindle.websocket.ended", `String how);
                ]
               @ raised)))
  in
  match
    open_websocket t ?timeout ?headers ?keep_alive ?max_message protocol url f
  with
  | Ok v ->
      log_end Logs.Info "closed";
      Ok v
  | Error e ->
      let level =
        match e with
        | `Socket (`Closed { Websocket.code = Normal | Going_away; _ }) ->
            Logs.Info
        | _ -> Logs.Warning
      in
      log_end level
        (match e with
        | #websocket_error as e -> websocket_error_to_string e
        | _ -> "its handler ended with a failure of its own");
      Error e
  | exception (Eio.Cancel.Cancelled _ as ex) -> raise ex
  | exception ex ->
      let bt = Printexc.get_raw_backtrace () in
      log_end Logs.Error
        ~raised:(Spindle_http.Log.raised ex bt)
        "its handler raised";
      Printexc.raise_with_backtrace ex bt

(* ------------------------------------------------------------------ *)
(* Spans, sent to a collector *)

module Otlp = struct
  module V = Wiretype.Value

  let batch_size = 512
  let queue_limit = 2048
  let send_interval = Mtime.Span.(5 * s)

  (* Filled from every domain, so behind a lock held only for a push or a
     take. [full] wakes the sender when a batch is waiting. *)
  type queue = {
    lock : Mutex.t;
    mutable spans : Trace.span list;  (** newest first *)
    mutable length : int;
    mutable dropped : int;
    full : Eio.Condition.t;
  }

  let push q span =
    let wake =
      Mutex.protect q.lock (fun () ->
          if q.length >= queue_limit then (
            q.dropped <- q.dropped + 1;
            false)
          else (
            q.spans <- span :: q.spans;
            q.length <- q.length + 1;
            q.length >= batch_size))
    in
    if wake then Eio.Condition.broadcast q.full

  let rec split_at n = function
    | x :: rest when n > 0 ->
        let first, later = split_at (n - 1) rest in
        (x :: first, later)
    | later -> ([], later)

  (* The oldest batch, and how many were dropped since the last take. *)
  let take_batch q =
    Mutex.protect q.lock (fun () ->
        let first, later = split_at batch_size (List.rev q.spans) in
        q.spans <- List.rev later;
        q.length <- List.length later;
        let dropped = q.dropped in
        q.dropped <- 0;
        (first, dropped))

  (* OTLP's JSON encoding: ids in hex, an instant and an integer as a
     decimal string, a kind and a status code as the protocol's numbers. *)
  let attribute_value : Trace.value -> V.t = function
    | `String s -> V.Object [ ("stringValue", V.String s) ]
    | `Int n -> V.Object [ ("intValue", V.String (string_of_int n)) ]
    | `Float f when Float.is_finite f ->
        V.Object [ ("doubleValue", V.Number f) ]
    | `Float f -> V.Object [ ("stringValue", V.String (Float.to_string f)) ]
    | `Bool b -> V.Object [ ("boolValue", V.Bool b) ]

  let attribute (k, v) =
    V.Object [ ("key", V.String k); ("value", attribute_value v) ]

  (* Nanoseconds since 1970, which 64 bits hold to the year 2262. *)
  let unix_nano t =
    let d, ps = Ptime.Span.to_d_ps (Ptime.to_span t) in
    Int64.to_string
      (Int64.add
         (Int64.mul (Int64.of_int d) 86_400_000_000_000L)
         (Int64.div ps 1_000L))

  let span (s : Trace.span) =
    V.Object
      ([ ("traceId", V.String s.trace_id); ("spanId", V.String s.span_id) ]
      @ (match s.parent_id with
        | Some p -> [ ("parentSpanId", V.String p) ]
        | None -> [])
      @ [
          ("name", V.String s.name);
          ( "kind",
            V.Number
              (match s.kind with
              | Trace.Internal -> 1.
              | Trace.Server -> 2.
              | Trace.Client -> 3.) );
          ("startTimeUnixNano", V.String (unix_nano s.start));
          ( "endTimeUnixNano",
            V.String (unix_nano (Spindle_http.Instant.add s.start s.duration))
          );
          ("attributes", V.Array (List.map attribute s.attributes));
          ( "status",
            V.Object
              (match s.status with
              | Trace.Unset -> []
              | Trace.Error how ->
                  [ ("code", V.Number 2.); ("message", V.String how) ]) );
        ])

  let document ~service spans =
    V.to_string
      (V.Object
         [
           ( "resourceSpans",
             V.Array
               [
                 V.Object
                   [
                     ( "resource",
                       V.Object
                         [
                           ( "attributes",
                             V.Array
                               [ attribute ("service.name", `String service) ]
                           );
                         ] );
                     ( "scopeSpans",
                       V.Array
                         [
                           V.Object
                             [
                               ( "scope",
                                 V.Object [ ("name", V.String "spindle") ] );
                               ("spans", V.Array (List.map span spans));
                             ];
                         ] );
                   ];
               ] );
         ])

  (* A batch per post. One the collector refuses is dropped and logged: a
     collector that is down would otherwise fill the queue. *)
  let rec send_waiting client q ~url ~headers ~service =
    match take_batch q with
    | [], 0 -> ()
    | spans, dropped ->
        if dropped > 0 then
          L.warn (fun m ->
              m "dropped %d spans: more ended than the collector was sent"
                dropped);
        (match spans with
        | [] -> ()
        | _ :: _ -> (
            match
              call client ~redirects:0
                ~headers:(("Content-Type", "application/json") :: headers)
                ~body:(document ~service spans) `POST url
            with
            | Ok r when Status.to_int r.status / 100 = 2 -> ()
            | Ok r ->
                L.warn (fun m ->
                    m "the collector refused %d spans: %d" (List.length spans)
                      (Status.to_int r.status))
            | Error e ->
                L.warn (fun m ->
                    m "could not send %d spans to the collector: %s"
                      (List.length spans) (error_to_string e))));
        if List.length spans = batch_size then
          send_waiting client q ~url ~headers ~service

  let run (type a) ?ratio ?(headers = []) ~now ~endpoint ~service client
      (f : Trace.exporter -> a) : a =
    let url =
      (if String.ends_with ~suffix:"/" endpoint then
         String.sub endpoint 0 (String.length endpoint - 1)
       else endpoint)
      ^ "/v1/traces"
    in
    let q =
      {
        lock = Mutex.create ();
        spans = [];
        length = 0;
        dropped = 0;
        full = Eio.Condition.create ();
      }
    in
    let exporter =
      Trace.exporter ?ratio ~now ~mono_clock:client.clock (push q)
    in
    (* One sender, so nothing is cancelled mid-post. Forked outside any
       request, so its own calls are in no trace and record no spans. *)
    let answer, answered = Eio.Promise.create () in
    let rec sender () =
      let finished =
        Eio.Fiber.any
          [
            (fun () ->
              Eio.Time.Mono.sleep_span client.clock send_interval;
              false);
            (fun () ->
              (* Asked again after each wake, and registered before it is
                 asked, so a batch that filled while a post was out, or on
                 another domain, is never missed. *)
              Eio.Condition.loop_no_mutex q.full (fun () ->
                  if Mutex.protect q.lock (fun () -> q.length >= batch_size)
                  then Some ()
                  else None);
              false);
            (fun () ->
              ignore (Eio.Promise.await answer : a);
              true);
          ]
      in
      send_waiting client q ~url ~headers ~service;
      if not finished then sender ()
    in
    Eio.Fiber.both (fun () -> Eio.Promise.resolve answered (f exporter)) sender;
    Eio.Promise.await answer
end

module Oauth = struct
  module Jwk = Spindle_http.Jwk
  module Value = Wiretype.Value
  module Urlencoded = Spindle_http.Urlencoded

  type keys = kid:string option -> Jwk.t list

  (* RFC 8414 §3.1 and OpenID Connect Discovery §4, in the order MCP's
     authorization tries them: the well-known names before the issuer's
     path, its terminating slash removed, then OpenID Connect's after it. *)
  let metadata_urls issuer =
    let u = Uri.of_string issuer in
    let path =
      let p = Uri.path u in
      if String.ends_with ~suffix:"/" p then String.sub p 0 (String.length p - 1)
      else p
    in
    let at p = Uri.to_string (Uri.with_path u p) in
    if String.equal path "" then
      [
        at "/.well-known/oauth-authorization-server";
        at "/.well-known/openid-configuration";
      ]
    else
      [
        at ("/.well-known/oauth-authorization-server" ^ path);
        at ("/.well-known/openid-configuration" ^ path);
        at (path ^ "/.well-known/openid-configuration");
      ]

  let ( let* ) = Result.bind

  let fetch client url =
    match call client ~redirects:0 `GET url with
    | Ok { status = `OK; body; _ } -> Ok body
    | Ok { status; _ } ->
        Error
          (Printf.sprintf "%s answered %d" url
             (Spindle_http.Status.to_int status))
    | Error e -> Error (error_to_string e)

  let member name = function
    | Value.Object members -> List.assoc_opt name members
    | _ -> None

  let string_member name v =
    match member name v with Some (Value.String s) -> Some s | _ -> None

  (* An authorization server's metadata, the first found where MCP looks for
     it, and used only where it names that issuer (RFC 8414 §3.3). *)
  let server_metadata client ~issuer =
    let rec first = function
      | [] -> Error "no metadata was found at any well-known URL"
      | url :: rest -> (
          match fetch client url with
          | Error _ -> first rest
          | Ok body -> (
              match Wiretype.Json.decode Value.shape body with
              | Error _ -> Error (url ^ " is no JSON")
              | Ok m -> (
                  match string_member "issuer" m with
                  | Some i when String.equal i issuer -> Ok m
                  | Some _ -> Error (url ^ " names another issuer")
                  | None -> Error (url ^ " names no issuer"))))
    in
    first (metadata_urls issuer)

  let jwks_uri client ~issuer =
    let* m = server_metadata client ~issuer in
    Option.to_result
      (string_member "jwks_uri" m)
      ~none:(issuer ^ "'s metadata names no jwks_uri")

  (* A token naming a key nobody has costs one fetch this often, however many
     arrive. *)
  let refetch_after = Mtime.Span.(1 * min)

  type kept = {
    mutable jwks_uri : string option;
    mutable keys : Jwk.t list;
    mutable fetched : Mtime.t option;
  }

  let keys client ~issuer =
    let lock = Eio.Mutex.create () in
    let kept = { jwks_uri = None; keys = []; fetched = None } in
    let refresh () =
      let now = Eio.Time.Mono.now client.clock in
      let fetched =
        let* uri =
          match kept.jwks_uri with
          | Some u -> Ok u
          | None ->
              let* u = jwks_uri client ~issuer in
              kept.jwks_uri <- Some u;
              Ok u
        in
        let* body = fetch client uri in
        Jwk.set_of_string body
      in
      kept.fetched <- Some now;
      match fetched with
      | Ok keys -> kept.keys <- keys
      | Error why ->
          L.warn (fun m -> m "the keys of %s were not fetched: %s" issuer why)
    in
    fun ~kid ->
      Eio.Mutex.use_rw ~protect:true lock (fun () ->
          let named k =
            match kid with
            | None -> true
            | Some id -> Option.equal String.equal (Jwk.kid k) (Some id)
          in
          let due =
            match kept.fetched with
            | None -> true
            | Some at ->
                Mtime.Span.compare
                  (Mtime.span at (Eio.Time.Mono.now client.clock))
                  refetch_after
                >= 0
          in
          if (not (List.exists named kept.keys)) && due then refresh ();
          List.filter named kept.keys)

  type registration = {
    issuer : string;
    client_id : string;
    secret : string option;
  }

  type tokens = {
    issuer : string;
    access : string;
    refresh : string option;
    expires : Ptime.t option;
    scopes : string list;
  }

  type store = {
    find : resource:string -> tokens option;
    keep : resource:string -> tokens -> unit;
  }

  let in_memory () =
    let kept = Atomic.make [] in
    {
      find = (fun ~resource -> List.assoc_opt resource (Atomic.get kept));
      keep =
        (fun ~resource tokens ->
          let rec put () =
            let old = Atomic.get kept in
            if
              not
                (Atomic.compare_and_set kept old
                   ((resource, tokens) :: List.remove_assoc resource old))
            then put ()
          in
          put ());
    }

  type oauth = {
    client : t;
    registered : registration list;
    metadata_document : string option;
    store : store;
    wait : Mtime.Span.t;
    now : unit -> Ptime.t;
    authorize : string -> unit;
  }

  (* The client's own, before this module's names them over. *)
  type calling = error

  let calling_to_string = error_to_string

  type nonrec error = [ error | `Oauth of string ]

  let error_to_string = function
    | #calling as e -> calling_to_string e
    | `Oauth why -> "signing in failed: " ^ why

  let is_https url =
    let u = Uri.of_string url in
    match (Uri.scheme u, Uri.host u) with
    | Some "https", Some h -> not (String.equal h "")
    | _ -> false

  (* A person given this long to sign in has walked away. *)
  let default_wait = Mtime.Span.(5 * min)

  let create ?(registered = []) ?metadata_document ?(store = in_memory ())
      ?(wait = default_wait) ~now ~authorize client =
    (match metadata_document with
    | Some url
      when not
             (is_https url
             && not (String.equal (Uri.path (Uri.of_string url)) "")) ->
        invalid_arg
          (Printf.sprintf
             "Spindle_client.Oauth.create: %S is no https URL with a path" url)
    | _ -> ());
    { client; registered; metadata_document; store; wait; now; authorize }

  let oauth_error why = Error (`Oauth why)
  let lift r = Result.map_error (fun why -> `Oauth why) r

  (* RFC 9728 §3.1, in the order MCP has a client try them: the resource's
     path after the well-known name, then the root. *)
  let resource_urls resource =
    let u = Uri.of_string resource in
    let at p = Uri.to_string (Uri.with_query (Uri.with_path u p) []) in
    let root = at "/.well-known/oauth-protected-resource" in
    let origin = Uri.to_string (Uri.with_query (Uri.with_path u "") []) in
    match Uri.path u with
    | "" | "/" -> [ (root, origin) ]
    | path ->
        let path =
          if String.ends_with ~suffix:"/" path then
            String.sub path 0 (String.length path - 1)
          else path
        in
        [
          (at ("/.well-known/oauth-protected-resource" ^ path), resource);
          (root, origin);
        ]

  (* The resource's metadata, used only where it names the resource it was
     found for (RFC 9728 §3.3): the URL a request went to where a challenge
     named it, else the identifier the well-known name was put in. *)
  let resource_metadata o ~resource ?metadata () =
    let candidates =
      match metadata with
      | Some url -> [ (url, resource) ]
      | None -> resource_urls resource
    in
    let rec first = function
      | [] -> oauth_error ("no metadata was found for " ^ resource)
      | (url, expected) :: rest -> (
          if not (is_https url) then oauth_error (url ^ " is no https URL")
          else
            match fetch o.client url with
            | Error _ -> first rest
            | Ok body -> (
                match Wiretype.Json.decode Value.shape body with
                | Error _ -> oauth_error (url ^ " is no JSON")
                | Ok m -> (
                    match string_member "resource" m with
                    | Some r when String.equal r expected -> Ok m
                    | Some _ -> oauth_error (url ^ " names another resource")
                    | None -> oauth_error (url ^ " names no resource"))))
    in
    first candidates

  let strings name m =
    match member name m with
    | Some (Value.Array l) ->
        List.filter_map (function Value.String s -> Some s | _ -> None) l
    | _ -> []

  let random_url_safe n =
    Base64.encode_string ~pad:false ~alphabet:Base64.uri_safe_alphabet
      (Mirage_crypto_rng.generate n)

  (* 32 random octets: RFC 7636 §4.1's 43 characters, and as long a state. *)
  let entropy = 32

  let form_encoded s =
    let pair = Urlencoded.to_string [ ("x", s) ] in
    String.sub pair 2 (String.length pair - 2)

  (* Who this client is to that server, in MCP's order: an id registered with
     it, then a metadata document where it reads them. *)
  let identity o ~issuer m =
    match
      List.find_opt
        (fun (r : registration) -> String.equal r.issuer issuer)
        o.registered
    with
    | Some r -> Ok (r.client_id, r.secret)
    | None -> (
        match
          (o.metadata_document, member "client_id_metadata_document_supported" m)
        with
        | Some url, Some (Value.Bool true) -> Ok (url, None)
        | _ ->
            oauth_error
              (issuer
             ^ " has no id registered for this client, and reads no metadata \
                document"))

  let token_request o ~endpoint ~client_id ~secret form =
    let form =
      form
      @ match secret with None -> [ ("client_id", client_id) ] | Some _ -> []
    in
    let headers =
      [
        ("content-type", "application/x-www-form-urlencoded");
        ("accept", "application/json");
      ]
      @
      match secret with
      | Some secret ->
          (* RFC 6749 §2.3.1: each form-encoded, then joined. *)
          [
            ( "authorization",
              "Basic "
              ^ Base64.encode_string
                  (form_encoded client_id ^ ":" ^ form_encoded secret) );
          ]
      | None -> []
    in
    match
      call o.client ~redirects:0 ~headers
        ~body:(Urlencoded.to_string form)
        `POST endpoint
    with
    | Error e -> Error e
    | Ok answer -> (
        match Wiretype.Json.decode Value.shape answer.body with
        | Error _ -> oauth_error "the token endpoint answered no JSON"
        | Ok v -> (
            match (answer.status, string_member "access_token" v) with
            | `OK, Some access -> (
                match string_member "token_type" v with
                | Some t when String.equal (String.lowercase_ascii t) "bearer"
                  ->
                    Ok (access, v)
                | _ -> oauth_error "the token endpoint issued no bearer token")
            | _ ->
                oauth_error
                  ("the token endpoint refused: "
                  ^ Option.value (string_member "error" v) ~default:"no reason"
                  )))

  let tokens_of o ~issuer ~requested ~previous (access, v) =
    let now = o.now () in
    {
      issuer;
      access;
      refresh =
        (match string_member "refresh_token" v with
        | Some r -> Some r
        | None -> previous);
      expires =
        (let seconds =
           match member "expires_in" v with
           | Some (Value.Int s) -> Some (Int64.to_float s)
           | Some (Value.Number s) -> Some s
           | _ -> None
         in
         match seconds with
         | Some s when s > 0. ->
             Some
               (Spindle_http.Instant.add now
                  (Mtime.Span.of_uint64_ns (Int64.of_float (s *. 1e9))))
         | _ -> None);
      scopes =
        (match string_member "scope" v with
        | Some s ->
            List.filter
              (fun x -> not (String.equal x ""))
              (String.split_on_char ' ' s)
        | None -> requested);
    }

  (* RFC 9207 §2.4, as MCP has it: a present iss is compared; an absent one
     is refused only where the server says it sends one. *)
  let issued_here ~issuer m params =
    match
      ( List.assoc_opt "iss" params,
        member "authorization_response_iss_parameter_supported" m )
    with
    | Some iss, _ when not (String.equal iss issuer) ->
        oauth_error "the answer names another issuer"
    | None, Some (Value.Bool true) -> oauth_error "the answer names no issuer"
    | _ -> Ok ()

  (* RFC 8252 §7.3: the browser is sent back to the loopback address, on a
     port the system gives, and the first answer there is the one. *)
  let callback o ~f =
    Eio.Switch.run @@ fun sw ->
    let socket =
      Eio.Net.listen o.client.net ~sw ~backlog:4 ~reuse_addr:true
        (`Tcp (Eio.Net.Ipaddr.V4.loopback, 0))
    in
    let port =
      match Eio.Net.listening_addr socket with `Tcp (_, p) -> p | `Unix _ -> 0
    in
    let answered, answer = Eio.Promise.create () in
    let module Head = Spindle_http.Private.Head in
    let module Write = Spindle_http.Private.Write in
    Eio.Fiber.fork_daemon ~sw (fun () ->
        let rec accept () =
          if Eio.Promise.is_resolved answered then `Stop_daemon
          else (
            Eio.Switch.run (fun sw ->
                let flow, _ = Eio.Net.accept ~sw socket in
                let ic = Eio.Buf_read.of_flow flow ~max_size:65_536 in
                match Head.Request.read ~max:65_536 ic with
                | Error _ -> ()
                | Ok head ->
                    let u = Uri.of_string head.target in
                    let found = String.equal (Uri.path u) "/callback" in
                    if found && not (Eio.Promise.is_resolved answered) then
                      Eio.Promise.resolve answer
                        (Urlencoded.parse
                           (Option.value (Uri.verbatim_query u) ~default:""));
                    let body =
                      if found then "Signed in. You can close this window."
                      else "Not found."
                    in
                    Eio.Buf_write.with_flow flow (fun oc ->
                        match
                          Write.response_head oc
                            (if found then `OK else `Not_found)
                            [
                              ("content-type", "text/plain; charset=utf-8");
                              ( "content-length",
                                string_of_int (String.length body) );
                              ("connection", "close");
                            ]
                        with
                        | Ok () -> Eio.Buf_write.string oc body
                        | Error _ -> ()));
            accept ())
        in
        accept ());
    f
      ~redirect_uri:(Printf.sprintf "http://127.0.0.1:%d/callback" port)
      ~answered

  let sign_in o ~resource ?metadata ?scopes () =
    let* r = resource_metadata o ~resource ?metadata () in
    let resource =
      Option.value (string_member "resource" r) ~default:resource
    in
    let* issuer =
      match strings "authorization_servers" r with
      | [] -> oauth_error "the resource names no authorization server"
      | first :: _ as servers -> (
          match
            List.find_opt
              (fun s ->
                List.exists
                  (fun (g : registration) -> String.equal g.issuer s)
                  o.registered)
              servers
          with
          | Some s -> Ok s
          | None -> Ok first)
    in
    let* () =
      if is_https issuer then Ok ()
      else oauth_error (issuer ^ " is no https URL")
    in
    let* m = lift (server_metadata o.client ~issuer) in
    let* client_id, secret = identity o ~issuer m in
    let* authorization_endpoint =
      Option.to_result
        (string_member "authorization_endpoint" m)
        ~none:(`Oauth "the server names no authorization endpoint")
    in
    let* token_endpoint =
      Option.to_result
        (string_member "token_endpoint" m)
        ~none:(`Oauth "the server names no token endpoint")
    in
    (* RFC 7636 and MCP: a server that names no S256 is not signed in
       with, since its codes could be redeemed by whoever saw them. *)
    let* () =
      if
        List.exists (String.equal "S256")
          (strings "code_challenge_methods_supported" m)
      then Ok ()
      else oauth_error "the server names no S256 PKCE"
    in
    let scopes =
      match scopes with
      | None -> strings "scopes_supported" r
      | Some asked ->
          let kept =
            match o.store.find ~resource with
            | Some (t : tokens) -> t.scopes
            | None -> []
          in
          kept
          @ List.filter (fun s -> not (List.exists (String.equal s) kept)) asked
    in
    let verifier = random_url_safe entropy
    and state = random_url_safe entropy in
    let challenge =
      Base64.encode_string ~pad:false ~alphabet:Base64.uri_safe_alphabet
        (Digestif.SHA256.to_raw_string (Digestif.SHA256.digest_string verifier))
    in
    callback o ~f:(fun ~redirect_uri ~answered ->
        let query =
          Urlencoded.to_string
            ([
               ("response_type", "code");
               ("client_id", client_id);
               ("redirect_uri", redirect_uri);
               ("code_challenge", challenge);
               ("code_challenge_method", "S256");
               ("state", state);
               ("resource", resource);
             ]
            @
            match scopes with
            | [] -> []
            | s -> [ ("scope", String.concat " " s) ])
        in
        let joined =
          match Uri.verbatim_query (Uri.of_string authorization_endpoint) with
          | Some _ -> authorization_endpoint ^ "&" ^ query
          | None -> authorization_endpoint ^ "?" ^ query
        in
        o.authorize joined;
        let* params =
          match
            Eio.Time.Timeout.run (Eio.Time.Timeout.v o.client.clock o.wait)
              (fun () -> Ok (Eio.Promise.await answered))
          with
          | Ok p -> Ok p
          | Error `Timeout -> oauth_error "nobody signed in in time"
        in
        (* RFC 9207 §2.4 before anything of the answer is believed, its error
           among them. *)
        let* () = issued_here ~issuer m params in
        let* () =
          match List.assoc_opt "state" params with
          | Some s when String.equal s state -> Ok ()
          | _ -> oauth_error "the answer is not this sign-in's"
        in
        let* code =
          match
            (List.assoc_opt "code" params, List.assoc_opt "error" params)
          with
          | Some c, _ -> Ok c
          | None, Some e -> oauth_error ("the server refused: " ^ e)
          | None, None -> oauth_error "the answer has no code"
        in
        let* issued =
          token_request o ~endpoint:token_endpoint ~client_id ~secret
            [
              ("grant_type", "authorization_code");
              ("code", code);
              ("redirect_uri", redirect_uri);
              ("code_verifier", verifier);
              ("resource", resource);
            ]
        in
        let tokens =
          tokens_of o ~issuer ~requested:scopes ~previous:None issued
        in
        o.store.keep ~resource tokens;
        Ok tokens)

  (* A token this close to its end is refreshed before it is sent. *)
  let refresh_within = Mtime.Span.(1 * min)

  let access o ~resource =
    match o.store.find ~resource with
    | None -> Ok None
    | Some (tokens : tokens) -> (
        let expiring =
          match tokens.expires with
          | None -> false
          | Some e ->
              Mtime.Span.compare
                (Spindle_http.Instant.until ~now:(o.now ()) e)
                refresh_within
              <= 0
        in
        match (expiring, tokens.refresh) with
        | false, _ -> Ok (Some tokens.access)
        | true, None -> Ok None
        | true, Some refresh -> (
            let refreshed =
              let* m = lift (server_metadata o.client ~issuer:tokens.issuer) in
              let* client_id, secret = identity o ~issuer:tokens.issuer m in
              let* token_endpoint =
                Option.to_result
                  (string_member "token_endpoint" m)
                  ~none:(`Oauth "the server names no token endpoint")
              in
              token_request o ~endpoint:token_endpoint ~client_id ~secret
                [
                  ("grant_type", "refresh_token");
                  ("refresh_token", refresh);
                  ("resource", resource);
                ]
            in
            match refreshed with
            | Ok issued ->
                let t =
                  tokens_of o ~issuer:tokens.issuer ~requested:tokens.scopes
                    ~previous:tokens.refresh issued
                in
                o.store.keep ~resource t;
                Ok (Some t.access)
            (* One that cannot be refreshed is signed in for again. *)
            | Error _ -> Ok None))
end
