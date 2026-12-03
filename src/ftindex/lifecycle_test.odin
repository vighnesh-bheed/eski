package ftindex

import "../label"

Labelled_Index :: struct {
	table:  label.Table,
	open:   label.Id,
	secret: label.Id,
	reader: label.Visibility,
}

labelled_setup :: proc(l: ^Labelled_Index) {
	label.table_init(&l.table)
	low, _ := label.label_make(0)
	high, _ := label.label_make(2, 3)
	l.open, _ = label.table_intern(&l.table, low)
	l.secret, _ = label.table_intern(&l.table, high)
	label.visibility_build(&l.reader, &l.table, low)
}

labelled_teardown :: proc(l: ^Labelled_Index) {
	label.visibility_destroy(&l.reader)
	label.table_destroy(&l.table)
}

label_fields :: proc() -> [4]Field {
	return [4]Field {
		{name = "t", source = "t", kind = .Text, weight = 1, separator = ','},
		{name = "g", source = "g", kind = .Tag, weight = 1, separator = ','},
		{name = "n", source = "n", kind = .Numeric, weight = 1, separator = ','},
		{name = "v", source = "v", kind = .Vector, weight = 1, separator = ',', vector = {method = .Flat, elem = .F32, metric = .L2, dim = 2}},
	}
}
