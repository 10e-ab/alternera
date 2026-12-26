defmodule Alternera.Testing.RequestDiffer do
  @moduledoc """
  Compares two recorded requests: method, URL, headers and body.
  `ResponseDiffer` compares answers; this is what a comparison of two
  flows' backend calls needs beside it (`FlowDiff`).

  A request is an `HttpExchange` or a map with its fields. It is read as its
  sender sent it: the head before any pipeline changed it
  (`Proxy.OriginalRequest.head_of_exchange/1`), and the body from the
  `request_*` columns, which keep the sender's.

  ## What counts as the same

    * The scheme and host compare without regard to case, a default port is
      no port, an empty path is `/`, and an escaped unreserved character is
      the character (`%7E` and `~`).
    * Query parameters compare by name, whatever order they come in. A
      repeated one compares as the set of its values, repeats counted.
    * Header names compare without regard to case. A `Host` header that
      says what the URL says is left out.
    * JSON bodies compare without regard to the order of keys
      (`MessageDiffer`).

  ## Headers left out

  Every `alternera-*` header, `traceparent` and `tracestate`, the headers of
  one connection (`Connection`, those it names, `Transfer-Encoding` and
  so on), the correlation header (`:correlation_header`), and
  `ResponseDiffer.volatile_headers/0`. The last are matched by their whole
  name here, where a response diff takes them as prefixes: `age` as a
  prefix would hide an `agent-id` one platform forgot to send.

  Options: `:rules`, the merged ignore rules, and `:correlation_header`.
  """

  alias Alternera.Proxy.ControlHeaders
  alias Alternera.Proxy.OriginalRequest
  alias Alternera.Proxy.RecordedBody
  alias Alternera.Proxy.Streaming.H1Grammar
  alias Alternera.Testing.Difference
  alias Alternera.Testing.MessageDiffer
  alias Alternera.Testing.ResponseDiffer

  @connection_headers ~w(connection keep-alive proxy-connection proxy-authorization
    proxy-authenticate te trailer transfer-encoding upgrade http2-settings)
  @trace_headers ~w(traceparent tracestate)
  @sequence_header "alternera-migration-seq"

  @typedoc """
  A request read once (`read/1`), for the pairing and the comparison.
  `sequence` is the number the sending platform gave the call
  (`ALTERNERA-MIGRATION-SEQ`), nil when it gave none.
  """
  @type request :: %{
          method: String.t(),
          url: String.t(),
          scheme: String.t() | nil,
          host: String.t(),
          path: String.t(),
          query: [{String.t(), String.t()}],
          headers: %{String.t() => String.t()},
          body: MessageDiffer.body(),
          sequence: String.t() | nil
        }

  @type diff :: %{
          result: Difference.result(),
          differences: [Difference.t()],
          not_comparable: [Difference.gap()]
        }

  @doc "Compares two exchanges' requests."
  @spec diff(map(), map(), keyword()) :: diff()
  def diff(old, new, opts \\ []), do: compare(read(old), read(new), opts)

  @doc "Compares two requests from `read/1`."
  @spec compare(request(), request(), keyword()) :: diff()
  def compare(old, new, opts \\ []) do
    rules = Keyword.get(opts, :rules) || %{}
    skip? = &(skip_header?(&1, opts) or &1 in ResponseDiffer.volatile_headers())

    outcomes = [
      {method(old, new) ++ url(old, new), []},
      query(old.query, new.query),
      compare_headers(host_told_apart(old), host_told_apart(new), rules, skip?),
      MessageDiffer.body(old.body, new.body, rules)
    ]

    summary(outcomes)
  end

  @doc "`{differences, gaps}` outcomes put together, with what they add up to."
  @spec summary([MessageDiffer.outcome()]) :: diff()
  def summary(outcomes) do
    differences = Enum.flat_map(outcomes, &elem(&1, 0))
    gaps = Enum.flat_map(outcomes, &elem(&1, 1))

    %{
      result: Difference.result(differences, gaps),
      differences: differences,
      not_comparable: gaps
    }
  end

  @doc """
  Compares two maps of lower-case header names, leaving out what `skip?`
  names and the headers either side's `Connection` names.
  """
  @spec compare_headers(map(), map(), map(), (String.t() -> boolean())) :: MessageDiffer.outcome()
  def compare_headers(old, new, rules, skip?) do
    named = connection_names(old) ++ connection_names(new)
    MessageDiffer.headers(old, new, rules, &(skip?.(&1) or &1 in named))
  end

  defp connection_names(headers) do
    headers
    |> Map.get("connection", "")
    |> String.downcase()
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
  end

  @doc """
  Whether a comparison of two flows leaves the header `lower` out of
  requests and answers alike: it belongs to Alternera, the trace, the
  correlation or the connection.
  """
  @spec skip_header?(String.t(), keyword()) :: boolean()
  def skip_header?(lower, opts) do
    correlation = Keyword.get(opts, :correlation_header)

    lower in @connection_headers or lower in @trace_headers or
      String.starts_with?(lower, ControlHeaders.prefix()) or
      (is_binary(correlation) and lower == String.downcase(correlation))
  end

  @doc "Reads an exchange's request for comparing: its URL taken apart, its body loaded."
  @spec read(map()) :: request()
  def read(exchange) do
    head = OriginalRequest.head_of_exchange(exchange)
    headers = MessageDiffer.by_lower_name(head.headers)
    url = to_string(head.url)
    uri = url |> H1Grammar.normalize_target() |> URI.parse()
    content_type = Map.get(exchange, :request_content_type) || headers["content-type"]

    %{
      method: head.method |> to_string() |> String.upcase(),
      url: url,
      scheme: uri.scheme,
      host: authority(uri),
      path: path(uri.path),
      query: query_pairs(uri.query),
      headers: headers,
      body: MessageDiffer.prepare_body(RecordedBody.read(exchange, :request), content_type),
      sequence: sequence(headers[@sequence_header])
    }
  end

  defp authority(%URI{host: host, port: port, scheme: scheme}) do
    host = String.downcase(host || "")
    if is_nil(port) or port == URI.default_port(scheme || ""), do: host, else: "#{host}:#{port}"
  end

  # The hex digits of an escape compare without regard to case (RFC 3986 §6.2.2.1).
  defp path(path) when path in [nil, ""], do: "/"
  defp path(path), do: Regex.replace(~r/%[0-9a-f]{2}/i, path, &String.upcase/1)

  defp sequence(value) when value in [nil, ""], do: nil
  defp sequence(value), do: value

  defp query_pairs(nil), do: []

  defp query_pairs(query) do
    query
    |> String.split("&", trim: true)
    |> Enum.map(fn pair ->
      case String.split(pair, "=", parts: 2) do
        [name, value] -> {decoded(name), decoded(value)}
        [name] -> {decoded(name), ""}
      end
    end)
    |> Enum.sort()
  end

  # A `%` that starts no escape is kept as it was sent, and compared so.
  defp decoded(text) do
    URI.decode_www_form(text)
  rescue
    ArgumentError -> text
  end

  defp method(%{method: same}, %{method: same}), do: []

  defp method(old, new),
    do: [Difference.new(:method, nil, :changed, old: old.method, new: new.method)]

  defp url(old, new) do
    for part <- [:scheme, :host, :path],
        old_value = Map.fetch!(old, part),
        new_value = Map.fetch!(new, part),
        old_value != new_value,
        do: Difference.new(:url, to_string(part), :changed, old: old_value, new: new_value)
  end

  defp query(old, new) do
    old = by_name(old)
    new = by_name(new)

    (Map.keys(old) ++ Map.keys(new))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.map(&parameter(&1, Map.get(old, &1), Map.get(new, &1)))
    |> MessageDiffer.split()
  end

  defp by_name(pairs), do: Enum.group_by(pairs, &elem(&1, 0), &elem(&1, 1))

  defp parameter(name, nil, new), do: Difference.new(:query, name, :added, new: shown(new))
  defp parameter(name, old, nil), do: Difference.new(:query, name, :removed, old: shown(old))

  defp parameter(name, old, new) do
    cond do
      Enum.any?(old ++ new, &MessageDiffer.marked?/1) -> Difference.gap(:query, name, :redacted)
      old == new -> nil
      true -> Difference.new(:query, name, :changed, old: shown(old), new: shown(new))
    end
  end

  defp shown([value]), do: value
  defp shown(values), do: values

  # The URL is compared already, so a `Host` that repeats it says nothing,
  # and one side having it and the other not is no difference.
  defp host_told_apart(%{headers: headers} = request) do
    default = URI.default_port(request.scheme || "")
    host = headers |> Map.get("host", "") |> String.downcase()

    if host in [request.host, "#{request.host}:#{default}"],
      do: Map.delete(headers, "host"),
      else: headers
  end
end
