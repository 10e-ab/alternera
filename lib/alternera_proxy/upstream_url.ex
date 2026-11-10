defmodule AlterneraProxy.UpstreamUrl do
  @moduledoc """
  `upstream_url` on a reverse site's pipeline request: where the door will
  send the request, as `scheme://host:port/`. An Authorize step picks the
  auth profile for it (`Plugins.Authorize`).

  The door seeds it with `put/2` before the steps run, from the site's
  upstream, and keeps beside it, under `:upstream_url_basis`, that upstream
  and the client-facing scheme, host and port the request carried. The
  runner calls `refresh/1` after every request step, so a step later in the
  run reads where the door will dial as the steps so far left the request,
  by the doors' own rule (`H1PoolForwarder.apply_reverse_baseline/2`,
  `H2HolderCodec.upstream_target/3`):

    * host or port moved away from the client-facing ones: the request goes
      to the new target, with the request's scheme;
    * only the scheme changed: the site's upstream, with the new scheme;
    * neither: the site's upstream as configured.

  A request with no basis (the forward door, an answer-only site) is left as
  it is, and one whose client-facing host was absent when it was seeded
  (an HTTP/2 stream without `:authority`) keeps the site's upstream.
  """

  alias AlterneraProxy.HttpUtils

  @doc """
  Seeds `request` with the URL of `upstream` (`%{scheme:, host:, port:}`), the
  site's fixed upstream, and the basis `refresh/1` works from. The request's
  own scheme, host and port are its client-facing ones.
  """
  @spec put(map(), %{scheme: atom() | String.t(), host: String.t(), port: integer()}) :: map()
  def put(request, %{scheme: scheme, host: host, port: port})
      when is_binary(host) and is_integer(port) do
    upstream = %{scheme: to_string(scheme), host: host, port: port}

    basis = %{upstream: upstream, client: target(request)}

    request
    |> Map.put(:upstream_url_basis, basis)
    |> Map.put(:upstream_url, url(upstream))
  end

  @doc """
  Brings `upstream_url` up to date with the request's scheme, host and port.
  """
  @spec refresh(map()) :: map()
  def refresh(%{upstream_url_basis: %{upstream: upstream, client: client}} = request) do
    current = target(request)

    dial =
      cond do
        # No client host to compare with (an HTTP/2 stream without
        # `:authority`, routed by the connection's site): the door dials the
        # site's upstream as configured whatever a step writes
        # (`H2HolderCodec.upstream_target/3`), so nothing here moves it.
        client.host == nil or current.host == nil ->
          upstream

        current.host != client.host or current.port != client.port ->
          current

        current.scheme != client.scheme and current.scheme in ["http", "https"] ->
          %{upstream | scheme: current.scheme}

        true ->
          upstream
      end

    Map.put(request, :upstream_url, url(dial))
  end

  def refresh(request), do: request

  defp url(%{scheme: scheme, host: host, port: port}) do
    host =
      if String.contains?(host, ":") and not String.starts_with?(host, "["),
        do: "[#{host}]",
        else: host

    "#{scheme}://#{host}:#{port}/"
  end

  # The request's scheme, host and port, as a door reads them: `host` may
  # carry the port (`rewrite_host` with one), and a missing port is the
  # scheme's default. Hosts compare without case.
  defp target(request) do
    scheme = request |> Map.get(:scheme) |> to_string() |> String.downcase()

    {host, port} =
      case HttpUtils.parse_host_port(to_string(Map.get(request, :host) || "")) do
        {nil, _port} -> {nil, nil}
        {"", _port} -> {nil, nil}
        {host, nil} -> {host, Map.get(request, :port)}
        {host, port} -> {host, port}
      end

    port = port || default_port(scheme)

    %{scheme: scheme, host: host && String.downcase(host), port: port}
  end

  defp default_port("https"), do: 443
  defp default_port(_scheme), do: 80
end
