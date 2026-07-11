# Elixir / Erlang Coding Guidelines

Practical, opinionated guidance for writing readable, debuggable Elixir in this
codebase. Each rule is grounded in the official Elixir anti-pattern docs and
widely-cited community guidance (sources at the bottom). Where this project
already has a hard rule (e.g. error logging in `CLAUDE.md`), that rule wins and
is restated here.

The through-line of every section is the same: **make intent explicit, make
failures loud, and don't hide state or errors.**

---

## 1. No silent errors — always log

> **Project hard rule** (`CLAUDE.md`): *Every error MUST be logged. NEVER
> silently swallow errors.* This section explains the reasoning and the
> nuances, but the rule itself is non-negotiable.

### The principle

A discarded error is a debugging session you've scheduled for your future self
at the worst possible time — in production, with no breadcrumbs. The community
consensus is blunt: *avoid silently discarding errors; propagate or log them.*

### Rules

1. **Log before you handle.** Any branch that matches `{:error, reason}` and
   recovers (returns a fallback, notifies the user, retries) must
   `Logger.error/1` or `Logger.warning/1` first, including enough context to
   identify *which* operation and *which* entity failed.

   ```elixir
   # ✅ Log, then handle
   case Repo.update(changeset) do
     {:ok, record} ->
       {:ok, record}

     {:error, reason} ->
       Logger.error("Failed to update exchange #{id}: #{inspect(reason)}")
       {:error, :update_failed}
   end

   # ❌ Silent swallow — forbidden
   case Repo.update(changeset) do
     {:ok, record} -> {:ok, record}
     {:error, _} -> {:error, :update_failed}
   end
   ```

2. **Include identifying context.** `inspect(reason)` alone is rarely enough.
   Add the id, the tenant, the stream, the path — whatever lets you grep
   `logs/error.log` and find the row.

3. **Pick the right level.**
   - `Logger.error/1` — something failed that the operator needs to know about.
   - `Logger.warning/1` — recoverable / expected-but-notable (e.g. a budget
     rejection, a retried connection).
   - `Logger.debug/1` — hot-path detail you'd only want when chasing a bug.
     Hot paths (per-frame, per-stream) should avoid `info`+ logging by default.

4. **Don't double-log.** Log at the layer that has the most context and is
   actually deciding what to do, not at every frame on the way up. A reason
   tuple that bubbles through five functions should be logged once, where it's
   handled — not five times.

### The nuance: "always log" vs "let it crash"

"Always log" does **not** mean "always rescue." For *unexpected* errors, the
right move is often to let the process crash (see §2) — but a crash is already
loud (the supervisor logs the crash report with a stacktrace). The rule targets
the dangerous case: **code that catches an error and then quietly continues as
if nothing happened.** That is the silent failure we forbid. A crash is not
silent; a swallowed `{:error, _}` is.

---

## 2. `{:error, _}` tuples vs. "let it crash"

The single most important error-handling decision is: **is this error expected
or unexpected?** That answer picks your tool.

| Situation | Approach |
|---|---|
| **Expected**, recoverable, part of normal flow (user not found, validation failed, upstream returned 503, decode failed on untrusted input) | Return a tagged tuple `{:ok, value}` / `{:error, reason}` and pattern match on it. |
| **Unexpected**, a violated invariant, "this should never happen" (a config value that must exist is missing, a response we built ourselves won't serialize) | Let it crash. Raise, or use a `!` function, and let the supervisor restart a clean process. |

### Guidance

- **Default to tagged tuples** for anything a caller can meaningfully act on.
  Don't mix `nil` and `{:error, _}` as failure signals in the same function —
  pick one and be consistent; it makes behaviour predictable.
- **Only return an error tuple if the caller can do something with it.** If no
  caller will ever branch on `{:error, :the_universe_is_broken}`, raising is
  clearer and gives you a stacktrace for free.
- **Don't use `try/rescue` for control flow.** Prefer `case` + pattern matching
  on a non-bang function. `try/rescue` is for genuinely exceptional situations,
  interop with code that raises, or wrapping a `!` call you've deliberately
  chosen.

  ```elixir
  # ❌ exception as control flow
  try do
    IO.puts(File.read!(path))
  rescue
    e -> Logger.error(Exception.message(e))
  end

  # ✅ pattern match on the expected error
  case File.read(path) do
    {:ok, bin} -> IO.puts(bin)
    {:error, reason} -> Logger.error("read #{path} failed: #{inspect(reason)}")
  end
  ```

- **Use `!` (bang) functions when failure is genuinely unexpected.**
  `Jason.decode!(our_own_payload)` is fine — if *our* payload won't decode, that
  is a bug we want to crash on, not defensively pattern-match around.
- **Library/boundary functions should offer both variants** where it makes
  sense: `do_thing/1` returning a tuple and `do_thing!/1` raising.

This is consistent with the project rule in §1: expected errors get logged and
handled; unexpected ones crash loudly (and the crash report *is* the log).

---

## 3. When to use `with`

`with` exists to flatten a "pyramid of doom" of nested `case` statements where
**each step depends on the previous one succeeding and you bail out the same way
on any failure.** That is its sweet spot — a happy-path pipeline of
`{:ok, _}`-returning steps.

```elixir
# ✅ Good use of with: linear happy path, bail out on first failure
with {:ok, encoded} <- File.read(path),
     {:ok, decoded} <- Base.decode64(encoded) do
  {:ok, String.trim(decoded)}
end
```

When every step returns a comparable shape and the caller just needs "the first
thing that went wrong," the non-`else` form returns that failing value verbatim.
That's clean and self-documenting.

### The `else` trap (the key rule)

The most cited `with` anti-pattern is the **complex `else` clause**. The moment
your `else` is doing surgery to figure out *which* step failed, `with` is the
wrong tool — or your steps aren't shaped right.

```elixir
# ❌ Anti-pattern: else has to disambiguate which step failed
with {:ok, encoded} <- File.read(path),
     {:ok, decoded} <- Base.decode64(encoded) do
  {:ok, String.trim(decoded)}
else
  {:error, _} -> {:error, :badfile}      # which one was this?
  :error      -> {:error, :badencoding}  # fragile, couples to step internals
end
```

This is fragile (two steps can return overlapping error shapes) and hard to
read. **Fix it by pushing the error-normalisation into named helper functions**
so each step returns a distinct, already-meaningful error and the `else` can
disappear entirely:

```elixir
# ✅ Each step owns its own error; with body stays linear, no else
with {:ok, encoded} <- file_read(path),
     {:ok, decoded} <- base_decode64(encoded) do
  {:ok, String.trim(decoded)}
end

defp file_read(path) do
  case File.read(path) do
    {:ok, contents} -> {:ok, contents}
    {:error, _} -> {:error, :badfile}
  end
end

defp base_decode64(contents) do
  case Base.decode64(contents) do
    {:ok, decoded} -> {:ok, decoded}
    :error -> {:error, :badencoding}
  end
end
```

### Rules of thumb

- **Use `with`** when: multiple sequential steps, each returns `{:ok, _}` /
  `{:error, _}` (or similar), and you bail out on the first failure with little
  or no per-step error differentiation.
- **Don't use `with`** when: you need to handle each error *differently* and the
  differences matter to control flow. That's a sign you want `case` (possibly
  several), or you should normalise errors into helpers (above).
- **A tag-only annotation is a smell.** If you find yourself tagging steps just
  so the `else` can tell them apart (`with {:read, {:ok, x}} <- {:read, ...}`),
  you've outgrown `with` — reach for `case`.
- **Keep the `else` small or absent.** One or two genuinely-shared fallbacks is
  fine. A growing `else` is the signal to refactor.
- **Watch the non-matching fall-through.** Without `else`, a value that matches
  no clause is returned *as-is* (it does not raise, unlike `case`). That's
  usually what you want for error tuples — but be aware of it.

---

## 4. When to use `case` (vs `with`)

Use `case` when **error conditions matter and you want to handle them
explicitly and distinctly.** `case` raises `CaseClauseError` on an unmatched
value, which makes it assertive — exactly what you want when you intend to
enumerate every outcome.

- One operation, several meaningfully-different outcomes → `case`.
- A failure that needs its own recovery path (retry vs. abort vs. fallback) →
  `case`, so the handling sits right next to the condition.
- If you have *one* fallible step, `case` is usually clearer than a one-line
  `with`.

A good heuristic: **`with` is for the happy path; `case` is for branching.** If
the interesting logic is in the success continuation, use `with`. If the
interesting logic is in telling failures apart, use `case`.

---

## 5. When to use the pipe `|>` (and when not)

The pipe is for **data transformation**: threading one subject value through a
series of functions that each take it as the first argument and return the same
shape. Used well, it reads top-to-bottom like a recipe.

```elixir
# ✅ Pipe shines for collection / data transforms
parts
|> Enum.map(&normalise/1)
|> Enum.reject(&empty?/1)
|> Enum.group_by(& &1.tenant_id)
```

### When NOT to pipe

1. **Don't pipe through `{:ok, _} | {:error, _}` side-effecting steps.** Each
   function then has to "know too much" about being mid-pipe, and you can't
   handle the error cleanly. That's a `with` or `case`, not a pipe.

   ```elixir
   # ❌ Don't thread fallible/side-effecting calls through a pipe
   conn |> authorize() |> load_user() |> render()

   # ✅ Use with — failures fall through, each step stays honest
   with {:ok, conn} <- authorize(conn),
        {:ok, user} <- load_user(conn) do
     render(user)
   end
   ```

2. **Never pipe into `case`/`with`/`if`.** Bind the intermediate value to a
   named variable first — it reads better and the name documents intent.

   ```elixir
   # ❌
   data |> transform() |> case do ... end

   # ✅
   transformed = transform(data)
   case transformed do ... end
   ```

3. **Don't start a pipe with a function call or a control structure.** Start
   with a plain variable or literal — the subject of the pipeline should be
   obvious at a glance.

   ```elixir
   # ❌ first link hides the real subject
   build_query(params) |> Repo.all()

   # ✅
   params
   |> build_query()
   |> Repo.all()
   ```

4. **Don't pipe a single call.** `String.trim(x)` beats `x |> String.trim()`.

5. **Avoid inline anonymous functions mid-pipe** where a named function would
   read better; reach for `then/2` / `tap/2` when you genuinely need to escape
   the first-argument convention or do a side effect without breaking the chain.

### Designing for pipes

Make functions "pipe-friendly": put the **subject as the first parameter** and
return the **same data type** you took, so chains compose naturally.

---

## 6. Assertive pattern matching — fail fast, don't paper over

Closely related to "no silent errors": **match the shape you expect, and let it
crash if reality disagrees.** Defensive code that tolerates malformed input
tends to return a subtly-wrong value that detonates far away from the cause.

```elixir
# ❌ Non-assertive: silently returns garbage on malformed input
[key, value] = "a=b=c" |> String.split("=") |> ...   # tolerated, wrong

# ✅ Assertive: binds the exact shape, raises MatchError on anything else
[key, value] = String.split(pair, "=")
```

**Map access:** use `map.key` (raises `KeyError` if absent) for keys you *expect*
to be present; reserve `map[:key]` (returns `nil`) for genuinely-optional keys.
`map[:key]` on a required key lets `nil` propagate and turns a clear crash-at-
source into a mystery downstream.

```elixir
# point is required to have :x and :y; :z is optional
def plot(point), do: {point.x, point.y, point[:z]}
```

This is the same spirit as §2: a violated expectation should crash *here*, not
return `{nil, 3, 4}` and break something three modules away.

---

## 7. The process dictionary — almost never

Each process has a private key-value store reachable via `Process.put/2`,
`Process.get/1`, etc. Treat it as **off-limits for application state.**

### Why it's an anti-pattern

Functions that read or write the process dictionary are **not pure** and not
predictable from their arguments. They carry hidden, implicit state that:

- makes the code hard to read (the inputs aren't visible in the signature),
- makes tests fragile (behaviour depends on invisible per-process state),
- breaks the functional model that the rest of the codebase relies on.

### What to use instead

- **Pass state explicitly** as function arguments / return values. First choice,
  almost always.
- **`GenServer` / `Agent`** for state that must live across calls and be owned
  by a process.
- **ETS** for shared, concurrent, high-throughput state (this codebase already
  uses named ETS tables for the H2 hot path and stream writers).

### The narrow legitimate uses

The process dictionary is acceptable for **framework/library-internal,
cross-cutting context that would be impractical to thread through every call** —
and even then, hidden behind a clean API, not read ad hoc. Canonical examples:

- `Logger` metadata (`Logger.metadata/1`) — ambient context for log lines.
- Distributed tracing / request-id propagation set once at a boundary.
- `$callers` / `$ancestors` that OTP itself manages for you.

The test: if removing it from a function's signature makes that function's
behaviour depend on something a reader can't see, and it isn't one of the
above ambient-context cases — don't use it.

---

## Quick reference

| Decision | Use | Avoid / smell |
|---|---|---|
| Recoverable, caller-actionable failure | `{:error, reason}` tuple + log | swallowing it silently |
| "Should never happen" invariant | raise / `!` function, let it crash | defensive `try/rescue` |
| Sequential `{:ok,_}` steps, bail on first failure | `with` (no/minimal `else`) | fat `else` disambiguating steps |
| Distinct handling per outcome | `case` | cramming it into `with`'s `else` |
| Threading a subject through transforms | `\|>` pipe | piping fallible/side-effecting steps |
| Required field on a map | `map.key` | `map[:key]` (lets `nil` leak) |
| State across calls | args / `GenServer` / `Agent` / ETS | process dictionary |
| Any caught error | `Logger.error`/`warning` first | silent recovery |

---

## Sources

Official Elixir documentation (primary):

- [Code-related anti-patterns](https://hexdocs.pm/elixir/code-anti-patterns.html) — complex `else` in `with`, non-assertive pattern matching, non-assertive map access, exceptions for control flow.
- [Design-related anti-patterns](https://hexdocs.pm/elixir/design-anti-patterns.html) — exceptions for control-flow, `!` vs tuple variants.
- [Process-related anti-patterns](https://hexdocs.pm/elixir/process-anti-patterns.html) — process dictionary and process-state anti-patterns.
- [`case`, `cond`, and `if`](https://hexdocs.pm/elixir/case-cond-and-if.html) and [`try`, `catch`, and `rescue`](https://hexdocs.pm/elixir/try-catch-and-rescue.html).

Community guidance:

- [Good and Bad Elixir — Chris Keathley](https://keathley.io/blog/good-and-bad-elixir.html) — `with`/`else`, pipes through side effects, raising vs returning, tagged tuples.
- [Elixir: Thoughts on the `with` Statement — Relistan](https://relistan.com/elixir-thoughts-on-the-with-statement)
- [Elixir Tip: Case vs. With](https://medium.com/swlh/elixir-tip-case-vs-with-28b04c4e522a)
- [How you handle error logging with "let it crash"? — Elixir Forum](https://elixirforum.com/t/how-you-handle-error-logging-with-let-it-crash-philosophy/41541)
- [Best practices on exception handling (let it crash vs try/catch) — Elixir Forum](https://elixirforum.com/t/best-practices-on-exception-handling-and-tracking-let-it-crash-vs-try-catch-tradeoffs/17052)

Project rules: `CLAUDE.md` — "CRITICAL: Error Logging Requirements".
