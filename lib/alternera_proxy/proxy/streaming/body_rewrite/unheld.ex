defmodule AlterneraProxy.Proxy.Streaming.BodyRewrite.Unheld do
  @moduledoc """
  Why the proxy did not hold one side's body for the pipelines' body steps
  (`Streaming.BodyRewrite.unheld/5`), classified by what it means for them:

    * `:absent` — the message has no body (a request without one, a HEAD,
      204 or 304 response): nothing is refused, the body steps are skipped
      as they always were;
    * `:size` — the body is over the tenant's body inspection cap or a
      pipeline's `body_max_bytes`: a refusing pipeline's body step fails
      with `body_too_large`;
    * `:unavailable` — every other reason (body transformations off, a
      coding the proxy cannot decode, an event stream, a `206`, the
      held-bytes budget or the disk budget, a spool that failed): a
      refusing pipeline's body step fails with `body_unavailable`.

  A refusal asks for 413 for a request body over a size and 502
  otherwise (`status/2`), except that a request refused because a budget
  is full (`:budget`, `:disk_budget`) asks for 503 with a `Retry-After`
  (`retry_after_ms/2`: the held-bytes budget's wait, 10 seconds by default,
  or 2 seconds for the disk budget): it is the instance's load, not the
  request, and the same request may pass a moment later.

  `reason` is what an execution records for a skipped step or body, the
  wording the proxy has always recorded; `message` is the error's, naming
  the specifics (the cap, the coding, the content type).
  """

  alias AlterneraProxy.Proxy.HeldBytesBudget

  @enforce_keys [:kind, :cause, :reason]
  defstruct [:kind, :cause, :reason, :message]

  @type kind :: :absent | :size | :unavailable

  @type cause ::
          :no_body
          | :transformations_off
          | :tenant_cap
          | :pipeline_limit
          | :ceiling
          | :matching_cap
          | :coding
          | :undecodable
          | :event_stream
          | :partial
          | :budget
          | :disk_budget
          | :spool_failed
          | :other

  @type t :: %__MODULE__{
          kind: kind(),
          cause: cause(),
          reason: String.t(),
          message: String.t() | nil
        }

  @transformations_off "body transformations are off for this tenant"

  # A budget that is full: the instance's load, gone a moment later.
  @busy [:budget, :disk_budget]
  @busy_retry_after_ms 2_000

  @doc "A message without a body: the request has none, or the response has none by the protocol."
  @spec no_body(:request | :response) :: t()
  def no_body(side) when side in [:request, :response],
    do: %__MODULE__{kind: :absent, cause: :no_body, reason: "#{side} has no body"}

  @doc "The tenant's body transformations are off."
  @spec transformations_off() :: t()
  def transformations_off,
    do: unavailable(:transformations_off, @transformations_off, @transformations_off)

  @doc """
  A body over a hold (`BodyRewrite.hold_cap/3`): the instance's ceiling
  on a held body when the hold is at it (`ceiling?`), else the tenant's
  body inspection cap, or a pipeline's `body_max_bytes` when the hold is
  a pipeline's.
  """
  @spec over_hold(map() | non_neg_integer() | nil, :request | :response) :: t()
  def over_hold(%{ceiling?: true, cap: cap}, side),
    do:
      size(
        :ceiling,
        "body over the ceiling",
        "the #{side} body is over the instance's ceiling on a held body#{of_bytes(cap)}"
      )

  def over_hold(%{source: {:pipeline, _name}, cap: cap}, side),
    do:
      size(
        :pipeline_limit,
        "body over the limit",
        "the #{side} body is over the pipeline's body limit#{of_bytes(cap)}"
      )

  # A codec holding no hold map (a spy's buffer cap) names the tenant's cap.
  def over_hold(cap, side) when is_integer(cap) or is_nil(cap), do: over_hold(%{cap: cap}, side)

  def over_hold(%{} = hold, side),
    do:
      size(
        :tenant_cap,
        "body over the cap",
        "the #{side} body is over the tenant's body inspection cap#{of_bytes(Map.get(hold, :cap))}"
      )

  @doc "A body held to match on that is over the body matching cap."
  @spec matching_cap(:request | :response) :: t()
  def matching_cap(side),
    do:
      size(
        :matching_cap,
        "body over the body matching cap",
        "the #{side} body is over the tenant's body matching cap"
      )

  @doc "A `Content-Encoding` the proxy cannot decode."
  @spec coding(String.t()) :: t()
  def coding(coding) do
    reason = "content-encoding #{inspect(coding)} cannot be decoded"
    unavailable(:coding, reason, "the body's #{reason}")
  end

  @doc "A coded body that does not decode (truncated, corrupt, inflating past the bound)."
  @spec undecodable(term()) :: t()
  def undecodable(detail) do
    reason = "body cannot be decoded (#{inspect(detail)})"
    unavailable(:undecodable, reason, "the #{reason}")
  end

  @doc "An event stream (`text/event-stream`), which has no end to hold it to."
  @spec event_stream(String.t() | nil) :: t()
  def event_stream(content_type \\ nil) do
    type = content_type || "text/event-stream"
    unavailable(:event_stream, "event stream", "the body is an event stream (#{type})")
  end

  @doc "A `206 Partial Content` response: the proxy never has the whole body."
  @spec partial() :: t()
  def partial,
    do: unavailable(:partial, "partial content", "the response is partial content (206)")

  @doc "The instance's held-bytes budget refused the hold (`Proxy.HeldBytesBudget`)."
  @spec budget() :: t()
  def budget,
    do: unavailable(:budget, "held-bytes budget", "the proxy's held-bytes budget is exhausted")

  @doc "The spool that was to hold the body failed; the bytes were recovered and go on."
  @spec spool_failed() :: t()
  def spool_failed,
    do: unavailable(:spool_failed, "spool failed", "the body could not be spooled to disk")

  @doc "The instance's disk budget for held bodies was full (`Proxy.HeldDiskBudget`)."
  @spec disk_budget() :: t()
  def disk_budget,
    do:
      unavailable(
        :disk_budget,
        "held-disk budget",
        "the proxy's disk budget for held bodies is full"
      )

  @doc "Why a spool's `feed/2` failed (`Proxy.BodySpool`): `:spool_failed` or `:disk_budget`."
  @spec spool(:spool_failed | :disk_budget) :: t()
  def spool(:disk_budget), do: disk_budget()
  def spool(:spool_failed), do: spool_failed()

  @doc """
  The reason a codec gave as a string, classified: the wordings the proxy
  records (`no_body/1`, `transformations_off/0`, …) map to their kind. A
  wording this module does not know is `:unavailable`, with the string as
  its message.
  """
  @spec from_reason(t() | String.t()) :: t()
  def from_reason(%__MODULE__{} = unheld), do: unheld

  def from_reason(reason) when is_binary(reason) do
    case Enum.find(fixed(), &(&1.reason == reason)) do
      %__MODULE__{} = unheld -> unheld
      nil -> classify(reason)
    end
  end

  # The reasons that carry no specifics, made by their constructors: each
  # wording is written once, where the reason is made.
  defp fixed,
    do: [
      no_body(:request),
      no_body(:response),
      transformations_off(),
      budget(),
      spool_failed(),
      disk_budget(),
      partial(),
      event_stream()
    ]

  defp classify("the request has no body"), do: no_body(:request)
  defp classify("the response has no body"), do: no_body(:response)

  defp classify("body over the cap" = reason),
    do: size(:tenant_cap, reason, "the body is over the tenant's body inspection cap")

  defp classify("body over the limit" = reason),
    do: size(:pipeline_limit, reason, "the body is over the pipeline's body limit")

  defp classify("body over the ceiling" = reason),
    do: size(:ceiling, reason, "the body is over the instance's ceiling on a held body")

  defp classify("body over the body matching cap" = reason),
    do: size(:matching_cap, reason, "the body is over the tenant's body matching cap")

  defp classify("content-encoding " <> _rest = reason),
    do: unavailable(:coding, reason, "the body's #{reason}")

  defp classify("body cannot be decoded" <> _rest = reason),
    do: unavailable(:undecodable, reason, "the #{reason}")

  defp classify(reason),
    do: unavailable(:other, reason, "the body was not held: #{reason}")

  @doc "The error type a refusal for this reason fails a body step with; nil when nothing is refused."
  @spec error_type(t()) :: String.t() | nil
  def error_type(%__MODULE__{kind: :size}), do: "body_too_large"
  def error_type(%__MODULE__{kind: :unavailable}), do: "body_unavailable"
  def error_type(%__MODULE__{kind: :absent}), do: nil

  @doc """
  The status a refusal asks for: 413 for a request body over a size, 503
  for a request refused because a budget is full, 502 otherwise.
  """
  @spec status(t(), :request | :response) :: 413 | 502 | 503
  def status(%__MODULE__{kind: :size}, :request), do: 413
  def status(%__MODULE__{cause: cause}, :request) when cause in @busy, do: 503
  def status(%__MODULE__{}, _side), do: 502

  @doc """
  The `Retry-After` a refusal asks for, in milliseconds, for a request
  refused because a budget is full, else nil. The held-bytes budget's is
  the most a claim waits in its line (`HeldBytesBudget.claim_wait_ms/0`,
  10 seconds by default), at least `@busy_retry_after_ms`: a refusal from
  the line came after that wait, and a client told to come back sooner
  queues again behind the same load, sending its body again. The disk
  budget's is `@busy_retry_after_ms`, 2 seconds.
  """
  @spec retry_after_ms(t(), :request | :response) :: pos_integer() | nil
  def retry_after_ms(%__MODULE__{cause: :budget}, :request),
    do: max(HeldBytesBudget.claim_wait_ms(), @busy_retry_after_ms)

  def retry_after_ms(%__MODULE__{cause: cause}, :request) when cause in @busy,
    do: @busy_retry_after_ms

  def retry_after_ms(%__MODULE__{}, _side), do: nil

  defp size(cause, reason, message),
    do: %__MODULE__{kind: :size, cause: cause, reason: reason, message: message}

  defp unavailable(cause, reason, message),
    do: %__MODULE__{kind: :unavailable, cause: cause, reason: reason, message: message}

  defp of_bytes(cap) when is_integer(cap), do: " of #{cap} bytes"
  defp of_bytes(_cap), do: ""
end
