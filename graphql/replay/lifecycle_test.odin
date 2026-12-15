package main

// Production lifecycle transitions: illegal transitions return false and leave
// the state unchanged; rejected and finished are absorbing.

import "core:testing"
import gql ".."

@(test)
test_illegal_transitions_leave_state_unchanged :: proc(t: ^testing.T) {
	l: gql.Lifecycle
	gql.lifecycle_init(&l)
	defer gql.lifecycle_destroy(&l)

	// Nothing but begin is legal initially.
	testing.expect(t, !gql.lifecycle_check(&l, 0, true, true, true, 1))
	testing.expect(t, !gql.lifecycle_seal(&l))
	_, ok := gql.lifecycle_dispatch(&l, 0, false)
	testing.expect(t, !ok)
	testing.expect(t, !gql.lifecycle_finish(&l))
	testing.expect(t, l.phase == .Initial)

	testing.expect(t, gql.lifecycle_begin(&l, 2, 2))
	testing.expect(t, !gql.lifecycle_begin(&l, 1, 1))
	testing.expect(t, l.root_count == 2 && l.limit == 2)
	testing.expect(t, !gql.lifecycle_seal(&l)) // cursor 0 != 2
	_, ok = gql.lifecycle_dispatch(&l, 0, false) // no dispatch before seal
	testing.expect(t, !ok)
	testing.expect(t, len(l.calls) == 0 && l.phase == .Checking)

	testing.expect(t, gql.lifecycle_check(&l, 1, true, true, true, 1))
	testing.expect(t, gql.lifecycle_check(&l, 1, true, true, true, 1)) // duplicate key is planned once
	testing.expect(t, !gql.lifecycle_check(&l, 2, true, true, true, 0)) // cursor == root_count
	testing.expect(t, len(l.planned_keys) == 1 && l.used == 2 && l.cursor == 2)
	testing.expect(t, gql.lifecycle_seal(&l))
	testing.expect(t, !gql.lifecycle_finish(&l)) // planned call outstanding

	_, ok = gql.lifecycle_dispatch(&l, 0, false)
	testing.expect(t, ok && l.phase == .Running && len(l.calls) == 1)
	_, ok = gql.lifecycle_dispatch(&l, 0, false) // nothing left to dispatch
	testing.expect(t, !ok && len(l.calls) == 1)
	testing.expect(t, gql.lifecycle_finish(&l))

	// finished is absorbing
	testing.expect(t, !gql.lifecycle_finish(&l))
	testing.expect(t, !gql.lifecycle_begin(&l, 1, 1))
	testing.expect(t, !gql.lifecycle_check(&l, 0, true, true, true, 0))
	_, ok = gql.lifecycle_dispatch(&l, 0, false)
	testing.expect(t, !ok && l.phase == .Finished)
}

@(test)
test_rejections_are_absorbing_and_fail_closed :: proc(t: ^testing.T) {
	cases := [?]struct {
		valid, authorized: bool,
		cost:              int,
		want:              gql.Lifecycle_Failure,
	}{{false, true, 0, .Validation}, {true, false, 0, .Forbidden}, {true, true, 3, .Resource_Limit}}
	for c in cases {
		l: gql.Lifecycle
		gql.lifecycle_init(&l)
		defer gql.lifecycle_destroy(&l)
		testing.expect(t, gql.lifecycle_begin(&l, 2, 2))
		testing.expect(t, gql.lifecycle_check(&l, 0, c.valid, c.authorized, true, c.cost))
		testing.expect_value(t, l.phase, gql.Phase.Rejected)
		testing.expect_value(t, l.failure, c.want)
		testing.expect(t, l.used == 0 && l.cursor == 0 && len(l.planned_keys) == 0 && len(l.calls) == 0)
		testing.expect(t, !gql.lifecycle_check(&l, 1, true, true, true, 0))
		testing.expect(t, !gql.lifecycle_seal(&l))
		_, ok := gql.lifecycle_dispatch(&l, 0, false)
		testing.expect(t, !ok)
		testing.expect(t, !gql.lifecycle_finish(&l))
		testing.expect_value(t, l.phase, gql.Phase.Rejected)
	}
}

@(test)
test_dispatch_terminal_failure_stops_further_calls :: proc(t: ^testing.T) {
	l: gql.Lifecycle
	gql.lifecycle_init(&l)
	defer gql.lifecycle_destroy(&l)
	testing.expect(t, gql.lifecycle_begin(&l, 2, 3))
	testing.expect(t, gql.lifecycle_check(&l, 2, true, true, true, 1))
	testing.expect(t, gql.lifecycle_check(&l, 0, true, true, true, 1))
	testing.expect(t, gql.lifecycle_seal(&l))
	k, ok := gql.lifecycle_dispatch(&l, 0, true)
	testing.expect(t, ok && k == 2)
	testing.expect_value(t, l.failure, gql.Lifecycle_Failure.Execution_Error)
	_, ok = gql.lifecycle_dispatch(&l, 0, false)
	testing.expect(t, !ok && len(l.calls) == 1)
	testing.expect(t, gql.lifecycle_finish(&l))
}
