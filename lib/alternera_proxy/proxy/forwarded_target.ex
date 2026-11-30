defmodule AlterneraProxy.Proxy.ForwardedTarget do
  @moduledoc """
  Where a request was sent, when a pipeline moved it away from where the
  client asked (`http_exchanges.forwarded_url` and `forwarded_host`).

  An exchange records its `url` and its Host as the client sent them
  (recording and mock matching use the client's address; see
  `H1PoolForwarder.with_original_identity/2`), so a request a pipeline's
  `rewrite_host`, `rewrite_url`, `path`, `rewrite`, `query` or `protocol`
  step sent elsewhere would otherwise not say where it went. The codecs
  hand the address they dialed to `Streaming.Recording` (`:forwarded_url`
  and `:forwarded_host` on `Recording.start_stream/1`), only for a request
  whose target or Host a pipeline changed; `for_recording/4` keeps each
  value only when it is not the client's.

  A request no pipeline moved records neither, so a reverse-proxied
  exchange does not record its site's upstream (that is the site's
  configuration, `reverse_site_id`), and a mocked one, which is never
  forwarded, records neither either.
  """

  alias AlterneraProxy.HeaderUtils
  alias AlterneraProxy.HttpUtils

  @doc """
  Whether the pipelines moved a request: the engine's output names another
  URL than its input (scheme, host, port, path or query, read as the
  engine's `transformed_url` is, `HttpUtils.build_url/1`) or carries
  another Host header. The codecs pass the forwarded target to the
  recording only for such a request.
  """
  @spec moved?(map(), map()) :: boolean()
  def moved?(input, output) do
    HttpUtils.build_url(input) != HttpUtils.build_url(output) or
      host_header(input) != host_header(output)
  end

  defp host_header(request) do
    Enum.find_value(Map.get(request, :headers) || %{}, fn {name, value} ->
      if HeaderUtils.downcase(to_string(name)) == "host", do: value
    end)
  end

  @doc """
  The values to record: the forwarded URL unless it names the same target
  as `recorded_url`, the forwarded Host unless it equals `recorded_host`
  (case-insensitively). Each is nil otherwise.

      iex> AlterneraProxy.Proxy.ForwardedTarget.for_recording("http://b:80/x", "b", "http://a:80/x", "a")
      {"http://b:80/x", "b"}

      iex> AlterneraProxy.Proxy.ForwardedTarget.for_recording("https://a/x", "a", "https://a:443/x", "A")
      {nil, nil}

      iex> AlterneraProxy.Proxy.ForwardedTarget.for_recording("https://a/x", "a", "https://a:443/x", "a:443")
      {nil, nil}
  """
  @spec for_recording(String.t() | nil, String.t() | nil, String.t() | nil, String.t() | nil) ::
          {String.t() | nil, String.t() | nil}
  def for_recording(forwarded_url, forwarded_host, recorded_url, recorded_host) do
    url = if forwarded_url && not same_target?(forwarded_url, recorded_url), do: forwarded_url

    host =
      if is_binary(forwarded_host) and forwarded_host != "" and
           not same_host?(forwarded_host, recorded_host),
         do: forwarded_host

    {url, host}
  end

  @doc """
  True when two URLs name one target: the same scheme, host and port (the
  scheme's default filled in), path and query. `https://h/p` and
  `https://h:443/p` are one target.
  """
  @spec same_target?(String.t() | nil, String.t() | nil) :: boolean()
  def same_target?(url, other) when is_binary(url) and is_binary(other) do
    target(url) == target(other)
  end

  def same_target?(_url, _other), do: false

  defp target(url) do
    uri = URI.parse(url)
    scheme = uri.scheme && HeaderUtils.downcase(uri.scheme)

    {scheme,
     uri.host &&
       uri.host |> HeaderUtils.downcase() |> String.trim_leading("[") |> String.trim_trailing("]"),
     uri.port || (scheme && URI.default_port(scheme)), path(uri.path), uri.query || ""}
  end

  defp path(nil), do: "/"
  defp path(""), do: "/"
  defp path(path), do: path

  # A Host and an authority name one host when the names match and so do
  # the ports, a missing port standing for either default (`a` is `a:443`
  # and `a:80`): the recorded authority always carries a port, a Host
  # header often does not.
  defp same_host?(host, other) when is_binary(other) do
    {name, port} = split_host(host)
    {other_name, other_port} = split_host(other)

    name == other_name and
      (port == other_port or (is_nil(port) and other_port in [80, 443]) or
         (is_nil(other_port) and port in [80, 443]))
  end

  defp same_host?(_host, _other), do: false

  defp split_host(host) do
    host = HeaderUtils.downcase(host)

    case Regex.run(~r/^(\[[^\]]*\]|[^:]*)(?::(\d+))?$/, host) do
      [_, name] -> {name, nil}
      [_, name, port] -> {name, String.to_integer(port)}
      nil -> {host, nil}
    end
  end
end
