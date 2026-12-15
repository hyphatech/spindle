(* RFC 3986 Appendix B's five parts, each as it was written; [None] is a
   part that is not there, which is not an empty one. *)
type parts = {
  scheme : string option;
  authority : string option;
  path : string;
  query : string option;
  fragment : string option;
}

(* §3.1. A colon after anything else is a path's: [1:2] has no scheme. *)
let is_scheme s =
  (match s with
    | "" -> false
    | _ -> ( match s.[0] with 'a' .. 'z' | 'A' .. 'Z' -> true | _ -> false))
  && String.for_all
       (function
         | 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '+' | '-' | '.' -> true
         | _ -> false)
       s

let before c s =
  match String.index_opt s c with
  | None -> (s, None)
  | Some i ->
      (String.sub s 0 i, Some (String.sub s (i + 1) (String.length s - i - 1)))

let parts url =
  let url, fragment = before '#' url in
  let url, query = before '?' url in
  let scheme, rest =
    match before ':' url with
    | s, Some rest when is_scheme s -> (Some (String.lowercase_ascii s), rest)
    | _ -> (None, url)
  in
  if String.starts_with ~prefix:"//" rest then
    let rest = String.sub rest 2 (String.length rest - 2) in
    let authority, path =
      match String.index_opt rest '/' with
      | None -> (rest, "")
      | Some i ->
          (String.sub rest 0 i, String.sub rest i (String.length rest - i))
    in
    { scheme; authority = Some authority; path; query; fragment }
  else { scheme; authority = None; path = rest; query; fragment }

let rooted = function "" -> "/" | path -> path
let path url = rooted (parts url).path

let request_target url =
  let p = parts url in
  match p.query with None -> rooted p.path | Some q -> rooted p.path ^ "?" ^ q

(* §5.2.4, over the segments: [.] goes, [..] takes the one before it, and
   either as the last leaves the slash it stood after. *)
let remove_dot_segments path =
  let rec walk kept = function
    | [] -> List.rev kept
    | [ "." ] -> List.rev ("" :: kept)
    | [ ".." ] -> List.rev ("" :: up kept)
    | "." :: rest -> walk kept rest
    | ".." :: rest -> walk (up kept) rest
    | segment :: rest -> walk (segment :: kept) rest
  and up = function _ :: kept -> kept | [] -> [] in
  if String.starts_with ~prefix:"/" path then
    let segments =
      String.split_on_char '/' (String.sub path 1 (String.length path - 1))
    in
    "/" ^ String.concat "/" (walk [] segments)
  else path

(* §5.2.3. *)
let merge base reference =
  match (base.authority, base.path) with
  | Some _, "" -> "/" ^ reference
  | _, path -> (
      match String.rindex_opt path '/' with
      | Some i -> String.sub path 0 (i + 1) ^ reference
      | None -> reference)

let to_string p =
  let part ~before = function None -> "" | Some s -> before ^ s in
  (match p.scheme with None -> "" | Some s -> s ^ ":")
  ^ part ~before:"//" p.authority
  ^ p.path ^ part ~before:"?" p.query
  ^ part ~before:"#" p.fragment

let resolve ~base reference =
  let base = parts base and r = parts reference in
  let target =
    match (r.scheme, r.authority, r.path) with
    | Some _, _, _ -> { r with path = remove_dot_segments r.path }
    | None, Some _, _ ->
        { r with scheme = base.scheme; path = remove_dot_segments r.path }
    | None, None, "" ->
        {
          base with
          query = (match r.query with Some _ as q -> q | None -> base.query);
          fragment = r.fragment;
        }
    | None, None, path ->
        let path =
          if String.starts_with ~prefix:"/" path then path else merge base path
        in
        {
          base with
          path = remove_dot_segments path;
          query = r.query;
          fragment = r.fragment;
        }
  in
  to_string
    {
      target with
      fragment =
        (match target.fragment with
        | Some _ as fragment -> fragment
        | None -> base.fragment);
    }
