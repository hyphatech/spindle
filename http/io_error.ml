let of_net : Eio.Net.error -> string = function
  | Connection_failure (Refused _) -> "connection refused"
  | Connection_failure Timeout -> "the connection timed out"
  | Connection_reset _ -> "the connection was reset"
  | Address_lookup_failed e -> Eio.Net.Getaddrinfo_error.to_message e
  | Invalid_option -> "a socket option the system does not have"

let to_string = function
  | Eio.Io (Eio.Net.E e, _) -> of_net e
  | Eio.Io
      ( ( Eio.Exn.X (Eio_unix.Unix_error (code, _, _))
        | Eio.Fs.E
            ( Permission_denied (Eio_unix.Unix_error (code, _, _))
            | Not_found (Eio_unix.Unix_error (code, _, _)) ) ),
        _ )
  | Unix.Unix_error (code, _, _) ->
      Unix.error_message code
  | End_of_file -> "the connection ended"
  | ex -> Printexc.to_string ex
