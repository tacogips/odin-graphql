// Implementation detail shared by graphql and graphql/transport, not a public
// API. The directory name is a convention; Odin does not enforce it.
package internal

import "core:mem"

// Terminal release of a dynamic arena: it only frees, and never allocates or
// resizes through the arena's allocators (core's destroy resets first, which
// can grow `unused_blocks`). The arena is zeroed and must not be reused.
//
// Depends on the pinned core:mem Dynamic_Arena layout and rollback rules:
// `current_block`, `used_blocks` and `unused_blocks` own disjoint blocks of
// `block_allocator`, and `out_band_allocations` owns the remaining objects.
// Recheck these on a toolchain pin change.
release_dynamic_arena :: proc(a: ^mem.Dynamic_Arena) {
	if a.current_block != nil {
		free(a.current_block, a.block_allocator)
	}
	for block in a.used_blocks {
		free(block, a.block_allocator)
	}
	for block in a.unused_blocks {
		free(block, a.block_allocator)
	}
	for allocation in a.out_band_allocations {
		free(allocation, a.out_band_allocations.allocator)
	}
	// The arrays hold the records drained above, so they are deleted last.
	delete(a.unused_blocks)
	delete(a.used_blocks)
	delete(a.out_band_allocations)
	a^ = {}
}
