/*
 * The JavaScript step's guest: QuickJS (the quickjs-ng sources) on the
 * framework's guest interface, version 0 (alternera_guest.h). Built by
 * build.sh beside it into ../priv/javascript.wasm.
 *
 * The engine, its context and the API prelude (prelude.js) are set up once,
 * in `alternera_preinit`, and the module's memory is snapshotted after it
 * (Wizer), so a call starts from a ready engine. Every call still runs in a
 * fresh instance of that snapshot: nothing one script leaves reaches the
 * next.
 *
 * The script's source is the body of a function: the glue compiles
 *
 *     (function () {<source>
 *     })
 *
 * with the opening on the script's own first line, so a line number in an
 * error is the script's, and calls it through the prelude's `run`.
 *
 * This file includes quickjs.c itself rather than linking it, for one
 * reason: the context seeds its random state and its hash seed from the
 * clock when it is created, which would put the build's time into the
 * snapshot (no two builds alike) and give every call the same
 * Math.random sequence. The glue sets both to fixed values before the
 * snapshot and reseeds them from WASI's random source at the start of each
 * call, which needs the context's private fields.
 */
#define ALTERNERA_GUEST_IMPLEMENTATION
#include "alternera_guest.h"

#include "quickjs.c"

#include <malloc.h>
#include <unistd.h>

/* The engine's own stack limit, so deep recursion is a RangeError the
 * script can catch rather than the runtime stopping the call. The engine
 * counts the module's shadow stack (1 MiB, build.sh); the runtime also
 * bounds the native stack the module's frames take (Wasmtime's 512 KiB
 * max_wasm_stack). On Wasmtime 51 that ran out first with the engine at
 * 256 KiB and not at 192 KiB (javascript_api_test.exs; on Wasmtime 47 the
 * edge lay between 256 and 512 KiB), so the engine stops at half the
 * failing size. A deeper
 * native frame per call (callbacks through builtins) can still reach the
 * runtime's limit: the call then fails as "call stack exhausted". */
#define ALT_MAX_STACK (128 * 1024)

/* A body is read from the host in pieces of this size. */
#define ALT_BODY_PIECE (64 * 1024)

static const char alt_prelude[] = {
#embed "prelude.js"
    , 0};

static JSRuntime *alt_rt;
static JSContext *alt_ctx;
static JSValue alt_api;

/* The bodies read in this call, by side, as their bytes came. */
static char *alt_raw[2];
static size_t alt_raw_len[2];

/* The engine's allocations go through the guest interface's allocator, so a
 * refused one fails the call with memory_limit whatever the script does
 * with the error it gets. */
static void *alt_calloc(void *opaque, size_t count, size_t size) {
  size_t total;
  if (__builtin_mul_overflow(count, size, &total)) {
    alternera_note_refused();
    return NULL;
  }
  void *ptr = alternera_mem_alloc(total);
  if (ptr) memset(ptr, 0, total);
  return ptr;
}

static void *alt_malloc(void *opaque, size_t size) { return alternera_mem_alloc(size); }

static void alt_free(void *opaque, void *ptr) { alternera_mem_free(ptr); }

static void *alt_realloc(void *opaque, void *ptr, size_t size) {
  if (size == 0) {
    alternera_mem_free(ptr);
    return NULL;
  }
  return alternera_mem_realloc(ptr, size);
}

static size_t alt_usable_size(const void *ptr) { return malloc_usable_size((void *)ptr); }

static const JSMallocFunctions alt_malloc_functions = {
    alt_calloc, alt_malloc, alt_free, alt_realloc, alt_usable_size,
};

/* native.host(op, argJson): [0, answerJson] or [1, type, message]. */
static JSValue alt_native_host(JSContext *ctx, JSValueConst this_val, int argc,
                               JSValueConst *argv) {
  size_t op_len, arg_len;
  const char *op = JS_ToCStringLen(ctx, &op_len, argv[0]);
  if (!op) return JS_EXCEPTION;
  const char *arg = JS_ToCStringLen(ctx, &arg_len, argv[1]);
  if (!arg) {
    JS_FreeCString(ctx, op);
    return JS_EXCEPTION;
  }

  alternera_bytes answer, type, message;
  int status = alternera_host(op, op_len, arg, arg_len, &answer, &type, &message);
  JS_FreeCString(ctx, op);
  JS_FreeCString(ctx, arg);

  if (status == ALTERNERA_HOST_REFUSED) return JS_ThrowOutOfMemory(ctx);

  JSValue reply = JS_NewArray(ctx);
  if (status == ALTERNERA_HOST_OK) {
    JS_SetPropertyUint32(ctx, reply, 0, JS_NewInt32(ctx, 0));
    JS_SetPropertyUint32(ctx, reply, 1, JS_NewStringLen(ctx, answer.ptr, answer.len));
  } else {
    JS_SetPropertyUint32(ctx, reply, 0, JS_NewInt32(ctx, 1));
    JS_SetPropertyUint32(ctx, reply, 1, JS_NewStringLen(ctx, type.ptr, type.len));
    JS_SetPropertyUint32(ctx, reply, 2, JS_NewStringLen(ctx, message.ptr, message.len));
  }
  /* The strings are copies: the host's reply buffer can go. */
  alternera_host_release();
  return reply;
}

/* native.body(which, size): the whole body of a side as a string, or null
 * when the step holds none. Its bytes are kept for the call, so a script
 * that returns the body unchanged gives back exactly what came. */
static JSValue alt_native_body(JSContext *ctx, JSValueConst this_val, int argc,
                               JSValueConst *argv) {
  int32_t which = 0;
  double hint = 0;
  JS_ToInt32(ctx, &which, argv[0]);
  JS_ToFloat64(ctx, &hint, argv[1]);
  if (which != ALTERNERA_REQUEST_BODY && which != ALTERNERA_RESPONSE_BODY) return JS_NULL;

  size_t cap = hint > 0 && hint < (double)SIZE_MAX ? (size_t)hint + 1 : ALT_BODY_PIECE;
  size_t len = 0;
  char *buffer = alternera_mem_alloc(cap);
  if (!buffer) return JS_ThrowOutOfMemory(ctx);

  /* Sized to the body plus one spare byte, so the read that finds its end
   * needs no larger buffer; grown only for a body longer than its size. */
  for (;;) {
    if (len == cap) {
      size_t grown_cap = cap * 2;
      char *grown = alternera_mem_realloc(buffer, grown_cap);
      if (!grown) {
        alternera_mem_free(buffer);
        return JS_ThrowOutOfMemory(ctx);
      }
      buffer = grown;
      cap = grown_cap;
    }
    size_t want = cap - len;
    if (want > ALT_BODY_PIECE) want = ALT_BODY_PIECE;
    int32_t got = alternera_body_read(which, (int64_t)len, buffer + len, (int32_t)want);
    if (got < 0) {
      alternera_mem_free(buffer);
      return JS_NULL;
    }
    if (got == 0) break;
    len += (size_t)got;
  }

  JSValue body = JS_NewStringLen(ctx, buffer, len);
  if (JS_IsException(body)) {
    alternera_mem_free(buffer);
    return body;
  }
  alternera_mem_free(alt_raw[which]);
  alt_raw[which] = buffer;
  alt_raw_len[which] = len;
  return body;
}

/* native.forget(): the bodies changed (a pipeline call); read them again. */
static JSValue alt_native_forget(JSContext *ctx, JSValueConst this_val, int argc,
                                 JSValueConst *argv) {
  for (int i = 0; i < 2; i++) {
    alternera_mem_free(alt_raw[i]);
    alt_raw[i] = NULL;
    alt_raw_len[i] = 0;
  }
  return JS_UNDEFINED;
}

/* The engine, its context and the prelude: run once, before the snapshot
 * (or on the first call of a module that was not pre-initialised). */
static int alt_setup(void) {
  alt_rt = JS_NewRuntime2(&alt_malloc_functions, NULL);
  if (!alt_rt) return -1;
  JS_SetMaxStackSize(alt_rt, ALT_MAX_STACK);

  JSContext *ctx = JS_NewContextRaw(alt_rt);
  if (!ctx) return -1;
  /* Fixed, so the snapshot holds no time; reseeded per call. */
  ctx->random_state = 0x9e3779b97f4a7c15ULL;
  ctx->hash_seed = 0x2545f491;

  /* The standard library without the performance timer (whose origin
   * would be the build's time). */
  if (JS_AddIntrinsicBaseObjects(ctx) || JS_AddIntrinsicDate(ctx) || JS_AddIntrinsicEval(ctx) ||
      JS_AddIntrinsicRegExp(ctx) || JS_AddIntrinsicJSON(ctx) || JS_AddIntrinsicProxy(ctx) ||
      JS_AddIntrinsicMapSet(ctx) || JS_AddIntrinsicTypedArrays(ctx) ||
      JS_AddIntrinsicPromise(ctx) || JS_AddIntrinsicWeakRef(ctx) || JS_AddIntrinsicAToB(ctx)) {
    return -1;
  }

  JSValue prelude = JS_Eval(ctx, alt_prelude, sizeof(alt_prelude) - 1, "alternera",
                            JS_EVAL_TYPE_GLOBAL | JS_EVAL_FLAG_STRICT);
  if (JS_IsException(prelude)) return -1;

  JSValue native = JS_NewObject(ctx);
  JS_SetPropertyStr(ctx, native, "host", JS_NewCFunction(ctx, alt_native_host, "host", 2));
  JS_SetPropertyStr(ctx, native, "body", JS_NewCFunction(ctx, alt_native_body, "body", 2));
  JS_SetPropertyStr(ctx, native, "forget",
                    JS_NewCFunction(ctx, alt_native_forget, "forget", 0));

  JSValue api = JS_Call(ctx, prelude, JS_UNDEFINED, 1, (JSValueConst *)&native);
  JS_FreeValue(ctx, prelude);
  JS_FreeValue(ctx, native);
  if (JS_IsException(api)) return -1;

  alt_api = api;
  alt_ctx = ctx;
  return 0;
}

/* Wizer's init function: the snapshot is taken after it returns. */
ALTERNERA_EXPORT("alternera_preinit") void alternera_preinit(void) {
  if (alt_setup() != 0) __builtin_trap();
}

/* Per call: the stack's top as this call has it, and fresh random state. */
static void alt_begin(void) {
  JS_UpdateStackTop(alt_rt);
  uint64_t seed = 0;
  if (getentropy(&seed, sizeof(seed)) != 0 || seed == 0) {
    struct timespec now;
    clock_gettime(CLOCK_REALTIME, &now);
    seed = ((uint64_t)now.tv_sec * 1000000000ULL + (uint64_t)now.tv_nsec) | 1;
  }
  alt_ctx->random_state = seed;
  /* No Map or Set exists before the script runs (the prelude makes none),
   * so the hash seed can change here. */
  alt_ctx->hash_seed = (uint32_t)(seed >> 32) ^ (uint32_t)seed;
}

/* The script wrapped as a function, NUL-terminated as JS_Eval needs. */
static char *alt_wrap(alternera_bytes source, size_t *len) {
  static const char head[] = "(function () {";
  static const char tail[] = "\n})";
  size_t total = sizeof(head) - 1 + source.len + sizeof(tail) - 1;
  char *wrapped = alternera_mem_alloc(total + 1);
  if (!wrapped) return NULL;
  memcpy(wrapped, head, sizeof(head) - 1);
  if (source.len) memcpy(wrapped + sizeof(head) - 1, source.ptr, source.len);
  memcpy(wrapped + sizeof(head) - 1 + source.len, tail, sizeof(tail) - 1);
  wrapped[total] = 0;
  *len = total;
  return wrapped;
}

static JSValue alt_api_call(const char *name, int argc, JSValueConst *argv) {
  JSValue fn = JS_GetPropertyStr(alt_ctx, alt_api, name);
  JSValue result = JS_Call(alt_ctx, fn, JS_UNDEFINED, argc, argv);
  JS_FreeValue(alt_ctx, fn);
  return result;
}

static int64_t alt_script_error(const char *message) {
  return alternera_reply(ALTERNERA_SCRIPT_ERROR, 0, alternera_str(message), alternera_none,
                         alternera_none, alternera_none);
}

/* The reply frame from the prelude's descriptor [status, flags, a, b, c,
 * outputs]; `a` a negative number is the own body's bytes as they came. */
static int64_t alt_reply(JSValue descriptor) {
  JSContext *ctx = alt_ctx;
  int32_t status = ALTERNERA_SCRIPT_ERROR, flags = 0;
  JSValue item = JS_GetPropertyUint32(ctx, descriptor, 0);
  JS_ToInt32(ctx, &status, item);
  JS_FreeValue(ctx, item);
  item = JS_GetPropertyUint32(ctx, descriptor, 1);
  JS_ToInt32(ctx, &flags, item);
  JS_FreeValue(ctx, item);

  alternera_bytes fields[4];
  const char *texts[4] = {NULL, NULL, NULL, NULL};
  for (int i = 0; i < 4; i++) {
    item = JS_GetPropertyUint32(ctx, descriptor, (uint32_t)(i + 2));
    fields[i] = alternera_none;
    if (JS_IsNumber(item)) {
      int32_t side = 0;
      JS_ToInt32(ctx, &side, item);
      side = -1 - side;
      if (i == 0 && (side == 0 || side == 1)) {
        fields[i].ptr = alt_raw[side];
        fields[i].len = alt_raw_len[side];
      }
    } else if (JS_IsString(item)) {
      size_t len;
      texts[i] = JS_ToCStringLen(ctx, &len, item);
      if (texts[i]) {
        fields[i].ptr = texts[i];
        fields[i].len = len;
      }
    }
    JS_FreeValue(ctx, item);
  }

  int64_t reply = alternera_reply(status, flags, fields[0], fields[1], fields[2], fields[3]);
  for (int i = 0; i < 4; i++) {
    if (texts[i]) JS_FreeCString(ctx, texts[i]);
  }
  return reply;
}

ALTERNERA_EXPORT("alternera_run") int64_t alternera_run(int32_t ptr, int32_t len) {
  if (!alt_ctx && alt_setup() != 0) return alt_script_error("the JavaScript engine did not start");
  alt_begin();

  alternera_request request;
  if (alternera_parse_request((const char *)(uintptr_t)ptr, (size_t)len, &request) != 0) {
    return alt_script_error("bad request frame");
  }

  size_t wrapped_len;
  char *wrapped = alt_wrap(request.source, &wrapped_len);
  if (!wrapped) return alt_script_error("out of memory");

  JSContext *ctx = alt_ctx;
  JSValue fn = JS_Eval(ctx, wrapped, wrapped_len, "script", JS_EVAL_TYPE_GLOBAL);
  alternera_mem_free(wrapped);

  JSValue descriptor;
  if (JS_IsException(fn)) {
    JSValue error = JS_GetException(ctx);
    descriptor = alt_api_call("failure", 1, (JSValueConst *)&error);
    JS_FreeValue(ctx, error);
  } else {
    JSValue env = JS_NewStringLen(ctx, request.env.ptr, request.env.len);
    JSValueConst run_args[2] = {fn, env};
    descriptor = alt_api_call("run", 2, run_args);
    JS_FreeValue(ctx, env);
    JS_FreeValue(ctx, fn);
  }

  if (JS_IsException(descriptor)) {
    JS_FreeValue(ctx, JS_GetException(ctx));
    return alt_script_error("the script's result could not be read");
  }
  int64_t reply = alt_reply(descriptor);
  JS_FreeValue(ctx, descriptor);
  return reply;
}

ALTERNERA_EXPORT("alternera_check") int64_t alternera_check(int32_t ptr, int32_t len) {
  static const char none[] = "[]";
  if (!alt_ctx && alt_setup() != 0) return 0;
  alt_begin();

  alternera_bytes source = {(const char *)(uintptr_t)ptr, (size_t)len};
  size_t wrapped_len;
  char *wrapped = alt_wrap(source, &wrapped_len);
  if (!wrapped) return 0;

  JSContext *ctx = alt_ctx;
  JSValue compiled = JS_Eval(ctx, wrapped, wrapped_len, "script",
                             JS_EVAL_TYPE_GLOBAL | JS_EVAL_FLAG_COMPILE_ONLY);
  alternera_mem_free(wrapped);
  if (!JS_IsException(compiled)) {
    JS_FreeValue(ctx, compiled);
    return alternera_pack(none, sizeof(none) - 1);
  }

  JSValue error = JS_GetException(ctx);
  JSValue problems = alt_api_call("problems", 1, (JSValueConst *)&error);
  JS_FreeValue(ctx, error);
  if (JS_IsException(problems)) {
    JS_FreeValue(ctx, JS_GetException(ctx));
    return 0;
  }
  size_t out_len;
  const char *text = JS_ToCStringLen(ctx, &out_len, problems);
  JS_FreeValue(ctx, problems);
  if (!text) return 0;
  /* Copied out of the engine's string, which is then freed. */
  char *out = alternera_mem_alloc(out_len);
  if (!out) {
    JS_FreeCString(ctx, text);
    return 0;
  }
  memcpy(out, text, out_len);
  JS_FreeCString(ctx, text);
  return alternera_pack(out, out_len);
}
