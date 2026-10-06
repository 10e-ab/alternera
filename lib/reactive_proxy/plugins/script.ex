defmodule ReactiveProxy.Plugins.Script do
  @moduledoc """
  Hands the body of the request or of the response to a Lua script as a
  string and sends on the string the script returns: for a change
  Transform's actions cannot express, on a JSON body or any other.

      %{"direction" => "response", "language" => "lua",
        "source" => "local payload = json.decode(body)\\n" <>
          "return json.encode(map(payload.items, function(item) return obj(\\"id\\", item.Id) end))"}

  String in, string out. The script gets two globals: `body`, the body as
  a Lua string, always, and `content_type`, the body's `Content-Type`
  value or nil (the body phase's context, `ReactiveProxy.Plugin`, as an
  earlier body step left it; assigning to it changes nothing). The plugin
  never decodes the body: JSON is the script's own business, with
  `json.decode(body)` and `json.encode(value)` (key order kept). The chunk
  must return a string, sent byte for byte, or nothing (or nil), which
  leaves the body as it was (`{:skip, :no_result}`). Anything else it
  returns (a table, a number, a boolean, `json.null`, a function) is the
  step's failure: the runner logs and records it, and the exchange goes on
  with the body unchanged.

  A second return value sets the message's `Content-Type`:

      return json.encode(rows), "application/json"

  It goes back as `{:ok, body, summary, %{content_type: value}}`, and into
  the summary as `content_type`. The runner checks it is one header value
  (`ReactiveProxy.Plugin.check_content_type/1`) and the forwarder replaces
  the header with it. A second value that is not a string or nil, or one
  with a nil body, is the step's failure.
  The helpers and the JSON ↔ Lua mapping are `Script.Lua`'s; the settings
  are checked by `Script.Settings`.

  XML is the script's business too: `xml.decode(body)` parses it into an
  element tree (`{name, attrs, children}`, with no DTD, no entities and
  nothing fetched), `xml.encode(tree)` writes it back, and `xml.find`,
  `xml.findall`, `xml.text`, `xml.attr`, `xml.element` and `xml.totable`
  (to a JSON-friendly table) work on it; `Script.Xml` parses and writes.

  Every call runs in a process of its own with a heap limit and a 1 s
  wall-clock limit (`Script.Sandbox`), from a state prepared once per
  script and cached (`Script.Cache`). What a limit or an error stops is a
  skip, so the body goes on unchanged and the execution records why:
  `:timeout`, `:memory_limit`, `"error: line N: …"`; each is logged with
  the tenant, the pipeline and the step, never the body.

  Without a second value `Content-Type` stays what it was. The body is the
  decoded one the codec holds within the tenant's
  `body_inspect_max_bytes`; the codec writes a new `Content-Length` for
  it.
  """

  use ReactiveProxy.Plugin,
    id: "script",
    name: "Script",
    description:
      "Runs a Lua script on the body as a string and sends on the string it returns: for a change Transform's actions cannot express, on JSON, XML or any other body.",
    feature: nil

  require Logger

  alias ReactiveProxy.Plugins.Script.Sandbox
  alias ReactiveProxy.Plugins.Script.Settings

  @impl true
  def init(settings), do: Settings.init(settings)

  @impl true
  def requirements(%{source: nil}), do: []
  def requirements(%{direction: :request}), do: [:request_body]
  def requirements(%{direction: :response}), do: [:response_body]

  @impl true
  def request_body(body, opts, context), do: run(body, opts, context)

  @impl true
  def response_body(body, opts, context), do: run(body, opts, context)

  @impl true
  def editor, do: ReactiveProxyWeb.PipelinesLive.Plugins.ScriptEditor

  @impl true
  def describe(settings), do: Settings.describe(settings)

  @impl true
  def settings_schema do
    [
      %{
        key: "direction",
        type: :enum,
        required: true,
        values: Settings.directions(),
        description: "The body the script gets, and so the one phase it runs in."
      },
      %{
        key: "language",
        type: :enum,
        required: false,
        values: Settings.languages(),
        description: "The script's language; `lua` (Lua 5.3) when absent."
      },
      %{
        key: "source",
        type: :string,
        required: false,
        description:
          "The script, at most #{div(Settings.max_source_bytes(), 1024)} KiB; it must compile. The body is the global `body` (a string) and its Content-Type the global `content_type` (or nil). The script returns the new body as a string, or nil to leave it unchanged; any other result fails the step. A second return value, a string, replaces the Content-Type header (`return json.encode(v), \"application/json\"`); without one the header stays. JSON goes through `json.decode(body)` and `json.encode(value)`, XML through `xml.decode(body)` (an element tree of name, attrs and children; a DOCTYPE is refused) and `xml.encode(tree)`, with `xml.find`, `xml.findall`, `xml.text`, `xml.attr`, `xml.element` and `xml.totable`. Each call has a 1 s and a memory limit. Without a source the step does nothing."
      }
    ]
  end

  @doc """
  Runs a prepared step on `body` the way a body phase does. `limits`
  (`Script.Sandbox.run/5`) replaces the sandbox's heap and time limits; a
  body phase passes none, tests pass their own.
  """
  @spec run(binary(), Settings.opts(), map(), keyword()) ::
          ReactiveProxy.Plugin.body_result()
  def run(body, opts, context, limits \\ [])

  def run(_body, %{source: nil}, _context, _limits), do: {:skip, :no_script}

  def run(body, %{source: source, hash: hash}, context, limits) do
    started = System.monotonic_time(:microsecond)
    result = Sandbox.run(source, hash, body, content_type(context), limits)
    elapsed = System.monotonic_time(:microsecond) - started

    case result do
      {:ok, new_body, nil} ->
        {:ok, new_body, %{time_us: elapsed}}

      {:ok, new_body, content_type} ->
        {:ok, new_body, %{time_us: elapsed, content_type: content_type},
         %{content_type: content_type}}

      {:skip, reason} ->
        {:skip, reason}

      :timeout ->
        warn(
          context,
          "ran past its #{Keyword.get(limits, :timeout_ms, Sandbox.timeout_ms())} ms limit and was stopped"
        )

        {:skip, :timeout}

      :memory_limit ->
        warn(context, "went over its memory limit and was stopped")
        {:skip, :memory_limit}

      {:error, {kind, message}} when kind in [:lua, :crash] ->
        warn(context, "failed: #{message}")
        {:skip, "error: #{message}"}

      {:error, {:result, message}} ->
        raise ArgumentError, message
    end
  end

  defp content_type(%{content_type: content_type}) when is_binary(content_type),
    do: content_type

  defp content_type(_context), do: nil

  defp warn(context, what) do
    Logger.warning(
      "Script step #{Map.get(context, :step)} of pipeline #{inspect(Map.get(context, :pipeline_name))} " <>
        "(#{Map.get(context, :pipeline_id)}), tenant #{Map.get(context, :tenant_id)}, " <>
        "#{Map.get(context, :phase)}: the script #{what}"
    )
  end
end
