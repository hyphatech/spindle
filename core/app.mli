(** An application: routes, what answers everything they do not match, and what
    applies to all of it.

    Its documents, a page for each part: [$(opam var spindle:doc)/llms.txt].

    A request is matched by method and path. A path some route claims under
    another method is [405] with [Allow], which names [OPTIONS] too: a plain
    [OPTIONS] of such a path, where no route declares one, is [204] with that
    [Allow] (RFC 9110 §9.3.7), and [OPTIONS *], which asks of the server, is
    [204] with nothing more. A path no route claims is the application's
    not-found answer, or [404]. A method no route declares and the framework
    does not know -- [PROPFIND], say, in an application that answers none -- is
    [501], before the not-found answer, since nothing here implements it. [HEAD]
    is answered by the [GET] route. A handler or a middleware that raises is
    [500], with the exception in the log -- except cancellation, which is how
    Eio stops work nobody is waiting for, and so is never caught here.

    {b An app is made, then started.} {!make} takes what is written in source --
    the routes and what applies to them -- and is a value a document or a
    command line describes with nothing else existing. {!start} takes what
    exists only once the program runs -- the resources, the keys, the clock, the
    filesystem -- and answers an {!type-instance}, which is what serves: each
    start is an instance of its own, so a server and a test started from one app
    share nothing they hold. *)

type t
(** The routes and what applies to them, before anything is started. *)

(** Whether [/users/kim/] is [/users/kim]. *)
type trailing_slash =
  | Strict  (** a different path, which no route matches *)
  | Redirect  (** a [308] to the path without it *)

val make :
  ?middleware:Middleware.t list ->
  ?refuses:Refusal.Code.t list ->
  ?not_found:(Response.t, Refusal.t) result Dep.t ->
  ?cors:Cors.t ->
  ?compress:Compress.t ->
  ?check_origin:bool ->
  ?trusted_origins:string list ->
  ?trailing_slash:trailing_slash ->
  Route.t list ->
  (t, string) result
(** Refuses, naming the route: two routes of one method that could both answer
    one URL -- the second could never be reached; a code of one name declared
    with two statuses, docs or challenges; a [401] code with no challenge
    ({!Refusal.Code.make}); a code whose status is no failure, outside [4xx] and
    [5xx]; a route declaring a success that is none, outside [2xx]
    ({!Returns.json}, {!Returns.empty}, {!Returns.json_response},
    {!Returns.empty_response}); a literal segment that is empty or holds a
    ["/"]; a path naming one parameter twice; a handler that reads a path
    parameter ({!Spindle.param}) its path does not have; and one whose
    dependencies read one input -- a query parameter, a header, a cookie, a
    form's field -- as different things: two descriptions, or one value and a
    list; and a body's content type that is no [type/subtype], [type/*] or
    [type/*+suffix] ({!Spindle.body_stream}, {!Dep.of_body}), which would refuse
    every body. A literal beats a parameter wherever the routes are listed, and
    a parameter that may decline ({!Path.Next_route}) beats one that may not;
    between two that both may, the one listed first answers. [not_found] answers
    every request no route claims, once the framework has answered its own -- a
    [405], a [501], a trailing-slash redirect -- with whatever status it gives;
    without it the answer is {!Refusal.not_found}. It is a route's inputs with
    no method or path: what it reads it reads as a route does ({!Dep}),
    [Spindle.param] aside, since no path matched -- a session, a cookie, a
    resource, which {!start} checks as it checks a route's -- and the codes its
    dependencies declare are ones it may refuse with. A rest route at the root
    ({!Path.rest}) takes every path no other route names, so behind one it is
    never reached. [middleware] wraps the routes and the not-found answer alike,
    the first listed outermost (see {!Middleware.t}). [refuses] is what they may
    refuse with, held to what a route's are -- one meaning to a name, a
    challenge on a [401] -- and not written into the API's document, since a
    middleware that is a policy for some routes would have them claimed by every
    operation. [trailing_slash] is [Strict] unless the application asks, because
    two spellings of one resource split its links and its caches. A raise -- a
    handler's, a middleware's, [not_found]'s -- is {!Refusal.internal}'s [500]
    and an [error] line with its backtrace. [cors] lets other sites' pages call
    the routes it covers ({!Cors}): absent unless given, since the origin check
    and the browser's own refusal are what keep a site's answers its own.
    [compress] writes answers with gzip where a client takes it ({!Compress}):
    {!Compress.none} unless given, and a route's own policy in its place.

    {b Forgery.} Every request by a method that changes something -- anything
    but [GET], [HEAD] and [OPTIONS] -- that a browser sent from another site is
    {!Refusal.cross_origin}, before any route or the not-found answer sees it. A
    browser says where a request came from: [Sec-Fetch-Site], read as the
    Structured Field token it is, passes it when [same-origin] or [none], and
    otherwise only when its [Origin] is one of [trusted_origins] (each written
    as the browser writes it, [https://example.com]); a browser too old to send
    that is judged by [Origin], which passes when trusted or when it names the
    host the request was sent to ({!Request.host}). [Origin: null] never passes.
    A request with neither header is not from a browser -- curl, an app, another
    server -- and passes, since forgery is an attack a browser is made to carry
    out. [check_origin:false] turns this off, for an application that has other
    protection; [SameSite] cookies are a second layer, not a replacement. A form
    a browser posts is read under this check and nothing else, so an application
    that turns it off has turned off what protects its forms. *)

val routes : t -> Route.info list
(** Every route, in the order listed: what each reads, answers and may refuse
    with, and what it says of itself -- enough to document the application
    without running it. *)

(** {1 Started} *)

type instance
(** An app started: its routes, and what they read that exists only once the
    program runs. *)

val start :
  ?resources:Dep.resource list ->
  ?keys:Key.ring ->
  ?fs:_ Eio.Path.t ->
  t ->
  mono_clock:_ Eio.Time.Mono.t ->
  (instance, string) result
(** An instance of the app, holding its [resources] ({!Dep.val-resource}), the
    [keys] its signed and encrypted cookies are sealed under ({!Cookie.signed}),
    read from a secret where the program starts ({!Key.of_secret}), and the
    [mono_clock] its limits are timed on ({!Rate}), counting from none; and what
    its routes read when the server starts -- the directory of a
    {!Static.directory} or a {!Files.directory} -- read from [fs], in the order
    they were listed, so an app whose routes read none needs no [fs]. Each call
    is an instance of its own: what one holds and counts, another never sees.

    [Error] says in a sentence why it could not start, naming the route: one
    that reads a resource ({!Dep.of_resource}) [resources] does not hold,
    outside a {!Dep.bind}, or a signed or encrypted cookie, or {!Spindle.keys},
    with no [keys]; a directory that cannot be read, or one read with no [fs]; a
    {!Dep.val-resource} given a dependency {!Dep.of_resource} did not make; one
    resource given twice. {!Spindle.serve} calls it before it serves; a program
    that runs {!Server.run} itself calls it and serves what it answers. *)

val app : instance -> t
(** What it was started from. *)

val keys : instance -> Key.ring option
(** The keys it was started with, which its answers' signed and encrypted
    cookies are sealed under: for whatever writes those answers. *)

(** What an answer held that nobody declared. *)
type undeclared =
  | Code of Refusal.Code.t
      (** a refusal's code that is not one of [make]'s [refuses], one the
          matched route declares, nor one of the framework's its document lists
          -- or, where no route matched, one of {!Refusal.Code.framework} *)
  | Status of Spindle_http.Status.t
      (** a success status the matched route does not list, where it lists the
          ones it may answer *)

type answered = {
  route : string option;
      (** the pattern of the route that answered, [/orders/{order_id}]; [None]
          when no route did -- the not-found answer, a [404], a [405], the
          framework's [OPTIONS], a redirect, or a middleware that answered alone
      *)
  undeclared : undeclared option;
      (** what in the answer nobody declared: a bug, which {!Test.call} raises
          on and the server logs *)
  access_log : Logs.level;
      (** the level of its line in the access log: the matched route's
          [access_log] ({!Route.maker}), and [Info] when none matched *)
  gzip : int option;
      (** the level its body is to be written with gzip at, where the app's
          [compress] took it ({!Compress}) *)
}
(** What answering a request taught the framework, beside the response. *)

val handle :
  ?within:
    (Mtime.Span.t option ->
    (unit -> Response.t) ->
    (Response.t, Mtime.Span.t) result) ->
  instance ->
  Request.t ->
  body:Body.source ->
  Response.t * answered
(** Answers a request: the seam that a connection loop -- {!Server}'s, or
    another -- and {!Test.call} drive. [body] reads its body, whole or a part at
    a time, and is asked only by a route that needs it, once its other
    dependencies refused nothing, and only while its handler runs; middleware
    and the not-found answer never see it.

    [within] is how the loop bounds a handler's time: given the route's own
    [handler_timeout] ({!Route.Limits}), [None] where it gave none, it runs the
    handler and answers [Error] with the limit it ran past once it has cancelled
    it, which is answered {!Refusal.timed_out}. A handler runs unbounded unless
    given. *)
