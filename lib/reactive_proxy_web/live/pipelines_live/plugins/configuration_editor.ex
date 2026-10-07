defmodule ReactiveProxyWeb.PipelinesLive.Plugins.ConfigurationEditor do
  @moduledoc """
  Editor for a Configuration step's settings
  (`ReactiveProxy.Plugins.Configuration`), mounted by the pipeline editor
  once per step: the retry policy, the read timeout and the upstream
  protocol preference, each optional ("Use Tenant Default" leaves the key
  out). Values and ranges are `Plugins.Configuration.Overrides`'.

  The pipeline editor mounts it only while the plugin's licence feature is
  enabled; a stored Configuration step on an installation without it is
  shown read-only by the pipeline editor instead, never through this form.

  Assigns from the pipeline editor: `id`, `index` (every DOM id and input
  name here starts with `pipeline-step-<index>`), `settings`, `errors`,
  `tenant_id`, `read_only` and `notify` (it ignores the others the pipeline
  editor passes every step editor). Each field reports its change on its
  own, the timeout as it is typed (debounced 300 ms); the new settings go to the pipeline editor with
  `PipelinesLive.Editor.notify_step_settings_changed/2`. A timeout that is
  not a whole number is kept as typed, and the save names it at this step.
  """
  use ReactiveProxyWeb, :live_component
  require Logger

  alias ReactiveProxy.Plugins.Configuration.Overrides
  alias ReactiveProxyWeb.PipelinesLive.Editor

  @fields [
    {"retry_policy", "retry-policy"},
    {"timeout_ms", "timeout-ms"},
    {"protocol_preference", "protocol-preference"}
  ]

  @impl true
  def update(assigns, socket) do
    socket =
      socket
      |> assign(assigns)
      |> assign_new(:errors, fn -> [] end)
      |> assign_new(:read_only, fn -> false end)
      |> assign(:prefix, "pipeline-step-#{assigns[:index] || socket.assigns[:index]}")

    {:ok, socket}
  end

  @impl true
  def handle_event(event, params, %{assigns: %{read_only: true}} = socket) do
    Logger.warning(
      "ConfigurationEditor #{event} refused: the pipeline editor is read-only (#{inspect(params)})"
    )

    {:noreply, socket}
  end

  # A field's change. The params carry whichever of this step's fields the
  # form sent; a field not among them keeps its value.
  def handle_event("change", params, socket) do
    prefix = socket.assigns.prefix

    settings =
      Enum.reduce(@fields, socket.assigns.settings || %{}, fn {key, suffix}, acc ->
        case Map.fetch(params, "#{prefix}-#{suffix}") do
          {:ok, value} -> put_setting(acc, key, value)
          :error -> acc
        end
      end)

    if settings == socket.assigns.settings do
      {:noreply, socket}
    else
      Editor.notify_step_settings_changed(socket.assigns, settings)
      {:noreply, assign(socket, :settings, settings)}
    end
  end

  def handle_event(event, params, socket) do
    Logger.warning("ConfigurationEditor ignored #{event}: #{inspect(params)}")
    {:noreply, socket}
  end

  defp put_setting(settings, key, value) when value in ["", nil], do: Map.delete(settings, key)

  defp put_setting(settings, "timeout_ms", value) do
    case Integer.parse(String.trim(value)) do
      {ms, ""} -> Map.put(settings, "timeout_ms", ms)
      _ -> Map.put(settings, "timeout_ms", value)
    end
  end

  defp put_setting(settings, key, value), do: Map.put(settings, key, value)

  @impl true
  def render(assigns) do
    {overrides, invalid} = Overrides.parse(assigns.settings || %{})
    {timeout_min, timeout_max} = Overrides.timeout_bounds()

    assigns =
      assign(assigns,
        overrides: overrides,
        invalid: invalid,
        timeout_min: timeout_min,
        timeout_max: timeout_max
      )

    ~H"""
    <div id={@id} data-step-editor="configuration" class="space-y-4">
      <div id={"#{@prefix}-settings"} class="group/code">
        <Editor.section_toggle id={"#{@prefix}-settings"}>Configuration</Editor.section_toggle>
        <div
          id={"#{@prefix}-settings-content"}
          class="mt-2 space-y-4 group-data-[collapsed]/code:hidden"
        >
          <p class="text-xs text-gray-500 dark:text-gray-300">
            Replace the tenant's retry policy, read timeout and upstream protocol preference for requests matching this pipeline.
          </p>
          <p
            :if={@invalid != []}
            id={"#{@prefix}-invalid"}
            class="text-xs text-red-600 dark:text-red-400"
          >
            Stored values that cannot be read and are ignored: {Enum.map_join(
              @invalid,
              ", ",
              &Overrides.describe_invalid/1
            )}. Pick a value to replace them.
          </p>
          <div class="grid grid-cols-1 gap-4">
            <div>
              <label
                for={"#{@prefix}-retry-policy"}
                class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
              >
                Retry Policy
              </label>
              <select
                id={"#{@prefix}-retry-policy"}
                name={"#{@prefix}-retry-policy"}
                phx-change="change"
                phx-target={@myself}
                class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
              >
                <option value="">Use Tenant Default</option>
                <option value="disabled" selected={@overrides[:retry_policy] == :disabled}>
                  Disabled - No retry
                </option>
                <option value="safe" selected={@overrides[:retry_policy] == :safe}>
                  Safe - GET/HEAD/OPTIONS/TRACE only
                </option>
                <option value="idempotent" selected={@overrides[:retry_policy] == :idempotent}>
                  Idempotent - Safe methods plus PUT/DELETE
                </option>
                <option value="all_methods" selected={@overrides[:retry_policy] == :all_methods}>
                  All Methods - Including POST/PATCH (bodyless requests only)
                </option>
              </select>
            </div>

            <div>
              <label
                for={"#{@prefix}-timeout-ms"}
                class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
              >
                Timeout (milliseconds)
              </label>
              <input
                type="number"
                id={"#{@prefix}-timeout-ms"}
                name={"#{@prefix}-timeout-ms"}
                phx-change="change"
                phx-debounce="300"
                phx-target={@myself}
                value={@overrides[:timeout_ms] || timeout_as_typed(@settings)}
                min={@timeout_min}
                max={@timeout_max}
                placeholder="Leave empty for tenant default"
                class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
              />
            </div>

            <div>
              <label
                for={"#{@prefix}-protocol-preference"}
                class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
              >
                Protocol Preference
              </label>
              <select
                id={"#{@prefix}-protocol-preference"}
                name={"#{@prefix}-protocol-preference"}
                phx-change="change"
                phx-target={@myself}
                class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
              >
                <option value="">Use Tenant Default</option>
                <option value="http1" selected={@overrides[:protocol_preference] == :http1}>
                  HTTP/1.1
                </option>
                <option value="http2" selected={@overrides[:protocol_preference] == :http2}>
                  HTTP/2
                </option>
              </select>
            </div>
          </div>
        </div>
      </div>

      <Editor.step_errors index={@index} errors={@errors} />
    </div>
    """
  end

  # A timeout the parser refused is shown as typed, so it can be corrected.
  defp timeout_as_typed(settings) when is_map(settings) do
    case Map.get(settings, "timeout_ms") do
      value when is_binary(value) -> value
      _ -> ""
    end
  end

  defp timeout_as_typed(_settings), do: ""
end
