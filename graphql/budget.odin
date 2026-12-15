package graphql

// Inclusive budget arithmetic. The guard `used <= limit && cost <= limit - used`
// is the exact predicate proved in proofs/Budget.lean: it never underflows the
// subtraction, never overflows the addition and refuses (leaving `used`
// unchanged) exactly when used + cost > limit or the prior state is invalid.

budget_can_charge :: proc "contextless" (limit, used, cost: u64) -> bool {
	return used <= limit && cost <= limit - used
}

// Usage after attempting to charge `cost`. A refused charge returns `used`.
budget_next_used :: proc "contextless" (limit, used, cost: u64) -> u64 {
	if budget_can_charge(limit, used, cost) {
		return used + cost
	}
	return used
}

@(private)
Counter :: struct {
	used, limit: u64,
}

@(private)
counter_charge :: proc "contextless" (c: ^Counter, cost: u64) -> bool {
	if !budget_can_charge(c.limit, c.used, cost) {
		return false
	}
	c.used = budget_next_used(c.limit, c.used, cost)
	return true
}
