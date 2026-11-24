defmodule AlterneraProxy.Plugins.ApiDocs.Page do
  @moduledoc """
  The page a Serve API docs step answers with (`render/1`) and the files
  it loads (`asset/1`): Swagger UI 5.34.1, the package's own copy
  under `priv/swagger-ui/` (its licence and notice beside it), read when
  the package compiles, and `init.js`, which starts it.

  The page holds no inline script, so its Content-Security-Policy
  (`content_security_policy/0`) lets scripts come from the page's own
  origin alone. What the script shows is in the page as data, a
  `<script type="application/json">` element: each definition's name,
  label and document, the one to show first and whether Try it out is on.
  JSON in HTML is written with `<`, `>`, `&` and the two line separators
  as `\\u` escapes, so no string in a document can end the element.

  The files are asked for with `?alternera-api-docs=<name>&v=<version>`
  on the page's own path: the pipeline that matched the page matches them
  too, and the version in the query lets a browser keep them for a year.
  """

  @library_version "5.34.1"
  @asset_param "alternera-api-docs"

  @priv Path.expand("../../../../priv/swagger-ui", __DIR__)
  @bundle_path Path.join(@priv, "swagger-ui-bundle.js")
  @css_path Path.join(@priv, "swagger-ui.css")
  @init_path Path.join(@priv, "init.js")
  @external_resource @bundle_path
  @external_resource @css_path
  @external_resource @init_path

  @bundle File.read!(@bundle_path)
  @css File.read!(@css_path)
  @init File.read!(@init_path)

  @doc "The query parameter that asks for one of the page's files."
  @spec asset_param() :: String.t()
  def asset_param, do: @asset_param

  @doc "The version of the library the page loads."
  @spec library_version() :: String.t()
  def library_version, do: @library_version

  @doc "A file the page loads: `{:ok, content_type, body}`, or `:error` for another name."
  @spec asset(String.t()) :: {:ok, String.t(), binary()} | :error
  def asset("swagger-ui-bundle.js"), do: {:ok, "text/javascript; charset=utf-8", @bundle}
  def asset("swagger-ui.css"), do: {:ok, "text/css; charset=utf-8", @css}
  def asset("init.js"), do: {:ok, "text/javascript; charset=utf-8", @init}
  def asset(_name), do: :error

  @doc """
  The page's Content-Security-Policy: scripts from its own origin only,
  no plugins, no `<base>`, framed by its own origin alone. Requests that
  Try it out sends are not limited: a definition's servers may name
  another host.
  """
  @spec content_security_policy() :: String.t()
  def content_security_policy,
    do:
      "script-src 'self'; object-src 'none'; base-uri 'none'; " <>
        "frame-ancestors 'self'; form-action 'self'"

  @doc """
  The page for `definitions` (each with `name`, `version`, and `json`, its
  document as JSON): `title`, `first` the name of the one to show first
  (nil: the first), `try_it_out` whether requests may be sent. The page
  names its files by query alone (`?alternera-api-docs=…`), a reference
  that keeps the page's own path whatever it is, so the path needs no
  encoding.
  """
  @spec render(%{
          title: String.t(),
          definitions: [map()],
          first: String.t() | nil,
          try_it_out: boolean()
        }) :: String.t()
  def render(%{title: title, definitions: definitions} = page) do
    first = Enum.find_index(definitions, &(&1.name == page.first)) || 0
    href = &("?" <> @asset_param <> "=" <> &1 <> "&amp;v=" <> @library_version)

    """
    <!doctype html>
    <html lang="en">
    <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title>#{escape(title)}</title>
    <link rel="stylesheet" href="#{href.("swagger-ui.css")}">
    <style>
    body { margin: 0; font-family: system-ui, -apple-system, "Segoe UI", sans-serif; background: #fff; }
    .alternera-api-docs-bar { display: flex; flex-wrap: wrap; align-items: center; gap: 12px; padding: 12px 20px; border-bottom: 1px solid #e5e7eb; }
    .alternera-api-docs-bar h1 { margin: 0; font-size: 18px; font-weight: 600; color: #111827; }
    .alternera-api-docs-bar select { font-size: 14px; padding: 4px 8px; border: 1px solid #d1d5db; border-radius: 6px; max-width: 100%; }
    .alternera-api-docs-none { padding: 40px 20px; color: #4b5563; }
    </style>
    </head>
    <body>
    <div class="alternera-api-docs-bar">
    <h1>#{escape(title)}</h1>
    #{picker(definitions, first)}
    </div>
    #{body(definitions)}
    <script type="application/json" id="alternera-api-docs-config">#{config(definitions, first, page.try_it_out)}</script>
    <script src="#{href.("swagger-ui-bundle.js")}"></script>
    <script src="#{href.("init.js")}"></script>
    </body>
    </html>
    """
  end

  defp picker(definitions, first) when length(definitions) > 1 do
    options =
      definitions
      |> Enum.with_index()
      |> Enum.map_join("", fn {definition, index} ->
        selected = if index == first, do: " selected", else: ""
        ~s(<option value="#{index}"#{selected}>#{escape(label(definition))}</option>)
      end)

    ~s(<label for="alternera-api-docs-picker" style="position:absolute;left:-9999px">API</label>) <>
      ~s(<select id="alternera-api-docs-picker">#{options}</select>)
  end

  defp picker(_definitions, _first), do: ""

  defp body([]),
    do: ~s(<p class="alternera-api-docs-none">There are no API definitions to show.</p>)

  defp body(_definitions), do: ~s(<div id="alternera-api-docs-ui"></div>)

  @doc "How the picker names a definition: its name and version, or `(draft)`."
  @spec label(map()) :: String.t()
  def label(%{name: name, version: version}) when is_binary(version), do: "#{name} #{version}"
  def label(%{name: name}), do: "#{name} (draft)"

  # The documents go in as the JSON `init/1` wrote, not decoded again.
  defp config(definitions, first, try_it_out) do
    entries =
      Enum.map_join(definitions, ",", fn definition ->
        ~s({"name":#{json(definition.name)},"label":#{json(label(definition))},"document":#{safe(definition.json)}})
      end)

    ~s({"first":#{first},"try_it_out":#{try_it_out},"definitions":[#{entries}]})
  end

  defp json(value), do: value |> Jason.encode!() |> safe()

  @doc """
  JSON made safe inside an HTML `<script>` element: `<`, `>` and `&`, and
  U+2028 and U+2029, as `\\u` escapes. They can only be inside strings,
  where the escape reads back the same.
  """
  @spec safe(String.t()) :: String.t()
  def safe(json) do
    json
    |> String.replace("<", "\\u003c")
    |> String.replace(">", "\\u003e")
    |> String.replace("&", "\\u0026")
    |> String.replace("\u2028", "\\u2028")
    |> String.replace("\u2029", "\\u2029")
  end

  defp escape(text) do
    text
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
    |> String.replace("'", "&#39;")
  end
end
