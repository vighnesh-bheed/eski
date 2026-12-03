package main

import lb "label"
import ow "owner"

Access_Resume :: struct {
	label:       lb.Label,
	owner:       ow.Owner,
	owner_named: bool,
	operator:    bool,
}

access_resume_operator :: proc() -> Access_Resume {
	return Access_Resume{label = access_scheme_top(), owner = ow.SHARED, operator = true}
}
