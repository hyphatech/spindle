(** The library's one log source, [spindle-sqlite]: a pool that could not be
    opened, and one with no connection free within its wait.

    Its documents, a page for each part:
    [$(opam var spindle-sqlite:doc)/llms.txt]. *)

val src : Logs.src
