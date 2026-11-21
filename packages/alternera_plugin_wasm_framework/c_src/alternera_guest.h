/*
 * alternera_guest.h: the guest side of the Alternera WebAssembly language
 * interface, version 0.
 *
 * A language plugin's module is a WebAssembly core module (a WASI reactor)
 * that runs one script per call. The proxy instantiates the module afresh
 * for every call and discards it after, so nothing a script leaves behind
 * reaches the next call. This header is everything a guest author needs:
 * the two imports, the exports the proxy calls, the frame formats and a
 * few helpers. `docs/internals.adoc` in the framework package describes
 * the host side.
 *
 * Use it as a single-header library: include it anywhere, and in exactly
 * one C file define ALTERNERA_GUEST_IMPLEMENTATION before including it.
 * That file then defines the exports `alternera_abi`, `alternera_alloc`
 * and `alternera_allocation_refused`; the guest defines `alternera_run`
 * and `alternera_check` itself.
 *
 * Exports the proxy calls:
 *
 *   int32_t alternera_abi(void)                 the interface version, 0
 *   int32_t alternera_alloc(int32_t len)        a buffer of len bytes, 0 when refused
 *   int64_t alternera_run(int32_t ptr, int32_t len)
 *       one call; ptr/len is the request frame, the result is
 *       (reply_ptr << 32) | reply_len of the reply frame
 *   int64_t alternera_check(int32_t ptr, int32_t len)
 *       compile only; ptr/len is the source, the result points at a JSON
 *       array of {"line": n, "message": "..."} (empty when it compiles;
 *       line is null for a problem of the whole source). A guest with
 *       nothing to check answers alternera_no_problems().
 *   int32_t alternera_allocation_refused(void)  optional: after a trap the
 *       proxy calls it, and 1 (an allocation was refused during the call)
 *       makes the call end as memory_limit instead of a trap. For a guest
 *       whose language aborts on a refused allocation.
 *   memory, and _initialize (a reactor's, unless the module is
 *   pre-initialised)
 *
 * Imports, module "alternera":
 *
 *   int64_t host_call(op_ptr, op_len, arg_ptr, arg_len)
 *       every host function, the operation named by a string ("store.get",
 *       "tenant.var", "pipeline.call", "log", ...). The host writes its
 *       reply into a buffer it gets from alternera_alloc and returns
 *       (ptr << 32) | len; the reply's first byte is 0 for ok (the rest is
 *       the operation's JSON answer) or 1 for an error (the rest is two
 *       fields, the error's type and its message). 0 when the guest
 *       refused the buffer.
 *   int32_t body_read(which, offset, ptr, len)
 *       copies up to len bytes of a held body from offset into guest
 *       memory: which is ALTERNERA_REQUEST_BODY or ALTERNERA_RESPONSE_BODY.
 *       Returns the bytes copied (0 at the end), or -1 when the step holds
 *       no such body. The body is not in the request frame: a script that
 *       never reads it copies nothing.
 *
 * Frames. A field is a 32-bit little-endian length and that many bytes.
 *
 *   request frame:  field source, then the env (JSON) to the end. The env
 *                   holds req, res, vars, steps, input, context, err, the
 *                   own side ("req" or "res"), the mode ("string" when the
 *                   step's target takes a string, "value" when it takes any
 *                   JSON value) and, for each message, body_size (null when
 *                   the step holds no body).
 *   reply frame:    u8 status, u8 flags, then four fields a, b, c, outputs:
 *     ALTERNERA_RETURNED         a = the value, b = the content type when
 *                                flags has ALTERNERA_HAS_CONTENT_TYPE; the
 *                                value is raw bytes, or JSON when flags has
 *                                ALTERNERA_VALUE_JSON
 *     ALTERNERA_NOTHING          the script returned nothing
 *     ALTERNERA_FAILED           fail(type, message, status): a = type,
 *                                b = message, c = status as decimal text or
 *                                empty
 *     ALTERNERA_SCRIPT_ERROR     a = message, b = the line as decimal text
 *                                or empty
 *     ALTERNERA_ALLOCATION_REFUSED
 *                                the guest was refused memory; the reply
 *                                helpers send it whatever the script
 *                                returned once any allocation was refused
 *     ALTERNERA_INVALID_RESULT   a = why the returned value is unusable
 *     ALTERNERA_HOST_ERROR       a host call failed and the script did not
 *                                handle it: a = type, b = message, as the
 *                                host gave them
 *   In every status, outputs is a JSON object of the named values the
 *   script set, or empty for none.
 *
 * The memory limit a script cannot swallow: an interpreter turns a refused
 * allocation into an error the script may catch. Route the interpreter's
 * allocator through alternera_mem_alloc / alternera_mem_realloc, which set
 * a flag on a refusal; alternera_reply then answers
 * ALTERNERA_ALLOCATION_REFUSED whatever the script did after, and the
 * proxy fails the step with memory_limit.
 *
 * Named parameters, the custom section `alternera.uses`. A module a user
 * uploads into a step declares the host resources it reaches as named
 * parameters, which the step binds to the tenant's stores, pipelines,
 * variables and secrets. The section's content is UTF-8 JSON, every key
 * optional:
 *
 *   {"stores": {"sessions": ["get", "put"]}, "pipelines": ["enrich"],
 *    "variables": ["region"], "secrets": ["api_key"]}
 *
 * `stores` maps a parameter to the operations it is used for, from get,
 * put, update, delete and list; the others list parameter names. A name
 * is 1 to 64 characters of A-Z a-z 0-9 _ . - and a module carries at most
 * one such section. The guest passes its own parameter name as the first
 * argument of a host call (`store.get` with ["sessions", key],
 * `pipeline.call` with ["enrich", inputs], `tenant.var` with ["region"],
 * `tenant.secret` with ["api_key"]); the host translates it through the
 * step's bindings and refuses a name or an operation the section does not
 * declare. `log` is always allowed, and is the only host call a module
 * without the section may make. Write the section with ALTERNERA_USES, in
 * one C file:
 *
 *   ALTERNERA_USES("{\"stores\":{\"sessions\":[\"get\",\"put\"]}}");
 *
 * A language plugin's interpreter does not carry the section: its step
 * reaches what the script names.
 */
#ifndef ALTERNERA_GUEST_H
#define ALTERNERA_GUEST_H

#include <stddef.h>
#include <stdint.h>

#define ALTERNERA_ABI 0

#define ALTERNERA_RETURNED 0
#define ALTERNERA_NOTHING 1
#define ALTERNERA_FAILED 2
#define ALTERNERA_SCRIPT_ERROR 3
#define ALTERNERA_ALLOCATION_REFUSED 4
#define ALTERNERA_INVALID_RESULT 5
#define ALTERNERA_HOST_ERROR 6

#define ALTERNERA_VALUE_JSON 1
#define ALTERNERA_HAS_CONTENT_TYPE 2

#define ALTERNERA_REQUEST_BODY 0
#define ALTERNERA_RESPONSE_BODY 1

#define ALTERNERA_HOST_OK 0
#define ALTERNERA_HOST_FAILED 1
#define ALTERNERA_HOST_REFUSED (-1)

#define ALTERNERA_EXPORT(name) __attribute__((export_name(name)))

/*
 * Writes the custom section `alternera.uses` from one JSON string literal,
 * at file scope, without its terminating NUL. Use it once in a module:
 * the linker joins sections of one name from several files into one,
 * which would no longer be JSON.
 *
 * It is assembler, not a variable: clang puts a variable given
 * __attribute__((section(".custom_section.NAME"))) in a data segment, not
 * in a custom section. Stringifying the literal escapes its quotes and
 * backslashes for the assembler's .ascii, so the section holds the
 * literal's text as C reads it.
 */
#define ALTERNERA_STRINGIFY_(x) #x
#define ALTERNERA_USES(json)                                    \
  __asm__(".section .custom_section.alternera.uses,\"\",@\n"    \
          ".ascii " ALTERNERA_STRINGIFY_(json) "\n"             \
          ".text\n")

__attribute__((import_module("alternera"), import_name("host_call"))) int64_t
alternera_host_call(const char *op, int32_t op_len, const char *arg, int32_t arg_len);

__attribute__((import_module("alternera"), import_name("body_read"))) int32_t
alternera_body_read(int32_t which, int64_t offset, char *ptr, int32_t len);

typedef struct {
  const char *ptr;
  size_t len;
} alternera_bytes;

typedef struct {
  alternera_bytes source;
  alternera_bytes env;
} alternera_request;

/* Bytes from a C string, and none. */
alternera_bytes alternera_str(const char *text);
extern const alternera_bytes alternera_none;

/* The allocator to route an interpreter's allocations through. */
void *alternera_mem_alloc(size_t len);
void *alternera_mem_realloc(void *ptr, size_t len);
void alternera_mem_free(void *ptr);

/* Whether any allocation was refused in this call, and noting one. */
int alternera_refused(void);
void alternera_note_refused(void);

/* Splits a request frame. 0 when it is well formed. */
int alternera_parse_request(const char *ptr, size_t len, alternera_request *out);

/*
 * Calls host operation op with arg. ALTERNERA_HOST_OK with the JSON answer
 * in *answer, ALTERNERA_HOST_FAILED with the error's type and message in
 * *type and *message, or ALTERNERA_HOST_REFUSED when the reply could not be
 * allocated (the call is then an allocation refusal).
 */
int alternera_host(const char *op, size_t op_len, const char *arg, size_t arg_len,
                   alternera_bytes *answer, alternera_bytes *type, alternera_bytes *message);

/*
 * Frees the reply buffer of the last alternera_host call, which *answer,
 * *type and *message point into; copy what is needed first. A guest that
 * never calls it keeps every reply until the call ends.
 */
void alternera_host_release(void);

/* The reply frame for alternera_run, as the value it returns. */
int64_t alternera_reply(int status, int flags, alternera_bytes a, alternera_bytes b,
                        alternera_bytes c, alternera_bytes outputs);

/* A buffer as the value alternera_check returns, 0 when refused. */
int64_t alternera_pack(const char *ptr, size_t len);

/* What alternera_check returns when the source has no problem: []. */
int64_t alternera_no_problems(void);

/* The export: 1 when an allocation was refused during this call. */
int32_t alternera_allocation_refused(void);

#ifdef ALTERNERA_GUEST_IMPLEMENTATION

#include <stdlib.h>
#include <string.h>

const alternera_bytes alternera_none = {0, 0};

static int alternera_refused_flag = 0;
static char *alternera_last_reply = 0;

alternera_bytes alternera_str(const char *text) {
  alternera_bytes bytes = {text, text ? strlen(text) : 0};
  return bytes;
}

int alternera_refused(void) { return alternera_refused_flag; }

void alternera_note_refused(void) { alternera_refused_flag = 1; }

void *alternera_mem_alloc(size_t len) {
  void *ptr = malloc(len);
  if (!ptr && len > 0) alternera_refused_flag = 1;
  return ptr;
}

void *alternera_mem_realloc(void *ptr, size_t len) {
  void *grown = realloc(ptr, len);
  if (!grown && len > 0) alternera_refused_flag = 1;
  return grown;
}

void alternera_mem_free(void *ptr) { free(ptr); }

ALTERNERA_EXPORT("alternera_abi") int32_t alternera_abi(void) { return ALTERNERA_ABI; }

ALTERNERA_EXPORT("alternera_allocation_refused") int32_t alternera_allocation_refused(void) {
  return alternera_refused_flag;
}

ALTERNERA_EXPORT("alternera_alloc") int32_t alternera_alloc(int32_t len) {
  return (int32_t)(uintptr_t)alternera_mem_alloc(len > 0 ? (size_t)len : 1);
}

static uint32_t alternera_u32(const char *at) {
  const unsigned char *b = (const unsigned char *)at;
  return (uint32_t)b[0] | ((uint32_t)b[1] << 8) | ((uint32_t)b[2] << 16) | ((uint32_t)b[3] << 24);
}

static char *alternera_put_field(char *at, alternera_bytes field) {
  uint32_t len = (uint32_t)field.len;
  at[0] = (char)(len & 0xff);
  at[1] = (char)((len >> 8) & 0xff);
  at[2] = (char)((len >> 16) & 0xff);
  at[3] = (char)((len >> 24) & 0xff);
  if (field.len) memcpy(at + 4, field.ptr, field.len);
  return at + 4 + field.len;
}

int alternera_parse_request(const char *ptr, size_t len, alternera_request *out) {
  if (len < 4) return -1;
  uint32_t source_len = alternera_u32(ptr);
  if ((size_t)source_len > len - 4) return -1;
  out->source.ptr = ptr + 4;
  out->source.len = source_len;
  out->env.ptr = ptr + 4 + source_len;
  out->env.len = len - 4 - source_len;
  return 0;
}

int alternera_host(const char *op, size_t op_len, const char *arg, size_t arg_len,
                   alternera_bytes *answer, alternera_bytes *type, alternera_bytes *message) {
  int64_t packed = alternera_host_call(op, (int32_t)op_len, arg, (int32_t)arg_len);
  const char *reply = (const char *)(uintptr_t)(uint32_t)((uint64_t)packed >> 32);
  size_t reply_len = (size_t)(uint32_t)packed;
  if (!reply || reply_len == 0) {
    alternera_refused_flag = 1;
    return ALTERNERA_HOST_REFUSED;
  }
  alternera_last_reply = (char *)reply;
  if (reply[0] == ALTERNERA_HOST_OK) {
    answer->ptr = reply + 1;
    answer->len = reply_len - 1;
    return ALTERNERA_HOST_OK;
  }
  /* An error: two fields, its type and its message. */
  const char *at = reply + 1;
  size_t left = reply_len - 1;
  *type = alternera_none;
  *message = alternera_none;
  if (left >= 4 && alternera_u32(at) <= left - 4) {
    type->ptr = at + 4;
    type->len = alternera_u32(at);
    at += 4 + type->len;
    left -= 4 + type->len;
    if (left >= 4 && alternera_u32(at) <= left - 4) {
      message->ptr = at + 4;
      message->len = alternera_u32(at);
    }
  }
  return ALTERNERA_HOST_FAILED;
}

void alternera_host_release(void) {
  free(alternera_last_reply);
  alternera_last_reply = 0;
}

/* The reply sent when even the reply could not be allocated. */
static char alternera_refused_reply[2 + 4 * 4] = {ALTERNERA_ALLOCATION_REFUSED, 0};

int64_t alternera_pack(const char *ptr, size_t len) {
  return (int64_t)(((uint64_t)(uint32_t)(uintptr_t)ptr << 32) | (uint64_t)(uint32_t)len);
}

static const char alternera_no_problems_json[2] = {'[', ']'};

int64_t alternera_no_problems(void) {
  return alternera_pack(alternera_no_problems_json, sizeof(alternera_no_problems_json));
}

int64_t alternera_reply(int status, int flags, alternera_bytes a, alternera_bytes b,
                        alternera_bytes c, alternera_bytes outputs) {
  if (alternera_refused_flag) {
    return alternera_pack(alternera_refused_reply, sizeof(alternera_refused_reply));
  }
  size_t len = 2 + 16 + a.len + b.len + c.len + outputs.len;
  char *reply = malloc(len);
  if (!reply) {
    alternera_refused_flag = 1;
    return alternera_pack(alternera_refused_reply, sizeof(alternera_refused_reply));
  }
  reply[0] = (char)status;
  reply[1] = (char)flags;
  char *at = reply + 2;
  at = alternera_put_field(at, a);
  at = alternera_put_field(at, b);
  at = alternera_put_field(at, c);
  alternera_put_field(at, outputs);
  return alternera_pack(reply, len);
}

#endif /* ALTERNERA_GUEST_IMPLEMENTATION */
#endif /* ALTERNERA_GUEST_H */
