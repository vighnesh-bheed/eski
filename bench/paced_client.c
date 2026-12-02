#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <getopt.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#define MAX_RATES 8
#define MAX_WORDS 16
#define DRAIN_NS 2000000000ULL
#define START_DELAY_NS 50000000ULL
#define KEY_BYTES 256
#define NUMBER_BYTES 24

typedef struct {
	uint64_t sched;
	uint64_t sent;
	int get;
} pending_t;

typedef struct {
	int fd;
	uint64_t next;
	uint64_t interval;
	pending_t *queue;
	size_t qcap;
	size_t qhead;
	size_t qlen;
	char *out;
	size_t outcap;
	size_t outlen;
	size_t outoff;
	char *in;
	size_t incap;
	size_t inlen;
	uint64_t rng;
	uint64_t cycle;
} conn_t;

typedef struct {
	uint64_t *from_sched;
	uint64_t *from_send;
	uint64_t *late;
	size_t count;
	size_t cap;
	size_t late_count;
	size_t late_cap;
	uint64_t scheduled;
	uint64_t sent;
	uint64_t late_over;
	uint64_t errors;
	uint64_t hits;
	uint64_t misses;
	uint64_t limit_hits;
	uint64_t unanswered;
	uint64_t carried;
	uint64_t max_outstanding;
	uint64_t *per_second_sent;
	uint64_t *per_second_done;
} stats_t;

typedef struct {
	int index;
	int cpu;
	conn_t *conns;
	int nconns;
	stats_t stats;
	pthread_t thread;
	int failed;
	char error[256];
} worker_t;

static struct {
	const char *host;
	int port;
	int threads;
	int connections;
	int cpus[256];
	int ncpus;
	double rates[MAX_RATES];
	int nrates;
	int seconds;
	int pipeline;
	const char *prefix;
	long kmin;
	long kmax;
	int data_size;
	int ratio_set;
	int ratio_get;
	char *words[MAX_WORDS];
	int nwords;
	const char *command;
	uint64_t seed;
	uint64_t repetition;
	uint64_t memory_limit;
	size_t max_outstanding;
	uint64_t late_limit_ns;
	double late_share;
	int limit;
	const char *out;
	const char *label;
	char *data;
} cfg;

static pthread_barrier_t barrier;
static volatile uint64_t phase_start;
static volatile int stop_all;

static uint64_t now_ns(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

static uint64_t next_random(uint64_t *state)
{
	uint64_t x = *state;
	x ^= x >> 12;
	x ^= x << 25;
	x ^= x >> 27;
	*state = x;
	return x * 0x2545F4914F6CDD1DULL;
}

static void die(const char *message)
{
	fprintf(stderr, "paced_client: %s\n", message);
	exit(2);
}

static void *grow(void *pointer, size_t *cap, size_t need, size_t size)
{
	if (need <= *cap)
		return pointer;
	size_t next = *cap ? *cap : 64;
	while (next < need)
		next *= 2;
	void *moved = realloc(pointer, next * size);
	if (!moved)
		die("out of memory");
	*cap = next;
	return moved;
}

static void append(conn_t *c, const char *bytes, size_t n)
{
	c->out = grow(c->out, &c->outcap, c->outlen + n, 1);
	memcpy(c->out + c->outlen, bytes, n);
	c->outlen += n;
}

static void append_bulk(conn_t *c, const char *bytes, size_t n)
{
	char head[32];
	int len = snprintf(head, sizeof head, "$%zu\r\n", n);
	append(c, head, (size_t)len);
	append(c, bytes, n);
	append(c, "\r\n", 2);
}

static int build_request(conn_t *c)
{
	char key[KEY_BYTES];
	uint64_t span = (uint64_t)(cfg.kmax - cfg.kmin + 1);
	long number = cfg.kmin + (long)(next_random(&c->rng) % span);
	int klen = snprintf(key, sizeof key, "%s%ld", cfg.prefix, number);
	char head[32];
	if (cfg.nwords) {
		int len = snprintf(head, sizeof head, "*%d\r\n", cfg.nwords);
		append(c, head, (size_t)len);
		for (int w = 0; w < cfg.nwords; w++) {
			if (strcmp(cfg.words[w], "__key__") == 0)
				append_bulk(c, key, (size_t)klen);
			else if (strcmp(cfg.words[w], "__data__") == 0)
				append_bulk(c, cfg.data, (size_t)cfg.data_size);
			else
				append_bulk(c, cfg.words[w], strlen(cfg.words[w]));
		}
		return strcasecmp(cfg.words[0], "GET") == 0;
	}
	int total = cfg.ratio_set + cfg.ratio_get;
	int set = (int)(c->cycle % (uint64_t)total) < cfg.ratio_set;
	c->cycle++;
	if (set) {
		append(c, "*3\r\n", 4);
		append_bulk(c, "SET", 3);
		append_bulk(c, key, (size_t)klen);
		append_bulk(c, cfg.data, (size_t)cfg.data_size);
		return 0;
	}
	append(c, "*2\r\n", 4);
	append_bulk(c, "GET", 3);
	append_bulk(c, key, (size_t)klen);
	return 1;
}

static long parse_reply(const char *b, size_t n, int *type, int *null)
{
	if (n < 1)
		return 0;
	const char *end = memchr(b, '\n', n);
	if (!end)
		return 0;
	size_t line = (size_t)(end - b) + 1;
	*type = b[0];
	switch (b[0]) {
	case '+':
	case '-':
	case ':':
	case '_':
	case ',':
	case '#':
		return (long)line;
	case '$': {
		long len = strtol(b + 1, NULL, 10);
		if (len < 0) {
			*null = 1;
			return (long)line;
		}
		if (n < line + (size_t)len + 2)
			return 0;
		return (long)(line + (size_t)len + 2);
	}
	case '*': {
		long count = strtol(b + 1, NULL, 10);
		if (count <= 0) {
			*null = count < 0;
			return (long)line;
		}
		size_t pos = line;
		for (long i = 0; i < count; i++) {
			int inner_type = 0;
			int inner_null = 0;
			long used = parse_reply(b + pos, n - pos, &inner_type, &inner_null);
			if (used <= 0)
				return used;
			pos += (size_t)used;
		}
		return (long)pos;
	}
	default:
		return -1;
	}
}

static void record(stats_t *s, uint64_t from_sched, uint64_t from_send)
{
	if (s->count == s->cap) {
		size_t next = s->cap ? s->cap * 2 : 65536;
		uint64_t *a = realloc(s->from_sched, next * sizeof(uint64_t));
		if (!a)
			die("out of memory");
		s->from_sched = a;
		uint64_t *b = realloc(s->from_send, next * sizeof(uint64_t));
		if (!b)
			die("out of memory");
		s->from_send = b;
		s->cap = next;
	}
	s->from_sched[s->count] = from_sched;
	s->from_send[s->count] = from_send;
	s->count++;
}

static void note_late(stats_t *s, uint64_t late)
{
	s->late = grow(s->late, &s->late_cap, s->late_count + 1, sizeof(uint64_t));
	s->late[s->late_count++] = late;
	if (late > cfg.late_limit_ns)
		s->late_over++;
}

static int flush_out(conn_t *c)
{
	while (c->outoff < c->outlen) {
		ssize_t n = send(c->fd, c->out + c->outoff, c->outlen - c->outoff, MSG_NOSIGNAL | MSG_DONTWAIT);
		if (n < 0) {
			if (errno == EAGAIN || errno == EWOULDBLOCK)
				return 0;
			if (errno == EINTR)
				continue;
			return -1;
		}
		c->outoff += (size_t)n;
	}
	c->outoff = 0;
	c->outlen = 0;
	return 0;
}

static int read_replies(conn_t *c, stats_t *s, uint64_t start)
{
	for (;;) {
		c->in = grow(c->in, &c->incap, c->inlen + 65536, 1);
		ssize_t n = recv(c->fd, c->in + c->inlen, c->incap - c->inlen, MSG_DONTWAIT);
		if (n < 0) {
			if (errno == EAGAIN || errno == EWOULDBLOCK)
				break;
			if (errno == EINTR)
				continue;
			return -1;
		}
		if (n == 0)
			return -1;
		c->inlen += (size_t)n;
		if ((size_t)n < c->incap - c->inlen + (size_t)n)
			break;
	}
	uint64_t t = now_ns();
	size_t pos = 0;
	while (pos < c->inlen) {
		int type = 0;
		int null = 0;
		long used = parse_reply(c->in + pos, c->inlen - pos, &type, &null);
		if (used < 0)
			return -1;
		if (used == 0)
			break;
		pos += (size_t)used;
		if (!c->qlen)
			return -1;
		pending_t *p = &c->queue[c->qhead];
		c->qhead = (c->qhead + 1) % c->qcap;
		c->qlen--;
		if (p->sched < start)
			continue;
		record(s, t - p->sched, t - p->sent);
		if (type == '-')
			s->errors++;
		else if (p->get) {
			if (null)
				s->misses++;
			else
				s->hits++;
		}
		uint64_t second = (t - start) / 1000000000ULL;
		if (second < (uint64_t)cfg.seconds + 3)
			s->per_second_done[second]++;
	}
	if (pos) {
		memmove(c->in, c->in + pos, c->inlen - pos);
		c->inlen -= pos;
	}
	return 0;
}

static int connect_one(void)
{
	int fd = socket(AF_INET, SOCK_STREAM, 0);
	if (fd < 0)
		return -1;
	struct sockaddr_in address;
	memset(&address, 0, sizeof address);
	address.sin_family = AF_INET;
	address.sin_port = htons((uint16_t)cfg.port);
	if (inet_pton(AF_INET, cfg.host, &address.sin_addr) != 1) {
		close(fd);
		return -1;
	}
	if (connect(fd, (struct sockaddr *)&address, sizeof address) < 0) {
		close(fd);
		return -1;
	}
	int one = 1;
	setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
	return fd;
}

static uint64_t phase_interval(double rate)
{
	uint64_t interval = (uint64_t)(1e9 * cfg.pipeline / rate);
	return interval ? interval : 1;
}

static void reserve(stats_t *s, int nconns, double rate)
{
	size_t batches = (size_t)((uint64_t)cfg.seconds * 1000000000ULL / phase_interval(rate) + 1) * (size_t)nconns;
	size_t requests = batches * (size_t)cfg.pipeline;
	if (requests > s->cap) {
		uint64_t *a = realloc(s->from_sched, requests * sizeof(uint64_t));
		if (!a)
			die("out of memory");
		s->from_sched = a;
		uint64_t *b = realloc(s->from_send, requests * sizeof(uint64_t));
		if (!b)
			die("out of memory");
		s->from_send = b;
		s->cap = requests;
	}
	if (batches > s->late_cap) {
		uint64_t *c = realloc(s->late, batches * sizeof(uint64_t));
		if (!c)
			die("out of memory");
		s->late = c;
		s->late_cap = batches;
	}
}

static void run_phase(worker_t *w, uint64_t start, double rate)
{
	stats_t *s = &w->stats;
	uint64_t end = start + (uint64_t)cfg.seconds * 1000000000ULL;
	uint64_t interval = phase_interval(rate);
	for (int i = 0; i < w->nconns; i++) {
		conn_t *c = &w->conns[i];
		c->interval = interval;
		c->next = start + next_random(&c->rng) % interval;
		s->carried += c->qlen;
	}
	struct pollfd *fds = calloc((size_t)w->nconns, sizeof *fds);
	if (!fds)
		die("out of memory");
	int draining = 0;
	uint64_t deadline = end + DRAIN_NS;
	for (;;) {
		uint64_t now = now_ns();
		if (!draining && now >= end)
			draining = 1;
		size_t waiting = 0;
		uint64_t wake = draining ? now + 1000000ULL : UINT64_MAX;
		for (int i = 0; i < w->nconns; i++) {
			conn_t *c = &w->conns[i];
			if (!draining) {
				while (c->next <= now && c->next < end) {
					s->scheduled += (uint64_t)cfg.pipeline;
					if (c->qlen + (size_t)cfg.pipeline > cfg.max_outstanding) {
						s->limit_hits++;
						c->next += c->interval;
						continue;
					}
					uint64_t sent = now_ns();
					for (int k = 0; k < cfg.pipeline; k++) {
						if (c->qlen + 1 > c->qcap) {
							size_t old = c->qcap;
							pending_t *moved = malloc(old * 2 * sizeof(pending_t));
							if (!moved)
								die("out of memory");
							for (size_t j = 0; j < c->qlen; j++)
								moved[j] = c->queue[(c->qhead + j) % old];
							free(c->queue);
							c->queue = moved;
							c->qcap = old * 2;
							c->qhead = 0;
						}
						int get = build_request(c);
						pending_t *p = &c->queue[(c->qhead + c->qlen) % c->qcap];
						p->sched = c->next;
						p->sent = sent;
						p->get = get;
						c->qlen++;
					}
					if (c->qlen > s->max_outstanding)
						s->max_outstanding = c->qlen;
					s->sent += (uint64_t)cfg.pipeline;
					note_late(s, sent - c->next);
					uint64_t second = (c->next - start) / 1000000000ULL;
					if (second < (uint64_t)cfg.seconds + 3)
						s->per_second_sent[second] += (uint64_t)cfg.pipeline;
					c->next += c->interval;
					if (flush_out(c) < 0) {
						w->failed = 1;
						snprintf(w->error, sizeof w->error, "send failed: %s", strerror(errno));
						free(fds);
						return;
					}
					now = now_ns();
				}
				if (c->next < end && c->next < wake)
					wake = c->next;
				if (wake > end)
					wake = end;
			}
			waiting += c->qlen;
			fds[i].fd = c->fd;
			fds[i].events = POLLIN | (c->outlen ? POLLOUT : 0);
			fds[i].revents = 0;
		}
		if (draining && (!waiting || now >= deadline)) {
			s->unanswered += waiting;
			break;
		}
		if (stop_all)
			break;
		struct timespec timeout = {0, 0};
		now = now_ns();
		if (wake > now) {
			uint64_t delta = wake - now;
			timeout.tv_sec = (time_t)(delta / 1000000000ULL);
			timeout.tv_nsec = (long)(delta % 1000000000ULL);
		}
		int ready = ppoll(fds, (nfds_t)w->nconns, wake == UINT64_MAX ? NULL : &timeout, NULL);
		if (ready < 0) {
			if (errno == EINTR)
				continue;
			w->failed = 1;
			snprintf(w->error, sizeof w->error, "ppoll failed: %s", strerror(errno));
			break;
		}
		for (int i = 0; i < w->nconns && ready > 0; i++) {
			if (!fds[i].revents)
				continue;
			conn_t *c = &w->conns[i];
			if (fds[i].revents & (POLLERR | POLLHUP | POLLNVAL)) {
				w->failed = 1;
				snprintf(w->error, sizeof w->error, "connection %d closed by the server", i);
				free(fds);
				return;
			}
			if ((fds[i].revents & POLLOUT) && flush_out(c) < 0) {
				w->failed = 1;
				snprintf(w->error, sizeof w->error, "send failed: %s", strerror(errno));
				free(fds);
				return;
			}
			if ((fds[i].revents & POLLIN) && read_replies(c, s, start) < 0) {
				w->failed = 1;
				snprintf(w->error, sizeof w->error, "reply read failed on connection %d", i);
				free(fds);
				return;
			}
		}
	}
	free(fds);
}

static void reset_stats(stats_t *s)
{
	s->count = 0;
	s->late_count = 0;
	s->scheduled = s->sent = s->late_over = s->errors = s->hits = s->misses = 0;
	s->limit_hits = s->unanswered = s->carried = s->max_outstanding = 0;
	memset(s->per_second_sent, 0, sizeof(uint64_t) * ((size_t)cfg.seconds + 3));
	memset(s->per_second_done, 0, sizeof(uint64_t) * ((size_t)cfg.seconds + 3));
}

static void *worker_main(void *argument)
{
	worker_t *w = argument;
	prctl(PR_SET_TIMERSLACK, 1UL, 0, 0, 0);
	if (w->cpu >= 0) {
		cpu_set_t set;
		CPU_ZERO(&set);
		CPU_SET(w->cpu, &set);
		if (pthread_setaffinity_np(pthread_self(), sizeof set, &set)) {
			w->failed = 1;
			snprintf(w->error, sizeof w->error, "cannot pin to CPU %d", w->cpu);
		}
	}
	for (int i = 0; i < w->nconns && !w->failed; i++) {
		conn_t *c = &w->conns[i];
		c->fd = connect_one();
		if (c->fd < 0) {
			w->failed = 1;
			snprintf(w->error, sizeof w->error, "cannot connect to %s:%d", cfg.host, cfg.port);
		}
		c->rng = (cfg.seed ^ (cfg.repetition * 0xD1B54A32D192ED03ULL)) * 0x9E3779B97F4A7C15ULL + (uint64_t)(w->index * 4096 + i + 1);
		if (!c->rng)
			c->rng = 1;
		c->qcap = 256;
		c->queue = calloc(c->qcap, sizeof(pending_t));
		if (!c->queue)
			die("out of memory");
	}
	w->stats.per_second_sent = calloc((size_t)cfg.seconds + 3, sizeof(uint64_t));
	w->stats.per_second_done = calloc((size_t)cfg.seconds + 3, sizeof(uint64_t));
	if (!w->stats.per_second_sent || !w->stats.per_second_done)
		die("out of memory");
	for (int r = 0; r < cfg.nrates; r++) {
		pthread_barrier_wait(&barrier);
		pthread_barrier_wait(&barrier);
		if (!w->failed && !stop_all) {
			uint64_t start = phase_start;
			reserve(&w->stats, w->nconns, cfg.rates[r]);
			struct timespec at = {(time_t)(start / 1000000000ULL), (long)(start % 1000000000ULL)};
			while (clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &at, NULL) == EINTR)
				;
			run_phase(w, start, cfg.rates[r]);
		}
		pthread_barrier_wait(&barrier);
		pthread_barrier_wait(&barrier);
	}
	return NULL;
}

static int compare_u64(const void *a, const void *b)
{
	uint64_t x = *(const uint64_t *)a;
	uint64_t y = *(const uint64_t *)b;
	return x < y ? -1 : x > y;
}

static uint64_t rank_value(const uint64_t *sorted, size_t n, double q)
{
	if (!n)
		return 0;
	size_t index = (size_t)(q / 100.0 * (double)n + 0.999999999);
	if (index < 1)
		index = 1;
	if (index > n)
		index = n;
	return sorted[index - 1];
}

static const double QUANTILES[] = {50, 90, 95, 99, 99.5, 99.9, 99.95, 99.99, 100};

static void print_ms(FILE *f, uint64_t ns)
{
	fprintf(f, "%.6f", (double)ns / 1e6);
}

static void print_percentiles(FILE *f, const uint64_t *sorted, size_t n)
{
	fprintf(f, "{");
	for (size_t i = 0; i < sizeof QUANTILES / sizeof QUANTILES[0]; i++) {
		fprintf(f, "%s\"p%.2f\": ", i ? ", " : "", QUANTILES[i]);
		print_ms(f, rank_value(sorted, n, QUANTILES[i]));
	}
	fprintf(f, "}");
}

typedef struct {
	uint64_t *from_sched;
	uint64_t *from_send;
	uint64_t *late;
	size_t count;
	size_t late_count;
	uint64_t scheduled, sent, late_over, errors, hits, misses, limit_hits, unanswered, carried, max_outstanding;
	uint64_t *per_second_sent;
	uint64_t *per_second_done;
	double cpu;
	double sum_sched;
	uint64_t start_ns;
	uint64_t end_ns;
	int failed;
	char error[256];
} merged_t;

static uint64_t *take(uint64_t *into, size_t have, uint64_t **from, size_t n)
{
	uint64_t *grown = realloc(into, (have + n + 1) * sizeof(uint64_t));
	if (!grown)
		die("out of memory");
	if (n)
		memcpy(grown + have, *from, n * sizeof(uint64_t));
	free(*from);
	*from = NULL;
	return grown;
}

static merged_t merge(worker_t *workers, double cpu)
{
	merged_t m;
	memset(&m, 0, sizeof m);
	m.per_second_sent = calloc((size_t)cfg.seconds + 3, sizeof(uint64_t));
	m.per_second_done = calloc((size_t)cfg.seconds + 3, sizeof(uint64_t));
	if (!m.per_second_sent || !m.per_second_done)
		die("out of memory");
	size_t taken = 0;
	for (int t = 0; t < cfg.threads; t++) {
		stats_t *s = &workers[t].stats;
		m.from_sched = take(m.from_sched, taken, &s->from_sched, s->count);
		taken += s->count;
	}
	for (int t = 0; t < cfg.threads; t++) {
		stats_t *s = &workers[t].stats;
		m.from_send = take(m.from_send, m.count, &s->from_send, s->count);
		m.late = take(m.late, m.late_count, &s->late, s->late_count);
		s->cap = 0;
		s->late_cap = 0;
		m.count += s->count;
		m.late_count += s->late_count;
		m.scheduled += s->scheduled;
		m.sent += s->sent;
		m.late_over += s->late_over;
		m.errors += s->errors;
		m.hits += s->hits;
		m.misses += s->misses;
		m.limit_hits += s->limit_hits;
		m.unanswered += s->unanswered;
		m.carried += s->carried;
		if (s->max_outstanding > m.max_outstanding)
			m.max_outstanding = s->max_outstanding;
		for (int k = 0; k < cfg.seconds + 3; k++) {
			m.per_second_sent[k] += s->per_second_sent[k];
			m.per_second_done[k] += s->per_second_done[k];
		}
		if (workers[t].failed && !m.failed) {
			m.failed = 1;
			snprintf(m.error, sizeof m.error, "%s", workers[t].error);
		}
	}
	for (size_t i = 0; i < m.count; i++)
		m.sum_sched += (double)m.from_sched[i];
	qsort(m.from_sched, m.count, sizeof(uint64_t), compare_u64);
	qsort(m.from_send, m.count, sizeof(uint64_t), compare_u64);
	qsort(m.late, m.late_count, sizeof(uint64_t), compare_u64);
	m.cpu = cpu;
	return m;
}

static void print_phase(FILE *f, merged_t *m, double rate)
{
	int connections = cfg.threads * cfg.connections;
	int late_bad = m->late_count && (double)m->late_over > cfg.late_share * (double)m->late_count;
	fprintf(f, "{\"rate_per_connection\": %.3f, \"requests_per_s\": %.3f, \"seconds\": %d, \"scheduled\": %llu, \"sent\": %llu, "
		   "\"completed\": %zu, \"unanswered\": %llu, \"carried_over\": %llu, \"errors\": %llu, \"ops_per_sec\": %.3f, "
		   "\"client_cpu_cores\": %.4f, ",
		rate, rate * connections, cfg.seconds, (unsigned long long)m->scheduled, (unsigned long long)m->sent, m->count,
		(unsigned long long)m->unanswered, (unsigned long long)m->carried, (unsigned long long)m->errors, (double)m->count / cfg.seconds,
		m->cpu);
	fprintf(f, "\"from_schedule_ms\": ");
	print_percentiles(f, m->from_sched, m->count);
	fprintf(f, ", \"from_send_ms\": ");
	print_percentiles(f, m->from_send, m->count);
	fprintf(f, ", \"mean_from_schedule_ms\": %.6f, ", m->count ? m->sum_sched / (double)m->count / 1e6 : 0.0);
	fprintf(f, "\"lateness_us\": {\"p50\": %.3f, \"p99\": %.3f, \"p99.9\": %.3f, \"max\": %.3f}, ",
		(double)rank_value(m->late, m->late_count, 50) / 1e3, (double)rank_value(m->late, m->late_count, 99) / 1e3,
		(double)rank_value(m->late, m->late_count, 99.9) / 1e3, (double)rank_value(m->late, m->late_count, 100) / 1e3);
	fprintf(f, "\"late_limit_us\": %.3f, \"late_share_limit\": %.4f, \"late_sends\": %llu, \"send_events\": %zu, "
		   "\"outstanding_limit\": %zu, \"outstanding_limit_hits\": %llu, \"max_outstanding_seen\": %llu, ",
		(double)cfg.late_limit_ns / 1e3, cfg.late_share, (unsigned long long)m->late_over, m->late_count, cfg.max_outstanding,
		(unsigned long long)m->limit_hits, (unsigned long long)m->max_outstanding);
	fprintf(f, "\"start_monotonic_ns\": %llu, \"end_monotonic_ns\": %llu, ", (unsigned long long)m->start_ns, (unsigned long long)m->end_ns);
	fprintf(f, "\"per_second_sent\": [");
	for (int k = 0; k < cfg.seconds; k++)
		fprintf(f, "%s%llu", k ? ", " : "", (unsigned long long)m->per_second_sent[k]);
	fprintf(f, "], \"per_second_completed\": [");
	for (int k = 0; k < cfg.seconds + 3; k++)
		fprintf(f, "%s%llu", k ? ", " : "", (unsigned long long)m->per_second_done[k]);
	fprintf(f, "], \"hits\": %llu, \"misses\": %llu, \"invalid_reasons\": [", (unsigned long long)m->hits, (unsigned long long)m->misses);
	int first = 1;
	if (m->failed) {
		fprintf(f, "\"client failed: %s\"", m->error);
		first = 0;
	}
	if (m->limit_hits) {
		fprintf(f, "%s\"outstanding_limit\"", first ? "" : ", ");
		first = 0;
	}
	if (m->unanswered) {
		fprintf(f, "%s\"unanswered\"", first ? "" : ", ");
		first = 0;
	}
	if (m->carried) {
		fprintf(f, "%s\"carried_over\"", first ? "" : ", ");
		first = 0;
	}
	if (m->errors) {
		fprintf(f, "%s\"error_replies\"", first ? "" : ", ");
		first = 0;
	}
	if (late_bad)
		fprintf(f, "%s\"client_behind_schedule\"", first ? "" : ", ");
	fprintf(f, "], \"valid\": %s}", (m->failed || m->limit_hits || m->unanswered || m->carried || m->errors || late_bad) ? "false" : "true");
}

static char *render_phase(merged_t *m, double rate)
{
	char *text = NULL;
	size_t size = 0;
	FILE *f = open_memstream(&text, &size);
	if (!f)
		die("out of memory");
	print_phase(f, m, rate);
	if (fclose(f))
		die("out of memory");
	return text;
}

static char *render_latency(merged_t *m)
{
	char *text = NULL;
	size_t size = 0;
	FILE *f = open_memstream(&text, &size);
	if (!f)
		die("out of memory");
	fprintf(f, "\"Max Latency\": ");
	print_ms(f, rank_value(m->from_sched, m->count, 100));
	fprintf(f, ", \"Percentile Latencies\": ");
	print_percentiles(f, m->from_sched, m->count);
	if (fclose(f))
		die("out of memory");
	return text;
}

static void release(merged_t *m)
{
	free(m->from_sched);
	free(m->from_send);
	free(m->late);
	m->from_sched = NULL;
	m->from_send = NULL;
	m->late = NULL;
}

static double cpu_seconds(void)
{
	struct rusage usage;
	getrusage(RUSAGE_SELF, &usage);
	return (double)usage.ru_utime.tv_sec + usage.ru_utime.tv_usec / 1e6 + (double)usage.ru_stime.tv_sec + usage.ru_stime.tv_usec / 1e6;
}

static void parse_cpus(const char *text)
{
	char *copy = strdup(text);
	char *save = NULL;
	for (char *part = strtok_r(copy, ",", &save); part; part = strtok_r(NULL, ",", &save)) {
		char *dash = strchr(part, '-');
		int low = atoi(part);
		int high = dash ? atoi(dash + 1) : low;
		for (int cpu = low; cpu <= high && cfg.ncpus < 256; cpu++)
			cfg.cpus[cfg.ncpus++] = cpu;
	}
	free(copy);
}

static void parse_rates(const char *text)
{
	char *copy = strdup(text);
	char *save = NULL;
	for (char *part = strtok_r(copy, ",", &save); part && cfg.nrates < MAX_RATES; part = strtok_r(NULL, ",", &save))
		cfg.rates[cfg.nrates++] = atof(part);
	free(copy);
}

static void parse_command(const char *text)
{
	char *copy = strdup(text);
	char *save = NULL;
	for (char *word = strtok_r(copy, " ", &save); word && cfg.nwords < MAX_WORDS; word = strtok_r(NULL, " ", &save))
		cfg.words[cfg.nwords++] = strdup(word);
	free(copy);
}

static uint64_t parse_size(const char *text)
{
	char *end = NULL;
	unsigned long long value = strtoull(text, &end, 10);
	uint64_t unit = 1;
	if (end && *end) {
		switch (*end) {
		case 'b': case 'B': unit = 1; break;
		case 'k': case 'K': unit = 1024ULL; break;
		case 'm': case 'M': unit = 1024ULL * 1024ULL; break;
		case 'g': case 'G': unit = 1024ULL * 1024ULL * 1024ULL; break;
		default: die("--memory-limit takes a size such as 2g");
		}
		if (end[1])
			die("--memory-limit takes a size such as 2g");
	}
	if (end == text || !value)
		die("--memory-limit takes a size such as 2g");
	return (uint64_t)value * unit;
}

static void json_string(FILE *f, const char *text)
{
	fputc('"', f);
	for (const char *p = text ? text : ""; *p; p++) {
		if (*p == '"' || *p == '\\')
			fputc('\\', f);
		if ((unsigned char)*p < 0x20)
			fprintf(f, "\\u%04x", (unsigned char)*p);
		else
			fputc(*p, f);
	}
	fputc('"', f);
}

int main(int argc, char **argv)
{
	static struct option options[] = {
		{"host", required_argument, 0, 'h'}, {"port", required_argument, 0, 'p'}, {"threads", required_argument, 0, 't'},
		{"connections", required_argument, 0, 'c'}, {"cpus", required_argument, 0, 'C'}, {"rates", required_argument, 0, 'r'},
		{"seconds", required_argument, 0, 's'}, {"pipeline", required_argument, 0, 'P'}, {"key-prefix", required_argument, 0, 'k'},
		{"key-minimum", required_argument, 0, 'm'}, {"key-maximum", required_argument, 0, 'M'}, {"data-size", required_argument, 0, 'd'},
		{"ratio", required_argument, 0, 'R'}, {"command", required_argument, 0, 'x'}, {"seed", required_argument, 0, 'S'},
		{"max-outstanding", required_argument, 0, 'o'}, {"late-limit-us", required_argument, 0, 'l'}, {"late-share", required_argument, 0, 'L'},
		{"limit", required_argument, 0, 'T'}, {"out", required_argument, 0, 'O'}, {"label", required_argument, 0, 'b'},
		{"repetition", required_argument, 0, 'e'}, {"memory-limit", required_argument, 0, 'X'}, {0, 0, 0, 0}};
	cfg.host = "127.0.0.1";
	cfg.threads = 1;
	cfg.connections = 1;
	cfg.seconds = 10;
	cfg.pipeline = 1;
	cfg.prefix = "";
	cfg.kmin = 1;
	cfg.kmax = 1;
	cfg.data_size = 64;
	cfg.ratio_get = 1;
	cfg.seed = 1;
	cfg.max_outstanding = 4096;
	cfg.late_limit_ns = 100000;
	cfg.late_share = 0.01;
	cfg.limit = 0;
	int option;
	while ((option = getopt_long(argc, argv, "", options, NULL)) != -1) {
		switch (option) {
		case 'h': cfg.host = optarg; break;
		case 'p': cfg.port = atoi(optarg); break;
		case 't': cfg.threads = atoi(optarg); break;
		case 'c': cfg.connections = atoi(optarg); break;
		case 'C': parse_cpus(optarg); break;
		case 'r': parse_rates(optarg); break;
		case 's': cfg.seconds = atoi(optarg); break;
		case 'P': cfg.pipeline = atoi(optarg); break;
		case 'k': cfg.prefix = optarg; break;
		case 'm': cfg.kmin = atol(optarg); break;
		case 'M': cfg.kmax = atol(optarg); break;
		case 'd': cfg.data_size = atoi(optarg); break;
		case 'R':
			if (sscanf(optarg, "%d:%d", &cfg.ratio_set, &cfg.ratio_get) != 2)
				die("--ratio takes SET:GET");
			break;
		case 'x': cfg.command = optarg; parse_command(optarg); break;
		case 'S': cfg.seed = strtoull(optarg, NULL, 10); break;
		case 'o': cfg.max_outstanding = (size_t)atol(optarg); break;
		case 'l': cfg.late_limit_ns = (uint64_t)(atof(optarg) * 1000.0); break;
		case 'L': cfg.late_share = atof(optarg); break;
		case 'T': cfg.limit = atoi(optarg); break;
		case 'O': cfg.out = optarg; break;
		case 'b': cfg.label = optarg; break;
		case 'e': cfg.repetition = strtoull(optarg, NULL, 10); break;
		case 'X': cfg.memory_limit = parse_size(optarg); break;
		default: die("unknown option");
		}
	}
	if (cfg.port <= 0 || cfg.threads < 1 || cfg.connections < 1 || cfg.nrates < 1 || cfg.seconds < 1 || cfg.pipeline < 1 || !cfg.out)
		die("needs --port, --threads, --connections, --rates, --seconds, --pipeline and --out with positive values");
	if (cfg.kmax < cfg.kmin || cfg.data_size < 1 || cfg.max_outstanding < (size_t)cfg.pipeline)
		die("invalid key range, data size or outstanding limit");
	if (!cfg.nwords && cfg.ratio_set + cfg.ratio_get < 1)
		die("--ratio needs at least one SET or GET");
	if (strlen(cfg.prefix) + NUMBER_BYTES > KEY_BYTES)
		die("the key prefix is too long for the key buffer");
	if (cfg.memory_limit) {
		struct rlimit limit = {(rlim_t)cfg.memory_limit, (rlim_t)cfg.memory_limit};
		if (setrlimit(RLIMIT_DATA, &limit))
			die("cannot set the memory limit");
	}
	for (int r = 0; r < cfg.nrates; r++)
		if (!(cfg.rates[r] > 0))
			die("every rate must be positive");
	signal(SIGPIPE, SIG_IGN);
	if (cfg.limit > 0)
		alarm((unsigned)cfg.limit);
	cfg.data = malloc((size_t)cfg.data_size);
	if (!cfg.data)
		die("out of memory");
	memset(cfg.data, 'x', (size_t)cfg.data_size);
	worker_t *workers = calloc((size_t)cfg.threads, sizeof *workers);
	if (!workers)
		die("out of memory");
	pthread_barrier_init(&barrier, NULL, (unsigned)cfg.threads + 1);
	for (int t = 0; t < cfg.threads; t++) {
		worker_t *w = &workers[t];
		w->index = t;
		w->cpu = cfg.ncpus ? cfg.cpus[t % cfg.ncpus] : -1;
		w->nconns = cfg.connections;
		w->conns = calloc((size_t)cfg.connections, sizeof(conn_t));
		if (!w->conns)
			die("out of memory");
		if (pthread_create(&w->thread, NULL, worker_main, w))
			die("cannot start a thread");
	}
	merged_t phases[MAX_RATES];
	char *rendered[MAX_RATES];
	char *latency = NULL;
	uint64_t begun = now_ns();
	for (int r = 0; r < cfg.nrates; r++) {
		pthread_barrier_wait(&barrier);
		for (int t = 0; t < cfg.threads; t++) {
			if (workers[t].failed)
				stop_all = 1;
			reset_stats(&workers[t].stats);
		}
		phase_start = now_ns() + START_DELAY_NS;
		double before = cpu_seconds();
		uint64_t clock_before = now_ns();
		pthread_barrier_wait(&barrier);
		pthread_barrier_wait(&barrier);
		double used = cpu_seconds() - before;
		double elapsed = (double)(now_ns() - clock_before) / 1e9;
		phases[r] = merge(workers, elapsed > 0 ? used / elapsed : 0.0);
		phases[r].start_ns = phase_start;
		phases[r].end_ns = phase_start + (uint64_t)cfg.seconds * 1000000000ULL;
		rendered[r] = render_phase(&phases[r], cfg.rates[r]);
		if (!r)
			latency = render_latency(&phases[r]);
		release(&phases[r]);
		pthread_barrier_wait(&barrier);
	}
	uint64_t finished = now_ns();
	for (int t = 0; t < cfg.threads; t++)
		pthread_join(workers[t].thread, NULL);
	FILE *f = fopen(cfg.out, "w");
	if (!f)
		die("cannot write the output file");
	merged_t *first = &phases[0];
	double seconds = (double)cfg.seconds;
	fprintf(f, "{\"configuration\": {\"tool\": \"eski-paced-client\", \"label\": ");
	json_string(f, cfg.label);
	fprintf(f, ", \"threads\": %d, \"clients\": %d, \"pipeline\": %d, \"test_time\": %d, \"key_prefix\": ", cfg.threads, cfg.connections,
		cfg.pipeline, cfg.seconds);
	json_string(f, cfg.prefix);
	fprintf(f, ", \"key_minimum\": %ld, \"key_maximum\": %ld, \"key_pattern\": \"R:R\", \"data_size\": %d, \"ratio\": \"%d:%d\", \"command\": ",
		cfg.kmin, cfg.kmax, cfg.data_size, cfg.ratio_set, cfg.ratio_get);
	json_string(f, cfg.command);
	fprintf(f, ", \"seed\": %llu, \"repetition\": %llu, \"memory_limit_bytes\": %llu, \"rates_per_connection\": [", (unsigned long long)cfg.seed,
		(unsigned long long)cfg.repetition, (unsigned long long)cfg.memory_limit);
	for (int r = 0; r < cfg.nrates; r++)
		fprintf(f, "%s%.3f", r ? ", " : "", cfg.rates[r]);
	fprintf(f, "]}, \"ALL STATS\": {\"Totals\": {\"Count\": %zu, \"Ops/sec\": %.3f, ", first->count, (double)first->count / seconds);
	if (cfg.nwords ? strcasecmp(cfg.words[0], "GET") == 0 : cfg.ratio_get > 0)
		fprintf(f, "\"Hits/sec\": %.3f, \"Misses/sec\": %.3f, ", (double)first->hits / seconds, (double)first->misses / seconds);
	fprintf(f, "\"Average Latency\": %.6f, %s, \"Time-Serie\": {", first->count ? first->sum_sched / (double)first->count / 1e6 : 0.0, latency);
	for (int k = 0; k < cfg.seconds; k++)
		fprintf(f, "%s\"%d\": {\"Count\": %llu}", k ? ", " : "", k, (unsigned long long)first->per_second_sent[k]);
	fprintf(f, "}}, \"Runtime\": {\"Total duration\": %.3f}, \"CPU\": {\"cpu_cores_used\": %.4f}}, \"PACED\": {\"resolution_ns\": 1, "
		   "\"latency_origin\": \"Totals are measured from each request's scheduled send time; from_send_ms from the moment the client "
		   "put the request in its connection's send buffer, which is when the kernel takes it unless the socket is full\", "
		   "\"wall_seconds\": %.3f, \"phases\": [",
		seconds * 1000.0, first->cpu, (double)(finished - begun) / 1e9);
	for (int r = 0; r < cfg.nrates; r++) {
		fprintf(f, "%s%s", r ? ", " : "", rendered[r]);
	}
	fprintf(f, "]}}\n");
	if (fclose(f))
		die("cannot write the output file");
	for (int r = 0; r < cfg.nrates; r++)
		if (phases[r].failed)
			return 3;
	return 0;
}
