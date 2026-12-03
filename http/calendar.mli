(** The names an HTTP-date gives a day of the week and a month.

    Its documents, a page for each part:
    [$(opam var spindle-http:doc)/llms.txt]. *)

val weekdays : string array
(** Three-letter names, Sunday first, as [Ptime.weekday_num] numbers them. *)

val months : string array
(** Three-letter names, January first. *)
