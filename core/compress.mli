(** Answers compressed with gzip, streams included: one policy for the app
    ({!App.make}'s [compress]), {!none} unless given, because it is CPU the
    process pays and the proxy in front often compresses already, and a route's
    own in place of it where the route gives one ({!Route.maker}'s [compress]).

    Its page, with its examples:
    [$(opam var spindle:doc)/pages/guide/compression.md].

    {[
    Spindle.serve env ~compress:Spindle.Compress.default routes
    ]}

    {b What is compressed}: a buffered answer of a listed type and at least
    [min_bytes], or a stream of one whose length is not known, to a client whose
    [Accept-Encoding] takes gzip, where the answer names no [Content-Encoding]
    of its own, says no [Cache-Control: no-transform], is no part of a range,
    under a policy that is not {!none}. A [HEAD] gets the length its [GET]
    would. Every answer of a listed type says [Vary: Accept-Encoding],
    compressed or not, and an entity tag on a compressed one carries the coding
    inside its quotes -- ["v1-gzip"] for ["v1"] -- so the two representations
    are never taken for one.

    {b A precondition sees through the mark}: a route is asked [If-Match] and
    [If-None-Match] with the mark taken off, the tags it set, so it compares
    them as it would uncompressed; [If-None-Match] only where the request takes
    gzip, since otherwise the client holds a representation it would not be
    answered with. A [304] repeats the compressed tag where the client sent it,
    and says [Vary: Accept-Encoding] unless it names a type never compressed; a
    [GET] or [HEAD] whose route answered whole, unasked, is answered [304] where
    the client holds the compressed answer it would be. [If-Range] is read as it
    came: a part is only ever of the uncompressed representation.

    {b A stream is compressed as it goes}: every [send] reaches the client as a
    sync flush, so what it sent can be decoded when it arrives and an event is
    not held back. A file of a known length is not compressed as it is read; its
    precompressed sibling is served instead ({!Static}, {!Files}).

    {b A route that answers a secret beside what a request sent} -- where the
    length of a compressed answer lets an observer guess the secret -- has a
    policy of its own: [Spindle.get ~compress:Compress.none ...]. Its answers do
    not vary by [Accept-Encoding], so they say no [Vary] for it. *)

type t = Compress_repr.t

val make : ?min_bytes:int -> ?level:int -> ?types:string list -> unit -> t
(** [min_bytes] (1024) is the least an answer is worth compressing at; [level]
    (6) is deflate's, 1 to 9; [types] are what is compressed, each
    [type/subtype], [type/*] or [type/*+suffix]: text, JSON, XML, JavaScript,
    SVG and event streams unless given. Raises [Invalid_argument] for a [level]
    outside 1 to 9, a negative [min_bytes] or a type that is none of those
    forms: each is a constant written in source. *)

val default : t
(** [make ()]: what an application that compresses usually wants. *)

val none : t
(** Compresses nothing: an app's policy unless it gives one, and a route's way
    to have its answers never compressed under an app's that compresses. *)
