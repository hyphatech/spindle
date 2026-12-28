---
title: HTTP client
---

`Spindle_client` calls other HTTP and HTTPS servers. It is a package of its
own, so a program that only calls out installs and links no framework:

```sh
opam install spindle-client
```

```lisp
(executable
 (name main)
 (libraries spindle-client eio_main))
```

An application on Spindle has it already: `opam install spindle` installs
it too.

## Making a request

```ocaml
let () =
  Eio_main.run @@ fun env ->
  Spindle_client.run env @@ fun client ->
  match Spindle_client.call client `GET "https://example.com/" with
  | Ok { status; body; _ } ->
      Printf.printf "%d, %d bytes\n"
        (Spindle_http.Status.to_int status)
        (String.length body)
  | Error e -> prerr_endline (Spindle_client.error_to_string e)
```

`Spindle_client.run env f` makes a client for as long as `f` runs and closes
its connections when `f` returns.

`call client meth url` answers `Ok` with the `status` (the same
`Spindle_http.Status.t` variant your routes answer with), the `headers` (names
lower-cased), the whole `body`, and the `url` it came from, the last one where
it was [redirected](#redirects) -- **any other status is an answer**, so a
`` `Not_found `` is `Ok`. Send a body with `~body` and `~headers`:

```ocaml
match
  Spindle_client.call client ~timeout:Mtime.Span.(10 * s)
    ~headers:[ ("content-type", "application/json") ] ~body
    `POST "https://api.example.com/v1/things"
with
| Ok { status = `OK; body; _ } -> decode body
| Ok r ->
    Error
      (Printf.sprintf "upstream answered %d" (Spindle_http.Status.to_int r.status))
| Error e -> Error (Spindle_client.error_to_string e)
```

### When a call fails

An error says what happened to the request, and the words for a log. Where the
connection failed, it has a reason to match on too:

| Error | What it means |
|---|---|
| `` `Unsent (reason, words) `` | the server never saw the request, so sending it again is safe |
| `` `Lost (reason, words) `` | the request may have gone, and no whole answer came: the server may have acted on it |
| `` `Unwritable words `` | a header or a path HTTP cannot carry: nothing was sent |
| `` `Too_large words `` | the answer is longer than `~max_body` |
| `` `Redirect words `` | a redirect the client does not follow, or one too many |

| Reason | |
|---|---|
| `` `Address `` | a URL the client cannot call |
| `` `Lookup `` | the host has no address |
| `` `Connect `` | nothing took the connection |
| `` `Certificate `` | the certificate has expired, is not trusted, or is another host's |
| `` `Tls `` | any other failure of TLS |
| `` `Timeout `` | a limit passed |
| `` `Closed `` | the connection closed |
| `` `Unreadable `` | the answer is not HTTP, or its body does not decode |

So an app has its own words for the ones its user can act on:

```ocaml
let tell_the_user : Spindle_client.error -> string = function
  | `Unsent (`Certificate, _) -> "This site's certificate is not valid."
  | `Unsent ((`Lookup | `Connect), _) -> "The site cannot be reached."
  | `Unsent (`Timeout, _) | `Lost (`Timeout, _) -> "The site took too long."
  | e -> Spindle_client.error_to_string e
```

A statement's failure in rowtype and a WebSocket's are the same `` `Unsent ``
and `` `Lost ``, so one `let*` runs over all of them.

### Redirects

A `301`, `302`, `303`, `307` or `308` is followed, at most ten in a row: a
`303` with a `GET`, a `POST` answered `301` or `302` with a `GET` too, and the
rest with the method and body they had. `~redirects` sets another limit, on the
client or on one call, and with `~redirects:0` the redirect is the answer.

Your `Authorization` and `Cookie` headers go no further than the scheme, host
and port you sent them to. A redirect from `https` to `http` is not followed,
nor one to a Unix socket. The deadline covers them all, and once the first
request went out a failure is `` `Lost ``, since the server may have acted on
it.

### Cookies

None are kept unless a call is given a store:

```ocaml
let cookies = Spindle_client.Cookies.create ~now:Ptime_clock.now () in
let signed_in = Spindle_client.call client ~cookies ~body `POST sign_in_url in
let playlist = Spindle_client.call client ~cookies `GET playlist_url in
...
```

It keeps what servers set and sends it back where RFC 6265 says, at each
redirect too, in memory alone. It knows no list of public suffixes, so a server
at `a.co.uk` can set a cookie for all of `co.uk`: give a host you do not trust
a store of its own.

### Compressed answers

With `~decompress:true` a call asks for gzip or deflate and gives you the body
decoded. `~max_body` bounds what it decodes to. A file that is itself a `.gz`
is left as it is, and so is the answer to a call with a `Range` or an
`Accept-Encoding` of your own.

### A server on a Unix socket

A server on this machine listening on a Unix socket is named in the URL,
its path percent-encoded as the host, as Docker's SDK names one:

```ocaml
Spindle_client.call client `GET "http+unix://%2Frun%2Fuser%2F501%2Fapp.sock/health"
```

Everything else is as over TCP -- deadlines, kept connections (kept for the
socket), streams, and `ws+unix://` for a WebSocket -- and the request names
`localhost` as its host. A socket that cannot be reached is `` `Unsent ``,
naming its path. `Spindle_mcp_client.create` takes such a URL too.

## Using a client inside a server

Make it once, with `Spindle_client.create`, on the application's switch --
never a request's, since the connections it keeps outlive any one request --
and supply it to the routes as a
[resource](/spindle/tutorial/dependencies/#resources), which they read with
`let+ client = upstream`:

```ocaml
let upstream : Spindle_client.t Spindle.Dep.t =
  Spindle.Dep.of_resource "upstream"

let () =
  Eio_main.run @@ fun env ->
  Eio.Switch.run @@ fun sw ->
  let client =
    Spindle_client.create ~sw ~net:(Eio.Stdenv.net env)
      ~mono_clock:(Eio.Stdenv.mono_clock env) ()
  in
  Spindle.serve env ~resources:[ Spindle.Dep.resource upstream client ] routes
```

`create` and `run` take the same options:

| Option | Default | |
|---|---|---|
| `~timeout` | 30 s | each call's deadline, over the whole call; a call can name its own |
| `~connect_timeout` | none | the part of it spent on the lookup, the connection and TLS; a call can name its own |
| `~redirects` | 10 | how many redirects a call follows; a call can name its own |
| `~user_agent` | none | the `User-Agent` of a request that has none |
| `~max_body` | 16 MiB | the longest answer read |
| `~per_host` | 4 | idle connections kept per scheme, host and port, on each domain |
| `~idle_timeout` | 15 s | how long an unused connection is kept |
| `~authenticator` | system trust store | what a server's certificate is checked against |
| `~certificates` | none | the client's own certificate and key, shown to every server that asks for one, a redirect's too |
| `~lookup` | `create`: `~net`'s own; `run`: `system_lookup` | finds a host's addresses |

Each wait is an `Mtime.Span.t`: `~timeout:Mtime.Span.(10 * s)`.

Good to know:

- Connections are reused when the answer was read to its end and neither side
  said `close`. A call never waits for a free connection; it opens its own.
  Limiting how many calls run at once is up to you.
- A host's addresses are raced: one that has not answered within 250 ms is
  joined by the next, IPv6 and IPv4 in turn, and the first to connect is used.
- `create` looks names up through the `~net` you give it, so closing the
  client's switch can wait for a resolver that does not answer.
  `~lookup:Spindle_client.system_lookup`, as `run` does, asks the system in a
  thread nothing waits for: choose it for a program that must quit at once.
- A cancelled call returns at once, and its connection is closed, whatever it
  was waiting for.
- A request is retried only when that is safe: one that could not be written
  on a reused connection, or an idempotent one (`GET`, `HEAD`, `PUT`,
  `DELETE`, `OPTIONS`, `TRACE`) whose reused connection closed before any
  answer. A `POST` that went out is never sent twice; it fails with
  `` `Lost ``, and you decide.
- Each call logs one `debug` line on `spindle-client`, never its headers or
  body.

## Streaming a response

`Spindle_client.stream` hands your function the `status`, `headers` and a
`body` to read piece by piece -- a streamed model answer, or a download too
large to hold:

```ocaml
Spindle_client.stream client `GET url (fun response ->
    let rec copy () =
      match Spindle_client.Body.read response.body with
      | Ok (`Data piece) -> print_string piece; copy ()
      | Ok `End -> Ok ()
      | Error e -> Error e
    in
    copy ())
```

`~timeout` bounds the head, and `~read_timeout` each wait for more of the
body. A read that fails is the body's end: every read after it answers the
same error, so waiting longer means a longer `~read_timeout`, not a second
read. `~total_timeout` bounds the whole stream, which has no limit without it:
once it passes, the next read answers `` `Lost (`Timeout, _) ``. To stop early,
return: the connection is then closed. The other options are a call's, and a
body is decoded and held a piece at a time, however long it is.

## Server-Sent Events

`Spindle_client.events client url f` asks for `text/event-stream` and hands
each event (its `name`, `data`, `id` and `retry_ms`) to `f`, which answers
`` `Continue `` or `` `Stop ``. It answers `Finished` (the server ended it) or
`Stopped`, each with the last event id, or `Answered` with the answer when it
was not an event stream. To reconnect, call it again with
`~last_event_id`.

## WebSockets and tracing

- `Spindle_client.websocket` opens a WebSocket: see
  [WebSockets](/spindle/guide/websockets/#connecting-as-a-client).
- A call made while a request is traced is a span of its trace, and
  `Spindle_client.Otlp` sends spans to a collector: see
  [Tracing](/spindle/tutorial/logging/#tracing).
