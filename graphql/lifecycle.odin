package graphql

// Admission/dispatch lifecycle for one request. This is the production state
// machine that execute_json drives and that graphql/replay replays against the
// Quint model in specs/admission.qnt. Every transition returns false and leaves
// the state unchanged when it is illegal.
//
// Keys are ordinals of merged root response keys. `used`/`limit` are the root
// work budget: check charges `cost` per root occurrence; dispatch charges the
// cost it is given (production passes 0, see implementation.md).

Phase :: enum u8 {
	Initial,
	Checking,
	Ready,
	Running,
	Rejected,
	Finished,
}

Lifecycle_Failure :: enum u8 {
	None,
	Validation,
	Forbidden,
	Resource_Limit,
	Execution_Error,
}

Lifecycle :: struct {
	phase:        Phase,
	root_count:   int,
	cursor:       int,
	limit:        int,
	used:         int,
	planned_keys: [dynamic]int,
	calls:        [dynamic]int,
	failure:      Lifecycle_Failure,
}

lifecycle_init :: proc(l: ^Lifecycle, allocator := context.allocator) {
	l^ = {}
	l.planned_keys = make([dynamic]int, 0, 0, allocator)
	l.calls = make([dynamic]int, 0, 0, allocator)
}

lifecycle_destroy :: proc(l: ^Lifecycle) {
	delete(l.planned_keys)
	delete(l.calls)
	l^ = {}
}

@(private)
lc_fits :: proc(l: ^Lifecycle, cost: int) -> bool {
	return l.used >= 0 && l.limit >= 0 && cost >= 0 && budget_can_charge(u64(l.limit), u64(l.used), u64(cost))
}

lifecycle_begin :: proc(l: ^Lifecycle, root_count, limit: int) -> bool {
	if l.phase != .Initial || root_count < 0 || limit < 0 {
		return false
	}
	l.phase = .Checking
	l.root_count = root_count
	l.limit = limit
	l.used = 0
	l.cursor = 0
	clear(&l.planned_keys)
	clear(&l.calls)
	l.failure = .None
	return true
}

lifecycle_check :: proc(l: ^Lifecycle, key: int, valid, authorized, included: bool, cost: int) -> bool {
	if l.phase != .Checking || l.cursor >= l.root_count || cost < 0 {
		return false
	}
	if !valid {
		l.phase = .Rejected
		l.failure = .Validation
		return true
	}
	if !authorized {
		l.phase = .Rejected
		l.failure = .Forbidden
		return true
	}
	if !lc_fits(l, cost) {
		l.phase = .Rejected
		l.failure = .Resource_Limit
		return true
	}
	l.used += cost
	l.cursor += 1
	if included {
		for k in l.planned_keys {
			if k == key {
				return true
			}
		}
		append(&l.planned_keys, key)
	}
	return true
}

lifecycle_seal :: proc(l: ^Lifecycle) -> bool {
	if l.phase != .Checking || l.cursor != l.root_count {
		return false
	}
	l.phase = .Ready
	return true
}

// Consumes the next planned key before evaluating the outcome of the call.
lifecycle_dispatch :: proc(l: ^Lifecycle, cost: int, terminal_err: bool) -> (key: int, ok: bool) {
	if (l.phase != .Ready && l.phase != .Running) || l.failure != .None || len(l.calls) >= len(l.planned_keys) || cost < 0 {
		return 0, false
	}
	key = l.planned_keys[len(l.calls)]
	append(&l.calls, key)
	l.phase = .Running
	if !lc_fits(l, cost) {
		l.failure = .Resource_Limit
	} else {
		l.used += cost
		if terminal_err {
			l.failure = .Execution_Error
		}
	}
	return key, true
}

lifecycle_finish :: proc(l: ^Lifecycle) -> bool {
	if l.phase != .Ready && l.phase != .Running {
		return false
	}
	if len(l.calls) != len(l.planned_keys) && l.failure == .None {
		return false
	}
	l.phase = .Finished
	return true
}
