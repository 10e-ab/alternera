defmodule ReactiveProxyWeb.PipelinesLive.Plugins.ConfigurationEditor do
  @moduledoc """
  Editor for a Configuration step's settings
  (`ReactiveProxy.Plugins.Configuration`), mounted by the pipeline editor
  once per step: the retry policy, the read timeout, the upstream
  protocol preference, the spool threshold and the large-body recording,
  each optional ("Use Tenant Default" leaves the key
  out). Values and ranges are `Plugins.Configuration.Overrides`'.

  The pipeline editor mounts it only while the plugin's licence feature is
  enabled; a stored Configuration step on an installation without it is
  shown read-only by the pipeline editor instead, never through this form.

  Assigns from the pipeline editor: `id`, `prefix` (the step's DOM id,
  which every DOM id and input name here starts with), `node_key`,
  `settings`, `errors`, `tenant_id`, `read_only` and `notify` (it ignores
  the others the pipeline
  editor passes every step editor). Each field reports its change on its
  own, the timeout and the spool threshold as they are typed (debounced
  300 ms); the new settings go to the pipeline editor with
  `PipelinesLive.Editor.notify_step_settings_changed/2`. A timeout or spool
  threshold that is not a whole number is kept as typed, and the save names
  it at this step.
  """
  use ReactiveProxyWeb, :live_component
  require Logger

  alias ReactiveProxy.Plugins.Configuration.Overrides
  alias ReactiveProxyWeb.PipelinesLive.Editor

  @fields [
    {"retry_policy", "retry-policy"},
    {"timeout_ms", "timeout-ms"},
    {"protocol_preference", "protocol-preference"},
    {"spool_threshold_bytes", "spool-threshold-bytes"},
    {"large_body_recording", "large-body-recording"}
  ]

  # The fields typed as whole numbers. A value that is not one is kept as
  # typed, and the save names it at this step.
  @integer_fields ["timeout_ms", "spool_threshold_bytes"]

  @impl true
  def update(assigns, socket) do
    socket =
      socket
      |> assign(assigns)
      |> assign_new(:errors, fn -> [] end)
      |> assign_new(:read_only, fn -> false end)
      |> assign(:prefix, assigns[:prefix] || socket.assigns[:prefix])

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

  defp put_setting(settings, key, value) when key in @integer_fields do
    case Integer.parse(String.trim(value)) do
      {number, ""} -> Map.put(settings, key, number)
      _ -> Map.put(settings, key, value)
    end
  end

  defp put_setting(settings, key, value), do: Map.put(settings, key, value)

  @impl true
  def render(assigns) do
    {overrides, invalid} = Overrides.parse(assigns.settings || %{})
    {timeout_min, timeout_max} = Overrides.timeout_bounds()
    {spool_min, spool_max} = Overrides.spool_threshold_bounds()

    assigns =
      assign(assigns,
        overrides: overrides,
        invalid: invalid,
        timeout_min: timeout_min,
        timeout_max: timeout_max,
        spool_min: spool_min,
        spool_max: spool_max
      )

    ~H"""
    <div id={@id} data-step-editor="configuration" class="space-y-4">
      <div id={"#{@prefix}-settings"} class="group/code">
        <Editor.section_toggle id={"#{@prefix}-settings"}>Configuration</Editor.section_toggle>
        <div
          id={"#{@prefix}-settings-content"}
          class="mt-2 space-y-3 group-data-[collapsed]/code:hidden"
        >
          <p class="text-xs text-gray-500 dark:text-gray-300">
            Replace the tenant's retry policy, read timeout, upstream protocol preference, spool threshold and large-body recording for requests matching this pipeline.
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
          <div class="grid grid-cols-1 gap-3">
            <div>
              <label
                for={"#{@prefix}-retry-policy"}
                class="block text-xs font-medium text-gray-700 dark:text-gray-300"
              >
                Retry Policy
              </label>
              <select
                id={"#{@prefix}-retry-policy"}
                name={"#{@prefix}-retry-policy"}
                phx-change="change"
                phx-target={@myself}
                class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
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
                class="block text-xs font-medium text-gray-700 dark:text-gray-300"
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
                value={@overrides[:timeout_ms] || as_typed(@settings, "timeout_ms")}
                min={@timeout_min}
                max={@timeout_max}
                placeholder="Leave empty for tenant default"
                class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
              />
            </div>

            <div>
              <label
                for={"#{@prefix}-protocol-preference"}
                class="block text-xs font-medium text-gray-700 dark:text-gray-300"
              >
                Protocol Preference
              </label>
              <select
                id={"#{@prefix}-protocol-preference"}
                name={"#{@prefix}-protocol-preference"}
                phx-change="change"
                phx-target={@myself}
                class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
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

            <div>
              <label
                for={"#{@prefix}-spool-threshold-bytes"}
                class="block text-xs font-medium text-gray-700 dark:text-gray-300"
              >
                Spool threshold (bytes)
              </label>
              <input
                type="number"
                id={"#{@prefix}-spool-threshold-bytes"}
                name={"#{@prefix}-spool-threshold-bytes"}
                phx-change="change"
                phx-debounce="300"
                phx-target={@myself}
                value={
                  @overrides[:spool_threshold_bytes] || as_typed(@settings, "spool_threshold_bytes")
                }
                min={@spool_min}
                max={@spool_max}
                step="1024"
                placeholder="Leave empty for tenant default"
                aria-describedby={"#{@prefix}-spool-threshold-bytes-help"}
                class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
              />
              <p
                id={"#{@prefix}-spool-threshold-bytes-help"}
                class="text-xs text-gray-500 dark:text-gray-300 mt-1"
              >
                Above this size, a body this pipeline holds for its body steps is written to the body storage directory instead of kept in memory. At least 65,536 (64&nbsp;KiB); empty uses the tenant's spool threshold.
              </p>
            </div>

            <div>
              <label
                for={"#{@prefix}-large-body-recording"}
                class="block text-xs font-medium text-gray-700 dark:text-gray-300"
              >
                Large bodies
              </label>
              <select
                id={"#{@prefix}-large-body-recording"}
                name={"#{@prefix}-large-body-recording"}
                phx-change="change"
                phx-target={@myself}
                aria-describedby={"#{@prefix}-large-body-recording-help"}
                class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
              >
                <option value="">Use Tenant Default</option>
                <option
                  value="file"
                  selected={@overrides[:large_body_recording] == :spill_to_file}
                >
                  Record in full to a file
                </option>
                <option value="truncate" selected={@overrides[:large_body_recording] == :truncate}>
                  Record the first part only
                </option>
              </select>
              <p
                id={"#{@prefix}-large-body-recording-help"}
                class="text-xs text-gray-500 dark:text-gray-300 mt-1"
              >
                How the exchanges this pipeline matches record a body over the inline threshold. Empty uses the tenant's large-payload file domains. A body recorded in full can be previewed in this editor.
              </p>
            </div>
          </div>
        </div>
      </div>
    </div>
    """
  end

  # A number the parser refused is shown as typed, so it can be corrected.
  defp as_typed(settings, key) when is_map(settings) do
    case Map.get(settings, key) do
      value when is_binary(value) -> value
      _ -> ""
    end
  end

  defp as_typed(_settings, _key), do: ""
end
