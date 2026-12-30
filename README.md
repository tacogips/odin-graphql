# odin-graphql

An embeddable GraphQL execution engine and HTTP server for Odin dev-2026-12.
The core owns parsing, validation, coercion and bounded execution. Applications
supply schemas, authorization and resolvers. Noko-specific operations and storage
belong in the host. The server is under development.

Set up a fresh checkout and run the checks.

```sh
git submodule update --init --recursive
mise trust && mise install
mise run build:raven
bin/raven veil install --check
mise run test
```

If the readiness check fails, the operator runs `bin/raven veil install` once
per machine. The suite runs native tests, the Lean comparison, Quint simulation,
exhaustive Veil model checks and Odin replay. Use `mise run verify:formal` for
the models, proofs, bindings and replays, or
`bin/raven verify graphql/specs/admission.qnt` for one model and its replay.
Use `mise run test:graphql` for the runtime suite and
[loopback example](graphql/cmd/example/main.odin). Set `ODIN_CHECK_RELEASE=1`
to include the optimized runtime tests.

An older checkout with real build output in the repository should run
`mise run builds:migrate` before running verification. Remove old managed
`.raven` and output links with `bin/raven builds unlink`.

Import `graphql` for in-process execution and `graphql/transport` for the
single-request IPv4 loopback server. The host supplies identity and authorization.
See [design](graphql/design.md) for the supported GraphQL subset and
[tests](graphql/tests.md) for coverage and limitations.

For custom execution, `transport.serve_one_with_executor` accepts a borrowed
context and synchronous executor. Identity is checked before the request body is
read; the executor receives the authenticated principal, exact body, limits and
caller allocator. Returned response bodies transfer ownership to the transport.
Use `execute_single_json` in the callback when strict single-operation execution
is required.
