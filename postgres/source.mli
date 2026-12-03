(** The library's one log source, [spindle-postgres]: a pool that could not be
    opened, and one with no connection free within its wait.

    Its documents, a page for each part:
    [$(opam var spindle-postgres:doc)/llms.txt]. *)

val src : Logs.src
