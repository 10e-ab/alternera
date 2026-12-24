defmodule Alternera.Proxy.TraceContext do
  @moduledoc """
  The W3C Trace Context wire format, as the proxy reads and writes it.

  Every exchange belongs to one trace, named by a 16-byte trace id. In
  Elixir it is held as a dashed UUID string, like every other id the
  recorder writes (the `trace_id` column is a `uuid`); on the wire, in the
  monitor and in the logs it is 32 lowercase hex, the form a backend's logs
  show. This module is the only place that converts between the two.

  An exchange's trace is the trace of the exchange that caused it, else the
  trace-id of a valid `traceparent` its client sent, else its own id: a
  UUIDv7 is 16 bytes and never all zero, so the proxy never mints a trace
  id of its own. `effective/1` reads it off a row or a map.

  `traceparent` is `version-trace_id-parent_id-flags`, lowercase hex
  (W3C Trace Context Level 1, §3.2):

      00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01

  `parse_traceparent/1` follows §3.2's rules: version `ff` is invalid, a
  version above `00` is read by its first 55 characters and may continue
  only with `-`, version `00` is exactly 55 characters, neither id may be
  all zero, uppercase hex is invalid. A request with more than one
  `traceparent` field is not adopted: the field is not a list, and two
  hops could read it differently.

  A `traceparent` the proxy sends names the call it is sent on: its
  parent-id is the right-most 8 bytes of the call's exchange id
  (`traceparent/3`), 62 random bits of a UUIDv7, so a backend's log of the
  parent-id leads back to the call's row.

  Pure functions. An invalid header is client data, not an error: the
  doors count it in telemetry rather than logging each one.
  """

  @typedoc "A trace id held as a dashed UUID string."
  @type trace_id :: String.t()

  @typedoc "What a valid `traceparent` carries."
  @type parsed :: %{trace_id: trace_id(), parent_id: String.t(), flags: 0..255}

  @typedoc "Why a `traceparent` was not adopted."
  @type invalid_reason :: :multiple | :version | :length | :format | :zero_id

  @field "traceparent"
  @zero_trace "00000000000000000000000000000000"
  @zero_parent "0000000000000000"

  @doc """
  The `traceparent` of a request, from its header list with lowercased
  names (as both doors parse it): `{:ok, parsed}`, `:none` without one, or
  `{:invalid, reason}`.
  """
  @spec parse_traceparent([{String.t(), String.t()}]) ::
          {:ok, parsed()} | :none | {:invalid, invalid_reason()}
  def parse_traceparent(headers) when is_list(headers) do
    case for({@field, value} <- headers, do: value) do
      [] -> :none
      [value] -> parse_value(trim_ows(value))
      [_ | _] -> {:invalid, :multiple}
    end
  end

  # The field's surrounding OWS (RFC 9110 §5.5: spaces and tabs) is not part
  # of the value. A binary walk rather than a regex: this runs at the door.
  defp trim_ows(value), do: value |> trim_leading_ows() |> trim_trailing_ows()

  defp trim_leading_ows(<<c, rest::binary>>) when c in [?\s, ?\t], do: trim_leading_ows(rest)
  defp trim_leading_ows(value), do: value

  defp trim_trailing_ows(value) do
    size = byte_size(value)

    if size > 0 and :binary.last(value) in [?\s, ?\t],
      do: trim_trailing_ows(binary_part(value, 0, size - 1)),
      else: value
  end

  defp parse_value(<<version::binary-size(2), "-", rest::binary>> = value) do
    cond do
      not lower_hex?(version) -> {:invalid, :format}
      version == "ff" -> {:invalid, :version}
      version == "00" and byte_size(value) != 55 -> {:invalid, :length}
      true -> parse_fields(rest, version)
    end
  end

  defp parse_value(_value), do: {:invalid, :format}

  defp parse_fields(
         <<trace::binary-size(32), "-", parent::binary-size(16), "-", flags::binary-size(2),
           tail::binary>>,
         version
       ) do
    cond do
      not (lower_hex?(trace) and lower_hex?(parent) and lower_hex?(flags)) ->
        {:invalid, :format}

      # A later version may append fields, each after a `-`; version 00
      # has no tail (its length was checked).
      version != "00" and tail != "" and not String.starts_with?(tail, "-") ->
        {:invalid, :format}

      trace == @zero_trace or parent == @zero_parent ->
        {:invalid, :zero_id}

      true ->
        {:ok, %{trace_id: dashed(trace), parent_id: parent, flags: String.to_integer(flags, 16)}}
    end
  end

  defp parse_fields(_rest, _version), do: {:invalid, :format}

  @doc """
  The request's `tracestate`, from its header list with lowercased names:
  the fields' values joined with `,` (RFC 9110 §5.3), or nil. Kept as it
  came, to send unchanged with an adopted trace.
  """
  @spec tracestate([{String.t(), String.t()}]) :: String.t() | nil
  def tracestate(headers) when is_list(headers) do
    case for({"tracestate", value} <- headers, do: value) do
      [] -> nil
      values -> Enum.join(values, ",")
    end
  end

  @doc "A trace id (or any dashed UUID) as 32 lowercase hex."
  @spec to_hex(trace_id()) :: String.t()
  def to_hex(uuid) when is_binary(uuid),
    do:
      uuid
      |> :binary.replace(Alternera.HeaderUtils.pattern(:dash, "-"), "", [:global])
      |> Alternera.HeaderUtils.lower_value()

  @doc """
  A trace id typed or pasted by a person, as a dashed UUID: 32 hex digits
  in either case, a dashed UUID, or a whole `traceparent` value. `:error`
  for anything else.
  """
  @spec from_input(term()) :: {:ok, trace_id()} | :error
  def from_input(text) when is_binary(text) do
    text = Alternera.HeaderUtils.trim(text)

    case parse_traceparent([{@field, text}]) do
      {:ok, %{trace_id: trace_id}} -> {:ok, trace_id}
      _ -> from_id(Alternera.HeaderUtils.lower_value(text))
    end
  end

  def from_input(_text), do: :error

  defp from_id(<<hex::binary-size(32)>>) do
    if lower_hex?(hex), do: {:ok, dashed(hex)}, else: :error
  end

  defp from_id(text) do
    case Ecto.UUID.cast(text) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> :error
    end
  end

  @doc """
  The `traceparent` the proxy sends on a call: version `00`, the trace,
  the call's exchange id's right-most 8 bytes as the parent-id, the flags.
  `:error` when those 8 bytes are zero, which W3C forbids as a parent-id
  (never for a UUIDv7 in practice): the call goes without one.
  """
  @spec traceparent(trace_id(), String.t(), 0..255) :: {:ok, String.t()} | :error
  def traceparent(trace_id, call_exchange_id, flags) when flags in 0..255 do
    case call_exchange_id |> to_hex() |> binary_part(16, 16) do
      @zero_parent ->
        :error

      parent ->
        flags =
          flags
          |> Integer.to_string(16)
          |> Alternera.HeaderUtils.lower_value()
          |> String.pad_leading(2, "0")

        {:ok, "00-" <> to_hex(trace_id) <> "-" <> parent <> "-" <> flags}
    end
  end

  @doc "An exchange's trace: its stored `trace_id`, else its own `id`."
  @spec effective(map()) :: trace_id()
  def effective(%{trace_id: trace_id}) when is_binary(trace_id), do: trace_id
  def effective(%{id: id}), do: id

  defp dashed(<<a::binary-8, b::binary-4, c::binary-4, d::binary-4, e::binary-12>>),
    do: a <> "-" <> b <> "-" <> c <> "-" <> d <> "-" <> e

  defp lower_hex?(""), do: false
  defp lower_hex?(text), do: all_lower_hex?(text)

  defp all_lower_hex?(<<c, rest::binary>>) when c in ?0..?9 or c in ?a..?f,
    do: all_lower_hex?(rest)

  defp all_lower_hex?(<<>>), do: true
  defp all_lower_hex?(_text), do: false
end
