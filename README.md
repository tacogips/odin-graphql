# odin-graphql

An embeddable GraphQL execution engine and HTTP server for Odin dev-2026-12.
The core owns parsing, validation, coercion and bounded execution. Applications
supply schemas, authorization and resolvers. Noko-specific operations and storage
belong in the host. The server is under development.

Initialize verification tools with `git submodule update --init --recursive`.
Build the pinned CLI with `mise run build:raven` and check the shared Veil
installation with `mise exec -- .raven/raven veil install --check`.
Run `mise run verify:graphql` for Lean proofs, Quint model checks and Rust
simulation, and Odin replay. Run `mise run test:graphql` for the runtime
suite and a [loopback example](graphql/cmd/example/main.odin).
`mise run test` runs both suites and checks the package boundaries.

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
