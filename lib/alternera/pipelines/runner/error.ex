defmodule Alternera.Pipelines.Runner.Error do
  @moduledoc """
  An error raised while a pipeline's steps run, or an upstream failure
  handed to a pipeline's On error section.

    * `type` — a slug naming what went wrong. The proxy's own types are
      `types/0`. A step may raise a type of its own
      (`{:error, type, message}`), so a pipeline can define its own
      vocabulary: any slug is a type.
    * `message` — what a person reads; never a body.
    * `step_id` — the step that failed, nil for an upstream failure.
    * `pipeline_id` — the pipeline the step belongs to.
    * `attempt` — 1 for a step's first (and in phase 1 only) attempt.
    * `status` — the status the error asks the answer to have (set by a
      Fail step, or the status the proxy itself would have answered an
      upstream failure with), or nil.
    * `on_purpose` — true when the pipeline's author raised the error: a
      Fail step, or a script's `fail(type, message, status)`. Its message
      was written for the client and its status asked for, so the error
      answer passes both on (`Pipelines.ErrorAnswer`); nil otherwise. Not
      recorded: the step's plugin and type already say it.
    * `declared_status` — true when `status` is one the failed step's
      plugin declares for the type (a `{type, status}` in its `raises/1`, a
      refusal's `refuses:`) or a container's refusal declares
      (`Pipelines.Guards.refusal_status/1`): the error answer keeps it
      (`Pipelines.ErrorAnswer.status/1`); nil otherwise. Not recorded.
    * `target` — what in the request the error is about, as a Fail step's
      `error_target` resolved (`q`, a field's name), or nil; the OData
      `target` of the error answer (`Pipelines.ErrorAnswer`).
    * `outputs` — what the failed step's To rows selected from the result
      that failed (a Request step's status and headers on `http_status`),
      by the variable a row writes, else its output
      (`Plugin.Targets.selected/2`), or nil. The step wrote none of it.
    * `header_vars` — which of `outputs` came from a response header, as
      a step summary marks them (`Pipelines.StepVars.header_marks/1`), so
      a recorded error redacts them as those headers; or nil.
    * `step` — the step that failed, so a handler in another pipeline can
      say which: `"id"`, `"plugin"`, `"description"`, `"pipeline_id"`,
      `"pipeline_name"`; nil for an upstream failure.
    * `request` — the call a Request step made (or was about to make):
      `"method"`, `"url"` (scheme, host, port and path), `"query"` (the
      parameters by name); a secret reference in it is the reference, as
      the step's settings write it, never the value; or nil.
    * `response` — the final response a Request step's call got when that
      response is the failure (`http_status`): `"status"`, `"headers"`
      (lower-case names), `"content_type"`, `"body"` (JSON when it
      parses, else text, at most `max_body_bytes/1`; nil when it is not
      UTF-8 text, with `"body_binary"` true), `"body_truncated"`,
      `"exchange_id"` (the call's own exchange); or nil.
    * `answer` — the answer the proxy would give for this error when
      nothing answers it (`Pipelines.ErrorAnswer`, at the tenant's
      `pipeline_error_detail`, or `error_detail`): `"status"`,
      `"content_type"`, `"body"`.
      Set when an On error or a catch starts handling a step's failure, so
      it can send the default answer or change it; nil for an upstream
      failure and anywhere else. Never recorded (`summary/1` drops it).
    * `cause` — the error an On error was handling when it failed itself,
      or a catch of the Try around a pivot when its own steps failed; the
      next handler outward gets this error with the original here. nil
      otherwise.
    * `error_detail` — the error answer's detail level a Configuration
      step set for the exchange before the step failed (`:none`,
      `:pipeline`, `:full`), which the answer uses in place of the
      tenant's `pipeline_error_detail`; nil when none did. Not recorded.
    * `outbound_us`, `calls` — the time a failed Request step waited on
      its calls, and those calls (`Plugins.Request`'s summary `calls`).
      They go on the failed step's own summary, not on the error.
    * `summary` — more entries of the failed step's own summary, a
      failure's `summary` (a plugin host step's `trace`); on the step, not
      on the error.

  Errors travel as plain data, so a compiled module and the recording can
  carry them.
  """

  @enforce_keys [:type, :message]
  defstruct type: nil,
            message: nil,
            step_id: nil,
            pipeline_id: nil,
            attempt: 1,
            status: nil,
            on_purpose: nil,
            declared_status: nil,
            target: nil,
            outputs: nil,
            header_vars: nil,
            step: nil,
            request: nil,
            response: nil,
            answer: nil,
            cause: nil,
            outbound_us: nil,
            calls: nil,
            retry_after_ms: nil,
            challenge: nil,
            error_detail: nil,
            summary: nil

  @type t :: %__MODULE__{
          type: String.t(),
          message: String.t(),
          step_id: String.t() | nil,
          pipeline_id: String.t() | nil,
          attempt: pos_integer(),
          status: 100..599 | nil,
          on_purpose: true | nil,
          declared_status: true | nil,
          target: String.t() | nil,
          outputs: map() | nil,
          header_vars: map() | nil,
          step: %{String.t() => term()} | nil,
          request: %{String.t() => term()} | nil,
          response: %{String.t() => term()} | nil,
          answer: %{String.t() => term()} | nil,
          cause: t() | nil,
          outbound_us: non_neg_integer() | nil,
          calls: [map()] | nil,
          retry_after_ms: pos_integer() | nil,
          challenge: String.t() | nil,
          error_detail: :none | :pipeline | :full | nil,
          summary: map() | nil
        }

  @types [
    %{
      type: "timeout",
      source: "step or upstream",
      description:
        "A step ran past its timeout_ms, or the upstream sent no response head within the read timeout."
    },
    %{
      type: "deadline",
      source: "step",
      description:
        "The pipeline's deadline_ms (its budget of step time for the exchange) ran out."
    },
    %{
      type: "script_error",
      source: "step",
      description:
        "A Script step's Lua raised, returned a value its target cannot take, or hit its memory cap."
    },
    %{type: "crashed", source: "step", description: "A step raised, threw or exited."},
    %{
      type: "pipelines_unavailable",
      source: "proxy",
      description:
        "The tenant's pipelines could not be read and this node had served none yet, so the request was refused (503) rather than run with no pipeline at all."
    },
    %{
      type: "pipelines_off",
      source: "proxy",
      description:
        "The tenant turned Pipelines off, and an access check guards the request, so it was refused (503)."
    },
    %{
      type: "forbidden",
      source: "proxy",
      description:
        "The pipeline's access block (access_groups, access_clients) does not allow the client, so the request was refused (403) before any of its steps ran; or the request is to an API that checks access (access_check) and is none of its operations, or its client holds no scope the operation asks for, refused (403) before any pipeline ran. No On error or catch sees it, and no other pipeline runs instead."
    },
    %{
      type: "unauthenticated",
      source: "proxy",
      description:
        "The request is to an API that checks access (access_check), for an operation whose security asks for a scope, and no client signed in, so it was refused (401) before any pipeline ran."
    },
    %{
      type: "memory_limit",
      source: "step",
      description:
        "A body step's process passed its memory limit (16 words per body byte, at least 128 MiB) and was stopped (status 500), or the proxy's held-bytes budget could not take what the step would hold (its plugin's factor times its bodies' bytes, 10 for a plugin that names none) within its wait (half the step's time, at most 10 s unless ALTERNERA_HELD_MEMORY_CLAIM_WAIT_MS sets another); error.status is then 503 with a Retry-After for a request and 502 for a response."
    },
    %{
      type: "body_too_large",
      source: "step",
      description:
        "A body step could not hold the body because it was over the tenant's body inspection cap or the pipeline's body_max_bytes, or the step left a body over that cap, and the pipeline's over_limit is refuse, or what the step would hold for its bodies is larger than the proxy's whole held-bytes budget; error.status is 413 for a request body and 502 for a response body."
    },
    %{
      type: "body_unavailable",
      source: "step",
      description:
        "A body step could not hold the body for a reason other than its size, and the pipeline's over_limit is refuse: body transformations are off for the tenant, a content coding the proxy cannot decode, an event stream, a 206 partial response, the proxy's held-bytes budget, or a spool that failed; the message names the reason, error.status is 502."
    },
    %{
      type: "malformed_body",
      source: "step",
      description:
        "A streamed body step met bytes it cannot read after part of the body had gone out: JSON or XML that broke off or stopped parsing, or a record over the size limit."
    },
    %{
      type: "invalid_result",
      source: "step",
      description: "A step returned a shape the plugin contract does not allow."
    },
    %{
      type: "write_refused",
      source: "step",
      description:
        "A step's write was refused: a location its section cannot write, or a variable over its limits."
    },
    %{
      type: "not_found",
      source: "step",
      description:
        "A Call step or pipeline.call named a pipeline that does not exist or is disabled, or a Request step's client is no longer granted to pipelines."
    },
    %{
      type: "depth_exceeded",
      source: "step",
      description:
        "Pipeline calls, or Request steps' calls back into the proxy, nested deeper than the cap."
    },
    %{
      type: "input_error",
      source: "step",
      description:
        "A Call step's input could not be read, its template did not resolve, or its value is over the variable cap."
    },
    %{
      type: "not_configured",
      source: "step",
      description:
        "A step left a required setting empty for a Configuration step to fill (plugins), and no Configuration step that ran before it in the exchange set it; the step did not run."
    },
    %{
      type: "step_unavailable",
      source: "step",
      description:
        "The step could not be prepared, so it did not run: its plugin is not installed on this node or is switched off, the plugin refused its stored settings, or an API definition or registry schema it names could not be read or does not exist. A step whose error policy is continue is skipped instead and recorded unavailable."
    },
    %{
      type: "invalid_config",
      source: "step",
      description:
        "The settings a Configuration step filled into a step (plugins) were refused by its plugin, or would change what the step reads or writes; the step did not run."
    },
    %{type: "failed", source: "step", description: "A Fail step's default type."},
    %{
      type: "no_response",
      source: "step",
      description:
        "A pipeline's Implementation has no Continue or Upstream step, and none of its steps made a response."
    },
    %{
      type: "no_upstream",
      source: "upstream",
      description:
        "An Upstream step on a reverse site that has no upstream any more; nothing was sent."
    },
    %{
      type: "invalid_items",
      source: "step",
      description:
        "A For each step's each read something that is not an array, or text that is not a JSON array."
    },
    %{
      type: "no_items",
      source: "step",
      description:
        "A For each step whose on_empty is fail read nothing, or an array with no elements."
    },
    %{
      type: "too_many_items",
      source: "step",
      description: "A For each step's each holds more elements than its max_items."
    },
    %{
      type: "async_full",
      source: "step",
      description:
        "An Async step found no free run slot (the tenant's Async runs per node, or the step's max_parallel) and its when_full is fail; no run started."
    },
    %{
      type: "no_client",
      source: "step",
      description:
        "An Async step names no client_id and the request signed in as no client (a reverse site's request), so there is no one to make the run as; no run started."
    },
    %{
      type: "store_key_not_found",
      source: "step",
      description:
        "A Store get without a default, or an update that writes only an existing key, found no entry (Lua store.get returns nil instead)."
    },
    %{
      type: "store_key_exists",
      source: "step",
      description: "A Store put with only-if-absent found the key already there."
    },
    %{
      type: "store_value_too_large",
      source: "step",
      description:
        "A value written to a store is over the store's value limit or its whole memory budget, an increment's result is too large for a number, or a value read in Lua is over the script's memory."
    },
    %{
      type: "store_full",
      source: "step",
      description:
        "A new key written to a persistent store that holds its most entries or bytes, when the store's When full setting is Refuse; a key that is there can still be written."
    },
    %{
      type: "store_invalid_value",
      source: "step",
      description:
        "A store name, key or value the store cannot hold: a name outside A-Z a-z 0-9 _ . -, an empty key, or a value that is not plain data."
    },
    %{
      type: "store_type_mismatch",
      source: "step",
      description:
        "A Store increment of a value that is not a number, or a merge into one that is not an object; the value is unchanged."
    },
    %{
      type: "store_unavailable",
      source: "step",
      description:
        "The store did not answer within 5 s on this proxy instance, the instance that owns a synchronized store's key could not be reached, or a persistent store's database did not answer within 2 s."
    },
    %{
      type: "validation",
      source: "step",
      description:
        "A Validate JSON step's body did not match its JSON Schema, a Validate API definition step's message did not match the definition (a path it lacks: 404, a method it lacks there: 405, a parameter, header, cookie, content type or body: 400 on a request, 502 on a response), or the proxy did not hold the body to check (a request without a body, or a pipeline whose over_limit is bypass)."
    },
    %{
      type: "connection",
      source: "upstream",
      description:
        "The upstream could not be reached, refused the connection, reset or closed it before a response head."
    },
    %{
      type: "response_too_large",
      source: "upstream",
      description:
        "A step's call to an upstream was answered with a body larger than the call reads (16 MiB unless the step reads more, such as a Request step whose target is a whole body), so the step failed without its response."
    },
    %{
      type: "tls",
      source: "upstream",
      description: "The TLS handshake with the upstream failed."
    },
    %{
      type: "unavailable",
      source: "upstream",
      description:
        "No upstream connection was available (the pool was full or the connect gate shed the request)."
    },
    %{
      type: "blocked",
      source: "step or upstream",
      description:
        "The proxy refused the call's address or protocol (the SSRF guard, the tenant's outbound protocols)."
    },
    %{
      type: "http_status",
      source: "step",
      description:
        "A Request step's call answered a status outside its success_statuses; error.status is that status."
    },
    %{
      type: "forward_pipeline_failed",
      source: "step",
      description: "A forward-side pipeline failed a Request step's call with nothing to answer."
    },
    %{
      type: "invalid_request",
      source: "step",
      description:
        "A Request step's call was refused before sending: a header with a line break or NUL, a field name that is not a token, a URL value with a . or .. segment, or userinfo in the URL."
    },
    %{
      type: "auth_failed",
      source: "step",
      description:
        "An Authorize step, or a Request step with authorize, found no enabled auth profile for the URL, or could not get a token from it; nothing was sent."
    },
    %{
      type: "unresolved_variable",
      source: "step",
      description:
        "A step's {{NAME}} or {{secret.NAME}} reference has no value: the tenant defines no such variable, the variable's kind does not match the reference, or a secret cannot be decrypted."
    },
    %{
      type: "throttled",
      source: "step",
      description:
        "A Throttle step, or a Request step's call inside a Throttle, got no turn within the throttle's wait or the step's time; nothing was sent. error.status is 429, and the answer's Retry-After says when a turn frees."
    },
    %{
      type: "rate_limited",
      source: "step",
      description:
        "A Rate limit step's key was over its rate; nothing was sent. error.status is 429, and the answer's Retry-After says when the key may pass again."
    },
    %{
      type: "circuit_open",
      source: "step",
      description:
        "A Circuit breaker step, or a Request step's call inside a Circuit breaker, was refused because the circuit is open after repeated failures; nothing was sent. error.status is 503, and the answer's Retry-After says when the circuit lets a trial through."
    },
    %{
      type: "resource_not_found",
      source: "step",
      description:
        "A Resource lookup step without a default found no record with the key, or the key resolved to nothing (Lua resources.get returns nil instead)."
    },
    %{
      type: "resource_error",
      source: "step",
      description:
        "A Resource lookup step, or Lua's resources.get, could not read the resource: the read failed, the resource is not in this build or has no lookup key, or the licence does not include resources."
    },
    %{
      type: "cache_miss",
      source: "step",
      description:
        "A Response cache step with on_miss \"fail\" found no stored response for the request; nothing was sent. error.status is 504, as for a request that asks for only-if-cached."
    }
  ]

  @doc """
  The error types the proxy itself raises, in a stable order, each with
  where it comes from (`"step"`, `"upstream"` or both) and what it means.
  A Fail step or a plugin may raise any other slug.
  """
  @spec types() :: [%{type: String.t(), source: String.t(), description: String.t()}]
  def types, do: @types

  @doc "Builds an error; `type` may be an atom or a string."
  @spec new(atom() | String.t(), String.t(), keyword()) :: t()
  def new(type, message, opts \\ []) do
    %__MODULE__{
      type: to_type(type),
      message: to_string(message),
      step_id: Keyword.get(opts, :step_id),
      pipeline_id: Keyword.get(opts, :pipeline_id),
      attempt: Keyword.get(opts, :attempt, 1),
      status: Keyword.get(opts, :status),
      on_purpose: if(Keyword.get(opts, :on_purpose) == true, do: true),
      declared_status: if(Keyword.get(opts, :declared_status) == true, do: true),
      target: Keyword.get(opts, :target),
      outputs: Keyword.get(opts, :outputs),
      header_vars: Keyword.get(opts, :header_vars),
      step: Keyword.get(opts, :step),
      request: Keyword.get(opts, :request),
      response: Keyword.get(opts, :response),
      cause: Keyword.get(opts, :cause),
      retry_after_ms: Keyword.get(opts, :retry_after_ms),
      challenge: Keyword.get(opts, :challenge)
    }
  end

  @doc "The most of a failed call's response body an error keeps (`Plugin.Error.max_body_bytes/1`)."
  @spec max_body_bytes(pos_integer() | nil) :: pos_integer()
  defdelegate max_body_bytes(inspect_max), to: Alternera.Plugin.Error

  @doc "Whether `type` is a valid error type (`Plugin.Error.valid_type?/1`)."
  @spec valid_type?(term()) :: boolean()
  defdelegate valid_type?(type), to: Alternera.Plugin.Error

  @doc """
  The error as the `error` location and Lua see it: string keys, the
  values as they are; `cause` the same, one level deep.
  """
  @spec to_map(t()) :: %{String.t() => term()}
  def to_map(%__MODULE__{} = error) do
    error
    |> flat_map()
    |> Map.put("cause", if(error.cause, do: flat_map(error.cause)))
  end

  defp flat_map(%__MODULE__{} = error) do
    %{
      "type" => error.type,
      "message" => error.message,
      "step_id" => error.step_id,
      "pipeline_id" => error.pipeline_id,
      "attempt" => error.attempt,
      "status" => error.status,
      "target" => error.target,
      "outputs" => error.outputs,
      "step" => error.step,
      "request" => error.request,
      "response" => error.response,
      "answer" => error.answer,
      "retry_after_ms" => error.retry_after_ms
    }
  end

  @doc """
  How an execution row words the failure that ended a pipeline's steps
  (`error_message`): `step <id> (<type>): <message>`. Reads an error, or
  its recorded summary with atom or string keys (`summary/1`).
  """
  @spec row_message(t() | map()) :: String.t()
  def row_message(error) do
    "step #{get(error, :step_id) || "?"} (#{get(error, :type)}): #{get(error, :message)}"
  end

  defp get(%{} = error, key), do: Map.get(error, key, Map.get(error, Atom.to_string(key)))

  @doc """
  The error as recorded on an execution summary (atom keys, nils dropped,
  `answer` left out), with its `cause` nested one level: the cause's own
  cause is left out.
  """
  @spec summary(t()) :: map()
  def summary(%__MODULE__{} = error) do
    case flat_summary(error) do
      %{cause: %__MODULE__{} = cause} = summary ->
        Map.put(summary, :cause, cause |> flat_summary() |> Map.delete(:cause))

      summary ->
        summary
    end
  end

  # `outbound_us`, `calls` and `summary` go on the failed step's own
  # summary (`Pipelines.Runner`), not on its error. `answer`, `on_purpose`,
  # `declared_status` and `error_detail` follow from the rest and the
  # exchange's settings, and are not recorded.
  defp flat_summary(error) do
    error
    |> Map.from_struct()
    |> Map.drop([
      :outbound_us,
      :calls,
      :summary,
      :answer,
      :on_purpose,
      :declared_status,
      :error_detail
    ])
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp to_type(type) when is_atom(type), do: Atom.to_string(type)
  defp to_type(type) when is_binary(type), do: type
end
