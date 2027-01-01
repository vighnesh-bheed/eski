#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
unset DEBUGINFOD_URLS

usage() {
	cat <<'USAGE'
usage: test/run_packages.sh [--group GROUPS] [--only ITEMS] [--list]
                            [--keyspace-threads N] [--compute-threads N]

Runs every package test and test driver, each as one item, reports every
failure by name at the end and exits 1 when any item failed.

  --group GROUPS  comma-separated groups to run: debug, sanitizer and release
                  (the package tests in each build mode), drivers (every
                  test driver), and drivers-address and drivers-thread (every
                  driver that starts a server, against a server built with
                  ./build.sh sanitizer or ./build.sh thread-sanitizer, or the
                  one ESKI_ADDRESS_BIN or ESKI_THREAD_BIN names; a sanitizer
                  report from any process fails the item), and fuzz
                  (every parser fuzz target at a short budget: the
                  coverage-guided targets of test/fuzz/fuzz.py and the
                  wire targets of test/fuzz/wire.py against the address
                  sanitizer server; ESKI_FUZZ_SCALE multiplies every
                  budget, ESKI_FUZZ_SEED changes the seed and
                  ESKI_FUZZ_PORTS names the two wire ports)
  --only ITEMS    comma-separated item names to run, as --list prints them
  --list          print every item as GROUP NAME and exit
  --keyspace-threads N, --compute-threads N
                  run the drivers group with workers: every driver that takes
                  one of these options runs once with the given counts, a twin
                  item declared with --keyspace-threads 0 is left out because
                  its twin with workers is the same run, and a driver that
                  takes neither option is left out and named at the end; with
                  --list, print each item that runs as GROUP NAME ARGUMENTS

An item's name is its two columns in the pass and FAIL lines joined by a
colon, for example sanitizer:src/hnsw or
owners-compact-workers:test/compatibility/owners_compact.py.
USAGE
}

groups=""
only=""
list=0
keyspace_threads=""
compute_threads=""
while [ "$#" -gt 0 ]; do
	case "$1" in
		--group|--only)
			if [ "$#" -lt 2 ] || [ -z "$2" ]; then
				echo "$1 needs a comma-separated list" >&2
				exit 2
			fi
			if [ "$1" = --group ]; then groups="$2"; else only="$2"; fi
			shift 2
			;;
		--keyspace-threads|--compute-threads)
			case "${2:-}" in
				''|*[!0-9]*) echo "$1 takes a number from 0 through 64" >&2; exit 2 ;;
			esac
			if [ "$2" -gt 64 ]; then
				echo "$1 takes a number from 0 through 64" >&2
				exit 2
			fi
			if [ "$1" = --keyspace-threads ]; then keyspace_threads="$2"; else compute_threads="$2"; fi
			shift 2
			;;
		--list) list=1; shift ;;
		-h|--help) usage; exit 0 ;;
		*) usage >&2; exit 2 ;;
	esac
done

ODIN="${ODIN:-}"
if [ "$list" = 0 ]; then
	if [ -n "$ODIN" ]; then
		found="$(command -v "$ODIN" 2>/dev/null || true)"
		if [ -z "$found" ] || [ ! -x "$found" ]; then
			echo "ODIN is set to $ODIN but that is not an executable odin compiler" >&2
			exit 1
		fi
		ODIN="$found"
	elif command -v odin >/dev/null 2>&1; then
		ODIN="$(command -v odin)"
	elif [ -x "$HOME/odin/current/odin" ]; then
		ODIN="$HOME/odin/current/odin"
	else
		echo "odin compiler not found; set ODIN, put odin on PATH or install it at $HOME/odin/current/odin" >&2
		exit 1
	fi
	export ODIN
	if ! command -v clang >/dev/null 2>&1; then
		echo "clang not found on PATH; odin links with clang, install it first" >&2
		exit 1
	fi
	if ! command -v python3 >/dev/null 2>&1; then
		echo "python3 not found on PATH; the runner scripts need it" >&2
		exit 1
	fi
fi

server_binary="${ESKI_TEST_BIN:-${ESKI_THREADING_BIN:-bin/eski}}"
fuzz_scale="${ESKI_FUZZ_SCALE:-1}"
case "$fuzz_scale" in
	''|0|*[!0-9]*) echo "ESKI_FUZZ_SCALE takes a whole number from 1" >&2; exit 2 ;;
esac
address_binary="${ESKI_ADDRESS_BIN:-}"
thread_binary="${ESKI_THREAD_BIN:-}"
threaded=0
if [ -n "$keyspace_threads$compute_threads" ]; then
	threaded=1
	if [ "$groups" != drivers ]; then
		echo "--keyspace-threads and --compute-threads apply to --group drivers alone" >&2
		exit 2
	fi
fi
ran=0
failures=()
left_out=()
item_groups=()
item_names=()
item_lines=()
phase=collect
work=""

test_dirs() {
	local root
	for root in src test tools; do
		if [ -d "$root" ]; then
			find "$root" -name '.*' -prune -o -type f -name '*_test.odin' -print | sed 's|/[^/]*$||'
		fi
	done | LC_ALL=C sort -u | grep -v -x -e test/storage -e test/slab || true
}

listed() {
	local wanted="$1" value="$2" part
	local -a parts
	IFS=, read -r -a parts <<<"$wanted"
	for part in "${parts[@]}"; do
		if [ "$part" = "$value" ]; then
			return 0
		fi
	done
	return 1
}

selected() {
	if [ -n "$groups" ] && ! listed "$groups" "$1"; then
		return 1
	fi
	if [ -n "$only" ] && ! listed "$only" "$2"; then
		return 1
	fi
	return 0
}

odin_test() {
	local mode="$1" dir="$2" log="$3" flags count
	case "$mode" in
		debug) flags="-debug" ;;
		sanitizer) flags="-debug -sanitize:address" ;;
		release) flags="-o:speed" ;;
	esac
	if "$ODIN" test "$dir" -thread-count:2 -define:ODIN_TEST_THREADS=1 $flags -out:"$work/odin-test" >"$log" 2>&1; then
		count="$(sed -n 's/^Finished \([0-9][0-9]*\) test.*/\1/p' "$log" | tail -n 1)"
		printf 'pass  %-14s %s (%s tests)\n' "$mode" "$dir" "${count:-0}"
		return 0
	fi
	return 1
}

ran_tests() {
	sed -n 's/^Ran \([0-9][0-9]*\) tests\{0,1\} in .*/\1/p' "$1" | tail -n 1
}

driver() {
	local label="$1" script="$2" log="$3" tests
	shift 3
	if python3 -B -I "$script" "$@" >"$log" 2>&1; then
		tests="$(ran_tests "$log")"
		printf 'pass  %-14s %s%s\n' "$label" "$script" "${tests:+ ($tests tests)}"
		return 0
	fi
	return 1
}

sanitized_driver() {
	local label="$1" script="$2" log="$3" reports variable options status=0 report tests
	local -a found
	shift 3
	reports="${log%.log}.reports"
	mkdir -p "$reports"
	if [ "$driver_sanitizer" = address ]; then
		variable=ASAN_OPTIONS
		options="halt_on_error=1:detect_leaks=1"
	else
		variable=TSAN_OPTIONS
		options="halt_on_error=1:second_deadlock_stack=1"
	fi
	if [ "$script" != test/compatibility/diagnostics.py ]; then
		options="$options:log_path=$reports/report"
	fi
	env "$variable=$options" python3 -B -I "$script" "$@" >"$log" 2>&1 || status=$?
	shopt -s nullglob
	found=("$reports"/report.*)
	shopt -u nullglob
	if [ "${#found[@]}" -gt 0 ]; then
		for report in "${found[@]}"; do
			printf 'sanitizer report of %s from process %s:\n' "$script" "${report##*.}" >&2
			head -n 200 "$report" >&2
		done
		printf '%s sanitizer reports\n' "${#found[@]}" >>"$log"
		return 1
	fi
	if [ "$status" = 0 ]; then
		tests="$(ran_tests "$log")"
		printf 'pass  %-14s %s%s\n' "$label" "$script" "${tests:+ ($tests tests)}"
		return 0
	fi
	return 1
}

takes_option() {
	grep -q -E "add_argument\(['\"]$2['\"]" "$1"
}

with_workers() {
	local path="$1" given=0
	shift
	threaded_args=()
	while [ "$#" -gt 0 ]; do
		if [ "$1" = --keyspace-threads ] && [ "$#" -ge 2 ]; then
			if [ "$2" = 0 ]; then
				return 2
			fi
			given=1
			threaded_args+=(--keyspace-threads "${keyspace_threads:-$2}")
			shift 2
			continue
		fi
		threaded_args+=("$1")
		shift
	done
	if [ "$given" = 0 ] && [ -n "$keyspace_threads" ] && takes_option "$path" --keyspace-threads; then
		threaded_args+=(--keyspace-threads "$keyspace_threads")
		given=1
	fi
	if [ -n "$compute_threads" ] && takes_option "$path" --compute-threads; then
		threaded_args+=(--compute-threads "$compute_threads")
		given=1
	fi
	[ "$given" = 1 ]
}

item() {
	local group="$1" label="$2" path="$3" kind="$4" runs=1
	shift 4
	local name="$label:$path" log
	if [ "$threaded" = 1 ]; then
		runs=0
		if [ "$group" = drivers ]; then
			if with_workers "$path" "$@"; then
				set -- "${threaded_args[@]}"
				runs=1
			elif [ "$?" = 1 ]; then
				runs=2
			fi
		fi
	fi
	if [ "$phase" = collect ]; then
		item_groups+=("$group")
		item_names+=("$name")
		if [ "$runs" = 1 ]; then
			item_lines+=("$group $name $*")
		fi
		return 0
	fi
	if ! selected "$group" "$name"; then
		return 0
	fi
	if [ "$runs" = 2 ]; then
		left_out+=("$name")
	fi
	if [ "$runs" != 1 ]; then
		return 0
	fi
	log="$work/$(printf '%s' "$name" | tr '/:+' '___').log"
	if "$kind" "$label" "$path" "$log" "$@"; then
		ran=$((ran + 1))
		return 0
	fi
	printf 'FAIL  %-14s %s\n' "$label" "$path"
	tail -n 40 "$log" >&2 || true
	failures+=("$name")
	return 0
}

script_item() {
	local label="$1" script="$2" part
	shift 2
	if [ "$driver_group" = drivers ]; then
		item drivers "$label" "$script" driver "$@"
		return 0
	fi
	for part in "$@"; do
		if [ "$part" = --server ]; then
			item "$driver_group" "$label$driver_suffix" "$script" sanitized_driver "$@"
			return 0
		fi
	done
}

items() {
	local mode dir
	for mode in debug sanitizer release; do
		while IFS= read -r dir; do
			item "$mode" "$mode" "$dir" odin_test
		done < <(test_dirs)
	done
	driver_items drivers "" "$server_binary" "${ESKI_TEST_SANITIZER:-none}"
	driver_items drivers-address -address "$address_binary" address
	driver_items drivers-thread -thread "$thread_binary" thread
	fuzz_items
}

fuzz_items() {
	local target
	for target in resp query json jsonpath vfilter snapshot changelog ship; do
		item fuzz "$target" test/fuzz/fuzz.py driver --target "$target" --runs "$((100000 * fuzz_scale))" --seed "${ESKI_FUZZ_SEED:-1}"
	done
	for target in memcached expression restore restore-sanitized aof snapshot-file; do
		item fuzz "wire-$target" test/fuzz/wire.py driver --target "$target" --server "$address_binary" --seed "${ESKI_FUZZ_SEED:-1}" --scale "$fuzz_scale"
	done
}

driver_items() {
	local script selected_binary
	driver_group="$1"
	driver_suffix="$2"
	driver_binary="$3"
	driver_sanitizer="$4"
	for script in test/*/run.py; do
		if [ ! -f "$script" ]; then
			continue
		fi
		if grep -q -e '--odin' "$script"; then
			script_item "debug+release" "$script" --odin "$ODIN"
		elif grep -q -e '--mode' "$script"; then
			script_item "debug" "$script" --mode debug
			script_item "release" "$script" --mode release
		elif grep -q -e '--server' "$script"; then
			selected_binary="$driver_binary"
			if [ "$driver_group" = drivers ] && [ "$script" = test/scripting/run.py ] && [ -z "${ESKI_TEST_BIN:-}" ]; then
				selected_binary="${ESKI_SCRIPTING_BIN:-$server_binary}"
			fi
			script_item "server" "$script" --server "$selected_binary"
		else
			script_item "debug+release" "$script"
		fi
	done

	script_item "managed-fixture" "test/conformance/test_managed_fixture.py"
	script_item "vector-set-normalisations" "test/vectorset/test_compare.py"
	script_item "search-normalisations" "test/search/test_compare.py"
	script_item "search-generator-guard" "test/search/test_generated.py"
	script_item "fuzz-seed-guard" "test/fuzz/test_seeds.py"
	script_item "sealed-file-opener" "test/compatibility/test_sealed_files.py"
	script_item "keyspace" "test/threading/keyspace.py" --server "$driver_binary"
	script_item "datatype-workers" "test/threading/full_keyspace.py" --server "$driver_binary"
	script_item "worker-features" "test/threading/features.py" --server "$driver_binary"
	script_item "vector-workers" "test/threading/vsim.py" --server "$driver_binary" --timeout 3600
	script_item "vector-kernels" "test/vectorset/kernel_paths.py" --server "$driver_binary"
	script_item "search-workers" "test/threading/search.py" --server "$driver_binary"
	script_item "search-scoped-replies" "test/search/scoped_capture.py" --server "$driver_binary"
	script_item "search-scoped-replies-workers" "test/search/scoped_capture.py" --server "$driver_binary" --compute-threads 2
	script_item "search-gate" "test/threading/search_gate.py" --odin "$ODIN"
	script_item "search-oracle-workers" "test/search/oracle.py" --server "$driver_binary" --port 0 --compute-threads 2 --seeds 1 --out "$work/search-oracle$driver_suffix"
	script_item "search-consistency-workers" "test/search/consistency.py" --server "$driver_binary" --port 0 --threads 2 --padding 80 --seeds 1 --modes off,labels,owners --steps 100 --out "$work/search-consistency$driver_suffix"
	script_item "memory-frontend" "test/compatibility/memory_threading.py" --server "$driver_binary"
	script_item "transport" "test/compatibility/transport.py" --server "$driver_binary"
	script_item "aof-manifest" "test/compatibility/aof_manifest.py" --server "$driver_binary"
	script_item "persistence" "test/compatibility/persistence_boundaries.py" --server "$driver_binary"
	script_item "request-lifecycle" "test/compatibility/request_lifecycle.py" --server "$driver_binary" --keyspace-threads 0
	script_item "request-workers" "test/compatibility/request_lifecycle.py" --server "$driver_binary" --keyspace-threads 2
	script_item "process-title" "test/compatibility/process_title.py" --server "$driver_binary"
	script_item "runtime-operations" "test/compatibility/runtime_operations.py" --server "$driver_binary"
	script_item "runtime-tuning" "test/compatibility/runtime_tuning.py" --server "$driver_binary"
	script_item "native-diagnostics" "test/compatibility/diagnostics.py" --server "$driver_binary" --sanitizer "$driver_sanitizer"
	script_item "propagation-errors-coordinator" "test/compatibility/propagation_errors.py" --server "$driver_binary" --keyspace-threads 0
	script_item "propagation-errors-workers" "test/compatibility/propagation_errors.py" --server "$driver_binary" --keyspace-threads 2
	script_item "server-defaults" "test/compatibility/server_defaults.py" --server "$driver_binary"
	script_item "client-metadata" "test/compatibility/client_metadata.py" --server "$driver_binary"
	script_item "lua-edges" "test/compatibility/lua_edges.py" --server "$driver_binary"
	script_item "field-expiry-reads" "test/compatibility/hfe_workers.py" --server "$driver_binary" --keyspace-threads 0
	script_item "field-expiry-worker-reads" "test/compatibility/hfe_workers.py" --server "$driver_binary" --keyspace-threads 2
	script_item "worker-metadata-coordinator" "test/compatibility/worker_metadata.py" --server "$driver_binary" --keyspace-threads 0
	script_item "worker-metadata-parallel" "test/compatibility/worker_metadata.py" --server "$driver_binary" --keyspace-threads 2
	script_item "field-expiry-aof" "test/compatibility/hfe_aof.py" --server "$driver_binary" --keyspace-threads 0
	script_item "field-expiry-workers" "test/compatibility/hfe_aof.py" --server "$driver_binary" --keyspace-threads 2
	script_item "field-expiry-aof-sealed" "test/compatibility/hfe_aof.py" --server "$driver_binary" --keyspace-threads 0 --sealed
	script_item "server-parity" "test/compatibility/server_parity.py" --server "$driver_binary" --keyspace-threads 0
	script_item "server-parity-workers" "test/compatibility/server_parity.py" --server "$driver_binary" --keyspace-threads 2
	script_item "datatype-parity" "test/compatibility/datatype_parity.py" --server "$driver_binary" --keyspace-threads 0
	script_item "datatype-parity-workers" "test/compatibility/datatype_parity.py" --server "$driver_binary" --keyspace-threads 2
	script_item "lua-debugger" "test/scripting/debugger.py" --server "$driver_binary"
	script_item "labels-coordinator" "test/compatibility/labels_subjects.py" --server "$driver_binary" --keyspace-threads 0
	script_item "labels-workers" "test/compatibility/labels_subjects.py" --server "$driver_binary" --keyspace-threads 2
	script_item "owners-coordinator" "test/compatibility/owners_subjects.py" --server "$driver_binary" --keyspace-threads 0
	script_item "owners-workers" "test/compatibility/owners_subjects.py" --server "$driver_binary" --keyspace-threads 2
	script_item "owners-keyspace-coordinator" "test/compatibility/owners_keyspace.py" --server "$driver_binary" --keyspace-threads 0
	script_item "owners-keyspace-workers" "test/compatibility/owners_keyspace.py" --server "$driver_binary" --keyspace-threads 2
	script_item "owners-compact-coordinator" "test/compatibility/owners_compact.py" --server "$driver_binary" --keyspace-threads 0
	script_item "owners-compact-workers" "test/compatibility/owners_compact.py" --server "$driver_binary" --keyspace-threads 2
	script_item "labels-keyspace-coordinator" "test/compatibility/labels_keyspace.py" --server "$driver_binary" --keyspace-threads 0
	script_item "labels-keyspace-workers" "test/compatibility/labels_keyspace.py" --server "$driver_binary" --keyspace-threads 2
	script_item "labels-persistence-coordinator" "test/compatibility/labels_persistence.py" --server "$driver_binary" --keyspace-threads 0
	script_item "labels-persistence-workers" "test/compatibility/labels_persistence.py" --server "$driver_binary" --keyspace-threads 2
	script_item "owners-persistence-coordinator" "test/compatibility/owners_persistence.py" --server "$driver_binary" --keyspace-threads 0
	script_item "owners-persistence-workers" "test/compatibility/owners_persistence.py" --server "$driver_binary" --keyspace-threads 2
	script_item "search-definitions" "test/compatibility/search_definitions.py" --server "$driver_binary"
	script_item "search-maintenance-coordinator" "test/compatibility/search_maintenance.py" --server "$driver_binary" --keyspace-threads 0
	script_item "search-maintenance-workers" "test/compatibility/search_maintenance.py" --server "$driver_binary" --keyspace-threads 2
	script_item "search-expiry-coordinator" "test/compatibility/search_expiry.py" --server "$driver_binary" --keyspace-threads 0
	script_item "search-expiry-workers" "test/compatibility/search_expiry.py" --server "$driver_binary" --keyspace-threads 2
	script_item "hash-search-coordinator" "test/compatibility/hash_search.py" --server "$driver_binary" --keyspace-threads 0
	script_item "hash-search-workers" "test/compatibility/hash_search.py" --server "$driver_binary" --keyspace-threads 2
	script_item "search-pipeline-coordinator" "test/compatibility/search_pipeline.py" --server "$driver_binary" --keyspace-threads 0
	script_item "search-pipeline-workers" "test/compatibility/search_pipeline.py" --server "$driver_binary" --keyspace-threads 2
	script_item "search-advanced-coordinator" "test/compatibility/search_advanced.py" --server "$driver_binary" --keyspace-threads 0
	script_item "search-advanced-workers" "test/compatibility/search_advanced.py" --server "$driver_binary" --keyspace-threads 2
	script_item "search-edges-coordinator" "test/compatibility/search_edges.py" --server "$driver_binary" --keyspace-threads 0
	script_item "search-edges-workers" "test/compatibility/search_edges.py" --server "$driver_binary" --keyspace-threads 2
	script_item "json-coordinator" "test/compatibility/json_commands.py" --server "$driver_binary" --keyspace-threads 0
	script_item "json-workers" "test/compatibility/json_commands.py" --server "$driver_binary" --keyspace-threads 2
	script_item "json-search-coordinator" "test/compatibility/json_search.py" --server "$driver_binary" --keyspace-threads 0
	script_item "json-search-workers" "test/compatibility/json_search.py" --server "$driver_binary" --keyspace-threads 2
	script_item "search-persistence" "test/compatibility/search_persistence.py" --server "$driver_binary"
	script_item "search-quota" "test/compatibility/search_quota.py" --server "$driver_binary"
	script_item "kill-matrix" "test/compatibility/kill_matrix.py" --server "$driver_binary"
	script_item "change-log-coordinator" "test/compatibility/change_log.py" --server "$driver_binary" --keyspace-threads 0
	script_item "change-log-workers" "test/compatibility/change_log.py" --server "$driver_binary" --keyspace-threads 2 PlainServer
	script_item "change-log-ship" "test/compatibility/change_log_ship.py" --server "$driver_binary" --keyspace-threads 0
	script_item "change-log-ship-sealed" "test/compatibility/change_log_ship.py" --server "$driver_binary" --keyspace-threads 0 --sealed
	script_item "change-log-faults" "test/compatibility/change_log_faults.py" --server "$driver_binary" --keyspace-threads 0
	script_item "change-log-faults-sealed" "test/compatibility/change_log_faults.py" --server "$driver_binary" --keyspace-threads 0 --sealed
	script_item "change-log-standby" "test/compatibility/change_log_standby.py" --server "$driver_binary" --keyspace-threads 0
	script_item "change-log-standby-workers" "test/compatibility/change_log_standby.py" --server "$driver_binary" --keyspace-threads 2 \
		Follow.test_a_plain_standby_reaches_the_state_of_its_primary ReadOnly.test_every_write_is_refused_on_a_plain_standby \
		Hooks.test_applied_plain_records_reach_waiting_clients
	script_item "change-log-replay" "test/compatibility/change_log_replay.py" --server "$driver_binary" --keyspace-threads 0
	script_item "change-log-replay-sealed" "test/compatibility/change_log_replay.py" --server "$driver_binary" --keyspace-threads 0 --sealed
	script_item "expiry-log-bytes" "test/compatibility/expiry_log_bytes.py" --server "$driver_binary"
	script_item "expiry-log-bytes-sealed" "test/compatibility/expiry_log_bytes.py" --server "$driver_binary" --sealed
	script_item "encryption" "test/compatibility/encryption.py" --server "$driver_binary" --keyspace-threads 0
	script_item "labelled-log" "test/compatibility/labelled_log.py" --server "$driver_binary" --keyspace-threads 0
	script_item "labelled-log-sealed" "test/compatibility/labelled_log.py" --server "$driver_binary" --keyspace-threads 0 --sealed
	script_item "labelled-aof" "test/compatibility/labelled_aof.py" --server "$driver_binary" --keyspace-threads 0
	script_item "labelled-aof-sealed" "test/compatibility/labelled_aof.py" --server "$driver_binary" --keyspace-threads 0 --sealed
	script_item "labelled-rejects" "test/compatibility/labelled_rejects.py" --server "$driver_binary" --keyspace-threads 0
	script_item "labelled-twins" "test/compatibility/labelled_twins.py" --server "$driver_binary" --keyspace-threads 0
	script_item "labelled-twins-sealed" "test/compatibility/labelled_twins.py" --server "$driver_binary" --keyspace-threads 0 --sealed
	script_item "slab-spill-coordinator" "test/slab/spill.py" --server "$driver_binary" --sanitizer "$driver_sanitizer" --keyspace-threads 0
	script_item "slab-spill-workers" "test/slab/spill.py" --server "$driver_binary" --sanitizer "$driver_sanitizer" --keyspace-threads 2
	script_item "value-types-coordinator" "test/compatibility/value_types.py" --server "$driver_binary" --keyspace-threads 0
	script_item "value-types-workers" "test/compatibility/value_types.py" --server "$driver_binary" --keyspace-threads 2
	script_item "table-release-coordinator" "test/compatibility/table_release.py" --server "$driver_binary" --keyspace-threads 0
	script_item "table-release-workers" "test/compatibility/table_release.py" --server "$driver_binary" --keyspace-threads 2
	script_item "direct-sets-coordinator" "test/compatibility/direct_sets.py" --server "$driver_binary" --keyspace-threads 0
	script_item "direct-sets-workers" "test/compatibility/direct_sets.py" --server "$driver_binary" --keyspace-threads 2
	script_item "direct-zsets-coordinator" "test/compatibility/direct_zsets.py" --server "$driver_binary" --keyspace-threads 0
	script_item "direct-zsets-workers" "test/compatibility/direct_zsets.py" --server "$driver_binary" --keyspace-threads 2
	script_item "direct-hashes-coordinator" "test/compatibility/direct_hashes.py" --server "$driver_binary" --keyspace-threads 0
	script_item "direct-hashes-workers" "test/compatibility/direct_hashes.py" --server "$driver_binary" --keyspace-threads 2
}

items
duplicates="$(printf '%s\n' "${item_names[@]}" | LC_ALL=C sort | uniq -d)"
if [ -n "$duplicates" ]; then
	echo "item names repeat: $duplicates" >&2
	exit 2
fi
if [ "$list" = 1 ] && [ "$threaded" = 1 ]; then
	printf '%s\n' "${item_lines[@]}"
	exit 0
fi
if [ "$list" = 1 ]; then
	for index in "${!item_names[@]}"; do
		printf '%s %s\n' "${item_groups[$index]}" "${item_names[$index]}"
	done
	exit 0
fi
unknown=()
if [ -n "$groups" ]; then
	IFS=, read -r -a wanted <<<"$groups"
	for part in "${wanted[@]}"; do
		listed "debug,sanitizer,release,drivers,drivers-address,drivers-thread,fuzz" "$part" || unknown+=("group $part")
	done
fi
if [ -n "$only" ]; then
	known="$(IFS=,; printf '%s' "${item_names[*]}")"
	IFS=, read -r -a wanted <<<"$only"
	for part in "${wanted[@]}"; do
		listed "$known" "$part" || unknown+=("item $part")
	done
fi
if [ "${#unknown[@]}" -gt 0 ]; then
	printf 'unknown %s\n' "${unknown[@]}" >&2
	exit 2
fi

bash tools/build_lua.sh all
bash tools/build_diagnostics.sh all

work="$(mktemp -d "${TMPDIR:-/tmp}/eski-packages.XXXXXX")"
trap 'rm -rf "$work"' EXIT
for sanitizer in address thread; do
	needed=0
	for index in "${!item_names[@]}"; do
		group="${item_groups[$index]}"
		if { [ "$group" = "drivers-$sanitizer" ] || { [ "$sanitizer" = address ] && [ "$group" = fuzz ] && [[ "${item_names[$index]}" == wire-* ]]; }; } && selected "$group" "${item_names[$index]}"; then
			needed=1
			break
		fi
	done
	if [ "$needed" = 0 ]; then
		continue
	fi
	if [ "$sanitizer" = address ]; then binary="$address_binary"; mode=sanitizer; else binary="$thread_binary"; mode=thread-sanitizer; fi
	if [ -n "$binary" ]; then
		if [ ! -f "$binary" ] || [ ! -x "$binary" ]; then
			echo "the $sanitizer sanitizer server $binary is not an executable file" >&2
			exit 1
		fi
	else
		binary="$work/eski-$sanitizer"
		if ! bash build.sh "$mode" "$binary" >"$work/build-$sanitizer.log" 2>&1; then
			tail -n 40 "$work/build-$sanitizer.log" >&2
			echo "./build.sh $mode failed" >&2
			exit 1
		fi
		echo "built the $sanitizer sanitizer server with ./build.sh $mode"
	fi
	if [ "$sanitizer" = address ]; then address_binary="$binary"; else thread_binary="$binary"; fi
done
phase=run
items

if [ "$threaded" = 1 ]; then
	echo "with ${keyspace_threads:-the default} keyspace threads and ${compute_threads:-the default} compute threads; ${#left_out[@]} drivers take no thread option and did not run:"
	if [ "${#left_out[@]}" -gt 0 ]; then
		printf 'without workers %s\n' "${left_out[@]}"
	fi
fi
if [ "${#failures[@]}" -gt 0 ]; then
	echo "${#failures[@]} of $((ran + ${#failures[@]})) runs failed:"
	printf 'failed %s\n' "${failures[@]}"
	exit 1
fi
if [ "$ran" -eq 0 ]; then
	if [ -n "$groups$only" ]; then
		echo "no item selected"
		exit 1
	fi
	echo "no test packages found yet"
elif [ -n "$groups$only" ]; then
	echo "all selected packages passed ($ran runs)"
else
	echo "all packages passed ($ran runs)"
fi
