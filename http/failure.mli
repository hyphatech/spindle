(** Why a connection failed, in the words every library of Hypha Stack uses.

    Its documents, a page for each part:
    [$(opam var spindle-http:doc)/llms.txt]. *)

type reason =
  [ `Address  (** nowhere to call: an address or a URL that names no host *)
  | `Request  (** what was to be sent cannot be written *)
  | `Lookup  (** the host's name has no address *)
  | `Connect  (** no address of it took a connection *)
  | `Certificate  (** its certificate is not trusted, or not for it *)
  | `Tls  (** any other failure of TLS *)
  | `Timeout  (** a limit on the wait passed *)
  | `Closed  (** the connection ended or failed *)
  | `Unreadable  (** what came back is not what the protocol says *)
  | `Too_large  (** what came back is longer than its limit *) ]
(** What went wrong, for a program to match on, beside the words for a log:
    [`Unsent (`Lookup, _)], [`Lost (`Timeout, _)]. rowtype and postgres-eio
    write out the same type, so a call's failure, a statement's and a socket's
    join in one result. *)
