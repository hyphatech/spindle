(** A file's media type by its name, and the precompressed siblings a build
    writes beside it, shared by {!Static} and {!Files}.

    Its documents, a page for each part: [$(opam var spindle:doc)/llms.txt]. *)

val content_type : types:(string * string) list -> string -> string
(** The type of a file by its extension, compared without case, [types] before
    the built-in table, and [application/octet-stream] for one neither knows. *)

val extension : string -> string
(** The suffix a coding's sibling file carries, [.br] for [br]; empty for a
    coding with none. *)

val siblings : (string * string) list
(** Each content coding and the suffix its sibling file carries, most preferred
    first. *)

val coding : Request.t -> available:string list -> string option
(** The coding to answer in, of those [available] that have a sibling, as the
    request's [Accept-Encoding] weighs them, {!siblings}' order breaking a tie;
    [None] for the file as it is. *)

val nosniff : string * string
(** [X-Content-Type-Options: nosniff], which every file's answer carries: its
    type is the one {!content_type} names, never one a browser guesses from the
    bytes, which would run an upload that reads as HTML as the site's own. *)
