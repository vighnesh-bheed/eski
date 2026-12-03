package main

import "base:runtime"
import "core:testing"
import lb "label"
import ow "owner"

@(private = "file")
scope_fixture_open :: proc(t: ^testing.T, owners: bool) {
	access_init()
	lb.config_destroy(&label_scheme)
	lb.table_destroy(&label_table)
	lb.config_init(&label_scheme)
	for name in ([]string{"U", "C", "S"}) {
		testing.expect_value(t, lb.config_add_level(&label_scheme, name), lb.Config_Error.None)
	}
	for name in ([]string{"A", "B"}) {
		testing.expect_value(t, lb.config_add_compartment(&label_scheme, name), lb.Config_Error.None)
	}
	for name in ([]string{"WEB", "VETTED"}) {
		testing.expect_value(t, lb.config_add_trust(&label_scheme, name), lb.Config_Error.None)
	}
	lb.table_init(&label_table)
	access_scheme_changed()
	labels_on = true
	owners_on = owners
	label_scheme_labelled = true
	access = {}
}

@(private = "file")
scope_fixture_close :: proc() {
	access = {}
	labels_on = false
	owners_on = false
	label_scheme_labelled = false
	lb.config_destroy(&label_scheme)
	lb.table_destroy(&label_table)
	lb.config_default(&label_scheme)
	lb.table_init(&label_table)
	access_scheme_changed()
}

@(private = "file")
words :: proc(list: ..string) -> [][]u8 {
	out := make([][]u8, len(list), context.temp_allocator)
	for s, i in list {
		out[i] = transmute([]u8)s
	}
	return out
}

@(private = "file")
marking_of :: proc(t: ^testing.T, text: string) -> lb.Label {
	l, f := lb.parse(&label_scheme, text)
	testing.expect_value(t, f.error, lb.Parse_Error.None)
	return l
}

@(test)
the_scope_helper_sets_and_clears_the_access_state :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	scope_fixture_open(t, true)
	defer scope_fixture_close()
	e, err := owner_intern(transmute([]u8)string("resume-user"))
	testing.expect_value(t, err, ow.Error.None)
	defer owner_drop(e.number)
	s := Access_Resume{label = marking_of(t, "C//A"), owner = e.number, owner_named = true}
	testing.expect(t, access_resume_enter(s))
	testing.expect_value(t, access.label, s.label)
	testing.expect_value(t, access.owner, e.number)
	testing.expect(t, access.owner_entry == e)
	testing.expect(t, access.owner_named)
	testing.expect(t, !access.top && !access.label_top && !access.operator)
	testing.expect(t, label_active)
	got := access_resume_capture()
	testing.expect_value(t, got, s)
	access_resume_leave()
	testing.expect(t, !label_active)
	testing.expect_value(t, access.owner, ow.SHARED)
	testing.expect_value(t, access.label, lb.Label{})
	op := access_resume_operator()
	testing.expect(t, access_resume_enter(op))
	testing.expect(t, access.top && access.label_top && access.operator && !access.owner_named)
	testing.expect_value(t, access.owner, ow.SHARED)
	access_resume_leave()
	testing.expect(t, !access_resume_enter(Access_Resume{label = marking_of(t, "C"), owner = ow.Owner(999999)}))
	testing.expect(t, !access_resume_enter(Access_Resume{label = marking_of(t, "C"), owner = ow.EVERY}))
	testing.expect(t, access_resume_enter(Access_Resume{label = marking_of(t, "C"), owner = ow.EVERY, operator = true}))
	access_resume_leave()
	bad := marking_of(t, "C")
	bad.level = 9
	testing.expect(t, !access_resume_enter(Access_Resume{label = bad}))
	owners_on = false
	testing.expect(t, !access_resume_enter(Access_Resume{label = marking_of(t, "C"), owner = e.number}))
	testing.expect(t, access_resume_enter(Access_Resume{label = marking_of(t, "S//A/B"), operator = true}))
	testing.expect(t, access.top)
	access_resume_leave()
}

@(test)
the_command_form_base_is_refused_while_a_scheme_is_configured :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	scope_fixture_open(t, false)
	defer scope_fixture_close()
	saved, saved_runtime := aof.preamble, label_scheme_runtime
	defer {
		aof.preamble, label_scheme_runtime = saved, saved_runtime
	}
	label_scheme_runtime = true
	aof.preamble = true
	testing.expect_value(t, label_preamble_apply(), "")
	testing.expect_value(t, label_persistence_refusal(true), "")
	aof.preamble = false
	testing.expect_value(t, label_preamble_apply(), LABEL_AOF_BASE)
	testing.expect_value(t, label_persistence_refusal(true), LABEL_AOF_BASE)
	testing.expect_value(t, label_persistence_refusal(false), "")
	labels_on = false
	testing.expect_value(t, label_preamble_apply(), "")
	testing.expect_value(t, label_persistence_refusal(true), "")
	labels_on = true
}
