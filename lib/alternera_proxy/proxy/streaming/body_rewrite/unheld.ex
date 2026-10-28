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
      held-bytes budget, a spool that failed): a refusing pipeline's body
      step fails with `body_unavailable`.

  `reason` is what an execution records for a skipped step or body, the
  wording the proxy has always recorded; `message` is the error's, naming
  the specifics (the cap, the coding, the content type).
  """

  @enforce_keys [:kind, :cause, :reason]
  defstruct [:kind, :cause, :reason, :message]

  @type kind :: :absent | :size | :unavailable

  @type cause ::
          :no_body
          | :transformations_off
          | :tenant_cap
          | :pipeline_limit
          | :matching_cap
          | :coding
          | :undecodable
          | :event_stream
          | :partial
          | :budget
          | :spool_failed
          | :other

  @type t :: %__MODULE__{
          kind: kind(),
          cause: cause(),
          reason: String.t(),
          message: String.t() | nil
        }

  @transformations_off "body transformations are off for this tenant"

  @doc "A message without a body: the request has none, or the response has none by the protocol."
  @spec no_body(:request | :response) :: t()
  def no_body(side) when side in [:request, :response],
    do: %__MODULE__{kind: :absent, cause: :no_body, reason: "#{side} has no body"}

  @doc "The tenant's body transformations are off."
  @spec transformations_off() :: t()
  def transformations_off,
    do: unavailable(:transformations_off, @transformations_off, @transformations_off)

  @doc """
  A body over a hold (`BodyRewrite.hold_cap/3`): the tenant's body
  inspection cap, or a pipeline's `body_max_bytes` when the hold is a
  pipeline's.
  """
  @spec over_hold(map() | non_neg_integer() | nil, :request | :response) :: t()
  def over_hold(%{source: {:pipeline, _name}, cap: cap}, side),
    do:
      size(
        :pipeline_limit,
        "body over the limit",
        "the #{side} body is over the pipeline's body limit#{of_bytes(cap)}"
      )

  # A codec holding no hold map (a spy's buffer cap) names the tenant's cap.
  def over_hold(cap, side) when is_integer(cap) or is_nil(cap), do: over_hold(%{cap: cap}, side)

  def over_hold(%{cap: cap}, side),
    do:
      size(
        :tenant_cap,
        "body over the cap",
        "the #{side} body is over the tenant's body inspection cap#{of_bytes(cap)}"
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

  @doc """
  The reason a codec gave as a string, classified: the wordings the proxy
  records (`no_body/1`, `transformations_off/0`, …) map to their kind. A
  wording this module does not know is `:unavailable`, with the string as
  its message.
  """
  @spec from_reason(t() | String.t()) :: t()
  def from_reason(%__MODULE__{} = unheld), do: unheld
  def from_reason("request has no body"), do: no_body(:request)
  def from_reason("the request has no body"), do: no_body(:request)
  def from_reason("response has no body"), do: no_body(:response)
  def from_reason("the response has no body"), do: no_body(:response)
  def from_reason(@transformations_off), do: transformations_off()
  def from_reason("held-bytes budget"), do: budget()
  def from_reason("spool failed"), do: spool_failed()
  def from_reason("partial content"), do: partial()
  def from_reason("event stream"), do: event_stream()

  def from_reason("body over the cap" = reason),
    do: size(:tenant_cap, reason, "the body is over the tenant's body inspection cap")

  def from_reason("body over the limit" = reason),
    do: size(:pipeline_limit, reason, "the body is over the pipeline's body limit")

  def from_reason("body over the body matching cap" = reason),
    do: size(:matching_cap, reason, "the body is over the tenant's body matching cap")

  def from_reason("content-encoding " <> _rest = reason),
    do: unavailable(:coding, reason, "the body's #{reason}")

  def from_reason("body cannot be decoded" <> _rest = reason),
    do: unavailable(:undecodable, reason, "the #{reason}")

  def from_reason(reason) when is_binary(reason),
    do: unavailable(:other, reason, "the body was not held: #{reason}")

  @doc "The error type a refusal for this reason fails a body step with; nil when nothing is refused."
  @spec error_type(t()) :: String.t() | nil
  def error_type(%__MODULE__{kind: :size}), do: "body_too_large"
  def error_type(%__MODULE__{kind: :unavailable}), do: "body_unavailable"
  def error_type(%__MODULE__{kind: :absent}), do: nil

  @doc "The status a refusal asks for: 413 for a request body over a size, 502 otherwise."
  @spec status(t(), :request | :response) :: 413 | 502
  def status(%__MODULE__{kind: :size}, :request), do: 413
  def status(%__MODULE__{}, _side), do: 502

  defp size(cause, reason, message),
    do: %__MODULE__{kind: :size, cause: cause, reason: reason, message: message}

  defp unavailable(cause, reason, message),
    do: %__MODULE__{kind: :unavailable, cause: cause, reason: reason, message: message}

  defp of_bytes(cap) when is_integer(cap), do: " of #{cap} bytes"
  defp of_bytes(_cap), do: ""
end
