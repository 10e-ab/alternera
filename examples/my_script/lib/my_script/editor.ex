defmodule MyScript.Editor do
  @moduledoc "My Script's step editor: the script, and the line that is wrong in it."

  use Phoenix.LiveComponent

  import AlterneraProxy.Plugin.Editor, only: [notify_step_settings_changed: 2]

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :problem, problem(assigns.settings["source"] || ""))

    ~H"""
    <div id={@id} data-step-editor="my_script">
      <label for={@prefix <> "-source"} class="block text-sm font-medium">Script</label>
      <textarea
        id={@prefix <> "-source"}
        name={@prefix <> "[source]"}
        rows="8"
        class="alternera-input mt-1 w-full font-mono"
        disabled={assigns[:read_only] == true}
        phx-change="change"
        phx-target={@myself}
        phx-debounce="300"
      >{@settings["source"]}</textarea>
      <p :if={@problem} class="mt-1 text-sm text-red-600 dark:text-red-400">{@problem}</p>
    </div>
    """
  end

  @impl true
  def handle_event("change", params, socket) do
    %{prefix: prefix, settings: settings} = socket.assigns
    source = get_in(params, [prefix, "source"]) || ""
    notify_step_settings_changed(socket.assigns, Map.put(settings, "source", source))
    {:noreply, socket}
  end

  defp problem(source) do
    case :my_script_core.parse(source) do
      {:ok, _ops} -> nil
      {:error, message} -> message
    end
  end
end
