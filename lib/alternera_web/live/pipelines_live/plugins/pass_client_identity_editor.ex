defmodule AlterneraWeb.PipelinesLive.Plugins.PassClientIdentityEditor do
  @moduledoc """
  Editor for a Pass client identity step's settings
  (`Alternera.Plugins.PassClientIdentity`), mounted by the pipeline editor
  once per step: **Audience** (required: the token's `aud`, what the
  upstream calls itself), **Lifetime** (seconds, 5..3600, 60 when blank),
  **Header** (`Alternera-Client` when blank; it suggests the common
  request headers the step may write, `PassClientIdentity.reserved_header?/1`
  leaving out the rest) and **Anonymous client**, a
  segmented From Configuration / Fail / Skip. While a Configuration step
  may set a field (`Plugin.Editor.ByMatch`), its empty input says "From
  Configuration", an empty Audience says the Configuration step must set
  it, and the first segment leaves Anonymous client out; Fail is then
  stored so the step's own choice wins.

  Assigns from the pipeline editor: `id`, `prefix` (the step's DOM id,
  which every DOM id and input name here starts with), `node_key`,
  `settings`, `errors`, `setting_errors` (each refusal under the field its
  key names), `read_only` and `notify` (it ignores the others).
  Every text field reports as it is typed (`change`, `_target` naming it)
  and is kept as typed: a lifetime that is not a number, or a header that
  is not a header name, is refused by the plugin on save. Blank
  fields, and Anonymous client on From Configuration, are left out of the
  settings, which go to the pipeline editor with
  the base's `put_settings/2` (it is on the editor base, `use
  Alternera.Plugin.Editor`, which refuses every event while read only and
  logs one it does not take).
  """
  use Alternera.Plugin.Editor

  import Alternera.Plugin.Editor.SuggestInput, only: [suggest_input: 1]

  alias Alternera.Plugin.Editor.ByMatch
  alias Alternera.Plugin.Editor.HeaderSuggestions
  alias Alternera.Plugin.Editor.RowErrors
  alias Alternera.Plugins.PassClientIdentity
  alias AlterneraWeb.PipelinesLive.Editor.StepFields

  @fields %{
    "audience" => "audience",
    "lifetime" => "lifetime_seconds",
    "header" => "header"
  }

  @keys ~w(audience lifetime_seconds header anonymous)

  @anonymous_options [{"fail", "Fail"}, {"skip", "Skip"}]
  # "" is the choice that leaves the key out, for a Configuration step to
  # set (`ByMatch`); offered only while the field is configurable.
  @anonymous_values ["" | Enum.map(@anonymous_options, &elem(&1, 0))]

  @input_class "alternera-input-sm w-full"

  @impl true
  def update(assigns, socket) do
    {:ok,
     socket
     |> update_props(assigns)
     |> assign_new(:configured, fn -> %{} end)
     |> assign_new(:editing_in, fn -> nil end)}
  end

  @impl true
  def handle_event("change", %{"_target" => [name]} = params, socket)
      when is_map_key(params, name) do
    suffix = String.replace_prefix(name, socket.assigns.prefix <> "-", "")

    case Map.fetch(@fields, suffix) do
      {:ok, key} ->
        report(
          socket,
          put(settings(socket.assigns.settings), key, Map.fetch!(params, name))
        )

      :error ->
        Logger.warning("PassClientIdentityEditor ignored a change of #{name}")
        {:noreply, socket}
    end
  end

  def handle_event("set_anonymous", %{"anonymous" => value}, socket)
      when value in @anonymous_values do
    settings = settings(socket.assigns.settings)

    # Without a Configuration choice, Fail is the default and stored as
    # nothing; with one, Fail is stored so the step's own choice wins.
    settings =
      if value == "" or (value == "fail" and not anonymous_by_match?()),
        do: Map.delete(settings, "anonymous"),
        else: Map.put(settings, "anonymous", value)

    report(socket, settings)
  end

  defp report(socket, settings) do
    if settings == settings(socket.assigns.settings),
      do: {:noreply, socket},
      else: {:noreply, put_settings(socket, settings)}
  end

  defp put(settings, key, value) when is_binary(value) do
    trimmed = String.trim(value)

    cond do
      trimmed == "" ->
        Map.delete(settings, key)

      key == "lifetime_seconds" ->
        case Integer.parse(trimmed) do
          {seconds, ""} -> Map.put(settings, key, seconds)
          _ -> Map.put(settings, key, trimmed)
        end

      true ->
        Map.put(settings, key, trimmed)
    end
  end

  defp put(settings, _key, _value), do: settings

  defp settings(settings) when is_map(settings) do
    settings
    |> Map.new(fn {key, value} -> {to_string(key), value} end)
    |> Map.take(@keys)
  end

  defp settings(_settings), do: %{}

  # The common request headers, less those the step refuses.
  defp header_names do
    :request
    |> HeaderSuggestions.names()
    |> Enum.reject(&PassClientIdentity.reserved_header?(&1.value))
    |> Jason.encode!()
  end

  defp text(nil), do: ""
  defp text(value) when is_binary(value), do: value
  defp text(value), do: to_string(value)

  defp anonymous(%{"anonymous" => value}) when value in ["fail", "skip"], do: value
  defp anonymous(_values), do: if(anonymous_by_match?(), do: "", else: "fail")

  defp anonymous_by_match?, do: ByMatch.configurable?(PassClientIdentity, "anonymous")

  defp anonymous_options(by_match) do
    case ByMatch.choice_label(by_match, "anonymous", "fail") do
      nil -> @anonymous_options
      label -> [{"", label} | @anonymous_options]
    end
  end

  @impl true
  def render(assigns) do
    # The From Configuration fields' context (`ByMatch.context/3`).
    assigns =
      assign(
        assigns,
        :by_match,
        ByMatch.context(PassClientIdentity, assigns[:configured], assigns[:settings])
      )

    assigns =
      assign(assigns,
        values: settings(assigns.settings),
        input_class: @input_class,
        header_names: header_names(),
        anonymous_options: anonymous_options(assigns.by_match)
      )

    ~H"""
    <div id={@id} data-step-editor="pass_client_identity" class="group/code">
      <StepFields.section_toggle id={@id} editing={@editing_in}>
        Configuration
      </StepFields.section_toggle>
      <div id={"#{@id}-content"} class="mt-2 space-y-3 group-data-[collapsed]/code:hidden">
        <p class="text-xs text-gray-500 dark:text-gray-300">
          Adds a short-lived token the tenant signs, naming the signed-in client, for the upstream to check against the tenant's key set. A header of the same name the client sent is replaced.
        </p>
        <div>
          <label for={"#{@prefix}-audience"} class={label_class()}>Audience</label>
          <input
            type="text"
            id={"#{@prefix}-audience"}
            name={"#{@prefix}-audience"}
            value={text(@values["audience"])}
            {ByMatch.field(@by_match, "audience", example: "orders-service")}
            required={not ByMatch.configurable?(PassClientIdentity, "audience")}
            maxlength="500"
            autocomplete="off"
            spellcheck="false"
            phx-change="change"
            phx-debounce="300"
            phx-target={@myself}
            class={[@input_class, "font-mono"]}
          />
          <p
            :if={field_error(@setting_errors, "audience")}
            id={"#{@prefix}-audience-error"}
            class="mt-1 text-xs text-red-600 dark:text-red-400"
          >
            {field_error(@setting_errors, "audience")}
          </p>
          <p class={help_class()}>
            What the upstream calls itself: the token's aud, which it checks.
          </p>
          <ByMatch.note
            id={"#{@prefix}-audience-by-match"}
            plugin={PassClientIdentity}
            key="audience"
            value={@values["audience"]}
          />
        </div>
        <div class="grid grid-cols-1 sm:grid-cols-2 gap-3">
          <div>
            <label for={"#{@prefix}-lifetime"} class={label_class()}>Lifetime (seconds)</label>
            <input
              type="number"
              id={"#{@prefix}-lifetime"}
              name={"#{@prefix}-lifetime"}
              value={text(@values["lifetime_seconds"])}
              min="5"
              max="3600"
              {ByMatch.field(@by_match, "lifetime_seconds", default: "60")}
              phx-change="change"
              phx-debounce="300"
              phx-target={@myself}
              class={@input_class}
            />
            <p
              :if={field_error(@setting_errors, "lifetime_seconds")}
              id={"#{@prefix}-lifetime-error"}
              class="mt-1 text-xs text-red-600 dark:text-red-400"
            >
              {field_error(@setting_errors, "lifetime_seconds")}
            </p>
            <p class={help_class()}>5 to 3600; 60 when left empty.</p>
          </div>
          <div>
            <label for={"#{@prefix}-header"} class={label_class()}>Header</label>
            <.suggest_input
              id={"#{@prefix}-header"}
              name={"#{@prefix}-header"}
              value={text(@values["header"])}
              suggestions={@header_names}
              placeholder="Alternera-Client"
              spellcheck="false"
              phx-change="change"
              phx-debounce="300"
              phx-target={@myself}
              class={[@input_class, "font-mono"]}
            />
            <p
              :if={field_error(@setting_errors, "header")}
              id={"#{@prefix}-header-error"}
              class="mt-1 text-xs text-red-600 dark:text-red-400"
            >
              {field_error(@setting_errors, "header")}
            </p>
          </div>
        </div>
        <div>
          <span id={"#{@prefix}-anonymous-label"} class={label_class()}>Anonymous client</span>
          <div
            id={"#{@prefix}-anonymous"}
            class="alternera-segmented mt-1"
            role="radiogroup"
            aria-labelledby={"#{@prefix}-anonymous-label"}
          >
            <button
              :for={{value, label} <- @anonymous_options}
              type="button"
              id={"#{@prefix}-anonymous-#{if value == "", do: "configuration", else: value}"}
              role="radio"
              aria-checked={to_string(anonymous(@values) == value)}
              disabled={@read_only}
              phx-click="set_anonymous"
              phx-value-anonymous={value}
              phx-target={@myself}
              title={
                value == "" &&
                  ByMatch.title(@by_match, "anonymous", default: "fail")
              }
              class="alternera-segment px-3"
            >
              {label}
            </button>
          </div>
          <p id={"#{@prefix}-anonymous-help"} class={help_class()}>
            {anonymous_help(anonymous(@values))}
          </p>
        </div>
      </div>
    </div>
    """
  end

  defp anonymous_help("skip"),
    do: "A request with no signed-in client goes on without the header."

  defp anonymous_help(""),
    do:
      "As a Configuration step for these requests sets it, else Fail: a request with no signed-in client fails the step with unauthenticated (401)."

  defp anonymous_help(_fail),
    do: "A request with no signed-in client fails the step with unauthenticated (401)."

  # A refusal under the field its key names.
  defp field_error(setting_errors, key) do
    case RowErrors.at(setting_errors, [key]) do
      nil -> nil
      error -> RowErrors.field_text(error)
    end
  end

  defp label_class, do: "block text-xs font-medium text-gray-700 dark:text-gray-300"

  defp help_class, do: "mt-1 text-xs text-gray-500 dark:text-gray-300"
end
