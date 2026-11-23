defmodule AlterneraProxy.Plugins.ApiDocs do
  @moduledoc """
  Answers the request with a page that shows the tenant's API definitions
  as browsable API docs (Swagger UI, `AlterneraProxy.Plugins.ApiDocs.Page`),
  their examples included: the step a pipeline at a path such as `/docs`
  holds, so that the docs are served under the pipeline's own sign-in,
  release control and recording, like any other answer.

      %{"api_definitions" => ["Orders API"], "api_definitions_version" => "^1", "try_it_out" => false}

  The definitions are read when the pipeline is prepared, not while it
  runs: `api_definitions` is marked `api_definition: :documents`
  (`AlterneraProxy.Plugin.schema_field`), so the host hands `init/1`
  `%{"definitions" => [document]}`, each document standing on its own
  (its registry schemas under `components.schemas`, its examples written
  in, its base path as `servers`) with the definition's `hosts`. None
  listed is every definition of the tenant; no version reads each one's
  newest release, `draft` the drafts. `init/1` writes each document as
  JSON once.

  Which definitions a request sees: the one whose hosts hold the
  request's host and whose base path the request's path is under (the
  longest base path when several are), so `api.example.com/v1/docs` shows
  the definition at `/v1` on that host; on any other path, every one the
  step holds, with a picker. `?api=<name>` picks the one shown first.

  The page loads its script and style sheet from the same path, with
  `alternera-api-docs=<asset>` in the query (`Page.asset/1`), so the
  pipeline that matches the page matches them too, whatever its path
  condition. They come from the package's own copy of the library, and
  the page asks nothing of any other site.

  Before only: it answers instead of the upstream.
  """

  use AlterneraProxy.Plugin,
    id: "api_docs",
    docs: "../../../docs/api_docs.md",
    guide: "../../../docs/guide.md",
    name: "Serve API docs",
    description:
      "Answers the request with a page that shows API definitions from the APIs tab as browsable docs, with their examples: one definition by the request's path, or all of them with a picker. Put it in a pipeline at a path such as /docs. Before only.",
    feature: nil

  require Logger

  alias AlterneraProxy.Plugin.Inputs
  alias AlterneraProxy.Plugins.ApiDocs.Page

  @keys ~w(api_definitions api_definitions_version try_it_out title)
  @default_title "API docs"
  @max_title 200

  @path %{in: :url, name: "path"}
  @host %{in: :url, name: "host"}
  @asset %{in: :query, name: Page.asset_param()}
  @api %{in: :query, name: "api"}

  @impl true
  def init(settings) when is_map(settings) do
    settings = Map.new(settings, fn {key, value} -> {to_string(key), value} end)

    with :ok <- known_keys(settings),
         {:ok, try_it_out} <- try_it_out(Map.get(settings, "try_it_out")),
         {:ok, title} <- title(Map.get(settings, "title")),
         {:ok, definitions} <- definitions(Map.get(settings, "api_definitions")) do
      {:ok, %{definitions: definitions, try_it_out: try_it_out, title: title}}
    else
      {:error, message} -> {:error, [message]}
    end
  end

  def init(_settings), do: {:error, ["Serve API docs settings must be an object"]}

  defp known_keys(settings) do
    case Map.keys(settings) -- @keys do
      [] ->
        :ok

      unknown ->
        {:error, "unknown Serve API docs setting(s): #{Enum.join(Enum.sort(unknown), ", ")}"}
    end
  end

  defp try_it_out(nil), do: {:ok, true}
  defp try_it_out(value) when is_boolean(value), do: {:ok, value}
  defp try_it_out(other), do: {:error, "try_it_out #{inspect(other)} is not true or false"}

  defp title(nil), do: {:ok, @default_title}

  defp title(title) when is_binary(title) do
    case String.trim(title) do
      "" -> {:ok, @default_title}
      title when byte_size(title) > @max_title -> {:error, "title is over #{@max_title} bytes"}
      title -> {:ok, title}
    end
  end

  defp title(other), do: {:error, "title #{inspect(other)} is not text"}

  # As the host hands them, read; as stored (no tenant at hand), the names.
  defp definitions(%{"definitions" => documents}) when is_list(documents) do
    Enum.reduce_while(documents, {:ok, []}, fn document, {:ok, acc} ->
      case definition(document) do
        {:ok, definition} -> {:cont, {:ok, [definition | acc]}}
        {:error, message} -> {:halt, {:error, message}}
      end
    end)
    |> case do
      {:ok, definitions} -> {:ok, {:read, Enum.reverse(definitions)}}
      error -> error
    end
  end

  defp definitions(nil), do: {:ok, {:names, []}}

  defp definitions(names) when is_list(names) do
    if Enum.all?(names, &(is_binary(&1) and &1 != "")),
      do: {:ok, {:names, names}},
      else: {:error, "api_definitions must list the names of API definitions"}
  end

  defp definitions(_other),
    do: {:error, "api_definitions must list the names of API definitions, or none for all"}

  defp definition(%{"name" => name, "document" => %{} = document} = read) when is_binary(name) do
    case Jason.encode(document) do
      {:ok, json} ->
        {:ok,
         %{
           name: name,
           revision: read["revision"],
           version: read["version"],
           base_path: read["base_path"],
           hosts: Enum.map(List.wrap(read["hosts"]), &bare_ipv6(String.downcase(&1))),
           json: json
         }}

      {:error, error} ->
        {:error,
         "API definition #{name} could not be written as JSON: #{Exception.message(error)}"}
    end
  end

  defp definition(_other), do: {:error, "an API definition the host handed has no document"}

  @impl true
  def sides, do: [:request]

  # The request's path and host pick the definition, the query the asset
  # or the definition shown first.
  @impl AlterneraProxy.Plugin
  def signature(_settings, derived) do
    reads = Enum.map([@path, @host, @asset, @api], &%{location: &1, at: []})
    %{derived | reads: derived.reads ++ reads}
  end

  @impl true
  def call(inputs, opts, _context) do
    case text(inputs, @asset) do
      nil -> page(inputs, opts)
      name -> asset(name, inputs, opts)
    end
  end

  defp asset(name, inputs, opts) do
    case Page.asset(name) do
      {:ok, content_type, body} ->
        answer = %{
          status: 200,
          headers: [
            {"cache-control", "public, max-age=31536000, immutable"},
            {"x-content-type-options", "nosniff"}
          ],
          body: body,
          content_type: content_type
        }

        {:respond, answer, [], %{asset: name}}

      :error ->
        # An asset the page never asks for: the page itself.
        page(inputs, opts)
    end
  end

  defp page(_inputs, %{definitions: {:names, names}}) do
    named = if names == [], do: "every API definition", else: Enum.join(names, ", ")
    Logger.error("Serve API docs ran with #{named} not read by the host")

    {:error, "api_definitions_unread",
     "The API definitions (#{named}) were not read; the docs cannot be served", %{status: 502}}
  end

  defp page(inputs, %{definitions: {:read, definitions}} = opts) do
    path = text(inputs, @path) || "/"
    shown = by_path(definitions, host(text(inputs, @host)), path)

    html =
      Page.render(%{
        title: opts.title,
        path: path,
        definitions: shown,
        first: text(inputs, @api),
        try_it_out: opts.try_it_out
      })

    answer = %{
      status: 200,
      headers: [
        {"cache-control", "no-cache"},
        {"content-security-policy", Page.content_security_policy()},
        {"x-content-type-options", "nosniff"}
      ],
      body: html,
      content_type: "text/html; charset=utf-8"
    }

    {:respond, answer, [],
     %{
       shown: Enum.map(shown, & &1.name),
       by_path: length(shown) == 1 and length(definitions) > 1
     }}
  end

  @doc """
  The definitions a request on `host` and `path` is shown: the one whose
  hosts cover `host` and whose base path `path` is under, the longest base
  path when several are; else all of them. A host `*.example.com` covers
  the hosts under example.com, not example.com itself, as a definition's
  hosts do elsewhere.
  """
  @spec by_path([map()], String.t() | nil, String.t()) :: [map()]
  def by_path(definitions, host, path) do
    definitions
    |> Enum.filter(&(covers?(&1.hosts, host) and under?(path, &1.base_path)))
    |> Enum.max_by(&String.length(&1.base_path), fn -> nil end)
    |> case do
      nil -> definitions
      definition -> [definition]
    end
  end

  defp covers?(_hosts, nil), do: false

  defp covers?(hosts, host) do
    Enum.any?(hosts, fn
      "*." <> suffix -> String.ends_with?(host, "." <> suffix)
      exact -> exact == host
    end)
  end

  defp under?(_path, base) when base in [nil, "", "/"], do: false

  defp under?(path, base) do
    base = String.trim_trailing(base, "/")
    path == base or String.starts_with?(path, base <> "/")
  end

  # `Host` may carry a port; the definitions' hosts do not. An IPv6
  # literal is compared without its brackets: `[::1]:8080`, `[::1]` and
  # `::1` (as the URL's host reads) are all `::1`.
  defp host(nil), do: nil

  defp host(host) do
    host = String.downcase(host)

    case String.split(host, ":") do
      _ipv6 when binary_part(host, 0, 1) == "[" -> bare_ipv6(host)
      [name, _port] -> name
      _bare -> host
    end
  end

  defp bare_ipv6("[" <> rest), do: hd(String.split(rest, "]"))
  defp bare_ipv6(host), do: host

  defp text(inputs, location) do
    case Inputs.read(inputs, location) do
      {:ok, value} when is_binary(value) and value != "" -> value
      {:ok, [value | _]} when is_binary(value) and value != "" -> value
      _none -> nil
    end
  end

  @impl true
  def editor, do: AlterneraProxy.Plugins.ApiDocs.Editor

  @impl true
  def settings_schema do
    [
      %{
        key: "api_definitions",
        type: :list,
        item: :string,
        required: false,
        configurable: false,
        api_definition: :documents,
        description:
          "The names of the API definitions on the APIs tab the docs show; none shows every one of the tenant's, a definition added later included. Which of their versions is api_definitions_version."
      },
      %{
        key: "api_definitions_version",
        type: :string,
        required: false,
        configurable: false,
        description:
          "Which version of each definition the docs show: none shows each one's newest release (a definition with no release is left out), a version range (^1.4, 1.x) the highest release it matches, and draft the definitions as they are stored, which a pipeline release refuses while the tenant requires released API definitions. Under release control, live traffic picks among the releases made before the active pipeline release went live."
      },
      %{
        key: "try_it_out",
        type: :boolean,
        required: false,
        configurable: false,
        description:
          "Whether the page lets a reader send requests to the API from the docs (true, the default). They go to the definition's servers, its base path on the same host when it gives none, and pass through the proxy like any other request."
      },
      %{
        key: "title",
        type: :string,
        required: false,
        configurable: false,
        description: "The page's title, \"API docs\" when none is given."
      }
    ]
  end

  @impl true
  def describe(settings) when is_map(settings) do
    names =
      case Map.get(settings, "api_definitions") do
        [_ | _] = names -> Enum.join(names, ", ")
        _all -> "every API definition"
      end

    "Answers with API docs of #{names}#{version_text(Map.get(settings, "api_definitions_version"))}"
  end

  def describe(_settings), do: "Answers with API docs"

  defp version_text(version) when is_binary(version) do
    case String.trim(version) do
      "" -> " (newest release)"
      "draft" -> " (draft)"
      range -> " #{range}"
    end
  end

  defp version_text(_version), do: " (newest release)"

  @impl true
  def raises(_settings), do: ["api_definitions_unread"]

  @impl true
  def responses(_settings), do: [200]
end
