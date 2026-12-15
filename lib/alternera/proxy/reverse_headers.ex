defmodule Alternera.Proxy.ReverseHeaders do
  @moduledoc """
  The values of the trace and timing headers a reverse site can add, each
  behind its own site flag (`Proxy.ReverseSite`):

    * `traceparent` toward the upstream (`send_traceparent`), written only
      when the request reaching the upstream carries none. It names the
      exchange's trace (`Proxy.TraceContext`: the adopted or inherited
      trace, else the exchange's own id) and, as its parent-id, the
      right-most 8 bytes of the exchange id, the scheme pipeline calls use
      (`TraceContext.traceparent/3`), so the upstream's log of either id
      leads back to the recorded row. Its flags are `01`, sampled: the
      proxy records the exchange. A `traceparent` the client sent, valid or
      not, or one a pipeline step wrote, goes as it is.
    * `X-Request-Start` toward the upstream (`send_request_start`):
      `t=` and the request's arrival at the proxy in microseconds since the
      Unix epoch, the form APM agents read to measure queueing. The
      proxy's value replaces every copy the client sent, as the
      `X-Forwarded-*` trio does: a client's arrival time is its own word.
    * `Server-Timing` toward the client (`send_server_timing`), on a
      response the upstream sent: the proxy's own field line, after any the
      upstream sent (RFC 9110 §5.3 combines them as one list, so the
      upstream's metrics are kept as they are). A matched Configuration
      step's `send_server_timing` decides in place of the flag
      (`server_timing?/2`).

  The codecs splice these into the wire bytes only, beside the
  `X-Forwarded-*` trio on the request and the spy result headers on the
  response: the recording keeps the request as the pipelines left it and
  the response as the upstream sent it.

  Pure functions.
  """

  alias Alternera.Proxy.TraceContext

  @doc """
  The `traceparent` the proxy writes for an exchange: its trace (nil when
  it is the exchange's own id) and its id. `:error` when the id's
  right-most 8 bytes are zero, which W3C forbids as a parent-id: the
  request then goes without one.
  """
  @spec traceparent(String.t() | nil, String.t()) :: {:ok, String.t()} | :error
  def traceparent(trace_id, exchange_id) when is_binary(exchange_id),
    do: TraceContext.traceparent(trace_id || exchange_id, exchange_id, 1)

  @doc "The `X-Request-Start` value for a request that arrived at `arrived_at`."
  @spec request_start(DateTime.t()) :: String.t()
  def request_start(%DateTime{} = arrived_at),
    do: "t=" <> Integer.to_string(DateTime.to_unix(arrived_at, :microsecond))

  # The names a site with `forward_headers` on states or drops itself, and
  # the sizes a twin of one can have.
  @forwarded_fields ~w(x-forwarded-for x-forwarded-proto x-forwarded-host x-real-ip)
  @forwarded_field_sizes @forwarded_fields |> Enum.map(&byte_size/1) |> Enum.uniq()

  @doc """
  Whether `name` is a twin of `X-Forwarded-For`, `X-Forwarded-Proto`,
  `X-Forwarded-Host` or `X-Real-IP`: the same name with `_` or `.` where
  the name has `-`, in any case (`X_Forwarded_For`, `x.real.ip`).

  A field name may hold both bytes, so a twin is another header to the
  proxy and to most servers, and passed beside the proxy's own. An upstream
  that hands headers to its application as CGI variables
  (`HTTP_X_FORWARDED_FOR`) maps `-`, and often `.`, to `_`: there the
  client's twin and the proxy's header are one variable, and which line
  wins is the server's choice. On a site that states the forwarded headers
  the codecs drop the twins with the client's own copies.

  A name with neither byte is not a twin (the names themselves are matched
  where they are replaced), so the common header costs one scan.
  """
  @spec forwarded_twin?(String.t()) :: boolean()
  def forwarded_twin?(name) when is_binary(name) and byte_size(name) in @forwarded_field_sizes do
    :binary.match(name, ["_", "."]) != :nomatch and fold_twin(name) in @forwarded_fields
  end

  def forwarded_twin?(_name), do: false

  defp fold_twin(name) do
    for <<c <- name>>, into: "" do
      cond do
        c in [?_, ?.] -> "-"
        c in ?A..?Z -> <<c + 32>>
        true -> <<c>>
      end
    end
  end

  @doc """
  Whether an exchange's response carries the proxy's `Server-Timing`: a
  matched Configuration step's `send_server_timing`, else the site's flag.
  Always false on the forward path, where `reverse` is nil.
  """
  @spec server_timing?(map() | nil, map()) :: boolean()
  def server_timing?(%{send_server_timing: site_flag}, directives),
    do: Map.get(directives, :send_server_timing, site_flag)

  def server_timing?(_reverse, _directives), do: false

  @doc """
  The proxy's `Server-Timing` value from durations in microseconds, each
  left out when nil:

    * `alternera-total` — the request's arrival to the response head,
    * `alternera-pipeline` — the request pipelines' evaluation,
    * `alternera-upstream` — the request head's send to the response head.

  Durations are milliseconds with three decimals, as the header's `dur`
  parameter takes them. nil when there is nothing to say.
  """
  @spec server_timing(%{
          optional(:total_us) => integer() | nil,
          optional(:pipeline_us) => integer() | nil,
          optional(:upstream_us) => integer() | nil
        }) :: String.t() | nil
  def server_timing(durations) when is_map(durations) do
    [
      {"alternera-total", Map.get(durations, :total_us)},
      {"alternera-pipeline", Map.get(durations, :pipeline_us)},
      {"alternera-upstream", Map.get(durations, :upstream_us)}
    ]
    |> Enum.flat_map(fn
      {name, us} when is_integer(us) and us >= 0 -> [name <> ";dur=" <> ms(us)]
      _ -> []
    end)
    |> case do
      [] -> nil
      metrics -> Enum.join(metrics, ", ")
    end
  end

  defp ms(us) do
    whole = div(us, 1000)
    frac = us |> rem(1000) |> Integer.to_string() |> String.pad_leading(3, "0")
    Integer.to_string(whole) <> "." <> frac
  end
end
