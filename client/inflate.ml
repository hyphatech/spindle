(* The deflate stream is decompress's to decode; what it is wrapped in is
   read here, since decompress reads gzip's header only where its ten bytes
   arrive together, its FEXTRA length in the wrong order and its CRC from
   the wrong half. *)

module Inf = De.Inf
module Crc32 = Checkseum.Crc32
module Adler32 = Checkseum.Adler32

type coding = Gzip | Deflate

type state =
  | Header  (** before the first member, or after one ended *)
  | Body
  | Trailer
  | Broken of string

type t = {
  coding : coding;
  inflater : Inf.decoder;  (** reset for each member *)
  output : De.bigstring;
  mutable taken : int;
      (** how much of [output] was handed on: decompress fills it across calls,
          and is given it back only when full *)
  mutable input : Cstruct.t;  (** fed, and not yet given to the decoder *)
  mutable unread : Cstruct.t;  (** [input] before its last byte was given *)
  mutable checksum : Optint.t;
  mutable size : int;
  mutable members : int;
  mutable state : state;
}

type step = Data of string | Hungry

let piece_bytes = 65_536

let create coding =
  let output = De.bigstring_create piece_bytes in
  {
    coding;
    inflater = Inf.decoder `Manual ~o:output ~w:(De.make_window ~bits:15);
    output;
    taken = 0;
    input = Cstruct.empty;
    unread = Cstruct.empty;
    checksum = Crc32.default;
    size = 0;
    members = 0;
    state = Header;
  }

let feed t s =
  let more = Cstruct.of_string s in
  t.input <-
    (if Cstruct.is_empty t.input then more else Cstruct.append t.input more)

let drop t n = t.input <- Cstruct.shift t.input n

(* A name or a comment has no limit of its own. *)
let max_header = 65_536

type header = Whole of int | Partial | Bad of string

(* RFC 1952 §2.3: the fixed ten bytes, then each field its flag announces.
   [at] is where the next one starts. *)
let gzip_header s =
  let have = Cstruct.length s in
  let starts i byte = have <= i || Cstruct.get_uint8 s i = byte in
  let rec zero_ended at =
    if at >= have then None
    else if Cstruct.get_uint8 s at = 0 then Some (at + 1)
    else zero_ended (at + 1)
  in
  if not (starts 0 0x1f && starts 1 0x8b && starts 2 8) then
    Bad "no gzip header, or not of a deflate body"
  else if have < 10 then Partial
  else
    let flags = Cstruct.get_uint8 s 3 in
    let flagged bit = flags land bit <> 0 in
    if flags land 0xe0 <> 0 then Bad "a gzip header with a reserved flag"
    else
      let after_fields =
        let ( let* ) = Option.bind in
        let* at =
          if not (flagged 4) then Some 10
          else if have < 12 then None
          else Some (12 + Cstruct.LE.get_uint16 s 10)
        in
        let* at = if flagged 8 then zero_ended at else Some at in
        if flagged 16 then zero_ended at else Some at
      in
      match after_fields with
      | None -> Partial
      | Some at when (at + if flagged 2 then 2 else 0) > have -> Partial
      | Some at when not (flagged 2) -> Whole at
      | Some at ->
          let crc =
            Crc32.digest_bigstring (Cstruct.to_bigarray s) 0 at Crc32.default
          in
          if Cstruct.LE.get_uint16 s at = Optint.to_int crc land 0xffff then
            Whole (at + 2)
          else Bad "a gzip header that fails its checksum"

(* RFC 1950 §2.2. A preset dictionary is one nobody told us of. *)
let zlib_header s =
  if Cstruct.length s < 2 then Partial
  else
    let cmf = Cstruct.get_uint8 s 0 and flags = Cstruct.get_uint8 s 1 in
    if
      cmf land 0x0f <> 8
      || cmf lsr 4 > 7
      || ((cmf * 256) + flags) mod 31 <> 0
      || flags land 0x20 <> 0
    then Bad "no zlib header"
    else Whole 2

let header t =
  match
    match t.coding with
    | Gzip -> gzip_header t.input
    | Deflate -> zlib_header t.input
  with
  | Partial when Cstruct.length t.input > max_header ->
      Bad "a gzip header past its limit"
  | (Partial | Whole _ | Bad _) as read -> read

let begin_body t =
  Inf.reset t.inflater;
  t.taken <- 0;
  t.size <- 0;
  t.checksum <-
    (match t.coding with Gzip -> Crc32.default | Deflate -> Adler32.default);
  t.state <- Body

(* A byte at a time: given more, decompress reads ahead by as much as two
   and gives one back, so the trailer would be looked for a byte late in
   one stream of seventeen. *)
let rec inflate t =
  match Inf.decode t.inflater with
  | `Await when Cstruct.is_empty t.input -> `Hungry
  | `Await ->
      Inf.src t.inflater t.input.Cstruct.buffer t.input.Cstruct.off 1;
      t.unread <- t.input;
      drop t 1;
      inflate t
  | (`Flush | `End | `Malformed _) as ended -> ended

let take t =
  let filled = De.bigstring_length t.output - Inf.dst_rem t.inflater in
  let n = filled - t.taken in
  let digest =
    match t.coding with
    | Gzip -> Crc32.digest_bigstring
    | Deflate -> Adler32.digest_bigstring
  in
  t.checksum <- digest t.output t.taken n t.checksum;
  let piece =
    Cstruct.to_string (Cstruct.of_bigarray t.output ~off:t.taken ~len:n)
  in
  t.taken <- filled;
  t.size <- t.size + n;
  piece

let broken t why =
  t.state <- Broken why;
  Error why

let trailer_bytes = function Gzip -> 8 | Deflate -> 4

(* RFC 1952 is least significant byte first, RFC 1950 most. *)
let trailer_is_sound t =
  let same stored n = Int32.equal stored (Int32.of_int n) in
  let checksum = Optint.to_int t.checksum in
  match t.coding with
  | Gzip ->
      same (Cstruct.LE.get_uint32 t.input 0) checksum
      && same (Cstruct.LE.get_uint32 t.input 4) t.size
  | Deflate -> same (Cstruct.BE.get_uint32 t.input 0) checksum

let rec step t =
  match t.state with
  | Broken why -> Error why
  | Header when Cstruct.is_empty t.input -> Ok Hungry
  | Header -> (
      match t.coding with
      | Deflate when t.members > 0 -> broken t "bytes after the body's end"
      | Deflate | Gzip -> (
          match header t with
          | Partial -> Ok Hungry
          | Bad why -> broken t why
          | Whole n ->
              drop t n;
              begin_body t;
              step t))
  | Body -> (
      match inflate t with
      | `Malformed why -> broken t why
      | `Hungry -> (
          match take t with "" -> Ok Hungry | piece -> Ok (Data piece))
      | `Flush -> (
          let piece = take t in
          Inf.flush t.inflater;
          t.taken <- 0;
          match piece with "" -> step t | _ -> Ok (Data piece))
      | `End -> (
          (* Its last byte, where none of its bits were the stream's. *)
          if Inf.src_rem t.inflater > 0 then t.input <- t.unread;
          t.state <- Trailer;
          match take t with "" -> step t | piece -> Ok (Data piece)))
  | Trailer ->
      let length = trailer_bytes t.coding in
      if Cstruct.length t.input < length then Ok Hungry
      else if not (trailer_is_sound t) then
        broken t "a body that fails its checksum"
      else begin
        drop t length;
        t.members <- t.members + 1;
        t.state <- Header;
        step t
      end

let finish t =
  match t.state with
  | Header when Cstruct.is_empty t.input -> Ok ()
  | Header | Body | Trailer -> Error "a compressed body cut short"
  | Broken why -> Error why
