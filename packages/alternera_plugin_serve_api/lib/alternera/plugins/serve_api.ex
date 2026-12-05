defmodule Alternera.Plugins.ServeApi do
  @moduledoc """
  Answers the request with one of the tenant's API definitions (an
  OpenAPI document on the APIs tab), whole, as JSON or YAML: the step a
  pipeline at a path such as `/openapi.json` holds, so that the definition
  is served under the pipeline's own sign-in, release control and
  recording, like any other answer.

      %{"api_definition" => "Orders API", "format" => "yaml"}

  The definition is read when the pipeline is prepared, not while it
  runs: `api_definition` is marked `api_definition: :document`
  (`Alternera.Plugin.schema_field`), so the host hands `init/1` the
  document of the version the step reads, with every registry schema it
  reaches under `components.schemas` and its base path as `servers`.
  With no `api_definition_version` (the usual case) the step follows the
  definition's versions: traffic in an environment that follows saves and pipeline tests read the
  Draft (the definition as stored), live traffic the Live version (the
  Active version the active pipeline release recorded under release
  control, the Active version at once without; for a definition with no
  Active version, the revision the traffic reads: the stored one, or the
  active pipeline release's pin under release control).
  `api_definition_version` is a rare override: a version range (`^1.2`)
  serves the release it picks, `draft` the revision the traffic reads,
  which a pipeline release refuses. `init/1` writes the answer's body
  then, once: JSON here, YAML by the host's writer
  (`Plugin.Host.write_yaml/1`). The host hands an operation's named
  examples as a `Jason.OrderedObject` in the order set for them, which
  both writers keep. Where no tenant is at
  hand (a save's checks, the editor) `init/1` sees the name and checks
  the rest.

  The answer is status 200 with `Content-Type` `application/json` (the
  default) or `application/yaml`. Before only: it answers instead of the
  upstream.
  """

  use Alternera.Plugin,
    id: "serve_api",
    docs: "../../../docs/serve_api.md",
    guide: "../../../docs/guide.md",
    name: "Serve API definition",
    description:
      "Answers the request with an API definition from the APIs tab, its whole OpenAPI document as JSON or YAML, with the schemas it refers to. Put it in a pipeline at a path such as /openapi.json. Before only."

  require Logger

  alias Alternera.Plugin.Host

  @keys ~w(api_definition api_definition_version format)
  @formats ~w(json yaml)
  @content_types %{"json" => "application/json", "yaml" => "application/yaml"}

  @impl true
  def init(settings) when is_map(settings) do
    settings = Map.new(settings, fn {key, value} -> {to_string(key), value} end)

    with :ok <- known_keys(settings),
         {:ok, format} <- format(Map.get(settings, "format")),
         {:ok, definition} <- definition(Map.get(settings, "api_definition"), format) do
      {:ok, %{format: format, definition: definition}}
    else
      {:error, message} -> {:error, [message]}
    end
  end

  def init(_settings), do: {:error, ["Serve API definition settings must be an object"]}

  defp known_keys(settings) do
    case Map.keys(settings) -- @keys do
      [] ->
        :ok

      unknown ->
        {:error,
         "unknown Serve API definition setting(s): #{Enum.join(Enum.sort(unknown), ", ")}"}
    end
  end

  defp format(nil), do: {:ok, "json"}
  defp format(format) when format in @formats, do: {:ok, format}

  defp format(other),
    do: {:error, "format #{inspect(other)} is not one of #{Enum.join(@formats, ", ")}"}

  defp definition(name, _format) when is_binary(name) and name != "", do: {:ok, {:name, name}}

  defp definition(
         %{"name" => name, "revision" => revision, "document" => %{} = document} = read,
         format
       )
       when is_binary(name) do
    case body(document, format) do
      {:ok, body} ->
        {:ok, %{name: name, revision: revision, version: read["version"], body: body}}

      {:error, reason} ->
        {:error, "API definition #{name} could not be written as #{format}: #{reason}"}
    end
  end

  defp definition(_other, _format),
    do: {:error, "a Serve API definition step needs an API definition"}

  defp body(document, "json") do
    case Jason.encode(ordered(document), pretty: true) do
      {:ok, json} -> {:ok, json}
      {:error, error} -> {:error, Exception.message(error)}
    end
  end

  defp body(document, "yaml"), do: Host.write_yaml(document)

  # OpenAPI's own order at the top (`openapi`, `info`, ... `components`),
  # any other key after it; below the top, as Jason writes a map.
  @top ~w(openapi info jsonSchemaDialect servers paths webhooks components security tags externalDocs)

  defp ordered(document) do
    {known, rest} = Enum.split_with(document, fn {key, _value} -> key in @top end)
    known = Enum.sort_by(known, fn {key, _value} -> Enum.find_index(@top, &(&1 == key)) end)
    Jason.OrderedObject.new(known ++ Enum.sort(rest))
  end

  @impl true
  def sides, do: [:request]

  @impl true
  def call(_inputs, %{definition: {:name, name}}, _context) do
    Logger.error("Serve API definition ran with API definition #{name} not read by the host")

    {:error, "api_definition_unread", "API definition #{name} was not read; it cannot be served",
     %{status: 502}}
  end

  def call(_inputs, %{definition: definition, format: format}, _context) do
    answer = %{
      status: 200,
      headers: [],
      body: definition.body,
      content_type: Map.fetch!(@content_types, format)
    }

    {:respond, answer, [],
     %{
       served: definition.name,
       revision: definition.revision,
       version: definition.version,
       format: format
     }}
  end

  @impl true
  def editor, do: Alternera.Plugins.ServeApi.Editor

  @impl true
  def settings_schema do
    [
      %{
        key: "api_definition",
        type: :string,
        required: true,
        configurable: false,
        api_definition: :document,
        description:
          "The name of an API definition on the APIs tab. Traffic in an environment that follows saves and pipeline tests get its draft (the definition as stored); live traffic its Active version: under release control the one the active pipeline release recorded, without release control the Active version as soon as it is made active. api_definition_version overrides this."
      },
      %{
        key: "api_definition_version",
        type: :string,
        required: false,
        configurable: false,
        description:
          "Rarely given: the step's own version of the API definition, in place of following its Active version. A version range (^1.4, ~1.4.2, 1.x, or an exact 1.4.0) picks the highest release it matches (under release control, live traffic picks among the releases made before the active pipeline release went live); draft serves the definition as it is stored, which a pipeline release refuses. Empty, the step follows the definition: its draft for traffic in an environment that follows saves and pipeline tests, its Active version for live traffic."
      },
      %{
        key: "format",
        type: :enum,
        required: false,
        configurable: false,
        values: @formats,
        description:
          "How the document is written: `json` (default, `application/json`) or `yaml` (`application/yaml`)."
      }
    ]
  end

  @impl true
  def describe(%{"api_definition" => name} = settings) when is_binary(name),
    do:
      "Answers with API definition #{name}#{version_text(settings)} as " <>
        String.upcase(Map.get(settings, "format", "json"))

  def describe(_settings), do: "Answers with an API definition"

  defp version_text(%{"api_definition_version" => version}) when is_binary(version) do
    case String.trim(version) do
      "" -> " (Active version)"
      version -> " #{version}"
    end
  end

  defp version_text(_settings), do: " (Active version)"

  @impl true
  def raises(_settings), do: ["api_definition_unread"]

  @impl true
  def responses(_settings), do: [200]
end
