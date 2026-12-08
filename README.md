<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/src/assets/logo-dark.svg">
    <img src="docs/src/assets/logo-light.svg" alt="Spindle" width="320">
  </picture>
</h1>

The web framework for modern OCaml.
Fast, ergonomic and RFC-strict. Eio-native and multicore by design.

[![ci](https://img.shields.io/github/actions/workflow/status/hyphatech/spindle/ci.yml?branch=main&label=ci)](https://github.com/hyphatech/spindle/actions/workflows/ci.yml)
[![release](https://img.shields.io/github/v/release/hyphatech/spindle?label=release)](https://github.com/hyphatech/spindle/releases)
[![license](https://img.shields.io/github/license/hyphatech/spindle)](LICENSE)
![OCaml 5.5+](https://img.shields.io/badge/OCaml-5.5%2B-EC6813?logo=ocaml&logoColor=white)
[![Hypha Stack](https://img.shields.io/badge/Hypha-Stack-d4a820?labelColor=15120e)](https://hyphatech.io/stack/)

**Documentation**: [hyphatech.github.io/spindle](https://hyphatech.github.io/spindle/)

## Features

- **RFC-strict**: its own HTTP/1.1 engine, every requirement it meets a test: RFC 9112 and 9110 for HTTP, 6455 for WebSockets, 7578 for forms, and RFC 9651's published suite for Structured Fields.
- **Eio-native**: straight-line handlers on OCaml 5, multicore by design.
- **Typed end to end**: JSON derived from your types, every input validated.
- **Interactive docs**: OpenAPI docs via Scalar, generated from your routes.
- **Front end in sync**: Zod or Melange schemas, derived from your OCaml types.
- **Batteries included**: SQLite and Postgres, WebSockets, SSE, sessions, logging, traces and metrics.

## Install

```sh
opam repo add open-opam https://github.com/open-opam/opam-repository.git
opam install spindle
```

Add to your `bin/dune`:

```lisp
(executable
 (name main)
 (libraries spindle eio_main)
 (preprocess (pps ppx_wiretype)))
```

A whole project: [your first app](https://hyphatech.github.io/spindle/tutorial/first-app/).

## Example

```ocaml
open Spindle.Syntax

type bill = {
  total : float; [@min 0.]
  tip : int; [@min 0] [@max 100]  (** percent *)
  people : int; [@min 1] [@max 50]
}
[@@deriving wiretype]

type share = { each : float } [@@deriving wiretype]

let split b =
  let total = b.total *. float (100 + b.tip) /. 100. in
  Ok { each = total /. float b.people }

let routes =
  [
    Spindle.post
      Spindle.Path.(s "split")
      (Spindle.Returns.json share_shape)
      (let+ b = Spindle.json bill_shape in
       split b);
  ]

let () =
  Spindle.Log.setup ();
  Eio_main.run @@ fun env ->
  Spindle.serve env (routes @ Spindle.Openapi.routes routes)
```

```console
$ curl localhost:8080/split --json '{"total": 90, "tip": 10, "people": 3}'
{"each":33}
```

Your API docs are at `localhost:8080/docs`, generated from your routes and
rendered by [Scalar](https://scalar.com). Each endpoint lists its schema,
with the bounds from your types, and every error it may answer.

![POST /split in the interactive docs at /docs](docs/src/assets/scalar.png)

## With an agent

Every package of spindle installs its documentation for an agent with it, at
`$(opam var <package>:doc)`: `llms.txt`, and every page in Markdown. An
agent reads it when your project's `AGENTS.md` tells it to:

```md
Before working with spindle, read `llms.txt` in `$(opam var <package>:doc)`,
for any spindle package the project installs, then the pages it lists for the
parts you need, and use those parts rather than writing your own.
```

## Contributing

See [AGENTS.md](AGENTS.md).

## Licence

MIT, copyright Hypha Technologies Ltd. See [LICENSE](LICENSE).
