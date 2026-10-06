defmodule ReactiveProxy.Plugins.Script do
  @moduledoc """
  Hands the JSON body of the request or of the response to a Lua script
  and sends on what the script returns: for reshaping a JSON body that
  Transform's actions cannot express.

      %{"direction" => "response", "language" => "lua",
        "source" => "return map(payload.items, function(item) return obj(\\"id\\", item.Id) end)"}

  The body, decoded, is the global `payload`; the chunk's return value,
  encoded as JSON, is the new body. A script that returns nothing (or nil)
  leaves the body as it was (`{:skip, :no_result}`). The JSON ↔ Lua
  mapping and the helpers are `Script.Lua`'s; the settings are checked by
  `Script.Settings`.

  Every call runs in a process of its own with a heap limit and a 1 s
  wall-clock limit (`Script.Sandbox`), from a state prepared once per
  script and cached (`Script.Cache`). What a limit or an error stops is a
  skip, so the body goes on unchanged and the execution records why:
  `:timeout`, `:memory_limit`, `"error: line N: …"`; each is logged with
  the tenant, the pipeline and the step, never the body. A result that
  cannot be written as JSON (a function, say) is the step's failure.

  JSON only, and the output has the input's format: a body phase cannot
  change `Content-Type`. The body is the decoded one the codec holds within
  the tenant's `body_inspect_max_bytes`.
  """

  use ReactiveProxy.Plugin,
    id: "script",
    name: "Script",
    description:
      "Runs a Lua script on a JSON body and sends on what it returns: for reshaping a body Transform's actions cannot express.",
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
          "The script, at most #{div(Settings.max_source_bytes(), 1024)} KiB; it must compile. The decoded body is the global `payload`, the returned value the new body. Each call has a 1 s and a memory limit. Without a source the step does nothing."
      }
    ]
  end

  @doc """
  Runs a prepared step on `body` the way a body phase does. `limits`
  (`Script.Sandbox.run/4`) replaces the sandbox's heap and time limits; a
  body phase passes none, tests pass their own.
  """
  @spec run(binary(), Settings.opts(), map(), keyword()) ::
          ReactiveProxy.Plugin.body_result()
  def run(body, opts, context, limits \\ [])

  def run(_body, %{source: nil}, _context, _limits), do: {:skip, :no_script}

  def run(body, %{source: source, hash: hash}, context, limits) do
    started = System.monotonic_time(:microsecond)
    result = Sandbox.run(source, hash, body, limits)
    elapsed = System.monotonic_time(:microsecond) - started

    case result do
      {:ok, new_body} ->
        {:ok, new_body, %{time_us: elapsed}}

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
        raise ArgumentError, "the script's result cannot be written as JSON: #{message}"
    end
  end

  defp warn(context, what) do
    Logger.warning(
      "Script step #{Map.get(context, :step)} of pipeline #{inspect(Map.get(context, :pipeline_name))} " <>
        "(#{Map.get(context, :pipeline_id)}), tenant #{Map.get(context, :tenant_id)}, " <>
        "#{Map.get(context, :phase)}: the script #{what}"
    )
  end
end
