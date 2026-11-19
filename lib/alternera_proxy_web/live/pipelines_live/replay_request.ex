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
  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Pipelines.ApiDefinitions
  alias AlterneraProxy.Pipelines.ApiDefinitions.ExampleExpect
  alias AlterneraProxy.Pipelines.ApiDefinitions.ExampleRequest
  alias AlterneraProxy.Pipelines.ApiExample
  alias AlterneraProxy.Pipelines.ApiExamples.Listing
  alias AlterneraProxy.Pipelines.PathLabel
  alias AlterneraProxy.Pipelines.SiteUpstream
  alias AlterneraProxy.Proxy.ReplayExecutor
  alias AlterneraProxy.Proxy.SiteCache

  @host_placeholder "<host>"

  @type t :: %{
          required(:method) => String.t(),
          required(:url) => String.t(),
          required(:direction) => :forward | :reverse,
          optional(:headers) => %{String.t() => String.t()},
          optional(:body) => String.t() | nil,
          optional(:example) => map()
        }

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

  @doc """
  The dialog's `open_request` for `example` (an `ApiExample`) of
  `definition`, in `tenant_id`: the request it sends
  (`ApiDefinitions.ExampleRequest`), with the headers and body, and
  `example` (`%{key:, operation:, summary:, description:, gaps:,
  expected:}`) for the note above it and the Expected panel beside the
  response (`ApiDefinitions.ExampleExpect`).
  From `pipeline`, the host and scheme are the pipeline's, as **New
  request**'s; from the API view (`nil`), the definition's first exact
  host (none for only wildcards, which leaves `<host>`) and its door.
  `{:ok, request}`, or `{:error, reason}` for an example whose operation
  the document no longer has.
  """
  @spec from_example(map(), map(), map() | nil, String.t()) :: {:ok, t()} | {:error, String.t()}
  def from_example(example, definition, pipeline, tenant_id) do
    target = pipeline || %{host_pattern: definition_host(definition)}
    direction = direction(target, tenant_id)
    %URI{scheme: scheme, host: host} = URI.parse(url(target, scheme(target, direction)))
    host = if host in [nil, "", @host_placeholder], do: nil, else: host

    case ExampleRequest.build(
           definition.document,
           %{operation: example.operation, body: example.body},
           base_path: definition.base_path,
           host: host,
           scheme: scheme
         ) do
      {:ok, request} ->
        {:ok,
         %{
           method: request.method,
           url: request.url,
           direction: direction,
           headers: request.headers,
           body: request.body,
           example: %{
             key: example.key,
             operation: example.operation,
             summary: text_or_nil(example.body["summary"]),
             description: text_or_nil(example.body["description"]),
             gaps: request.gaps,
             expected: ExampleExpect.expected(Listing.compile(definition), example)
           }
         }}

      {:error, :no_operation} ->
        {:error, "the definition no longer has #{example.operation}"}
    end
  end

  defp text_or_nil(text) when is_binary(text) and text != "", do: text
  defp text_or_nil(_text), do: nil

  @doc """
  `from_example/4` for the example `example_id`, read with its definition
  as `user` in `tenant_id`: `{:ok, request}` or `{:error, reason}` (not
  readable, or detached from its operation), for the log.
  """
  @spec read_example(String.t(), map() | nil, term(), String.t()) ::
          {:ok, t()} | {:error, String.t()}
  def read_example(example_id, pipeline, user, tenant_id) do
    opts = [actor: user, tenant: tenant_id]

    with {:ok, example} <- read(ApiExample, example_id, opts, "example"),
         {:ok, definition} <-
           read(ApiDefinition, example.api_definition_id, opts, "API definition") do
      from_example(example, definition, pipeline, tenant_id)
    end
  end

  defp read(resource, id, opts, noun) do
    case Ash.get(resource, id, opts) do
      {:ok, record} ->
        {:ok, record}

      {:error, error} ->
        {:error, "#{noun} #{id} not readable in tenant #{opts[:tenant]} (#{inspect(error)})"}
    end
  end

  # An exact host of the definition, or nil (only wildcards, or none).
  defp definition_host(definition) do
    case ApiDefinitions.hosts(definition) do
      {:ok, hosts} -> Enum.find(hosts, &(not String.contains?(&1, ["*", "{"])))
      # Logged by `hosts/1`.
      _error -> nil
    end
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
    unless Matching.negated?(condition) do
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
