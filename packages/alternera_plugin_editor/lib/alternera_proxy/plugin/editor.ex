defmodule AlterneraProxy.Plugin.Editor do
  @moduledoc """
  What a plugin's step editor builds on: the props the pipeline editor gives
  it, the way back to the pipeline editor (`notify_step_settings_changed/2`)
  and `icon/1`.

  A step editor is a LiveComponent the pipeline editor mounts once per step,
  inside its own form. A plugin writes one like this, and its `editor/0`
  returns the module:

      defmodule MyPlugin.Editor do
        use Phoenix.LiveComponent
        import AlterneraProxy.Plugin.Editor

        @impl true
        def render(assigns) do
          ~H\"\"\"
          <div id={@id}>
            <button type="button" id={@prefix <> "-add"} phx-click="add" phx-target={@myself}>
              <.icon name="hero-plus" class="h-3 w-3" /> Add
            </button>
          </div>
          \"\"\"
        end

        @impl true
        def handle_event("add", _params, socket) do
          notify_step_settings_changed(socket.assigns, %{"added" => true})
          {:noreply, socket}
        end
      end

  ## Props

  Every step editor gets all of these on every update, whichever plugin it
  edits (`props/0` lists them). An editor reads what it needs and ignores the
  rest. Several exist for one or two editors, named below.

  The step:

    * `id`: the LiveComponent's id, `pipeline-step-editor-<node_key>`, with a
      prefix where the pipeline is drawn more than once on a page. Put it on
      the root element.
    * `prefix`: the step card's DOM id. Start every DOM id and input name in
      the editor with it, so that two steps never collide.
    * `node_key`: the step's key in the editor's tree. It is not the step id
      shown on the card, and it is what `notify_step_settings_changed/2` names
      the step by.
    * `plugin`: the plugin id, a string. It tells apart plugins that share an
      editor (Rewrite and Transform, Call and For each).
    * `section`: the section the step sits in, `"before"`, `"implementation"`,
      `"after"` or `"on_error"`. No editor reads it today: a directional
      plugin's side arrives in `settings` instead.
    * `settings`: the step's settings, a map, never nil. See "Settings".
    * `errors`: the messages the last save was refused with for this step, a
      list of strings, `[]` without any. The messages about its Id and
      Description, which the card shows, are left out.
    * `read_only`: a boolean. When true the pipeline editor ignores what an
      editor reports, so an editor refuses its events and logs them.
    * `starter`: the source last generated for the step, or nil. The Script
      editor asks before replacing a source unless it equals this one.
    * `input_as_recorded?`: whether the step's body is the one the exchange
      recorded: no enabled body step comes before it on its side. Only then
      do `json_paths` describe the step's input.
    * `steps_before`: the earlier steps whose outputs this step may read, in
      flow order, as `%{id, outputs}`: the step's id and its plugin's outputs
      as `%{name, label, keyed?, kind}`. A step without an id or without
      outputs is left out.
    * `editing_in`: who else is in this step's settings, as `%{node, clients}`:
      the step's id in the editing session, nil before it has one, and the
      other clients, `[]` without any. The proxy's Configuration toggle draws
      them on its line.

  The preview exchange, the exchange the pipeline editor previews against:

    * `exchange_id`: its id, or nil without one. The Call editor passes it on
      in its link to the called pipeline.
    * `step_input?`: whether there is one, that is `exchange_id` is not nil.
      The Script editor offers "Generate from step input" only then.
    * `json_paths`: the JSON paths of its bodies, as `%{request: [path],
      response: [path]}`, both empty without an exchange, for suggestions.
      Paths, never values.
    * `name_hints`: names to suggest, a map from `:request_headers`,
      `:response_headers` and `:query` to `[{name, masked_value}]`, and from
      `:path` (the parameters of the pipeline's path template) and `:context`
      (its declared context names) to `[{name, nil}]`.
    * `played_header_names`: the response header names of this step's own
      played call or saved output, a list of strings, `[]` without one. The
      Request editor suggests them for a To row. Names, never values.

  The pipeline and the tenant:

    * `tenant_id`: the tenant's id.
    * `pipeline_id`: this pipeline's id, nil for a pipeline not saved yet.
    * `pipelines`: the tenant's other pipelines, `[]` until the page's socket
      connects, as `%{id, name, private?, inputs, parameters}`:
      `inputs` the names each reads, `parameters` its declaration. The Call
      editor's targets.
    * `calls_back`: a `MapSet` of the ids of those that call this pipeline
      back, directly or through others. A Call step naming one closes a cycle.
    * `granted_proxy_users`: the tenant's active proxy users granted to
      pipelines, records with at least `id` and `display_name`, read once when
      the pipeline editor mounts. The Request editor's picker.
    * `cache_ids`: the ids of the pipeline's caches, as they are or will be on
      save, a list of strings. The Store editor's Invalidate picker.

  The way back:

    * `notify`: the pipeline editor's `@myself`, for `send_update/2`.

  ## Settings

  `settings` has string keys, as stored: a stored step goes through a
  normalisation that turns its settings' keys to strings at every level. It is
  `%{}` for a step with none. A directional plugin's settings carry a
  `"direction"` no stored step has: `"request"`, `"answer"` or `"response"`, by
  the section the step sits in. An editor sends it back like any other key,
  and the pipeline editor drops it again.
  """

  use Phoenix.Component

  import Phoenix.LiveView, only: [send_update: 2]

  @props ~w(id prefix node_key plugin section settings errors tenant_id read_only
            json_paths name_hints played_header_names step_input? input_as_recorded?
            starter pipelines pipeline_id calls_back exchange_id granted_proxy_users
            editing_in steps_before cache_ids notify)a

  @doc "The assigns every step editor gets, in the order the pipeline editor passes them."
  @spec props() :: [atom()]
  def props, do: @props

  @doc """
  Reports a step's new settings to the pipeline editor. `assigns` are the step
  editor's own: `notify` names the pipeline editor and `node_key` the step.
  Send string keys, as the settings are stored.
  """
  @spec notify_step_settings_changed(map(), map()) :: :ok
  def notify_step_settings_changed(%{notify: notify, node_key: key}, settings)
      when is_map(settings) do
    send_update(notify, %{step_settings_changed: {key, settings}})
    :ok
  end

  @doc """
  Renders a [Heroicon](https://heroicons.com), the `hero-*` class on a span.

      <.icon name="hero-x-mark-solid" />
      <.icon name="hero-arrow-path" class="ml-1 w-3 h-3 animate-spin" />
  """
  @doc type: :component
  attr :name, :string, required: true
  attr :class, :any, default: nil
  attr :rest, :global, doc: "further attributes for the span"

  def icon(%{name: "hero-" <> _} = assigns) do
    ~H"""
    <span class={[@name, @class]} {@rest} />
    """
  end
end
