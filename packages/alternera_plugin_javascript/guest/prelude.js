// The JavaScript step's API, evaluated once when the module is built (the
// snapshot holds it), as one function the C glue (javascript_guest.c) calls
// with its native functions. It answers the glue's entry points: `run`,
// `failure` and `problems`. Nothing of it is a global until `run` installs
// the script's globals, and every builtin it relies on is taken here, so a
// script that replaces JSON.stringify or Object.keys changes only its own
// results.
//
// A run's answer, the "descriptor", is the reply frame as an array:
// [status, flags, a, b, c, outputs], each of a, b and c a string, or for
// `a` a negative number meaning "the bytes of the own body as they came"
// (-1 the request's, -2 the response's), so a script that returns the body
// it read gives back the very bytes it got.
(function (native) {
  "use strict";

  const RETURNED = 0;
  const NOTHING = 1;
  const FAILED = 2;
  const SCRIPT_ERROR = 3;
  const INVALID_RESULT = 5;
  const HOST_ERROR = 6;
  const VALUE_JSON = 1;
  const HAS_CONTENT_TYPE = 2;

  const REQUEST = 0;
  const RESPONSE = 1;

  const global = globalThis;
  const stringify = JSON.stringify;
  const parse = JSON.parse;
  const keys = Object.keys;
  const defineProperty = Object.defineProperty;
  const getPrototypeOf = Object.getPrototypeOf;
  const ObjectProto = Object.prototype;
  const ErrorCtor = Error;
  const isInteger = Number.isInteger;
  const StringCtor = String;
  const isArray = Array.isArray;
  const exec = RegExp.prototype.exec;
  const call = Function.prototype.call;
  const join = Array.prototype.join;
  const map = Array.prototype.map;

  const kFail = Symbol("fail");
  const kHost = Symbol("host");

  let own = REQUEST;
  // The own body's string as the script read it, to know a returned
  // string is that body unchanged.
  let ownBody;

  function text(value) {
    try {
      return StringCtor(value);
    } catch (_error) {
      return "a value that cannot be shown as text";
    }
  }

  // Drops trailing undefined arguments, so an optional argument left out
  // is left out of the host call, not sent as null.
  function args(list) {
    let n = list.length;
    while (n > 0 && list[n - 1] === undefined) n--;
    const out = [];
    for (let i = 0; i < n; i++) out[i] = list[i];
    return out;
  }

  function host(op, list) {
    const reply = native.host(op, stringify(args(list)));
    if (reply[0] === 0) return parse(reply[1]);
    const error = new ErrorCtor(reply[2]);
    defineProperty(error, "type", { value: reply[1], enumerable: true });
    defineProperty(error, kHost, { value: true });
    throw error;
  }

  // A message's body is read from the host when the script first reads
  // it, once; a step that holds no body reads null.
  function message(m, which) {
    if (m === null || typeof m !== "object") return m;
    const size = m.body_size;
    delete m.body_size;
    let loaded = false;
    let body;
    defineProperty(m, "body", {
      enumerable: true,
      configurable: true,
      get() {
        if (!loaded) {
          body = size === null || size === undefined ? null : native.body(which, size);
          loaded = true;
          if (which === own) ownBody = body;
        }
        return body;
      },
      set(value) {
        loaded = true;
        body = value;
      }
    });
    return m;
  }

  function install(env) {
    own = env.own === "res" ? RESPONSE : REQUEST;
    ownBody = undefined;
    global.req = message(env.req, REQUEST);
    global.res = message(env.res === undefined ? null : env.res, RESPONSE);
    global.vars = env.vars || {};
    global.steps = env.steps || {};
    global.input = env.input || {};
    global.context = env.context || {};
    global.err = env.err === undefined ? null : env.err;
    global.outputs = {};
    global.store = store;
    global.tenant = tenant;
    global.pipeline = pipeline;
    global.fail = fail;
    global.log = log;
    global.console = { log: log, info: log, warn: log, error: log };
  }

  const store = {
    get(name, key, fallback) {
      return host("store.get", [name, key, fallback])[0];
    },
    // true, or false when `if_absent` found the key there.
    put(name, key, value, opts) {
      return host("store.put", [name, key, value, opts])[0];
    },
    // The new value, or false when the key is missing and not created.
    update(name, key, opts) {
      return host("store.update", [name, key, opts])[0];
    },
    delete(name, key) {
      return host("store.delete", [name, key])[0];
    },
    // { entries: [{ key, value, age }], more }
    list(name, opts) {
      const answer = host("store.list", [name, opts]);
      return { entries: answer[0], more: answer[1] };
    }
  };

  const tenant = {
    var(name) {
      return host("tenant.var", [name])[0];
    },
    secret(name) {
      return host("tenant.secret", [name])[0];
    }
  };

  const pipeline = {
    // The callee's result; req, res and vars are what it left, its body
    // the step's own from then on.
    call(name, inputs) {
      const answer = host("pipeline.call", [name, inputs]);
      const exchange = answer[1] || {};
      native.forget();
      ownBody = undefined;
      if (exchange.req !== undefined) global.req = message(exchange.req, REQUEST);
      if (exchange.res !== undefined) global.res = message(exchange.res, RESPONSE);
      if (exchange.vars !== undefined) global.vars = exchange.vars;
      return answer[0];
    }
  };

  function fail(type, message, status) {
    const error = new ErrorCtor(message === undefined || message === null ? "" : text(message));
    defineProperty(error, kFail, {
      value: {
        type: text(type),
        message: message === undefined || message === null ? "" : text(message),
        status: isInteger(status) && status > 0 ? text(status) : ""
      }
    });
    throw error;
  }

  function log() {
    host("log", [call.call(join, call.call(map, arguments, text), " ")]);
  }

  function outputsJson() {
    const value = global.outputs;
    if (value === null || typeof value !== "object" || isArray(value)) return "";
    if (keys(value).length === 0) return "";
    try {
      return stringify(value) || "";
    } catch (_error) {
      return "";
    }
  }

  function lineOf(error) {
    if (error === null || typeof error !== "object") return "";
    let stack;
    try {
      stack = error.stack;
    } catch (_error) {
      return "";
    }
    if (typeof stack !== "string") return "";
    const match = call.call(exec, /\bscript:(\d+)/, stack);
    return match ? match[1] : "";
  }

  function errorText(error) {
    if (error instanceof ErrorCtor) {
      const name = text(error.name);
      const msg = text(error.message);
      return msg === "" ? name : name + ": " + msg;
    }
    return "uncaught " + text(error);
  }

  function failure(error) {
    const outputs = outputsJson();
    if (error !== null && typeof error === "object") {
      const failed = error[kFail];
      if (failed) return [FAILED, 0, failed.type, failed.message, failed.status, outputs];
      if (error[kHost]) return [HOST_ERROR, 0, text(error.type), text(error.message), "", outputs];
    }
    return [SCRIPT_ERROR, 0, errorText(error), lineOf(error), "", outputs];
  }

  function raw(value) {
    return value === ownBody && typeof value === "string" ? -1 - own : value;
  }

  const stringHint =
    "the target takes a string: return a string, JSON.stringify(value) for JSON, " +
    "or { body, contentType }";

  function bodyWithType(result) {
    if (getPrototypeOf(result) !== ObjectProto) return null;
    const names = keys(result);
    if (names.length !== 2 || !("body" in result) || !("contentType" in result)) return null;
    if (typeof result.body !== "string" || typeof result.contentType !== "string") return null;
    return result;
  }

  function finish(result, mode) {
    const outputs = outputsJson();
    if (result === undefined || result === null) {
      return [NOTHING, 0, "", "", "", outputs];
    }
    if (mode === "string") {
      if (typeof result === "string") return [RETURNED, 0, raw(result), "", "", outputs];
      const typed = typeof result === "object" ? bodyWithType(result) : null;
      if (typed) {
        return [RETURNED, HAS_CONTENT_TYPE, raw(typed.body), typed.contentType, "", outputs];
      }
      return [INVALID_RESULT, 0, stringHint, "", "", outputs];
    }
    let json;
    try {
      json = stringify(result);
    } catch (error) {
      return [INVALID_RESULT, 0, "the returned value is not JSON: " + errorText(error), "", "", outputs];
    }
    if (json === undefined) {
      return [INVALID_RESULT, 0, "the returned value is not JSON: " + typeof result, "", "", outputs];
    }
    return [RETURNED, VALUE_JSON, json, "", "", outputs];
  }

  return {
    // fn: the script compiled as a function; envJson: the request frame's env.
    run(fn, envJson) {
      const env = parse(envJson);
      install(env);
      let result;
      try {
        result = fn();
      } catch (error) {
        return failure(error);
      }
      return finish(result, env.mode);
    },
    failure: failure,
    // What alternera_check answers for a source that did not compile.
    problems(error) {
      const line = lineOf(error);
      return stringify([
        line === "" ? { message: errorText(error) } : { line: +line, message: errorText(error) }
      ]);
    }
  };
})
