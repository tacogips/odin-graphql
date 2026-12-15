# odin-graphql

An embeddable GraphQL execution engine and HTTP server for Odin dev-2026-12.
The core owns parsing, validation, coercion and bounded execution. Applications
supply schemas, authorization and resolvers. Noko-specific operations and storage
belong in the host. The server is under development.

Initialize verification tools with `git submodule update --init --recursive`.
Run the compiler and proof checks with `mise run test` once implemented.
