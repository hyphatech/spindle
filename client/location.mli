(** A URL as the text it was written in, taken apart and resolved without
    decoding any of it: a signed URL is signed as it was written, and a CDN's
    redirects are signed URLs. *)

val request_target : string -> string
(** The path and query a request for this URL names, as the URL wrote them, with
    an empty path as [/] (RFC 9112 §3.2.1) and no fragment. *)

val path : string -> string
(** The path alone, as it was written, an empty one as [/]. *)

val resolve : base:string -> string -> string
(** [resolve ~base reference] is RFC 3986 §5.2's, strictly, of any reference
    against an absolute URL, its scheme in lower case. The base's fragment is
    kept where the reference has none, as RFC 9110 §10.2.2 asks of a redirect.
*)
