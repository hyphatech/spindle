(** What watches the statements of every connection the library makes.

    Its documents, a page for each part:
    [$(opam var spindle-sqlite:doc)/llms.txt]. *)

val observer : Rowtype_sqlite.observer
(** Each statement a {!Spindle.Trace.Client} span of the trace the fiber is in,
    named [sqlite], as OpenTelemetry names a statement it has no summary of,
    with its text as [db.query.text] and never its parameters; outside a kept
    trace, the statement alone. *)
