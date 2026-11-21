/*
 * The framework's test guest: not an interpreter, but a module on
 * alternera_guest.h whose "source" picks one fixed behaviour, so the
 * framework's own tests can exercise the runtime, the frames and the host
 * calls without a real language. Built by build.sh beside it into
 * ../fixtures/test_guest.wasm.
 *
 * The source is a command and its argument, separated by one space:
 *
 *   return TEXT        returns TEXT as a string
 *   json JSON          returns JSON as a value
 *   typed TYPE TEXT    returns TEXT with content type TYPE
 *   nothing            returns nothing
 *   env                returns the env JSON as a string
 *   body WHICH         returns the whole body WHICH (request or response),
 *                      read through body_read in 7-byte pieces
 *   host OP ARG        calls host operation OP with ARG; returns its JSON
 *                      answer as a value, or fails with its error
 *   hostcatch OP ARG   the same, returning "caught" on an error
 *   hostloop N         calls "log" N times, returns nothing
 *   outputs JSON       returns nothing and sets the outputs object JSON
 *   fail TYPE STATUS MESSAGE   fail(TYPE, MESSAGE, STATUS); STATUS - for none
 *   error LINE MESSAGE a script error on LINE
 *   invalid MESSAGE    an unusable result
 *   loop               runs forever
 *   grow               allocates 1 MiB at a time until refused, then
 *                      returns "survived", as a script that catches it
 *   trap               traps
 *   global             returns "fresh" and sets a global; returns "reused"
 *                      when the global was already set
 *
 * alternera_check reports a line that starts with "!" as a syntax error.
 */
#define ALTERNERA_GUEST_IMPLEMENTATION
#include "../../c_src/alternera_guest.h"

#include <stdlib.h>
#include <string.h>

static int global_set = 0;

static int starts(alternera_bytes text, const char *word, alternera_bytes *rest) {
  size_t n = strlen(word);
  if (text.len < n || memcmp(text.ptr, word, n) != 0) return 0;
  if (text.len > n && text.ptr[n] != ' ') return 0;
  rest->ptr = text.ptr + (text.len > n ? n + 1 : n);
  rest->len = text.len > n ? text.len - n - 1 : 0;
  return 1;
}

/* The next word of *text, which moves past it and one space. */
static alternera_bytes word(alternera_bytes *text) {
  size_t i = 0;
  while (i < text->len && text->ptr[i] != ' ') i++;
  alternera_bytes w = {text->ptr, i};
  size_t skip = i < text->len ? i + 1 : i;
  text->ptr += skip;
  text->len -= skip;
  return w;
}

static int64_t returned(alternera_bytes value, int flags, alternera_bytes type) {
  return alternera_reply(ALTERNERA_RETURNED, flags, value, type, alternera_none, alternera_none);
}

static int64_t nothing(alternera_bytes outputs) {
  return alternera_reply(ALTERNERA_NOTHING, 0, alternera_none, alternera_none, alternera_none,
                         outputs);
}

static int64_t read_body(alternera_bytes which_name) {
  int which = which_name.len == 8 && memcmp(which_name.ptr, "response", 8) == 0
                  ? ALTERNERA_RESPONSE_BODY
                  : ALTERNERA_REQUEST_BODY;
  size_t cap = 64, len = 0;
  char *buffer = alternera_mem_alloc(cap);
  if (!buffer) return nothing(alternera_none);
  for (;;) {
    if (len + 7 > cap) {
      cap *= 2;
      char *grown = alternera_mem_realloc(buffer, cap);
      if (!grown) return nothing(alternera_none);
      buffer = grown;
    }
    int32_t got = alternera_body_read(which, (int64_t)len, buffer + len, 7);
    if (got < 0) {
      return alternera_reply(ALTERNERA_SCRIPT_ERROR, 0, alternera_str("no such body"),
                             alternera_str("1"), alternera_none, alternera_none);
    }
    if (got == 0) break;
    len += (size_t)got;
  }
  alternera_bytes body = {buffer, len};
  return returned(body, 0, alternera_none);
}

static int64_t host(alternera_bytes rest, int catch_error) {
  alternera_bytes op = word(&rest);
  alternera_bytes answer, type, message;
  switch (alternera_host(op.ptr, op.len, rest.ptr, rest.len, &answer, &type, &message)) {
    case ALTERNERA_HOST_OK:
      return returned(answer, ALTERNERA_VALUE_JSON, alternera_none);
    case ALTERNERA_HOST_FAILED:
      if (catch_error) return returned(alternera_str("caught"), 0, alternera_none);
      return alternera_reply(ALTERNERA_HOST_ERROR, 0, type, message, alternera_none,
                             alternera_none);
    default:
      return nothing(alternera_none);
  }
}

static int64_t grow(void) {
  /* Held on purpose: a script that keeps what it allocated. */
  void *held = NULL;
  for (;;) {
    void **chunk = alternera_mem_alloc(1024 * 1024);
    if (!chunk) break;
    *chunk = held;
    held = chunk;
  }
  return returned(alternera_str("survived"), 0, alternera_none);
}

ALTERNERA_EXPORT("alternera_run") int64_t alternera_run(int32_t ptr, int32_t len) {
  alternera_request request;
  if (alternera_parse_request((const char *)(uintptr_t)ptr, (size_t)len, &request) != 0) {
    return alternera_reply(ALTERNERA_SCRIPT_ERROR, 0, alternera_str("bad request frame"),
                           alternera_none, alternera_none, alternera_none);
  }
  alternera_bytes source = request.source, rest;

  if (starts(source, "return", &rest)) return returned(rest, 0, alternera_none);
  if (starts(source, "json", &rest)) return returned(rest, ALTERNERA_VALUE_JSON, alternera_none);
  if (starts(source, "typed", &rest)) {
    alternera_bytes type = word(&rest);
    return returned(rest, ALTERNERA_HAS_CONTENT_TYPE, type);
  }
  if (starts(source, "nothing", &rest)) return nothing(alternera_none);
  if (starts(source, "env", &rest)) return returned(request.env, 0, alternera_none);
  if (starts(source, "body", &rest)) return read_body(rest);
  if (starts(source, "hostcatch", &rest)) return host(rest, 1);
  if (starts(source, "hostloop", &rest)) {
    long n = strtol(rest.ptr, NULL, 10);
    alternera_bytes answer, type, message;
    for (long i = 0; i < n; i++) {
      alternera_host("log", 3, "\"tick\"", 6, &answer, &type, &message);
    }
    return nothing(alternera_none);
  }
  if (starts(source, "host", &rest)) return host(rest, 0);
  if (starts(source, "outputs", &rest)) return nothing(rest);
  if (starts(source, "fail", &rest)) {
    alternera_bytes type = word(&rest);
    alternera_bytes status = word(&rest);
    if (status.len == 1 && status.ptr[0] == '-') status = alternera_none;
    return alternera_reply(ALTERNERA_FAILED, 0, type, rest, status, alternera_none);
  }
  if (starts(source, "error", &rest)) {
    alternera_bytes line = word(&rest);
    return alternera_reply(ALTERNERA_SCRIPT_ERROR, 0, rest, line, alternera_none,
                           alternera_none);
  }
  if (starts(source, "invalid", &rest)) {
    return alternera_reply(ALTERNERA_INVALID_RESULT, 0, rest, alternera_none, alternera_none,
                           alternera_none);
  }
  if (starts(source, "loop", &rest)) {
    volatile unsigned long spins = 0;
    for (;;) spins++;
  }
  if (starts(source, "grow", &rest)) return grow();
  if (starts(source, "trap", &rest)) __builtin_trap();
  if (starts(source, "global", &rest)) {
    int was = global_set;
    global_set = 1;
    return returned(alternera_str(was ? "reused" : "fresh"), 0, alternera_none);
  }
  return alternera_reply(ALTERNERA_SCRIPT_ERROR, 0, alternera_str("unknown command"),
                         alternera_str("1"), alternera_none, alternera_none);
}

ALTERNERA_EXPORT("alternera_check") int64_t alternera_check(int32_t ptr, int32_t len) {
  const char *source = (const char *)(uintptr_t)ptr;
  static const char none[] = "[]";
  int line = 1;
  for (int32_t i = 0; i < len; i++) {
    if ((i == 0 || source[i - 1] == '\n') && source[i] == '!') {
      char *json = alternera_mem_alloc(64);
      if (!json) return 0;
      int n = 0;
      const char *head = "[{\"line\":";
      memcpy(json, head, strlen(head));
      n += (int)strlen(head);
      char digits[12];
      int d = 0, value = line;
      do {
        digits[d++] = (char)('0' + value % 10);
        value /= 10;
      } while (value);
      while (d) json[n++] = digits[--d];
      const char *tail = ",\"message\":\"unexpected !\"}]";
      memcpy(json + n, tail, strlen(tail));
      n += (int)strlen(tail);
      return alternera_pack(json, (size_t)n);
    }
    if (source[i] == '\n') line++;
  }
  return alternera_pack(none, sizeof(none) - 1);
}
