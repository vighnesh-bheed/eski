package lua_runtime

import "core:c"
import "core:strings"
import "core:testing"

ISOLATE_READ :: "local a,b,c=cjson.encode_sparse_array();return {tostring(a),b,c,cjson.encode_max_depth(),cjson.decode_max_depth(),cjson.encode_number_precision(),tostring(cjson.encode_keep_buffer()),tostring(cjson.encode_invalid_numbers()),tostring(cjson.decode_invalid_numbers())}"

isolate_frame :: proc(t: ^testing.T, result: ^Result) -> string {
	testing.expect_value(t, result.status, OK)
	out := ""
	if result.data != nil {
		out = strings.clone(string(result.data[:int(result.len)]), context.temp_allocator)
	}
	free_result(result)
	return out
}

@(test)
ffi_isolated_evals_start_from_pristine_codec_settings :: proc(t: ^testing.T) {
	reset()
	defer reset()
	options := native_options()
	options.isolate = 1
	first := eval(native_arg(ISOLATE_READ), 0, nil, 0, nil, 2, &options, nil)
	pristine := isolate_frame(t, &first)
	testing.expect(t, len(pristine) > 0)
	changes := [?]string{
		"cjson.encode_max_depth(7);return 1",
		"cjson.decode_max_depth(9);return 1",
		"cjson.encode_number_precision(3);return cjson.encode(1/3)",
		"cjson.encode_sparse_array(true,2,3);return 1",
		"cjson.encode_keep_buffer(false);return cjson.encode({1,2,3})",
		"cjson.encode_invalid_numbers('null');cjson.decode_invalid_numbers(true);return 1",
		"return cjson.encode({a={b={c='a longer text that grows the kept buffer of the encoder'}}})",
		"cjson.encode_max_depth(5);error('expected')",
		"return 1",
		"cjson.encode_max_depth(6);cjson.decode_max_depth(6);return cjson.encode_max_depth()",
	}
	for change, i in changes {
		changed := eval(native_arg(change), 0, nil, 0, nil, 2, &options, nil)
		want: i32 = OK
		if i == 7 {
			want = ERROR
		}
		testing.expect_value(t, changed.status, want)
		free_result(&changed)
		again := eval(native_arg(ISOLATE_READ), 0, nil, 0, nil, 2, &options, nil)
		testing.expect_value(t, isolate_frame(t, &again), pristine)
	}
	cached := eval_cached(native_arg("cjson.encode_number_precision(2);return cjson.encode(1/3)"), native_arg("isolate-cached"), 0, nil, 0, nil, 2, &options, nil)
	native_finish(t, &cached, OK, "$4\r\n0.33\r\n")
	after := eval_cached(native_arg(ISOLATE_READ), native_arg("isolate-read"), 0, nil, 0, nil, 2, &options, nil)
	testing.expect_value(t, isolate_frame(t, &after), pristine)

	options.memory_limit = 128*1024
	refused := eval(native_arg("cjson.encode_number_precision(3);return string.rep('x',1048576)"), 0, nil, 0, nil, 2, &options, nil)
	native_finish(t, &refused, MEMORY)
	recovered := eval(native_arg(ISOLATE_READ), 0, nil, 0, nil, 2, &options, nil)
	testing.expect_value(t, isolate_frame(t, &recovered), pristine)

	reset()
	options.isolate = 0
	unscoped := eval(native_arg("return cjson.encode_number_precision(6)"), 0, nil, 0, nil, 2, &options, nil)
	native_finish(t, &unscoped, OK, ":6\r\n")
	options.isolate = 1
	reisolated := eval(native_arg(ISOLATE_READ), 0, nil, 0, nil, 2, &options, nil)
	testing.expect_value(t, isolate_frame(t, &reisolated), pristine)
	changed := eval(native_arg("return cjson.encode_number_precision(7)"), 0, nil, 0, nil, 2, &options, nil)
	native_finish(t, &changed, OK, ":7\r\n")
	options.isolate = 0
	retained := eval(native_arg("return cjson.encode_number_precision()"), 0, nil, 0, nil, 2, &options, nil)
	native_finish(t, &retained, OK, ":7\r\n")
}

@(test)
ffi_isolated_function_calls_start_from_pristine_codec_settings :: proc(t: ^testing.T) {
	functions_reset()
	defer functions_reset()
	options := native_options()
	options.isolate = 1
	source := "\nredis.register_function('tune',function(k,a) cjson.encode_max_depth(7);cjson.encode_number_precision(3);cjson.encode_sparse_array(true,2,3);return cjson.encode(1/3) end)\nredis.register_function('read',function() " + ISOLATE_READ + " end)\nredis.register_function('fail',function() cjson.decode_max_depth(4);error('expected') end)"
	loaded := library_load(native_arg(source), &options)
	testing.expect_value(t, loaded.result.status, OK)
	free_result(&loaded.result)
	testing.expect(t, loaded.library != nil)
	if loaded.library == nil {
		return
	}
	defer library_free(loaded.library)
	tune, read, fail := -1, -1, -1
	for i in 0 ..< int(library_count(loaded.library)) {
		info := library_info(loaded.library, c.size_t(i))
		switch string(info.name.data[:int(info.name.len)]) {
		case "tune":
			tune = i
		case "read":
			read = i
		case "fail":
			fail = i
		}
	}
	testing.expect(t, tune >= 0 && read >= 0 && fail >= 0)
	if tune < 0 || read < 0 || fail < 0 {
		return
	}
	first := library_call(loaded.library, c.size_t(read), 0, nil, 0, nil, 2, &options, nil)
	pristine := isolate_frame(t, &first)
	testing.expect(t, len(pristine) > 0)
	for _ in 0 ..< 3 {
		tuned := library_call(loaded.library, c.size_t(tune), 0, nil, 0, nil, 2, &options, nil)
		native_finish(t, &tuned, OK, "$5\r\n0.333\r\n")
		again := library_call(loaded.library, c.size_t(read), 0, nil, 0, nil, 2, &options, nil)
		testing.expect_value(t, isolate_frame(t, &again), pristine)
		failed := library_call(loaded.library, c.size_t(fail), 0, nil, 0, nil, 2, &options, nil)
		testing.expect_value(t, failed.status, ERROR)
		free_result(&failed)
		once_more := library_call(loaded.library, c.size_t(read), 0, nil, 0, nil, 2, &options, nil)
		testing.expect_value(t, isolate_frame(t, &once_more), pristine)
	}
}

@(test)
ffi_scoped_proxy_finalizes_in_its_creating_run :: proc(t: ^testing.T) {
	reset()
	defer reset()
	options := native_options()
	options.isolate = 1
	options.enable_deprecated_api = 1
	options.finalizer_scope = (u64(7) << 32) | 11
	body := "local n=0;do local p=newproxy(true);getmetatable(p).__gc=function()n=n+1 end end;collectgarbage('collect');return n"
	result := eval_cached(native_arg(body), native_arg("proxy-count"), 0, nil, 0, nil, 2, &options, nil)
	native_finish(t, &result, OK, ":1\r\n")
}

@(test)
ffi_reserved_finalizer_scopes_still_reset_codec_settings :: proc(t: ^testing.T) {
	reset()
	defer reset()
	options := native_options()
	options.isolate = 1
	first := eval(native_arg(ISOLATE_READ), 0, nil, 0, nil, 2, &options, nil)
	pristine := isolate_frame(t, &first)
	for scope in ([?]u64{max(u64) - 2, max(u64) - 1, max(u64)}) {
		options.finalizer_scope = scope
		changed := eval(native_arg("return cjson.encode_number_precision(3)"), 0, nil, 0, nil, 2, &options, nil)
		native_finish(t, &changed, OK, ":3\r\n")
		again := eval(native_arg(ISOLATE_READ), 0, nil, 0, nil, 2, &options, nil)
		testing.expect_value(t, isolate_frame(t, &again), pristine)
	}
}
