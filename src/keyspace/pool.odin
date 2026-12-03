package keyspace

import "base:intrinsics"
import "base:runtime"
import "core:sync"
import "core:sys/linux"
import "core:thread"
import "../sysclock"

CAPACITY :: 64
MAX_WORKERS :: 64

#assert(MAX_WORKERS <= 64)

Op :: enum u8 {
	Get,
	Set,
	Custom,
}

Job_State :: enum u32 {
	Idle,
	Admitted,
	Queued,
	Running,
	Completed,
}

Value :: struct {
	pool:       ^Pool,
	refs:       u64,
	bytes:      []u8,
	allocation: []u8,
}

Record :: struct {
	db:          int,
	key:         string,
	owner:       int,
	exists:      bool,
	value:       ^Value,
	clock:       u32,
	changed:     bool,
	value_changed: bool,
	string_copy: bool,
	expire_at:   i64,
	encoding:    u8,
	kind:        u8,
	object:      rawptr,
	hash_minimum: u64,
	object_charge: int,
	object_destroy: proc "contextless" (object: rawptr),
	touched:     bool,
	pool:        ^Pool,
	allocation:  []u8,
}

Job :: struct {
	record:       ^Record,
	op:           Op,
	value:        ^Value,
	clock:        u32,
	touch:        bool,
	data:         rawptr,
	result:       ^Value,
	result_found: bool,
	elapsed_ns:   i64,
	state:        Job_State,
	records:      []^Record,
	executor:     proc "contextless" (job: ^Job),
	context_executor: proc(job: ^Job),
	participants: int,
	arrived:      int,
	departed:     int,
	executed:     bool,
	abort:        bool,
	cancelled:    bool,
	batchable:    bool,
}

@(private)
Shard :: struct {
	ready:  sync.Cond,
	queued: [CAPACITY]^Job,
	head:   int,
	len:    int,
	parked: bool,
	output_seen: u64,
}

Pool :: struct {
	mutex:        sync.Mutex,
	quiescent:    sync.Cond,
	rendezvous:   sync.Cond,
	shards:       [MAX_WORKERS]Shard,
	threads:      [MAX_WORKERS]^thread.Thread,
	worker_enter: proc(),
	worker_leave: proc(),
	input_work:   proc(rawptr),
	input_data:   rawptr,
	input_waiting: bool,
	output_work:  proc(rawptr),
	output_data:  rawptr,
	output_epoch: u64,
	output_active: int,
	output_waiting: bool,
	crowded:      bool,
	assertion_failure: runtime.Assertion_Failure_Proc,
	configured:   int,
	nthreads:     int,
	parked:       int,
	pausing:      int,
	queued:       int,
	running:      int,
	initialized:  bool,
	accepting:    bool,
	paused:       bool,
	stopping:     bool,
	halted:       bool,
	fd:           linux.Fd,
	completed:    [CAPACITY]^Job,
	done_head:    int,
	done_len:     int,
	outstanding:  int,
	records:      int,
	memory_limit: int,
	memory_bytes: int,
	owed:         u64,
	signals:      u64,
	attention_lead: [7]u64,
	attention:    u64,
	attention_tail: [7]u64,
	output_attention: u64,
	output_attention_tail: [7]u64,
}

INPUT_LINGER_NS :: 50_000
INPUT_LINGER_TURNS :: 1024
INPUT_LINGER_SPINS :: 32
AFFINITY_WORDS :: 16

@(private)
Allocation_Header :: struct {
	pool:     ^Pool,
	charge:   int,
	size:     int,
	reserved: uintptr,
}

#assert(size_of(Allocation_Header) % 16 == 0)
#assert(align_of(Value) <= 16)
#assert(align_of(Record) <= 16)

@(private = "file")
clock_ns :: proc "contextless" () -> i64 {
	ts, _ := sysclock.monotonic()
	return i64(ts.time_sec) * 1_000_000_000 + i64(ts.time_nsec)
}

memory_used :: proc "contextless" (p: ^Pool) -> int {
	return intrinsics.atomic_load_explicit(&p.memory_bytes, .Acquire) if p != nil else 0
}

allocation_charge :: #force_inline proc "contextless" (size: int, reservation := 0) -> int {
	if size <= 0 || size > max(int) - size_of(Allocation_Header) || reservation < 0 || reservation > max(int) - size_of(Allocation_Header) - size {
		return 0
	}
	return size + size_of(Allocation_Header) + reservation
}

budget :: #force_inline proc "contextless" (p: ^Pool) -> (limit: int, initialized: bool) {
	initialized = intrinsics.atomic_load_explicit(&p.initialized, .Acquire)
	limit = intrinsics.atomic_load_explicit(&p.memory_limit, .Acquire)
	return
}

allocate :: proc "contextless" (p: ^Pool, size: int, reservation := 0) -> []u8 {
	charge := allocation_charge(size, reservation)
	if p == nil || charge == 0 { return nil }
	limit, initialized := budget(p)
	if !initialized || charge > limit {
		return nil
	}
	used := intrinsics.atomic_load_explicit(&p.memory_bytes, .Relaxed)
	for {
		if used > limit - charge {
			return nil
		}
		previous, ok := intrinsics.atomic_compare_exchange_weak_explicit(&p.memory_bytes, used, used + charge, .Acq_Rel, .Relaxed)
		if ok {
			break
		}
		used = previous
	}
	base := runtime.heap_alloc(size + size_of(Allocation_Header), false)
	if base == nil {
		intrinsics.atomic_sub_explicit(&p.memory_bytes, charge, .Release)
		return nil
	}
	header := cast(^Allocation_Header)base
	header^ = Allocation_Header{pool = p, charge = charge, size = size}
	payload := cast([^]u8)(uintptr(base) + uintptr(size_of(Allocation_Header)))
	return payload[:size]
}

free :: proc "contextless" (p: ^Pool, region: []u8) -> bool {
	if len(region) == 0 {
		return true
	}
	if p == nil {
		return false
	}
	header := cast(^Allocation_Header)(uintptr(raw_data(region)) - uintptr(size_of(Allocation_Header)))
	if header.pool != p || header.size != len(region) {
		return false
	}
	charge := header.charge
	runtime.heap_free(header)
	intrinsics.atomic_sub_explicit(&p.memory_bytes, charge, .Release)
	return true
}

value_new :: proc "contextless" (p: ^Pool, bytes: []u8) -> ^Value {
	if len(bytes) > max(int) - size_of(Value) {
		return nil
	}
	region := allocate(p, size_of(Value) + len(bytes))
	if len(region) == 0 {
		return nil
	}
	v := cast(^Value)raw_data(region)
	v^ = Value{pool = p, refs = 1, bytes = region[size_of(Value):], allocation = region}
	if len(bytes) > 0 {
		intrinsics.mem_copy_non_overlapping(raw_data(v.bytes), raw_data(bytes), len(bytes))
	}
	return v
}

value_data :: proc "contextless" (v: ^Value) -> []u8 {
	return v.bytes if v != nil else nil
}

value_retain :: proc "contextless" (v: ^Value) -> ^Value {
	if v != nil {
		intrinsics.atomic_add_explicit(&v.refs, 1, .Relaxed)
	}
	return v
}

value_release :: proc "contextless" (v: ^Value) {
	if v == nil {
		return
	}
	if intrinsics.atomic_sub_explicit(&v.refs, 1, .Acq_Rel) == 1 {
		p := v.pool
		region := v.allocation
		free(p, region)
	}
}

record_key :: #force_inline proc "contextless" (r: ^Record, length: int) -> []u8 {
	return (cast([^]u8)(uintptr(r) + size_of(Record)))[:length]
}

record_prefetch :: #force_inline proc "contextless" (r: ^Record, length: int) {
	first := uintptr(r) &~ 63
	last := uintptr(r) + size_of(Record) + uintptr(max(length, 1)) - 1
	for line := first; line <= last && line < first + 4 * 64; line += 64 {
		intrinsics.prefetch_read_data(rawptr(line), 3)
	}
}

record_new :: proc "contextless" (p: ^Pool, db: int, key: []u8, owner: int, exists: bool, seed: []u8, lru: u32) -> ^Record {
	if p == nil || db < 0 || owner < 0 || len(key) > max(int) - size_of(Record) {
		return nil
	}
	sync.mutex_lock(&p.mutex)
	valid := p.initialized && owner < p.configured
	sync.mutex_unlock(&p.mutex)
	if !valid {
		return nil
	}
	region := allocate(p, size_of(Record) + len(key))
	if len(region) == 0 {
		return nil
	}
	seed_value: ^Value
	if exists {
		seed_value = value_new(p, seed)
		if seed_value == nil {
			free(p, region)
			return nil
		}
	}
	r := cast(^Record)raw_data(region)
	key_bytes := region[size_of(Record):]
	if len(key) > 0 {
		intrinsics.mem_copy_non_overlapping(raw_data(key_bytes), raw_data(key), len(key))
	}
	r^ = Record{db = db, key = transmute(string)key_bytes, owner = owner, exists = exists, value = seed_value, clock = lru, pool = p, allocation = region}
	sync.mutex_lock(&p.mutex)
	p.records += 1
	sync.mutex_unlock(&p.mutex)
	return r
}

record_free :: proc "contextless" (p: ^Pool, r: ^Record) -> bool {
	if r == nil {
		return true
	}
	if p == nil || r.pool != p {
		return false
	}
	sync.mutex_lock(&p.mutex)
	if !p.paused || p.accepting || p.queued != 0 || p.running != 0 || p.outstanding != 0 {
		sync.mutex_unlock(&p.mutex)
		return false
	}
	p.records -= 1
	sync.mutex_unlock(&p.mutex)
	value_release(r.value)
	record_object_clear(r)
	region := r.allocation
	return free(p, region)
}

@(private = "file")
execute_job :: proc(job: ^Job) {
	if job.op == .Custom {
		if job.context_executor != nil { job.context_executor(job) } else { job.executor(job) }
		return
	}
	r := job.record
	switch job.op {
	case .Get:
		job.result_found = r.exists
		if r.exists {
			job.result = value_retain(r.value)
			if job.touch {
				r.clock = job.clock
				r.touched = true
			}
		}
	case .Custom:
	case .Set:
		old := r.value
		created := !r.exists
		r.value = value_retain(job.value)
		r.exists = true
		r.changed = true
		r.value_changed = true
		if created || job.touch {
			r.clock = job.clock
			r.touched = true
		}
		value_release(old)
		job.result_found = true
	}
}

@(private = "file")
idle :: proc "contextless" (p: ^Pool) -> bool {
	return p.input_work == nil && p.queued == 0 && p.running == 0 && p.parked == p.nthreads
}

@(private = "file")
notify_completion :: proc "contextless" (fd: linux.Fd) {
	one := u64(1)
	for {
		_, err := linux.write(fd, ([^]u8)(&one)[:size_of(one)])
		if err != .EINTR {
			return
		}
	}
}

@(private = "file")
worker_batch :: proc(p: ^Pool, shard: ^Shard) {
	jobs: [16]^Job = ---
	count := 0
	for count < min(shard.len, len(jobs)) {
		slot := (shard.head + count) % CAPACITY
		job := shard.queued[slot]
		if !job.batchable { break }
		jobs[count] = job
		shard.queued[slot] = nil
		count += 1
	}
	shard.head = (shard.head + count) % CAPACITY
	shard.len -= count
	p.queued -= count
	p.running += 1
	halted := p.halted
	sync.mutex_unlock(&p.mutex)
	for job in jobs[:count] {
		intrinsics.atomic_store_explicit(&job.state, .Running, .Release)
		job.arrived = 1
		job.cancelled = halted
		start := clock_ns()
		if !halted { execute_job(job) }
		job.elapsed_ns = max(clock_ns() - start, 0)
		job.executed = true
		job.departed = 1
		if job.abort && !halted {
			sync.mutex_lock(&p.mutex)
			p.halted = true
			sync.mutex_unlock(&p.mutex)
			halted = true
		}
	}
	sync.mutex_lock(&p.mutex)
	notify := p.done_len == 0
	for job in jobs[:count] {
		p.completed[(p.done_head + p.done_len) % CAPACITY] = job
		p.done_len += 1
		intrinsics.atomic_store_explicit(&job.state, .Completed, .Release)
	}
	p.running -= 1
	sync.mutex_unlock(&p.mutex)
	if notify { notify_completion(p.fd) }
}

@(private = "file")
affinity_crowded :: proc "contextless" (threads: int) -> bool {
	mask: [AFFINITY_WORDS]u64
	size, err := linux.sched_getaffinity(0, size_of(mask), &mask)
	if err != .NONE || size <= 0 { return false }
	cpus := 0
	for word in mask { cpus += int(intrinsics.count_ones(word)) }
	return cpus > 0 && cpus < threads
}

crowded :: #force_inline proc "contextless" (p: ^Pool) -> bool {
	return p.crowded
}

input_linger :: proc "contextless" (p: ^Pool, seen: u64, word: ^u64 = nil) {
	watched := word if word != nil else &p.attention
	start := clock_ns()
	for _ in 0 ..< INPUT_LINGER_TURNS {
		for _ in 0 ..< INPUT_LINGER_SPINS {
			if intrinsics.atomic_load_explicit(watched, .Acquire) != seen { return }
			intrinsics.cpu_relax()
		}
		if clock_ns() - start >= INPUT_LINGER_NS { return }
		linux.sched_yield()
	}
}

@(private = "file")
worker_main :: proc(t: ^thread.Thread) {
	context.allocator = runtime.heap_allocator()
	context.temp_allocator = runtime.nil_allocator()
	p := cast(^Pool)t.data
	context.assertion_failure_proc = p.assertion_failure if p.assertion_failure != nil else context.assertion_failure_proc
	if p.worker_enter != nil { p.worker_enter() }
	defer { if p.worker_leave != nil { p.worker_leave() } }
	shard := &p.shards[t.user_index]
	for {
		sync.mutex_lock(&p.mutex)
		for shard.len == 0 && !(t.user_index == 0 && p.input_work != nil) && !(p.output_work != nil && shard.output_seen != p.output_epoch) && !p.stopping {
			if !shard.parked {
				shard.parked = true
				p.parked += 1
				if p.pausing > 0 && idle(p) {
					sync.cond_broadcast(&p.quiescent)
				}
			}
			sync.cond_wait(&shard.ready, &p.mutex)
		}
		if shard.parked {
			shard.parked = false
			p.parked -= 1
		}
		if t.user_index == 0 && p.input_work != nil {
			work, data := p.input_work, p.input_data
			sync.mutex_unlock(&p.mutex)
			work(data)
			sync.mutex_lock(&p.mutex)
			p.input_work, p.input_data = nil, nil
			if p.input_waiting { sync.cond_broadcast(&p.quiescent) }
			seen := intrinsics.atomic_load_explicit(&p.attention, .Acquire)
			linger := shard.len == 0 && p.pausing == 0 && !p.stopping && !p.crowded
			sync.mutex_unlock(&p.mutex)
			if linger { input_linger(p, seen) }
			continue
		}
		if p.output_work != nil && shard.output_seen != p.output_epoch {
			shard.output_seen = p.output_epoch
			work, data := p.output_work, p.output_data
			p.output_active += 1
			sync.mutex_unlock(&p.mutex)
			work(data)
			sync.mutex_lock(&p.mutex)
			p.output_active -= 1
			if p.output_active == 0 && p.output_waiting { sync.cond_broadcast(&p.quiescent) }
			word := &p.attention if t.user_index == 0 else &p.output_attention
			seen := intrinsics.atomic_load_explicit(word, .Acquire)
			linger := shard.len == 0 && p.pausing == 0 && !p.stopping && !p.crowded
			sync.mutex_unlock(&p.mutex)
			if linger { input_linger(p, seen, word) }
			continue
		}
		if shard.len == 0 {
			sync.mutex_unlock(&p.mutex)
			return
		}
		if p.configured == 1 && shard.len > 1 && shard.queued[shard.head].batchable && shard.queued[(shard.head + 1) % CAPACITY].batchable {
			worker_batch(p, shard)
			continue
		}
		job := shard.queued[shard.head]
		shard.queued[shard.head] = nil
		shard.head = (shard.head + 1) % CAPACITY
		shard.len -= 1
		p.queued -= 1
		p.running += 1
		intrinsics.atomic_store_explicit(&job.state, .Running, .Release)
		job.arrived += 1
		leader := job.arrived == job.participants
		if leader {
			job.cancelled = p.halted
			sync.mutex_unlock(&p.mutex)
			start := clock_ns()
			if !job.cancelled { execute_job(job) }
			job.elapsed_ns = max(clock_ns() - start, 0)
			sync.mutex_lock(&p.mutex)
			if job.abort { p.halted = true }
			job.executed = true
			if job.participants > 1 {
				sync.cond_broadcast(&p.rendezvous)
			}
		} else {
			for !job.executed {
				sync.cond_wait(&p.rendezvous, &p.mutex)
			}
		}
		job.departed += 1
		p.running -= 1
		complete := job.departed == job.participants
		notify := complete && p.done_len == 0
		if complete {
			p.completed[(p.done_head + p.done_len) % CAPACITY] = job
			p.done_len += 1
			intrinsics.atomic_store_explicit(&job.state, .Completed, .Release)
		}
		sync.mutex_unlock(&p.mutex)
		if notify {
			notify_completion(p.fd)
		}
	}
}

init :: proc(p: ^Pool, workers, max_memory: int, worker_enter: proc() = nil, worker_leave: proc() = nil, assertion_failure: runtime.Assertion_Failure_Proc = nil) -> bool {
	if p == nil || workers < 1 || workers > MAX_WORKERS || max_memory < 0 {
		return false
	}
	sync.mutex_lock(&p.mutex)
	if p.initialized || p.nthreads != 0 || p.outstanding != 0 || p.records != 0 || memory_used(p) != 0 {
		sync.mutex_unlock(&p.mutex)
		return false
	}
	fd, err := linux.eventfd(0, {.CLOEXEC, .NONBLOCK})
	if err != .NONE {
		sync.mutex_unlock(&p.mutex)
		return false
	}
	p.fd = fd
	p.configured = workers
	p.crowded = affinity_crowded(workers + 1)
	intrinsics.atomic_store_explicit(&p.memory_limit, max_memory, .Release)
	p.worker_enter = worker_enter
	p.worker_leave = worker_leave
	p.assertion_failure = assertion_failure
	intrinsics.atomic_store_explicit(&p.initialized, true, .Release)
	p.paused = true
	intrinsics.atomic_store_explicit(&p.accepting, false, .Release)
	p.stopping = false
	sync.mutex_unlock(&p.mutex)
	if !resume(p) {
		destroy(p)
		return false
	}
	return true
}

resume :: proc(p: ^Pool) -> bool {
	if p == nil {
		return false
	}
	if intrinsics.atomic_load_explicit(&p.accepting, .Acquire) {
		return true
	}
	sync.mutex_lock(&p.mutex)
	if !p.initialized || !p.paused && !p.accepting {
		sync.mutex_unlock(&p.mutex)
		return false
	}
	if p.accepting {
		sync.mutex_unlock(&p.mutex)
		return true
	}
	workers := p.configured
	if p.nthreads != 0 {
		p.paused = false
		p.halted = false
		intrinsics.atomic_store_explicit(&p.accepting, true, .Release)
		sync.mutex_unlock(&p.mutex)
		return true
	}
	p.stopping = false
	sync.mutex_unlock(&p.mutex)
	for i in 0 ..< workers {
		t := thread.create(worker_main, name = "eski-keyspace")
		if t == nil {
			stop(p)
			return false
		}
		t.data = p
		t.user_index = i
		sync.mutex_lock(&p.mutex)
		p.threads[i] = t
		p.nthreads = i + 1
		sync.mutex_unlock(&p.mutex)
		thread.start(t)
	}
	sync.mutex_lock(&p.mutex)
	p.paused = false
	p.halted = false
	intrinsics.atomic_store_explicit(&p.accepting, true, .Release)
	sync.mutex_unlock(&p.mutex)
	return true
}

start_input :: proc "contextless" (p: ^Pool, work: proc(rawptr), data: rawptr, wake := true) -> bool {
	sync.mutex_lock(&p.mutex)
	defer sync.mutex_unlock(&p.mutex)
	shard := &p.shards[0]
	if p.nthreads == 0 || p.stopping || p.pausing > 0 || p.halted || !p.accepting && !p.paused ||
	   p.outstanding != 0 || p.input_work != nil || work == nil || shard.parked && !wake {
		return false
	}
	p.input_work, p.input_data = work, data
	intrinsics.atomic_add_explicit(&p.attention, 1, .Release)
	if shard.parked {
		shard.parked = false
		p.parked -= 1
		sync.cond_signal(&shard.ready)
	}
	return true
}

join_input :: proc "contextless" (p: ^Pool) {
	sync.mutex_lock(&p.mutex)
	defer sync.mutex_unlock(&p.mutex)
	for p.input_work != nil {
		p.input_waiting = true
		sync.cond_wait(&p.quiescent, &p.mutex)
	}
	p.input_waiting = false
}

start_output :: proc "contextless" (p: ^Pool, work: proc(rawptr), data: rawptr, helpers: int) -> bool {
	sync.mutex_lock(&p.mutex)
	defer sync.mutex_unlock(&p.mutex)
	if p.nthreads == 0 || p.crowded || p.stopping || p.pausing > 0 || p.halted || !p.accepting && !p.paused ||
	   p.input_work != nil || p.output_work != nil || p.output_active != 0 || work == nil {
		return false
	}
	p.output_epoch += 1
	p.output_work, p.output_data = work, data
	intrinsics.atomic_add_explicit(&p.attention, 1, .Release)
	intrinsics.atomic_add_explicit(&p.output_attention, 1, .Release)
	missing := helpers - (p.nthreads - p.parked)
	for index in 0 ..< p.nthreads {
		if missing <= 0 { break }
		shard := &p.shards[index]
		if shard.parked {
			shard.parked = false
			p.parked -= 1
			sync.cond_signal(&shard.ready)
			missing -= 1
		}
	}
	return true
}

join_output :: proc "contextless" (p: ^Pool) {
	sync.mutex_lock(&p.mutex)
	defer sync.mutex_unlock(&p.mutex)
	p.output_work, p.output_data = nil, nil
	for p.output_active != 0 {
		p.output_waiting = true
		sync.cond_wait(&p.quiescent, &p.mutex)
	}
	p.output_waiting = false
}

submit :: proc "contextless" (p: ^Pool, job: ^Job) -> bool {
	if p == nil || job == nil {
		return false
	}
	_, claimed := intrinsics.atomic_compare_exchange_strong_explicit(&job.state, .Idle, .Admitted, .Acquire, .Relaxed)
	if !claimed {
		return false
	}
	sync.mutex_lock(&p.mutex)
	r := job.record
	valid := p.accepting && !p.halted && p.outstanding < CAPACITY && r != nil && r.pool == p && r.owner >= 0 && r.owner < p.configured && job.result == nil
	owners: [MAX_WORKERS]bool
	if valid {
		owners[r.owner] = true
	}
	if job.op == .Set {
		valid = valid && job.value != nil && job.value.pool == p
	} else if job.op == .Get {
		valid = valid && job.value == nil
	} else if job.op == .Custom {
		valid = valid && (job.executor != nil || job.context_executor != nil) && len(job.records) > 0 && job.value == nil
		for record in job.records {
			if record == nil || record.pool != p || record.owner < 0 || record.owner >= p.configured {
				valid = false
				break
			}
			owners[record.owner] = true
		}
	} else {
		valid = false
	}
	if !valid {
		sync.mutex_unlock(&p.mutex)
		intrinsics.atomic_store_explicit(&job.state, .Idle, .Release)
		return false
	}
	job.result_found = false
	job.elapsed_ns = 0
	job.participants = 0
	job.arrived = 0
	job.departed = 0
	job.executed = false
	job.abort = false
	job.cancelled = false
	wake: u64
	others := false
	for owned, owner in owners[:p.configured] {
		if !owned {
			continue
		}
		if owner != 0 { others = true }
		shard := &p.shards[owner]
		shard.queued[(shard.head + shard.len) % CAPACITY] = job
		shard.len += 1
		p.queued += 1
		job.participants += 1
		if shard.parked {
			shard.parked = false
			p.parked -= 1
			wake |= u64(1) << uint(owner)
		}
	}
	p.outstanding += 1
	if owners[0] {
		intrinsics.atomic_add_explicit(&p.attention, 1, .Release)
	}
	if others {
		intrinsics.atomic_add_explicit(&p.output_attention, 1, .Release)
	}
	if wake != 0 {
		intrinsics.atomic_or_explicit(&p.owed, wake, .Release)
	}
	intrinsics.atomic_store_explicit(&job.state, .Queued, .Release)
	sync.mutex_unlock(&p.mutex)
	return true
}

signal_owed :: proc "contextless" (p: ^Pool) {
	if p == nil || intrinsics.atomic_load_explicit(&p.owed, .Relaxed) == 0 {
		return
	}
	owed := intrinsics.atomic_exchange_explicit(&p.owed, 0, .Acq_Rel)
	count: u64
	for owed != 0 {
		owner := intrinsics.count_trailing_zeros(owed)
		owed &= owed - 1
		sync.cond_signal(&p.shards[owner].ready)
		count += 1
	}
	intrinsics.atomic_add_explicit(&p.signals, count, .Relaxed)
}

signal_count :: proc "contextless" (p: ^Pool) -> u64 {
	return intrinsics.atomic_load_explicit(&p.signals, .Relaxed) if p != nil else 0
}

execute_inline :: proc(p: ^Pool, job: ^Job) -> bool {
	if p == nil || job == nil || job.op != .Custom || (job.executor == nil && job.context_executor == nil) || len(job.records) == 0 || job.value != nil || job.result != nil {
		return false
	}
	if intrinsics.atomic_load_explicit(&job.state, .Acquire) != .Idle {
		return false
	}
	sync.mutex_lock(&p.mutex)
	valid := p.accepting && !p.halted && p.outstanding == 0 && p.queued == 0 && p.running == 0
	for record in job.records {
		if record == nil || record.pool != p || record.owner < 0 || record.owner >= p.configured {
			valid = false
			break
		}
	}
	sync.mutex_unlock(&p.mutex)
	if !valid {
		return false
	}
	job.result_found = false
	job.elapsed_ns = 0
	job.participants = 0
	job.arrived = 0
	job.departed = 0
	job.executed = false
	job.abort = false
	job.cancelled = false
	context.allocator = runtime.heap_allocator()
	context.temp_allocator = runtime.nil_allocator()
	context.assertion_failure_proc = p.assertion_failure if p.assertion_failure != nil else context.assertion_failure_proc
	execute_job(job)
	job.executed = true
	if job.abort {
		sync.mutex_lock(&p.mutex)
		p.halted = true
		sync.mutex_unlock(&p.mutex)
	}
	return true
}

poll_all :: proc "contextless" (p: ^Pool, out: []^Job) -> int {
	if p == nil || len(out) == 0 {
		return 0
	}
	sync.mutex_lock(&p.mutex)
	n := min(p.done_len, len(out))
	for i in 0 ..< n {
		job := p.completed[p.done_head]
		p.completed[p.done_head] = nil
		p.done_head = (p.done_head + 1) % CAPACITY
		intrinsics.atomic_store_explicit(&job.state, .Idle, .Release)
		out[i] = job
	}
	p.done_len -= n
	p.outstanding -= n
	sync.mutex_unlock(&p.mutex)
	return n
}

poll :: proc "contextless" (p: ^Pool) -> ^Job {
	out: [1]^Job
	if poll_all(p, out[:]) == 0 {
		return nil
	}
	return out[0]
}

pause :: proc "contextless" (p: ^Pool) {
	if p == nil {
		return
	}
	signal_owed(p)
	sync.mutex_lock(&p.mutex)
	intrinsics.atomic_store_explicit(&p.accepting, false, .Release)
	intrinsics.atomic_add_explicit(&p.attention, 1, .Release)
	intrinsics.atomic_add_explicit(&p.output_attention, 1, .Release)
	signal_owed(p)
	for !idle(p) {
		p.pausing += 1
		sync.cond_wait(&p.quiescent, &p.mutex)
		p.pausing -= 1
	}
	p.paused = true
	sync.mutex_unlock(&p.mutex)
}

stop :: proc(p: ^Pool) {
	if p == nil {
		return
	}
	pause(p)
	sync.mutex_lock(&p.mutex)
	p.stopping = true
	n := p.nthreads
	for i in 0 ..< n {
		sync.cond_broadcast(&p.shards[i].ready)
	}
	sync.mutex_unlock(&p.mutex)
	for i in 0 ..< n {
		t := p.threads[i]
		thread.join(t)
		thread.destroy(t)
		p.threads[i] = nil
	}
	sync.mutex_lock(&p.mutex)
	p.nthreads = 0
	sync.mutex_unlock(&p.mutex)
}

destroy :: proc(p: ^Pool) -> bool {
	if p == nil {
		return true
	}
	stop(p)
	sync.mutex_lock(&p.mutex)
	defer sync.mutex_unlock(&p.mutex)
	if p.outstanding != 0 || p.records != 0 || memory_used(p) != 0 {
		return false
	}
	if p.initialized {
		intrinsics.atomic_store_explicit(&p.initialized, false, .Release)
		linux.close(p.fd)
		p.fd = -1
	}
	p.configured = 0
	intrinsics.atomic_store_explicit(&p.memory_limit, 0, .Release)
	return true
}

completion_fd :: proc "contextless" (p: ^Pool) -> linux.Fd {
	if p == nil || !intrinsics.atomic_load_explicit(&p.initialized, .Acquire) {
		return -1
	}
	return p.fd
}

drain_notifications :: proc "contextless" (p: ^Pool) {
	fd := completion_fd(p)
	if fd < 0 {
		return
	}
	buf: [8]u8
	for {
		_, err := linux.read(fd, buf[:])
		if err != .EINTR {
			return
		}
	}
}

active_workers :: proc "contextless" (p: ^Pool) -> int {
	if p == nil {
		return 0
	}
	sync.mutex_lock(&p.mutex)
	n := p.nthreads
	sync.mutex_unlock(&p.mutex)
	return n
}

pending :: proc "contextless" (p: ^Pool) -> int {
	if p == nil {
		return 0
	}
	sync.mutex_lock(&p.mutex)
	n := p.outstanding
	sync.mutex_unlock(&p.mutex)
	return n
}

reserve_external :: proc "contextless" (p: ^Pool, bytes: int) -> bool {
	if p == nil || bytes < 0 { return false }
	limit, initialized := budget(p)
	if !initialized || bytes > limit { return false }
	used := intrinsics.atomic_load_explicit(&p.memory_bytes, .Relaxed)
	for {
		if used > limit - bytes { return false }
		previous, ok := intrinsics.atomic_compare_exchange_weak_explicit(&p.memory_bytes, used, used + bytes, .Acq_Rel, .Relaxed)
		if ok { return true }
		used = previous
	}
}

release_external :: proc "contextless" (p: ^Pool, bytes: int) {
	if bytes > 0 { intrinsics.atomic_sub_explicit(&p.memory_bytes, bytes, .Release) }
}

record_object_clear :: proc "contextless" (r: ^Record) {
	r.hash_minimum = 0
	if r.object != nil {
		r.object_destroy(r.object)
		r.object = nil
	}
	release_external(r.pool, r.object_charge)
	r.object_charge = 0
}
