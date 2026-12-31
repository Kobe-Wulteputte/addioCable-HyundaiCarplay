#!/bin/sh
# tests/decoder-retry.sh - a decoder that does not start once must not leave the whole stream silent.
# Runs pipe_up from vendor/cpaac.c with a stand-in for GStreamer.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SRC=${1:-$ROOT/vendor/cpaac.c}
CC=${CC:-cc}
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
python3 - "$SRC" > "$TMP/cut.inc" <<'PY'
import sys
src = open(sys.argv[1], encoding="utf-8").read()
def cut(a, b):
    i = src.index(a)
    return src[i:src.index(b, i) + len(b)]
print(cut("typedef struct {\n\tuint32_t rate, fmt", "} ASBD;"))
print(cut("typedef struct {\n\tvoid (*eos)", "} G;"))
end = src.index("} Conv;") + 7
print(src[src.rindex("\ntypedef struct {", 0, end):end])
print("static int on_sample(void *sink, void *user) { (void)sink; (void)user; return 0; }")
print(cut("static void pipe_down(Conv *c)", "\n}\n"))
print(cut("#define PIPE_TRIES", "\n#define PIPE_RETRY_MS 2000.0\n"))
print(cut("static int pipe_up(Conv *c)", "\n}\n"))
PY
cat > "$TMP/t.c" <<'C'
#define _GNU_SOURCE
#include <assert.h>
#include <dlfcn.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#define L(...) ((void)(0 && printf(__VA_ARGS__)))
#define FOURCC(a, b, c, d) (((uint32_t)(a) << 24) | ((uint32_t)(b) << 16) | ((uint32_t)(c) << 8) | (uint32_t)(d))
#define FMT_AAC FOURCC('a', 'a', 'c', ' ')
#define FMT_OPUS FOURCC('o', 'p', 'u', 's')
typedef struct OpusEncoder OpusEncoder;
static double now_ms = 1000;
static double mono_ms(void) { return now_ms; }
static int gst_load(void);
#include "cut.inc"
static int loads = 1, starts = 1, tries, refs;
static char obj;
static int gst_load(void) { tries += !loads; return loads; }
static void *parse(const char *d, void **e) { (void)d; (void)e; tries++; refs++; return &obj; }
static void *by_name(void *b, const char *n) { (void)b; (void)n; refs++; return &obj; }
static void *new_pad(const char *n, int d) { (void)n; (void)d; refs++; return &obj; }
static int state(void *e, int s) { (void)e; return s == 4 ? starts : 1; }
static int active(void *p, int a) { (void)p; (void)a; return 1; }
static int plug(void *a, void *b) { (void)a; (void)b; return 0; }
static int push(void *p, void *e) { (void)p; (void)e; return 1; }
static void *str(const char *s) { (void)s; return &obj; }
static void *ev(void *c) { return c; }
static void *evs(const void *c) { (void)c; return &obj; }
static void *seg(void) { return &obj; }
static void seg_init(void *s, int f) { (void)s; (void)f; }
static void drop(void *o) { (void)o; }
static void unref(void *o) { (void)o; refs--; }
static void callbacks(void *s, AppSinkCallbacks *c, void *u, void (*d)(void *)) { (void)s; (void)c; (void)u; (void)d; }

int main(void)
{
	G.parse_launch = parse; G.bin_get_by_name = by_name; G.element_get_static_pad = by_name; G.pad_new = new_pad;
	G.element_set_state = state; G.pad_set_active = active; G.pad_link = plug; G.pad_push_event = push;
	G.event_new_stream_start = str; G.caps_from_string = str; G.event_new_caps = ev; G.event_new_segment = evs;
	G.segment_new = seg; G.segment_init = seg_init; G.segment_free = drop; G.mini_object_unref = drop;
	G.object_unref = unref; G.app_sink_set_callbacks = callbacks;
	for (int early = 0; early < 2; early++) {	/* no GStreamer at all, or a pipeline that does not start */
		int *ok = early ? &loads : &starts;
		Conv c = { .codec = FMT_AAC };
		*ok = 0; tries = refs = 0;
		assert(!pipe_up(&c) && tries == 1 && refs == 0);
		assert(!pipe_up(&c) && tries == 1);	/* not for every packet */
		*ok = 1; now_ms += 1999;
		assert(!pipe_up(&c));
		now_ms += 1;
		assert(pipe_up(&c) && c.pipe);		/* the sound is back in the same stream */
		assert(pipe_up(&c));
		pipe_down(&c);
		assert(refs == 0);
		*ok = 0; tries = 0; now_ms += 2000;	/* a new start has all its tries again */
		for (int i = 0; i < 100; i++, now_ms += 2000) assert(!pipe_up(&c));
		assert(tries == PIPE_TRIES && refs == 0);
		*ok = 1;
	}
	return 0;
}
C
"$CC" -Wall -Wextra -Werror -Wno-missing-field-initializers -o "$TMP/t" "$TMP/t.c" -lpthread -ldl
"$TMP/t"
echo "decoder-retry.sh: OK"
