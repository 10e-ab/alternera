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

  # The trio the proxy states itself: the client's copies stay on the
  # request (a condition and the recording read them) and are replaced on
  # the wire.
  @stated_fields ~w(x-forwarded-for x-forwarded-proto x-forwarded-host)

  @doc """
  Whether `name`, a lower-case request header name, is one a site with
  `forward_headers` on takes from no client: any other `X-Forwarded-*`
  (`-Port`, `-Prefix`, `-Scheme`, `-Ssl`, `-Server`), `X-Original-URL`,
  `X-Rewrite-URL` and `X-Original-Host`, each with `_` or `.` for `-` too.

  Frameworks build redirects and links from the first group and route on
  the last three, and the proxy states none of them, so a copy that
  arrives is the client's word about the hop in front of the upstream.
  The doors drop them before any step runs (`drop_client_forwarding/1`),
  so a step may still set one for the upstream. The three names the proxy
  states are not among them: they are replaced on the wire.
  """
  @spec client_forwarding?(String.t()) :: boolean()
  def client_forwarding?(<<"x", s1, "forwarded", s2, _rest::binary>> = name)
      when s1 in [?-, ?_, ?.] and s2 in [?-, ?_, ?.],
      do: name not in @stated_fields

  def client_forwarding?(<<"x", s1, "original", s2, rest::binary>>)
      when s1 in [?-, ?_, ?.] and s2 in [?-, ?_, ?.],
      do: rest in ["url", "host"]

  def client_forwarding?(<<"x", s1, "rewrite", s2, "url">>)
      when s1 in [?-, ?_, ?.] and s2 in [?-, ?_, ?.],
      do: true

  def client_forwarding?(_name), do: false

  @doc """
  `headers` (lower-case names) split into the ones kept and the ones
  `client_forwarding?/1` names, each in the order they came, or
  `:unchanged` when it holds none: the common request is one scan and no
  new list.

  The doors hand the dropped ones to the recording
  (`Streaming.Recording.start_stream/1`'s `:dropped_request_headers`,
  `http_exchanges.dropped_request_headers`), so a client that sent
  `X-Original-URL: /admin` is found in the monitor; nothing else reads
  them.
  """
  @spec drop_client_forwarding([{String.t(), String.t()}]) ::
          {:ok, kept :: [{String.t(), String.t()}], dropped :: [{String.t(), String.t()}]}
          | :unchanged
  def drop_client_forwarding(headers) when is_list(headers) do
    if Enum.any?(headers, fn {name, _value} -> client_forwarding?(name) end) do
      {dropped, kept} =
        Enum.split_with(headers, fn {name, _value} -> client_forwarding?(name) end)

      {:ok, kept, dropped}
    else
      :unchanged
    end
  end

  # The fields that frame a message. A twin of one is dropped whether or
  # not the field itself is there: an upstream that folds the names would
  # read a length the proxy did not frame by.
  @framing_fields ~w(content-length transfer-encoding)

  @doc """
  The names in `headers` (lower-case names) that are twins of another
  header: the same name with `_` or `.` where the other has `-`, when the
  other is in `headers` too or frames the message (`Content-Length`,
  `Transfer-Encoding`). `[]` for the common request, after one scan of the
  names.

  A header a step set for the upstream (`X-Authenticated-Client`) and a
  client's `X_Authenticated_Client` are two headers to the proxy and one
  variable to an upstream that hands headers to its application CGI-style
  (`HTTP_X_AUTHENTICATED_CLIENT`), and which line wins is the server's
  choice. A reverse site sends the upstream the header and not its twin.
  A twin whose `-` form is not in the request passes: it shadows nothing.
  """
  @spec shadowing_twins([{String.t(), String.t()}]) :: [String.t()]
  def shadowing_twins(headers) when is_list(headers) do
    case for {name, _value} <- headers, twin_bytes?(name), do: name do
      [] ->
        []

      candidates ->
        for name <- Enum.uniq(candidates),
            folded = fold_twin(name),
            folded in @framing_fields or List.keymember?(headers, folded, 0),
            do: name
    end
  end

  @doc """
  The names in `headers` (lower-case names) that are twins of `header`
  (lower case), which the proxy is about to add: they would shadow it as
  `shadowing_twins/1` says, which ran before the header was there.
  """
  @spec twins_of([{String.t(), String.t()}], String.t()) :: [String.t()]
  def twins_of(headers, header) when is_list(headers) and is_binary(header) do
    for {name, _value} <- headers, twin_bytes?(name), fold_twin(name) == header, do: name
  end

  @doc """
  Whether `name` is another header than `header` (both lower case) that an
  upstream handing headers on CGI-style may read as the same one: they
  differ only in `-`, `_` and `.`, whichever of the two holds which.
  """
  @spec same_to_cgi?(String.t(), String.t()) :: boolean()
  def same_to_cgi?(name, header) when is_binary(name) and is_binary(header) do
    byte_size(name) == byte_size(header) and name != header and
      fold_twin(name) == fold_twin(header)
  end

  defp twin_bytes?(name) when is_binary(name), do: :binary.match(name, ["_", "."]) != :nomatch
  defp twin_bytes?(_name), do: false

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
