defmodule AlterneraProxyWeb.PipelinesLive.ReplayRequest do
  @moduledoc """
  The request a pipeline's **New request** starts from, for the Replay dialog
  (`Components.ReplayModal`'s `open_request`), and the door a pipeline's
  requests come in by.

  The method is the first of the pipeline's first enabled, not negated method
  condition, else `GET`. The URL is https, http at a reverse site with no
  certificate (it has no TLS), the host pattern when it names one host, and
  the path of its path condition (`Pipelines.PathLabel`), else `/`.
  A wildcard host leaves `<host>` and a path template its `{param}`s, for the
  user to fill in; the dialog refuses a URL that still holds one
  (`unfinished_url?/1`).

  The direction is what `Pipelines.SiteUpstream.site/2` says of the host
  pattern: anything but `:forward` is a reverse site's. A pipeline's stored
  copy of an exchange does not hold the exchange's direction, so a replay from
  the copy reads it here too.
  """

  alias AlterneraProxy.Matching
  alias AlterneraProxy.Pipelines.Matcher
  alias AlterneraProxy.Pipelines.PathLabel
  alias AlterneraProxy.Pipelines.SiteUpstream
  alias AlterneraProxy.Proxy.ReplayExecutor
  alias AlterneraProxy.ReverseProxy.SiteCache

  @host_placeholder "<host>"

  @type t :: %{method: String.t(), url: String.t(), direction: :forward | :reverse}

  @doc "The dialog's `open_request` for `pipeline` in `tenant_id`."
  @spec new(map(), String.t()) :: t()
  def new(pipeline, tenant_id) do
    direction = direction(pipeline, tenant_id)

    %{
      method: method(pipeline),
      url: url(pipeline, scheme(pipeline, direction)),
      direction: direction
    }
  end

  @doc "The method a new request of `pipeline` starts on."
  @spec method(map()) :: String.t()
  def method(pipeline) do
    pipeline
    |> Map.get(:conditions)
    |> Matching.conditions()
    |> Enum.find_value("GET", &condition_method/1)
  end

  defp condition_method(%{"type" => "method"} = condition) do
    unless Matcher.negated?(condition) do
      condition
      |> Map.get("value")
      |> List.wrap()
      |> Enum.filter(&is_binary/1)
      |> Enum.map(&String.upcase/1)
      |> Enum.find(&(&1 in ReplayExecutor.known_methods()))
    end
  end

  defp condition_method(_condition), do: nil

  @doc "The URL a new request of `pipeline` starts on."
  @spec url(map(), String.t()) :: String.t()
  def url(pipeline, scheme \\ "https") do
    conditions = pipeline |> Map.get(:conditions) |> Matching.conditions()

    "#{scheme}://#{host(pipeline)}#{PathLabel.condition_path(conditions) || "/"}"
  end

  defp scheme(pipeline, :reverse) do
    case SiteCache.match(Map.get(pipeline, :host_pattern)) do
      {:ok, %{cert_id: nil}} -> "http"
      _certificate_or_not_known -> "https"
    end
  end

  defp scheme(_pipeline, :forward), do: "https"

  defp host(pipeline) do
    case Map.get(pipeline, :host_pattern) do
      host when is_binary(host) and host != "" ->
        if String.contains?(host, ["*", "{"]), do: @host_placeholder, else: host

      _none ->
        @host_placeholder
    end
  end

  @doc "The door requests of `pipeline` in `tenant_id` come in by."
  @spec direction(map(), String.t()) :: :forward | :reverse
  def direction(pipeline, tenant_id) do
    case SiteUpstream.site(tenant_id, Map.get(pipeline, :host_pattern)) do
      :forward -> :forward
      _site -> :reverse
    end
  end

  @doc """
  Whether `url` is not one a request can go to yet: no http or https scheme,
  no host, or a placeholder left in it.
  """
  @spec unfinished_url?(String.t()) :: boolean()
  def unfinished_url?(url) do
    uri = URI.parse(url)

    uri.scheme not in ["http", "https"] or uri.host in [nil, ""] or
      String.contains?(url, ["<", ">", "{", "}", "*"])
  end
end
