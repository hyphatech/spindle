(* RFC 6265 §5, its algorithms in its own order. *)

type cookie = {
  name : string;
  value : string;
  domain : string;
  host_only : bool;
  path : string;
  secure : bool;
  expires : Ptime.t option;
  created : int;  (** by the store's count, as [used] is *)
  used : int;
}

type t = {
  now : unit -> Ptime.t;
  lock : Mutex.t;
  mutable cookies : cookie list;
  mutable count : int;  (** goes up as a cookie is set or sent *)
}

let create ~now () = { now; lock = Mutex.create (); cookies = []; count = 0 }
let clear t = Mutex.protect t.lock (fun () -> t.cookies <- [])

(* The least §6.1 has a user agent hold, taken as the most. *)
let max_cookie_bytes = 4096
let max_per_domain = 50
let max_cookies = 3000
let is_digit = function '0' .. '9' -> true | _ -> false
let nonempty s = not (String.equal s "")

(* §5.1.1: tokens in any order, since servers write dates no RFC ever had.
   What a token starts with is read, and anything but a digit may follow. *)
module Date = struct
  let is_delimiter = function
    | '\x09'
    | '\x20' .. '\x2f'
    | '\x3b' .. '\x40'
    | '\x5b' .. '\x60'
    | '\x7b' .. '\x7e' ->
        true
    | _ -> false

  let number ~least ~most s =
    let rec digits i =
      if i < String.length s && is_digit s.[i] then digits (i + 1) else i
    in
    let n = digits 0 in
    if n < least || n > most then None else int_of_string_opt (String.sub s 0 n)

  let time s =
    let field = number ~least:1 ~most:2 in
    match String.split_on_char ':' s with
    | h :: m :: s :: _ when String.for_all is_digit (h ^ m) -> (
        match (field h, field m, field s) with
        | Some h, Some m, Some s when h <= 23 && m <= 59 && s <= 59 ->
            Some (h, m, s)
        | _ -> None)
    | _ -> None

  let month s =
    if String.length s < 3 then None
    else
      let is m = String.equal m (String.lowercase_ascii (String.sub s 0 3)) in
      Option.map succ
        (List.find_index is
           (String.split_on_char ' '
              "jan feb mar apr may jun jul aug sep oct nov dec"))

  type found = {
    time : (int * int * int) option;
    day : int option;
    month : int option;
    year : int option;
  }

  (* A token is the first of the four still missing that it reads as. *)
  let take found token =
    let missing known read =
      match known with Some _ -> None | None -> read token
    in
    match missing found.time time with
    | Some _ as time -> { found with time }
    | None -> (
        match missing found.day (number ~least:1 ~most:2) with
        | Some _ as day -> { found with day }
        | None -> (
            match missing found.month month with
            | Some _ as month -> { found with month }
            | None -> (
                match missing found.year (number ~least:2 ~most:4) with
                | Some _ as year -> { found with year }
                | None -> found)))

  let parse s =
    let tokens =
      String.map (fun c -> if is_delimiter c then ' ' else c) s
      |> String.split_on_char ' ' |> List.filter nonempty
    in
    match
      List.fold_left take
        { time = None; day = None; month = None; year = None }
        tokens
    with
    | { time = Some time; day = Some day; month = Some month; year = Some year }
      ->
        let year =
          if year >= 70 && year <= 99 then year + 1900
          else if year <= 69 then year + 2000
          else year
        in
        if year < 1601 then None
        else Ptime.of_date_time ((year, month, day), (time, 0))
    | _ -> None
end

let is_address host = Result.is_ok (Ipaddr.of_string host)

(* §5.1.3. *)
let domain_matches ~host domain =
  String.equal host domain
  || (String.ends_with ~suffix:("." ^ domain) host && not (is_address host))

(* §5.1.4. *)
let default_path path =
  match String.rindex_opt path '/' with
  | None | Some 0 -> "/"
  | Some i -> String.sub path 0 i

let path_matches ~request path =
  String.equal request path
  || String.starts_with ~prefix:path request
     && (String.ends_with ~suffix:"/" path
        || Char.equal request.[String.length path] '/')

type lifetime = Session | Until of Ptime.t

(* §5.2.2. Past what a [Ptime.t] or an [int] can say is for ever, which in
   memory is as long as a session. *)
let max_age ~now s =
  let digits =
    if String.starts_with ~prefix:"-" s then String.sub s 1 (String.length s - 1)
    else s
  in
  if not (nonempty digits && String.for_all is_digit digits) then None
  else if String.starts_with ~prefix:"-" s then Some (Until Ptime.epoch)
  else
    match
      Option.bind (int_of_string_opt digits) (fun seconds ->
          if seconds = 0 then Some Ptime.epoch
          else Ptime.add_span now (Ptime.Span.of_int_s seconds))
    with
    | Some at -> Some (Until at)
    | None -> Some Session

let split_at c s =
  match String.index_opt s c with
  | None -> (String.trim s, None)
  | Some i ->
      ( String.trim (String.sub s 0 i),
        Some (String.trim (String.sub s (i + 1) (String.length s - i - 1))) )

(* §5.2 and §5.3: the cookie a [Set-Cookie] names, or [None] for one to be
   ignored. *)
let parse ~now ~host ~path ~count field =
  let ( let* ) = Option.bind in
  let* () = if String.length field > max_cookie_bytes then None else Some () in
  let* pair, attributes =
    match String.split_on_char ';' field with
    | pair :: attributes -> Some (pair, attributes)
    | [] -> None
  in
  let* name, value =
    match split_at '=' pair with
    | "", _ | _, None -> None
    | name, Some value -> Some (name, value)
  in
  (* The last of each name is the one that counts. *)
  let attributes =
    List.rev_map
      (fun a ->
        let name, value = split_at '=' a in
        (String.lowercase_ascii name, Option.value value ~default:""))
      attributes
  in
  let last name read =
    List.find_map
      (fun (n, v) -> if String.equal n name then read v else None)
      attributes
  in
  let lifetime =
    match last "max-age" (max_age ~now) with
    | Some _ as lifetime -> lifetime
    | None ->
        last "expires" (fun v -> Option.map (fun t -> Until t) (Date.parse v))
  in
  let* domain, host_only =
    match
      last "domain" (fun v ->
          let v = String.lowercase_ascii v in
          let v =
            if String.starts_with ~prefix:"." v then
              String.sub v 1 (String.length v - 1)
            else v
          in
          if nonempty v then Some v else None)
    with
    | None -> Some (host, true)
    (* §5.3's step 5, of the suffixes known here: those of one label. *)
    | Some d when not (String.contains d '.') ->
        if String.equal d host then Some (host, true) else None
    | Some d -> if domain_matches ~host d then Some (d, false) else None
  in
  let path =
    match List.assoc_opt "path" attributes with
    | Some p when String.starts_with ~prefix:"/" p -> p
    | Some _ | None -> default_path path
  in
  Some
    {
      name;
      value;
      domain;
      host_only;
      path;
      secure = List.mem_assoc "secure" attributes;
      expires =
        (match lifetime with
        | None | Some Session -> None
        | Some (Until at) -> Some at);
      created = count;
      used = count;
    }

let is_live ~now c =
  match c.expires with None -> true | Some at -> Ptime.is_later at ~than:now

let same a b =
  String.equal a.name b.name
  && String.equal a.domain b.domain
  && String.equal a.path b.path

(* The least recently used of [among] gone, until [most] are left; cookies
   sent together go by which was set first. *)
let rec keep_at_most most ~among cookies =
  match List.filter among cookies with
  | first :: rest when List.length rest >= most ->
      let sooner a b =
        a.used < b.used || (a.used = b.used && a.created < b.created)
      in
      let oldest =
        List.fold_left (fun o c -> if sooner c o then c else o) first rest
      in
      keep_at_most most ~among
        (List.filter (fun c -> c.created <> oldest.created) cookies)
  | _ -> cookies

let counted t =
  t.count <- t.count + 1;
  t.count

let receive t ~host ~path fields =
  let host = String.lowercase_ascii host in
  match fields with
  | [] -> ()
  | _ :: _ ->
      let now = t.now () in
      Mutex.protect t.lock (fun () ->
          List.iter
            (fun field ->
              match parse ~now ~host ~path ~count:(counted t) field with
              | None -> ()
              | Some c ->
                  let replaced, others = List.partition (same c) t.cookies in
                  let c =
                    match replaced with
                    | old :: _ -> { c with created = old.created }
                    | [] -> c
                  in
                  t.cookies <-
                    c :: others
                    |> List.filter (is_live ~now)
                    |> keep_at_most max_per_domain ~among:(fun x ->
                        String.equal x.domain c.domain)
                    |> keep_at_most max_cookies ~among:(fun _ -> true))
            fields)

(* §5.4. *)
let header t ~https ~host ~path =
  let host = String.lowercase_ascii host and now = t.now () in
  Mutex.protect t.lock @@ fun () ->
  let goes c =
    (if c.host_only then String.equal host c.domain
     else domain_matches ~host c.domain)
    && path_matches ~request:path c.path
    && (https || not c.secure) && is_live ~now c
  in
  match List.partition goes t.cookies with
  | [], _ -> None
  | sent, others ->
      let count = counted t in
      t.cookies <-
        List.rev_append
          (List.map (fun c -> { c with used = count }) sent)
          others;
      let sent =
        List.sort
          (fun a b ->
            match Int.compare (String.length b.path) (String.length a.path) with
            | 0 -> Int.compare a.created b.created
            | by_length -> by_length)
          sent
      in
      Some
        (String.concat "; " (List.map (fun c -> c.name ^ "=" ^ c.value) sent))
