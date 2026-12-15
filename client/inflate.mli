(** A compressed body decoded a piece at a time, never holding more of what
    comes out than one piece: a few bytes may inflate to a gigabyte. *)

type coding =
  | Gzip  (** RFC 1952, one member or several *)
  | Deflate  (** RFC 1950's zlib format, as RFC 9110 §8.4.1.2 says *)

type t

val create : coding -> t

type step =
  | Data of string  (** the next piece, at most 64 KiB *)
  | Hungry  (** nothing more until {!feed} *)

val step : t -> (step, string) result
(** What the bytes given so far decode to next; what is wrong with them, in
    words. *)

val feed : t -> string -> unit
(** More of the body, once {!step} answered [Hungry]. *)

val finish : t -> (unit, string) result
(** Once the body has ended and {!step} answered [Hungry]: whether the coding
    ended with it. An empty body is one nothing was coded in. *)
