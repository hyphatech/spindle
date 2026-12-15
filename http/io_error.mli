(** The words for an exception a connection raised: one line for a person, with
    none of Eio's own names.

    Its documents, a page for each part:
    [$(opam var spindle-http:doc)/llms.txt]. *)

val to_string : exn -> string
(** What the system said went wrong, or [Printexc]'s words for an exception that
    is no I/O error. *)
