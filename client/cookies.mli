(** Cookies kept between calls, in memory, by RFC 6265 §5. The half an
    application sees is [Spindle_client.Cookies]. *)

type t

val create : now:(unit -> Ptime.t) -> unit -> t
val clear : t -> unit

val receive : t -> host:string -> path:string -> string list -> unit
(** Takes each [Set-Cookie] of the answer to a request for [host] and [path]. *)

val header : t -> https:bool -> host:string -> path:string -> string option
(** The value of the [Cookie] a request sends, where it has one. *)
