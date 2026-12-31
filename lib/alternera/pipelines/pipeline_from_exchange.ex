defmodule Alternera.Pipelines.PipelineFromExchange do
  @moduledoc """
  The pipeline a recorded exchange suggests, for the editor to open on when
  the operator picks **Create Pipeline** on an exchange (the monitor's HTTP
  tab, Search). Nothing is created here; the pipeline exists once the
  operator saves it.

  The seed matches requests like the one recorded: its host as the host
  pattern (a plain host is an exact, case-insensitive match), and a method
  and a path condition. Its Implementation is the default (`Flow.default_implementation/1`)
  for the door the exchange came in by: `[Upstream]` from the forward
  proxy, `[Continue]` from a reverse site with an upstream, empty from an
  answer-only one (`Pipelines.SiteUpstream`); the operator adds the steps
  it should run.

  A pipeline acts on the request, so an exchange without a response (an
  aborted one, one still in flight) is as good a source as a completed one.
  Only the URL is needed.

  A pipeline matches the request as the client sent it, before any pipeline
  ran, while an exchange records its head as forwarded, after them. So the
  seed is taken from the original head (`Proxy.OriginalRequest.of_exchange/1`,
  kept when a pipeline changed the head) when there is one, and from the
  recorded `url` and `method` otherwise: a pipeline that rewrote the host or
  the path would else make the seed match the rewritten request, which never
  reaches the engine.
  """

  require Logger

  alias Alternera.HostPattern
  alias Alternera.HostPattern.Upgrade
  alias Alternera.LogSafe
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.SiteUpstream
  alias Alternera.Proxy.OriginalRequest

  @name_max 120

  @doc """
  The `Pipeline` struct to open the editor on, or `{:error, message}` when
  the exchange has no URL with a host to match on.
  """
  @spec seed(map(), String.t()) :: {:ok, Pipeline.t()} | {:error, String.t()}
  def seed(exchange, tenant_id) do
    {url, method} = client_head(exchange)

    case parse_url(url) do
      {:ok, host, path} ->
        method = method |> to_string() |> String.upcase()
        host_pattern = HostPattern.exact_for_url(url)

        # The Host field takes no port: a port other than the scheme's
        # default becomes a Port condition (`HostPattern.Upgrade`).
        {:ok, field_host, conditions} = Upgrade.upgrade(host_pattern, conditions(method, path))

        {:ok,
         %Pipeline{
           tenant_id: tenant_id,
           source_exchange_id: Map.get(exchange, :id),
           name: name(method, host, path),
           host_pattern: field_host,
           priority: 100,
           enabled: true,
           conditions: conditions,
           before: [],
           implementation: Flow.default_implementation(site(exchange, tenant_id, host_pattern)),
           after: [],
           on_error: []
         }}

      :error ->
        {:error, "That request has no URL with a host, so there is nothing to match on."}
    end
  end

  # Where the exchange came in decides the default Implementation: the forward
  # proxy's `[Upstream]`, or the reverse site's own (`[Continue]` with an
  # upstream, empty on an answer-only site). An exchange without a
  # direction is placed by its host.
  defp site(exchange, tenant_id, host_pattern) do
    case Map.get(exchange, :direction) do
      :forward ->
        :forward

      :reverse ->
        if SiteUpstream.site(tenant_id, host_pattern) == :answer_only,
          do: :answer_only,
          else: :reverse

      _unknown ->
        SiteUpstream.site(tenant_id, host_pattern)
    end
  end

  # The URL and method the client sent: the original head's when a
  # pipeline changed the head and its URL has a host, the recorded ones
  # otherwise.
  defp client_head(exchange) do
    recorded = {Map.get(exchange, :url), Map.get(exchange, :method)}

    case OriginalRequest.of_exchange(exchange) do
      %{url: url, method: method} ->
        case parse_url(url) do
          {:ok, _host, _path} ->
            {url, method || elem(recorded, 1)}

          :error ->
            Logger.warning(
              "Exchange #{inspect(Map.get(exchange, :id))} keeps an original request " <>
                "without a URL with a host (#{inspect(LogSafe.url(url))}); seeding the pipeline " <>
                "from the request as forwarded"
            )

            recorded
        end

      nil ->
        recorded
    end
  end

  defp parse_url(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: host, path: path} when is_binary(host) and host != "" ->
        {:ok, String.downcase(host), if(path in [nil, ""], do: "/", else: path)}

      _ ->
        :error
    end
  end

  defp parse_url(_url), do: :error

  defp conditions("", path), do: [path_condition(path)]

  defp conditions(method, path),
    do: [%{"type" => "method", "value" => method}, path_condition(path)]

  defp path_condition(path), do: %{"type" => "path", "pattern" => path, "operator" => "equals"}

  defp name(method, host, path) do
    [method, host <> path]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join(" ")
    |> String.slice(0, @name_max)
  end
end
