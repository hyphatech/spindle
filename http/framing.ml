module A = Angstrom

type t = No_body | Fixed of int | Chunked | Until_close

let is_digits s =
  String.length s > 0
  && String.for_all (function '0' .. '9' -> true | _ -> false) s

(* RFC 9112 §6.3 accepts a list of equal lengths, "5, 5", as one length.
   Past eighteen digits it is no length anybody means, and no int. *)
let content_length values =
  match List.concat_map Field.elements values with
  | [] -> Error "an empty Content-Length"
  | first :: rest ->
      if not (is_digits first && String.length first <= 18) then
        Error "a Content-Length that is not a length"
      else if not (List.for_all (String.equal first) rest) then
        Error "Content-Length given twice, differently"
      else Ok (int_of_string first)

let of_content_length values =
  Result.map (function 0 -> No_body | n -> Fixed n) (content_length values)

(* Read as a list, so an empty element is nothing (RFC 9110 §5.6.1).
   Chunked twice is refused: no sender may write it (RFC 9112 §6.1), and two
   readers could unwrap it to different depths. *)
let transfer_codings values =
  let codings =
    List.concat_map Field.elements values |> List.map String.lowercase_ascii
  in
  if List.length (List.filter (String.equal "chunked") codings) > 1 then `Twice
  else
    match List.rev codings with
    | [ "chunked" ] -> `Chunked
    | "chunked" :: _ -> `Under_chunked
    | _ -> `Not_chunked

let of_request (head : Head.Request.t) =
  let bad_request detail = Error (`Bad_request, detail) in
  let all = Field.all head.headers in
  match (all "transfer-encoding", all "content-length") with
  | [], [] -> Ok No_body
  | _ :: _, _ :: _ -> bad_request "both Transfer-Encoding and Content-Length"
  | [], lengths ->
      Result.map_error (fun d -> (`Bad_request, d)) (of_content_length lengths)
  | values, [] -> (
      match transfer_codings values with
      | `Chunked -> Ok Chunked
      | `Under_chunked ->
          Error (`Not_implemented, "a transfer coding under chunked")
      | `Twice -> bad_request "chunked applied more than once"
      | `Not_chunked ->
          bad_request "a Transfer-Encoding that does not end in chunked")

(* RFC 9112 §6.3, in its order: no content whatever the fields say, then a
   tunnel, then the fields. *)
let of_response ~request_meth (head : Head.Response.t) =
  let code = Status.to_int head.status in
  let is_connect = Meth.equal request_meth `CONNECT in
  let all = Field.all head.headers in
  if Meth.equal request_meth `HEAD || code < 200 || code = 204 || code = 304
  then Ok No_body
  else if is_connect && code < 300 then Ok No_body
  else
    match (all "transfer-encoding", all "content-length") with
    | [], [] -> Ok Until_close
    (* A response that can be read two ways. *)
    | _ :: _, _ :: _ -> Error "both Transfer-Encoding and Content-Length"
    | [], lengths -> of_content_length lengths
    | values, [] -> (
        match transfer_codings values with
        | `Chunked -> Ok Chunked
        | `Twice -> Error "chunked applied more than once"
        (* Read to the close, this would be the coding's bytes, which nothing
           here decodes (§7.4). *)
        | `Under_chunked | `Not_chunked ->
            Error "a transfer coding this reader does not decode")

(* Why a body could not be read to its end: the connection went first, or
   what came is no body. *)
type broken = Cut of string | Malformed of string
type state = Size_line | In_chunk of int | Done | Failed of broken

(* [extensions] counts the bytes after ";" on chunk-size lines, which are
   never delivered but count against the body's limit. *)
type reader = {
  framing : t;
  ic : Eio.Buf_read.t;
  max_trailer : int;
  mutable consumed : int;
  mutable extensions : int;
  mutable state : state;
}

let reader framing ic ~max_trailer =
  let state =
    match framing with
    | No_body -> Done
    | Fixed _ | Chunked | Until_close -> Size_line
  in
  { framing; ic; max_trailer; consumed = 0; extensions = 0; state }

let bytes_spent r = r.consumed + r.extensions

(* The largest piece read at once. *)
let piece_bytes = 65_536

exception Broken of broken

let malformed m = raise (Broken (Malformed m))

(* [Failure] is [Buf_read]'s parser refusing a byte it expected; anything
   else the flow raises, a TLS alert say, is the flow failing under the
   body. *)
let read_or_break r f =
  match f r.ic with
  | v -> v
  | exception End_of_file -> raise (Broken (Cut "the body ended early"))
  | exception Eio.Buf_read.Buffer_limit_exceeded ->
      malformed "a chunk-size line longer than the buffer"
  | exception Failure _ -> malformed "a chunk not followed by CRLF"
  | exception (Eio.Cancel.Cancelled _ as ex) -> raise ex
  | exception ex -> raise (Broken (Cut (Io_error.to_string ex)))

(* CRLF only, where RFC 9112 §7.1 gives no leniency -- a chunk-size line, a
   chunk's end, a trailer line: a reader that took a bare LF here would find
   a different body in the same bytes. *)
let read_crlf_line r =
  match
    read_or_break r (fun ic ->
        match Eio.Buf_read.take_while (fun c -> not (Char.equal c '\n')) ic with
        | exception Eio.Buf_read.Buffer_limit_exceeded -> None
        | l ->
            Eio.Buf_read.char '\n' ic;
            Some l)
  with
  | None -> malformed "a line in a chunked body past the buffer"
  | Some l ->
      let n = String.length l in
      if n = 0 || not (Char.equal l.[n - 1] '\r') then
        malformed "a line in a chunked body ending in LF"
      else
        let l = String.sub l 0 (n - 1) in
        if String.contains l '\r' then malformed "a bare CR in a chunked body"
        else l

(* Up to [n] of what is buffered, waiting for at least one byte. *)
let take_buffered r n =
  read_or_break r (fun ic ->
      Eio.Buf_read.ensure ic 1;
      Eio.Buf_read.take (Int.min n (Eio.Buf_read.buffered_bytes ic)) ic)

let is_hex = function
  | '0' .. '9' | 'a' .. 'f' | 'A' .. 'F' -> true
  | _ -> false

(* RFC 9112 §7.1.1's [*( BWS ";" BWS chunk-ext-name [ BWS "=" BWS
   chunk-ext-val ] )]. No extension is understood, but each is read: a byte
   one reader skips and another stops at is where the two part ways. *)
let chunk_extensions =
  A.(
    many
      (Grammar.ows *> char ';' *> Grammar.ows *> Grammar.token
      *> option "" (Grammar.ows *> char '=' *> Grammar.ows *> Grammar.value))
    *> return ())

(* chunk-size [BWS ";" chunk-ext]. Fifteen hex digits is past any int a body
   could be. *)
let chunk_size line =
  let size =
    match String.index_opt line ';' with
    | None -> line
    | Some i -> (
        match
          Grammar.parse ~what:"chunk extensions" chunk_extensions
            (String.sub line i (String.length line - i))
        with
        | Error m -> malformed m
        | Ok () ->
            let s = String.sub line 0 i in
            let rec trimmed_length n =
              if n > 0 && (s.[n - 1] = ' ' || s.[n - 1] = '\t') then
                trimmed_length (n - 1)
              else n
            in
            String.sub s 0 (trimmed_length (String.length s)))
  in
  if
    String.length size > 0
    && String.length size <= 15
    && String.for_all is_hex size
  then int_of_string ("0x" ^ size)
  else malformed "a chunk size that is not one"

(* Held to the head's field grammar: a line that is not a field is where a
   reader that skips it and one that does not part ways. *)
let rec skip_trailer r ~seen =
  match read_crlf_line r with
  | "" -> ()
  | line -> (
      let seen = seen + String.length line in
      if seen > r.max_trailer then malformed "a trailer past its limit"
      else
        match Field.parse line with
        | Ok _ -> skip_trailer r ~seen
        | Error detail -> malformed ("a trailer line: " ^ detail))

(* At most [n] bytes; [None] at the end. *)
let rec next r n =
  match (r.framing, r.state) with
  | _, Done -> None
  | _, Failed why -> raise (Broken why)
  | No_body, _ -> None
  | Fixed total, _ ->
      let left = total - r.consumed in
      if left = 0 then (
        r.state <- Done;
        None)
      else
        let s = take_buffered r (Int.min n left) in
        r.consumed <- r.consumed + String.length s;
        Some s
  | Chunked, Size_line -> (
      let size_line = read_crlf_line r in
      (match String.index_opt size_line ';' with
      | Some i -> r.extensions <- r.extensions + String.length size_line - i
      | None -> ());
      match chunk_size size_line with
      | 0 ->
          skip_trailer r ~seen:0;
          r.state <- Done;
          None
      | size ->
          r.state <- In_chunk size;
          next r n)
  | Until_close, _ ->
      (* The end of input is this body's end, not a body cut short. *)
      let at_end ic =
        match Eio.Buf_read.ensure ic 1 with
        | () -> false
        | exception End_of_file -> true
      in
      if read_or_break r at_end then (
        r.state <- Done;
        None)
      else
        let s = take_buffered r n in
        r.consumed <- r.consumed + String.length s;
        Some s
  | Chunked, In_chunk left ->
      let s = take_buffered r (Int.min n left) in
      let left = left - String.length s in
      r.consumed <- r.consumed + String.length s;
      if left = 0 then (
        read_or_break r (Eio.Buf_read.string "\r\n");
        r.state <- Size_line)
      else r.state <- In_chunk left;
      Some s

let fail_on_break r f =
  match f () with
  | v -> v
  | exception Broken why ->
      r.state <- Failed why;
      raise (Broken why)

let unread = function Cut m -> `Cut m | Malformed m -> `Unreadable m

let read r ~max ~reserve =
  (* Pieces rather than a buffer sized ahead: most bodies arrive as one
     piece, which is then the body. *)
  let rec collect pieces =
    match fail_on_break r (fun () -> next r piece_bytes) with
    | None -> (
        match pieces with
        | [ s ] -> Ok s
        | _ -> Ok (String.concat "" (List.rev pieces)))
    | Some s ->
        if bytes_spent r > max then Error `Too_large
        else if not (reserve (String.length s)) then Error `Over_budget
        else collect (s :: pieces)
  in
  (* Reserved as bytes arrive, not as a length declares them. *)
  match r.framing with
  | No_body -> Ok ""
  | Fixed n when n > max -> Error `Too_large
  | Fixed _ | Chunked | Until_close -> (
      try collect [] with Broken why -> Error (unread why))

let read_some r ~max ~reserve =
  match r.framing with
  | Fixed n when n > max -> Error `Too_large
  | No_body | Fixed _ | Chunked | Until_close -> (
      match fail_on_break r (fun () -> next r piece_bytes) with
      | None -> Ok `End
      | Some s ->
          if bytes_spent r > max then Error `Too_large
          else if not (reserve (String.length s)) then Error `Over_budget
          else Ok (`Data s)
      | exception Broken why -> Error (unread why))

let discard r ~limit =
  let rec discard_up_to left =
    if left < 0 then false
    else
      let before = bytes_spent r in
      match fail_on_break r (fun () -> next r (left + 1)) with
      | None -> true
      | Some _ -> discard_up_to (left - (bytes_spent r - before))
  in
  match (r.framing, r.state) with
  | _, Done -> true
  | _, Failed _ -> false
  | Fixed total, _ when total - r.consumed > limit -> false
  | (No_body | Fixed _ | Chunked | Until_close), _ -> (
      try discard_up_to limit with Broken _ -> false)
