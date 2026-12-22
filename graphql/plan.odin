package graphql

// Static validation, variable binding and plan construction. Every operation
// of the document is walked (selected or not) so that nothing reaches a
// resolver unless the whole document is valid.

@(private)
Named_Kind :: enum u8 {
	Scalar,
	Enum,
	Object,
	JSON_Object,
}

// Merged field node. Children are merged by response key.
@(private)
Pnode :: struct {
	key:        string,
	field:      string, // schema field name
	ftype:      Type_Ref,
	named_kind: Named_Kind,
	args:       Value, // first occurrence, used for equality and authorization
	rargs:      Value, // resolver view, list origin ORed over included occurrences
	rargs_seeded: bool, // rargs holds bits of an included occurrence
	first_seq:  int, // sequence of the first included occurrence, -1 if none
	children:   [dynamic]^Pnode,
}

@(private)
Bound :: struct {
	name:            string,
	type:            Type_Ref,
	nonnull_default: bool,
	value:           Value,
	used:            bool,
}

@(private)
Planned_Op :: struct {
	kind: Op_Kind,
	root: ^Pnode, // fake root: children are the root fields
	root_occurrences: int,
	included_roots: int,
	has_alias: bool,
}

@(private)
Walk :: struct {
	c:    ^Ctx,
	srv:  ^Server,
	doc:  ^Ast_Doc,
	kind: Op_Kind,
	vars: []Bound,
	seq:  int,
	root_occurrences: int,
	included_roots: int,
	has_alias: bool,
}

@(private)
find_fragment :: proc(doc: ^Ast_Doc, name: string) -> int {
	for i in 0 ..< len(doc.fragments) {
		if doc.fragments[i].name == name {
			return i
		}
	}
	return -1
}

@(private)
find_var :: proc(w: ^Walk, name: string) -> int {
	for i in 0 ..< len(w.vars) {
		if w.vars[i].name == name {
			return i
		}
	}
	return -1
}

// ---------------------------------------------------------------------------
// Literals
// ---------------------------------------------------------------------------

// Checks variable references and input-object shape of a literal against its
// location type. Marks variables used.
@(private)
check_var_refs :: proc(w: ^Walk, a: ^Ast_Value, t: Type_Ref, loc_has_default: bool) -> bool {
	if failed(w.c) {
		return false
	}
	if a.kind == .Var {
		i := find_var(w, a.s)
		if i < 0 {
			return fail(w.c, .Validation)
		}
		w.vars[i].used = true
		if !types_compatible(w.vars[i].type, w.vars[i].nonnull_default, t, loc_has_default) {
			return fail(w.c, .Validation)
		}
		return true
	}
	inner := strip_nn(t)
	if len(inner.wrap) > 0 {
		elem := Type_Ref{inner.name, inner.wrap[1:]}
		if a.kind == .List {
			for i in 0 ..< len(a.items) {
				if !check_var_refs(w, &a.items[i], elem, false) {
					return false
				}
			}
			return true
		}
		return check_var_refs(w, a, elem, false)
	}
	switch a.kind {
	case .List:
		for i in 0 ..< len(a.items) {
			if !check_var_refs(w, &a.items[i], Type_Ref{"JSON", nil}, false) {
				return false
			}
		}
	case .Object:
		// Duplicate keys are invalid for every object literal, JSON included.
		for i in 0 ..< len(a.fields) {
			for k in 0 ..< i {
				if a.fields[k].name == a.fields[i].name {
					return fail(w.c, .Validation)
				}
			}
		}
		td, found := find_type(&w.srv.schema, inner.name)
		if found && td.kind == .Input_Object {
			for i in 0 ..< len(a.fields) {
				d: ^Input_Field
				for j in 0 ..< len(td.inputs) {
					if td.inputs[j].name == a.fields[i].name {
						d = &td.inputs[j]
						break
					}
				}
				if d == nil {
					return fail(w.c, .Validation)
				}
				for k in 0 ..< i {
					if a.fields[k].name == a.fields[i].name {
						return fail(w.c, .Validation)
					}
				}
				if !check_var_refs(w, &a.fields[i].value, d.type, d.has_default) {
					return false
				}
			}
		} else {
			for i in 0 ..< len(a.fields) {
				if !check_var_refs(w, &a.fields[i].value, Type_Ref{"JSON", nil}, false) {
					return false
				}
			}
		}
	case .Var, .Null, .Bool, .Int, .Float, .String, .Enum:
	}
	return true
}

// Converts a literal into a Value, resolving variables to their bound values.
@(private)
ast_to_value :: proc(w: ^Walk, a: Ast_Value, nested := false) -> Value {
	switch a.kind {
	case .Var:
		i := find_var(w, a.s)
		if i < 0 {
			return {}
		}
		v := w.vars[i].value
		// A variable used directly as an argument is borrowed unchanged. One
		// embedded in a literal is copied by the coercion that follows, so its
		// composite nodes are charged again as new input values.
		if nested && (v.kind == .List || v.kind == .Object) {
			charge(w.c, .Input_Nodes, count_nodes(v))
		}
		return v
	case .Null: return v_null()
	case .Bool: return v_bool(a.b)
	case .Int: return v_int(a.i)
	case .Float: return v_float(a.f)
	case .String: return v_str(a.s)
	case .Enum: return v_enum(a.s)
	case .List:
		items := make([]Value, len(a.items))
		for it, i in a.items {
			if len(items) == len(a.items) {
				items[i] = ast_to_value(w, it, true)
			}
		}
		return v_list(items)
	case .Object:
		fields := make([dynamic]Field_Value, 0, len(a.fields))
		for f in a.fields {
			v := ast_to_value(w, f.value, true)
			if v.kind != .Absent {
				append(&fields, Field_Value{f.name, v})
			}
		}
		return v_obj(fields[:])
	}
	return {}
}

@(private)
has_var :: proc(a: Ast_Value) -> bool {
	switch a.kind {
	case .Var: return true
	case .List:
		for it in a.items {
			if has_var(it) {return true}
		}
	case .Object:
		for f in a.fields {
			if has_var(f.value) {return true}
		}
	case .Null, .Bool, .Int, .Float, .String, .Enum:
	}
	return false
}

// Coerces supplied field arguments against the root definition.
@(private)
coerce_args :: proc(w: ^Walk, defs: []Input_Field, supplied: []Ast_Arg) -> (Value, bool) {
	for i in 0 ..< len(supplied) {
		known := false
		for d in defs {
			if d.name == supplied[i].name {
				known = true
				break
			}
		}
		if !known {
			return {}, fail(w.c, .Validation)
		}
		for k in 0 ..< i {
			if supplied[k].name == supplied[i].name {
				return {}, fail(w.c, .Validation)
			}
		}
	}
	for i in 0 ..< len(supplied) {
		for d in defs {
			if d.name == supplied[i].name {
				if !check_var_refs(w, &supplied[i].value, d.type, d.has_default) {
					return {}, false
				}
			}
		}
	}
	out := make([dynamic]Field_Value, 0, len(defs))
	for d in defs {
		idx := -1
		for s, i in supplied {
			if s.name == d.name {
				idx = i
				break
			}
		}
		val: Value
		direct_var := idx >= 0 && supplied[idx].value.kind == .Var
		if idx >= 0 {
			val = ast_to_value(w, supplied[idx].value)
			if failed(w.c) {
				return {}, false
			}
		}
		if val.kind == .Absent {
			if d.has_default {
				if !charge(w.c, .Input_Nodes, count_nodes(d.default)) {
					return {}, false
				}
				r, ok := coerce_value(w.c, w.srv, d.default, d.type, false, 1)
				if !ok {
					return {}, false
				}
				append(&out, Field_Value{d.name, r})
			} else if is_nn(d.type) {
				return {}, fail(w.c, .Coercion)
			}
			continue
		}
		if direct_var {
			// Already coerced to the variable's type, which check_var_refs proved
			// compatible with this location. Borrow it; only null needs a check.
			if val.kind == .Null && is_nn(d.type) {
				return {}, fail(w.c, .Coercion)
			}
			append(&out, Field_Value{d.name, val})
			continue
		}
		r, ok := coerce_value(w.c, w.srv, val, d.type, false, 1)
		if !ok {
			return {}, false
		}
		append(&out, Field_Value{d.name, r})
	}
	if failed(w.c) {
		return {}, false
	}
	return v_obj(out[:]), true
}

// ---------------------------------------------------------------------------
// Directives
// ---------------------------------------------------------------------------

@(private)
eval_directives :: proc(w: ^Walk, dirs: []Ast_Dir) -> (include: bool, ok: bool) {
	include = true
	seen_skip, seen_include: bool
	for d in dirs {
		if d.name == "skip" {
			if seen_skip {
				return false, fail(w.c, .Validation)
			}
			seen_skip = true
		} else {
			if seen_include {
				return false, fail(w.c, .Validation)
			}
			seen_include = true
		}
		if len(d.args) != 1 || d.args[0].name != "if" {
			return false, fail(w.c, .Validation)
		}
		arg := d.args[0].value
		cond: bool
		#partial switch arg.kind {
		case .Bool: cond = arg.b
		case .Var:
			i := find_var(w, arg.s)
			if i < 0 {
				return false, fail(w.c, .Validation)
			}
			w.vars[i].used = true
			if !types_compatible(w.vars[i].type, w.vars[i].nonnull_default, Type_Ref{"Boolean", WRAP_NN[:]}, false) {
				return false, fail(w.c, .Validation)
			}
			bv := w.vars[i].value
			if bv.kind != .Bool {
				return false, fail(w.c, .Coercion)
			}
			cond = bv.b
		case: return false, fail(w.c, .Validation)
		}
		if d.name == "skip" && cond {
			include = false
		}
		if d.name == "include" && !cond {
			include = false
		}
	}
	return include, true
}

// ---------------------------------------------------------------------------
// Selection walk
// ---------------------------------------------------------------------------

@(private)
find_child :: proc(parent: ^Pnode, key: string) -> ^Pnode {
	for ch in parent.children {
		if ch.key == key {
			return ch
		}
	}
	return nil
}

// Returns `base` with list origin bits ORed with those of `other`. `other` is
// equal to `base` by value_equal. With `reset`, base bits are treated as false.
// Unchanged subtrees are shared. Changed paths are copied before writing.
@(private)
merge_origin :: proc(c: ^Ctx, base, other: Value, reset: bool) -> (Value, bool, bool) {
	out := base
	changed := false
	switch base.kind {
	case .List:
		bit := (!reset && base.implicit_list) || (other.kind == .List && other.implicit_list)
		if bit != base.implicit_list {
			out.implicit_list = bit
			changed = true
		}
		for i in 0 ..< len(base.items) {
			o: Value
			if other.kind == .List && i < len(other.items) {
				o = other.items[i]
			}
			r, ch, ok := merge_origin(c, base.items[i], o, reset)
			if !ok {
				return {}, false, false
			}
			if ch {
				if raw_data(out.items) == raw_data(base.items) {
					items := make([]Value, len(base.items))
					if len(items) != len(base.items) {
						return {}, false, fail(c, .Internal)
					}
					copy(items, base.items)
					out.items = items
				}
				out.items[i] = r
				changed = true
			}
		}
	case .Object:
		for i in 0 ..< len(base.fields) {
			o, _ := value_get(other, base.fields[i].name)
			r, ch, ok := merge_origin(c, base.fields[i].value, o, reset)
			if !ok {
				return {}, false, false
			}
			if ch {
				if raw_data(out.fields) == raw_data(base.fields) {
					fields := make([]Field_Value, len(base.fields))
					if len(fields) != len(base.fields) {
						return {}, false, fail(c, .Internal)
					}
					copy(fields, base.fields)
					out.fields = fields
				}
				out.fields[i].value = r
				changed = true
			}
		}
	case .Absent, .Null, .Bool, .Int, .Float, .String, .Enum:
	}
	return out, changed, true
}

@(private)
walk_sels :: proc(w: ^Walk, sels: []Ast_Sel, parent_type: string, parent: ^Pnode, included: bool, depth: int) -> bool {
	if !within(w.c, .Depth, depth, w.c.limits.depth) {
		return false
	}
	is_root := parent_type == "Query" || parent_type == "Mutation"
	for i in 0 ..< len(sels) {
		s := &sels[i]
		if failed(w.c) {
			return false
		}
		if !charge(w.c, .Sel_Exp, 1) {
			return false
		}
		switch s.kind {
		case .Spread, .Inline:
			if !charge(w.c, .Fragments, 1) {
				return false
			}
			inc, dok := eval_directives(w, s.dirs)
			if !dok {
				return false
			}
			children: []Ast_Sel
			cond: string
			has_cond: bool
			if s.kind == .Spread {
				fi := find_fragment(w.doc, s.name)
				if fi < 0 {
					return fail(w.c, .Validation)
				}
				children = w.doc.fragments[fi].sels
				cond = w.doc.fragments[fi].cond
				has_cond = true
			} else {
				children = s.sels
				cond = s.cond
				has_cond = s.has_cond
			}
			if has_cond && cond != parent_type {
				return fail(w.c, .Validation)
			}
			if !walk_sels(w, children, parent_type, parent, included && inc, depth + 1) {
				return false
			}
		case .Field:
			if s.has_alias && !charge(w.c, .Alias_Exp, 1) {
				return false
			}
			if is_root && !charge(w.c, .Roots, 1) {
				return false
			}
			inc, dok := eval_directives(w, s.dirs)
			if !dok {
				return false
			}
			w.has_alias = w.has_alias || s.has_alias
			if is_root {
				w.root_occurrences += 1
				if included && inc {w.included_roots += 1}
			}
			key := s.has_alias ? s.alias : s.name
			node_field: string
			ftype: Type_Ref
			args: Value = v_obj(nil)
			if is_root {
				root, found := find_root(&w.srv.schema, w.kind, s.name)
				if !found {
					return fail(w.c, .Unknown_Field)
				}
				node_field = root.name
				ftype = root.result
				a, aok := coerce_args(w, root.args, s.args)
				if !aok {
					return false
				}
				args = a
			} else {
				td, found := find_type(&w.srv.schema, parent_type)
				if !found || td.kind != .Object {
					return fail(w.c, .Unknown_Field)
				}
				fd: ^Field_Def
				for j in 0 ..< len(td.fields) {
					if td.fields[j].name == s.name {
						fd = &td.fields[j]
						break
					}
				}
				if fd == nil {
					return fail(w.c, .Unknown_Field)
				}
				if len(s.args) > 0 {
					return fail(w.c, .Validation)
				}
				node_field = fd.name
				ftype = fd.type
			}
			nk := Named_Kind.Scalar
			if !is_builtin_scalar(ftype.name) {
				td, found := find_type(&w.srv.schema, ftype.name)
				if !found {
					return fail(w.c, .Internal)
				}
				switch td.kind {
				case .Object: nk = .Object
				case .Enum: nk = .Enum
				case .JSON_Object: nk = .JSON_Object
				case .Input_Object: return fail(w.c, .Internal) // refused at mount
				}
			}
			if nk == .Object {
				if !s.has_set {
					return fail(w.c, .Validation)
				}
			} else if s.has_set {
				return fail(w.c, .Validation)
			}
			node := find_child(parent, key)
			if node == nil {
				node = new(Pnode)
				if node == nil {return fail(w.c, .Internal)}
				node.key = key
				node.field = node_field
				node.ftype = ftype
				node.named_kind = nk
				node.args = args
				node.rargs = args
				node.first_seq = -1
				append(&parent.children, node)
				// Unseeded until the first included occurrence.
				node.rargs_seeded = included && inc
			} else if node.field != node_field || !value_equal(node.args, args) {
				return fail(w.c, .Validation)
			} else if included && inc {
				r, _, mok := merge_origin(w.c, node.rargs, args, !node.rargs_seeded)
				if !mok {
					return false
				}
				node.rargs = r
				node.rargs_seeded = true
			}
			finc := included && inc
			if finc && node.first_seq < 0 {
				node.first_seq = w.seq
				w.seq += 1
			}
			if nk == .Object {
				if !walk_sels(w, s.sels, ftype.name, node, finc, depth + 1) {
					return false
				}
			}
		}
	}
	return !failed(w.c)
}

// ---------------------------------------------------------------------------
// Operation planning
// ---------------------------------------------------------------------------

@(private)
plan_op :: proc(c: ^Ctx, srv: ^Server, doc: ^Ast_Doc, op: ^Ast_Op, supplied: Value) -> (Planned_Op, bool) {
	w := Walk {
		c    = c,
		srv  = srv,
		doc  = doc,
		kind = op.kind,
	}
	vars := make([]Bound, len(op.vars))
	if len(vars) != len(op.vars) {
		return {}, fail(c, .Internal)
	}
	w.vars = vars
	// Declarations first so defaults and later variables can be checked.
	for i in 0 ..< len(op.vars) {
		v := &op.vars[i]
		for k in 0 ..< i {
			if op.vars[k].name == v.name {
				return {}, fail(c, .Validation)
			}
		}
		t := Type_Ref{v.type.name, v.type.wrap}
		if !is_builtin_scalar(t.name) {
			td, found := find_type(&srv.schema, t.name)
			if !found || td.kind == .Object {
				return {}, fail(c, .Validation)
			}
		}
		vars[i].name = v.name
		vars[i].type = t
		if v.has_default && v.default.kind != .Null {
			vars[i].nonnull_default = true
		}
	}
	for i in 0 ..< len(op.vars) {
		v := &op.vars[i]
		t := vars[i].type
		coerced: Value
		if v.has_default {
			if has_var(v.default) {
				return {}, fail(c, .Validation)
			}
			if !check_var_refs(&w, &v.default, t, false) {
				return {}, false
			}
			r, ok := coerce_value(c, srv, ast_to_value(&w, v.default), t, false, 1)
			if !ok {
				return {}, false
			}
			coerced = r
		}
		sv, present := value_get(supplied, v.name)
		switch {
		case present:
			r, ok := coerce_value(c, srv, sv, t, true, 1)
			if !ok {
				return {}, false
			}
			vars[i].value = r
		case v.has_default:
			vars[i].value = coerced
		case is_nn(t):
			return {}, fail(c, .Coercion)
		}
	}
	root := new(Pnode)
	if root == nil {return {}, fail(c, .Internal)}
	root.first_seq = -1
	rname := op.kind == .Query ? "Query" : "Mutation"
	if !walk_sels(&w, op.sels, rname, root, true, 1) {
		return {}, false
	}
	for v in vars {
		if !v.used {
			return {}, fail(c, .Validation)
		}
	}
	// Roots in plan order: included roots by first included occurrence, then
	// roots that are only reachable through skipped branches.
	sort_children(root)
	return Planned_Op{kind = op.kind, root = root, root_occurrences = w.root_occurrences, included_roots = w.included_roots, has_alias = w.has_alias}, !failed(c)
}

// Stable order: included children by first_seq, then never-included children
// in creation order.
@(private)
sort_children :: proc(n: ^Pnode) {
	kids := n.children[:]
	for i in 1 ..< len(kids) {
		j := i
		for j > 0 && child_before(kids[j], kids[j - 1]) {
			kids[j], kids[j - 1] = kids[j - 1], kids[j]
			j -= 1
		}
	}
}

@(private)
child_before :: proc(a, b: ^Pnode) -> bool {
	if a.first_seq >= 0 && b.first_seq >= 0 {
		return a.first_seq < b.first_seq
	}
	return a.first_seq >= 0 && b.first_seq < 0
}
