defmodule ReactiveProxyWeb.PipelinesLive.Editor do
  @moduledoc """
  The pipeline editor: the match fields (name, description, host pattern,
  priority, enabled, continue, labels, conditions) and the ordered list of
  steps.

  Steps are added from `ReactiveProxy.Plugins.available/0` (the Add step
  picker), moved up or down, and removed. Each step whose plugin is
  installed and licensed mounts that plugin's editor (`plugin.editor/0`), a
  LiveComponent given `id`, `index`, `plugin` (the step's plugin id),
  `settings`, `errors`, `tenant_id`, `read_only`, `json_paths`, `name_hints`,
  `step_input?`, `starter` and `notify` (this editor's `@myself`).
  `json_paths` is `%{request: [...], response: [...]}`, the JSON paths of
  the source exchange's bodies (`Pipelines.JsonPaths`), empty without one,
  for a step editor to offer as completions; `name_hints` are its header and
  query parameter names with their values masked for the viewer
  (`PipelinesLive.NameHints`), likewise empty without one; `step_input?`
  says there is an exchange to build a step's input from, and `starter` is
  the Script source this editor last generated for the step (nil
  otherwise).

  A Script step's starter (`Plugins.Script.Starter`, key names only, never
  values) is built on demand from the step's input: its side's body of the
  preview exchange as the enabled steps before it leave it
  (`Pipelines.Preview.step_input/4`, the preview's own body phase). A
  Script step added from the picker gets it at once (its input is the body
  after every current step), and so does one whose editor asks with
  `request_step_input/1` ("Generate from step input"). A JSON body gets a
  script that rebuilds it, any other body `return req.body` (`res.body` on
  the response); when there is no
  body to build from (none recorded, empty, over the cap, or body
  transformations off) the step editor gets a note back instead. A
  direction change while the source is still the starter generated for
  the step swaps it for the starter of the other side (or `return res.body`).
  A step editor reports
  a change with `notify_step_settings_changed/2`, which hands this editor
  `{:step_settings_changed, index, settings}` through `send_update/2`: one
  message, so it is handled before any event the page sends after it.
  A step's header names its position, its step id (typed, or the one save
  gives it) and its plugin, and, when its settings carry a `direction`
  (Rewrite, Transform), that side as a badge. Under it, collapsed behind an
  "Id & description" toggle (`step_meta/1`: client-side, shown on its own
  while a field has an error or focus), the step's Id field, its step id
  (`Pipelines.Step`): a step added from
  the picker gets its default step id (`<plugin>-<n>`) at once; a stored
  step shows its stored one. A cleared field shows as placeholder the step
  id save will give the step (`Step.assign_ids/2`, the rule the resource
  applies), and a step id that is not a slug or that another step has is
  flagged under the field as it is typed. Under the Id, the step's
  optional Description, checked as it is typed too. Each change
  (`set_step_id`, `set_step_description`) keeps the typed value on the
  step; the preview shows each step's description under it.

  A step with an error, from the live check of its fields or from the
  last save, is marked as a whole: a red border and tint
  (`data-error`), and the save's message for its settings in a red box
  under its header (`step_errors/1`), so it can be found in a long list.

  A chevron before each step's title (`toggle_step_collapsed`,
  `pipeline-step-N-collapse`) collapses the card to its header and, when it
  has one, its description. The flag lives on the step (`:collapsed`), so
  it moves with it, and save never stores it; the body is hidden, not
  dropped, so the step editor keeps its state. A step with an error shows
  its body whatever the flag says.

  Each step's header has an Enabled switch (`toggle_step_enabled`,
  `pipeline-step-N-enabled`). A disabled step (`"enabled" => false` on
  save, `Pipelines.Step`) keeps its card, muted and badged "Disabled", and
  its fields stay editable: save still checks its settings, so enabling it
  later holds no surprise. It does not run, in the preview or on traffic.
  A stored step whose plugin is not licensed or not installed can be
  switched as well; save counts that as unchanged.

  A stored step whose plugin is not licensed is shown read-only with a note
  and can be removed, never edited; one whose plugin is not installed
  likewise. Save writes `steps`; a refusal the resource names by position
  (`Pipelines.Changes.ValidateSteps`, "step N: …") is shown at that step.

  The Linked Exchange box sets the pipeline's `source_exchange_id`, as the
  Mock/Spy editor's box sets a test's: a pasted id (Update) that names an
  exchange the user can read in the tenant, the pipeline's last match (Link
  to last match), or none (Clear). Enter in the id box links it as Update
  does: the input belongs to a form of its own, so Enter does not submit
  (save) the pipeline form. It changes the editor's state at once
  and is written on save (`Pipelines.Changes.ValidateSourceExchange` checks
  it again there, and `Changes.SnapshotLinkedExchange` copies the exchange
  into `linked_exchange_snapshot`).

  The preview (`PreviewPanel`) sits beside the form and runs against the
  linked exchange or the pipeline's last match (`PipelinesLive.LastMatch`),
  whichever the selector above it names (`preview` in the URL, given as the
  `preview_choice` assign: "source" or "last"); without a choice, or with one
  that is not available, the linked exchange when there is one, else the
  last match. The last match is read once, when the editor connects, and
  kept until Refresh with "Last match" selected, so the preview does not
  move while the pipeline is edited. A pipeline with neither has no
  preview; a new pipeline has no last match. The preview runs when the
  editor opens and again after every change to the fields, the conditions
  or the steps; the exchange is read on the first run and kept, and Refresh
  reads it again. Once the saved linked exchange is no longer stored, the
  preview runs against the pipeline's copy of it (`linked_exchange_snapshot`,
  `Testing.ExchangeSnapshot.as_exchange/2`), and the selector and panel say
  so. The exchange it runs against also gives the step editors
  their `json_paths` and `name_hints`, a new Rewrite or Transform step its
  default side, and Script steps their starter. A choice in the selector
  is sent to the page as `{:pipeline_editor_preview, choice}`.

  Under the header, a saved pipeline shows its linked exchange and its last
  match in the last hour (`PipelinesLive.ActivityLinks`).

  Save builds the update from the pipeline as the page handed it in
  (`given_pipeline`), not from `@pipeline`: label and condition edits are
  made on `@pipeline` in place, and a changeset whose data already holds
  the new values sees no change to write.
  """
  use ReactiveProxyWeb, :live_component
  require Ash.Query
  require Logger

  alias ReactiveProxy.Partition.UUIDv7
  alias ReactiveProxy.Pipelines
  alias ReactiveProxy.Pipelines.JsonPaths
  alias ReactiveProxy.Plugins
  alias ReactiveProxy.Plugins.Script.Starter
  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.Settings
  alias ReactiveProxy.Testing.ExchangeSnapshot
  alias ReactiveProxyWeb.Components.ProxyUserCondition
  alias ReactiveProxyWeb.Components.ReactiveDetailsView
  alias ReactiveProxyWeb.PipelinesLive.LastMatch
  alias ReactiveProxyWeb.PipelinesLive.NameHints
  alias ReactiveProxyWeb.PipelinesLive.Plugins.LocationPicker
  alias ReactiveProxyWeb.PipelinesLive.PreviewPanel
  alias ReactiveProxyWeb.PipelineWriteAccess

  # What a read-only editor still answers: the history panel and the
  # preview are reads (the preview sends and writes nothing).
  @read_only_events ~w(toggle_history run_preview set_preview_source)

  @no_json_paths %{request: [], response: []}

  @doc """
  Called by a step editor (a plugin's LiveComponent) with the step's new
  settings. `assigns` are the step editor's own: `notify` names this editor
  and `index` the step.
  """
  @spec notify_step_settings_changed(map(), map()) :: :ok
  def notify_step_settings_changed(%{notify: notify, index: index}, settings)
      when is_map(settings) do
    send_update(notify, %{step_settings_changed: {index, settings}})
    :ok
  end

  @doc """
  Called by a Script step editor for the starter of its step's input
  ("Generate from step input"). This editor puts it in the step's source,
  or, when there is no input body to build from, sends the step editor
  (`myself`) a `generate_note` saying why.
  """
  @spec request_step_input(map()) :: :ok
  def request_step_input(%{notify: notify, index: index, myself: myself}) do
    send_update(notify, %{step_input_requested: {index, myself}})
    :ok
  end

  # Convert list to map for UI editing
  defp list_to_map_for_ui(nil), do: %{}
  defp list_to_map_for_ui([]), do: %{}

  defp list_to_map_for_ui(list) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.into(%{}, fn {item, idx} -> {"item_#{idx}", item} end)
  end

  defp list_to_map_for_ui(map) when is_map(map), do: map

  # A step editor's change (`notify_step_settings_changed/2`). An index the
  # list no longer has (the step was removed in between) changes nothing.
  @impl true
  def update(%{step_settings_changed: {index, settings}}, socket) do
    steps = socket.assigns.steps

    cond do
      socket.assigns.read_only ->
        Logger.warning("PipelinesLive.Editor ignored a step change: the editor is read-only")
        {:ok, socket}

      index in 0..(length(steps) - 1)//1 ->
        {settings, generated} = swap_starter(socket, index, Enum.at(steps, index), settings)

        steps =
          List.update_at(steps, index, fn step ->
            step |> Map.put(:settings, settings) |> Map.put(:generated, generated)
          end)

        {:ok, socket |> assign(:steps, steps) |> assign(:step_errors, %{}) |> refresh_preview()}

      true ->
        Logger.warning("PipelinesLive.Editor ignored a change to step #{index}: no such step")
        {:ok, socket}
    end
  end

  # A Script step editor's "Generate from step input"
  # (`request_step_input/1`).
  def update(%{step_input_requested: {index, step_editor}}, socket) do
    steps = socket.assigns.steps
    step = if socket.assigns.read_only, do: :read_only, else: index >= 0 && Enum.at(steps, index)

    case step do
      :read_only ->
        Logger.warning("PipelinesLive.Editor ignored a starter request: the editor is read-only")
        {:ok, socket}

      %{plugin: "script", settings: settings} ->
        direction = Map.get(settings, "direction", "request")

        case step_input_starter(socket, index, direction) do
          {:ok, source} ->
            send_update(step_editor, %{generate_note: nil})

            steps =
              List.update_at(steps, index, fn step ->
                step
                |> Map.put(:settings, Map.put(settings, "source", source))
                |> Map.put(:generated, source)
              end)

            {:ok,
             socket |> assign(:steps, steps) |> assign(:step_errors, %{}) |> refresh_preview()}

          {:none, why} ->
            Logger.info("PipelinesLive.Editor: no Script starter for step #{index + 1}: #{why}")
            send_update(step_editor, %{generate_note: "No body before this step: #{why}."})
            {:ok, socket}
        end

      _other ->
        Logger.warning(
          "PipelinesLive.Editor ignored a starter request for step #{index}: no Script step there"
        )

        {:ok, socket}
    end
  end

  # The page rendered the editor again with the pipeline it opened on (a
  # patch that changed `preview_choice`): the unsaved edits stay, only the other
  # assigns and the preview's exchange follow.
  def update(%{pipeline: given} = assigns, %{assigns: %{given_pipeline: given}} = socket) do
    {:ok,
     socket
     |> assign(Map.delete(assigns, :pipeline))
     |> assign_preview_target()
     |> refresh_preview()}
  end

  def update(%{pipeline: given} = assigns, socket) do
    pipeline = given

    pipeline = %{
      pipeline
      | conditions: list_to_map_for_ui(pipeline.conditions),
        labels: pipeline.labels || %{}
    }

    changeset = build_changeset(pipeline)
    socket_tenant_id = assigns[:tenant_id] || socket.assigns[:tenant_id]

    socket =
      socket
      |> assign(assigns)
      |> assign_new(:read_only, fn -> false end)
      |> assign(:pipeline, pipeline)
      |> assign(:steps, editor_steps(pipeline.steps))
      |> assign(:step_errors, %{})
      |> assign(:form, to_form(changeset))
      |> assign(:form_params, %{})
      |> assign(:form_error, nil)
      |> assign(:condition_types, condition_types())
      |> assign_new(:proxy_user_options, fn ->
        ProxyUserCondition.options(assigns[:tenant_id], assigns[:current_user])
      end)
      |> assign_new(:show_history, fn -> false end)
      |> assign(:given_pipeline, given)
      |> assign(:linked_exchange_id, Map.get(pipeline, :source_exchange_id))
      |> assign(:exchange_id_input, "")
      |> assign_new(:preview_choice, fn -> nil end)
      |> assign_last_match()
      |> assign_preview_target()
      |> assign(:new_label_key, "")
      |> assign(:new_label_value, "")
      # Read on every update: the note under the conditions follows the
      # tenant setting, and both reads are settings-cache lookups.
      |> assign(:body_matching_enabled, Settings.body_matching_enabled?(socket_tenant_id))
      |> assign(:body_match_max_bytes, Settings.get_body_match_max_bytes(socket_tenant_id))
      |> refresh_preview()

    {:ok, socket}
  end

  # The pipeline's last match, read once when the editor connects (a saved
  # pipeline only) and kept until Refresh re-reads it.
  defp assign_last_match(socket) do
    pipeline_id = socket.assigns.pipeline.id

    cond do
      Map.has_key?(socket.assigns, :last_match) -> socket
      is_nil(pipeline_id) or not connected?(socket) -> assign(socket, :last_match, nil)
      true -> assign(socket, :last_match, fetch_last_match(socket))
    end
  end

  defp fetch_last_match(socket) do
    %{pipeline: pipeline, current_user: user, tenant_id: tenant_id} = socket.assigns
    LastMatch.fetch(pipeline.id, user, tenant_id)
  end

  # What the preview selector offers, in order: the linked exchange, then
  # the last match when it ran on a recorded exchange. Each with its time,
  # the linked exchange's from its UUIDv7 id.
  defp preview_options(assigns) do
    linked =
      case assigns.linked_exchange_id do
        nil -> []
        id -> [%{kind: :source, exchange_id: id, at: exchange_time(id)}]
      end

    last =
      case assigns.last_match do
        {:ok, %{exchange_id: id, at: at}} when is_binary(id) ->
          [%{kind: :last, exchange_id: id, at: at}]

        _ ->
          []
      end

    linked ++ last
  end

  defp exchange_time(exchange_id) do
    case UUIDv7.to_datetime(exchange_id) do
      {:ok, at} ->
        at

      {:error, reason} ->
        Logger.warning(
          "Pipeline preview: no time in exchange id #{exchange_id}: #{inspect(reason)}"
        )

        nil
    end
  end

  # The option the preview runs against: the one `preview_choice` names when it is
  # offered, else the first offered (the linked exchange before the last
  # match), else none.
  defp chosen_option(options, requested) do
    kind =
      case requested do
        "source" -> :source
        "last" -> :last
        _ -> nil
      end

    Enum.find(options, &(&1.kind == kind)) || List.first(options)
  end

  # Settles which exchange the preview runs against. The exchange is read
  # once per editor session (`:preview_exchange`, nil until the first run
  # reads it) and kept; it is read again only for another exchange or on
  # Refresh.
  defp assign_preview_target(socket) do
    options = preview_options(socket.assigns)
    chosen = chosen_option(options, socket.assigns.preview_choice)
    exchange_id = chosen && chosen.exchange_id

    socket =
      socket
      |> assign(:preview_options, options)
      |> assign(:preview_kind, chosen && chosen.kind)

    if Map.has_key?(socket.assigns, :preview_exchange_id) and
         socket.assigns.preview_exchange_id == exchange_id do
      socket
    else
      reset_preview_exchange(socket, exchange_id)
    end
  end

  defp reset_preview_exchange(socket, exchange_id) do
    socket
    |> assign(:preview_exchange_id, exchange_id)
    |> assign(:preview_exchange, nil)
    |> assign(:preview_copy_at, nil)
    |> assign(:preview, nil)
    |> assign(:json_paths, @no_json_paths)
    |> assign(:name_hints, NameHints.none())
  end

  # The JSON paths of the exchange's two bodies, offered as completions by
  # the step editors. Only a body stored inline as text is read; the paths
  # are key names and array positions, never values.
  defp json_paths({:ok, exchange}) do
    %{
      request: JsonPaths.paths(Map.get(exchange, :request_text_body)),
      response: JsonPaths.paths(Map.get(exchange, :response_text_body))
    }
  end

  defp json_paths(_state), do: @no_json_paths

  # The Script starter for the step at `index` on `direction`: the shape of
  # that side's body as the enabled steps before it leave it, run on the
  # preview exchange with the preview's own body phase
  # (`Pipelines.Preview.step_input/4`), or `return req.body` / `return
  # res.body` when that body is not JSON. Key names only, never values: the body itself goes nowhere
  # else. `{:ok, source}` or `{:none, why}`.
  defp step_input_starter(socket, index, direction) do
    side = if direction == "response", do: :response, else: :request

    case socket.assigns.preview_exchange do
      {:ok, exchange} ->
        pipeline = preview_pipeline(socket)
        pipeline = %{pipeline | steps: Enum.take(pipeline.steps, index)}

        with {:ok, body, _content_type} <- Pipelines.Preview.step_input(pipeline, exchange, side),
             {:ok, source} <- Starter.from_body(body, side) do
          {:ok, source}
        else
          {:error, reason} -> {:none, reason}
          :error -> {:none, "the #{side} body is empty"}
        end

      _no_exchange ->
        {:none, "no exchange to preview against"}
    end
  end

  # A Script step's settings with the starter of its input in the source,
  # and the starter (nil when there is none: the source stays).
  defp with_starter(socket, "script", %{"direction" => direction} = settings, index) do
    case step_input_starter(socket, index, direction) do
      {:ok, source} ->
        {Map.put(settings, "source", source), source}

      {:none, why} ->
        Logger.info("PipelinesLive.Editor: no Script starter for step #{index + 1}: #{why}")
        {settings, nil}
    end
  end

  defp with_starter(_socket, _plugin, settings, _index), do: {settings, nil}

  # A Script step whose direction changed while its source is still the
  # starter generated for it gets the starter of the other side's input
  # (or the default script, when that side has no body). Any other change keeps
  # the step's starter for the next comparison.
  defp swap_starter(socket, index, %{plugin: "script", settings: old} = step, settings) do
    generated = Map.get(step, :generated)
    direction = Map.get(settings, "direction")

    if generated != nil and direction != Map.get(old, "direction") and
         Map.get(settings, "source") == generated do
      source =
        case step_input_starter(socket, index, direction) do
          {:ok, source} ->
            source

          {:none, why} ->
            Logger.info("PipelinesLive.Editor: no Script starter for step #{index + 1}: #{why}")
            Starter.default_source(if direction == "response", do: :response, else: :request)
        end

      {Map.put(settings, "source", source), source}
    else
      {settings, generated}
    end
  end

  defp swap_starter(_socket, _index, step, settings), do: {settings, Map.get(step, :generated)}

  # The steps as the editor holds them: each with a key that stays with the
  # step when it moves, so its editor keeps its LiveComponent id.
  defp editor_steps(steps) when is_list(steps) do
    Enum.flat_map(steps, fn step ->
      case Pipelines.Step.normalize(step) do
        {:ok, %{"plugin" => plugin, "settings" => settings} = normalized} ->
          [
            plugin
            |> new_step(settings, stored_text(normalized, "id"))
            |> Map.put(:description, stored_text(normalized, "description"))
            |> Map.put(:enabled, Pipelines.Step.enabled?(normalized))
            |> Map.put(:stored, stored_skipped(plugin, settings))
          ]

        :error ->
          Logger.warning(
            "PipelinesLive.Editor dropped a stored step it cannot read: #{inspect(step)}"
          )

          []
      end
    end)
  end

  defp editor_steps(_steps), do: []

  # A stored step is loaded leniently for traffic (`ReactiveProxy.Plugin`'s
  # `load/1`): the entries its plugin cannot use are skipped. Kept with the
  # settings they were worked out for, so the note goes once the step is
  # edited.
  defp stored_skipped(plugin_id, settings) do
    skipped =
      with {:ok, plugin} <- Plugins.fetch(plugin_id),
           {:ok, _opts, skipped} <- plugin.load(settings) do
        skipped
      else
        _unavailable_or_unusable -> []
      end

    %{settings: settings, skipped: skipped}
  end

  defp step_skipped(%{stored: %{settings: settings, skipped: skipped}, settings: settings}),
    do: skipped

  defp step_skipped(_step), do: []

  # The settings a step added from the picker starts with. Rewrite and the
  # body plugins (Transform, Map, Script) need a direction. Rewrite starts
  # on the request; a body plugin on the response when the exchange the
  # pipeline was made from sent an empty request body (a GET), and on the
  # request otherwise. A Script starts with a script that returns the body
  # as it is; `with_starter/4` then puts the starter of its input there
  # when it has one.
  defp initial_settings("rewrite", _exchange),
    do: %{"direction" => "request", "rewrites" => []}

  defp initial_settings("transform", exchange),
    do: %{"direction" => transform_direction(exchange), "actions" => []}

  defp initial_settings("map", exchange),
    do: %{"direction" => transform_direction(exchange), "fields" => []}

  defp initial_settings("script", exchange) do
    direction = transform_direction(exchange)

    %{
      "direction" => direction,
      "language" => "lua",
      "source" =>
        Starter.default_source(if direction == "response", do: :response, else: :request)
    }
  end

  defp initial_settings(_id, _exchange), do: %{}

  defp transform_direction({:ok, exchange}) do
    empty? =
      (Map.get(exchange, :request_body_size) || 0) == 0 and
        Map.get(exchange, :request_text_body) in [nil, ""]

    if empty?, do: "response", else: "request"
  end

  defp transform_direction(_no_exchange), do: "request"

  defp new_step(plugin, settings, step_id),
    do: %{
      key: "s#{System.unique_integer([:positive])}",
      plugin: plugin,
      settings: settings,
      step_id: step_id,
      description: "",
      enabled: true,
      generated: nil
    }

  # A stored step id or description as its field shows it: "" for none (a
  # step stored before steps had ids then shows the id save gives it as
  # its placeholder), a value that is not a string as text.
  defp stored_text(step, key) do
    case Map.fetch(step, key) do
      {:ok, text} when is_binary(text) -> text
      {:ok, other} -> inspect(other)
      :error -> ""
    end
  end

  # The step id each step has, or will get on save: the typed one, else the
  # one `Step.assign_ids/2` gives it from the pipeline's stored steps, as
  # the resource does.
  defp effective_ids(steps, stored) do
    steps
    |> stored_steps()
    |> Pipelines.Step.assign_ids(stored_step_list(stored))
    |> Enum.map(&Pipelines.Step.id/1)
  end

  # The steps as save writes them: a step with a blank Id field gets the
  # step id its placeholder shows, so a step stored before steps had ids
  # gets one at the next save even when nothing else changed.
  defp steps_with_ids(steps, stored),
    do: Pipelines.Step.assign_ids(stored_steps(steps), stored_step_list(stored))

  defp stored_step_list(steps) when is_list(steps) do
    Enum.flat_map(steps, fn step ->
      case Pipelines.Step.normalize(step) do
        {:ok, step} -> [step]
        :error -> []
      end
    end)
  end

  defp stored_step_list(_steps), do: []

  # The live check of each step's Id field, index => message: the format
  # (`Step.id_error/1`), then a step id an earlier step has. A blank field
  # gets a step id on save and is not flagged.
  defp id_errors(steps) do
    {errors, _seen} =
      steps
      |> Enum.with_index()
      |> Enum.reduce({%{}, %{}}, fn {step, index}, {errors, seen} ->
        step_id = String.trim(step.step_id || "")

        cond do
          step_id == "" ->
            {errors, seen}

          message = Pipelines.Step.id_error(step_id) ->
            {Map.put(errors, index, sentence(message)), seen}

          earlier = Map.get(seen, step_id) ->
            {Map.put(
               errors,
               index,
               "Id #{inspect(step_id)} is already used by step #{earlier}"
             ), seen}

          true ->
            {errors, Map.put(seen, step_id, index + 1)}
        end
      end)

    errors
  end

  # The live check of each step's Description field, index => message
  # (`Step.description_error/1` on the description as it is stored).
  defp description_errors(steps) do
    steps
    |> Enum.with_index()
    |> Enum.reduce(%{}, fn {step, index}, errors ->
      with {:ok, %{"description" => description}} <-
             Pipelines.Step.normalize(%{
               "plugin" => "-",
               "description" => Map.get(step, :description)
             }),
           message when is_binary(message) <- Pipelines.Step.description_error(description) do
        Map.put(errors, index, sentence(message))
      else
        _valid_or_blank -> errors
      end
    end)
  end

  # The description of each step by its effective step id, for the
  # preview's step lists (`PipelineExecutionComponents.step_outcomes/1`).
  defp step_descriptions(steps, stored) do
    steps
    |> steps_with_ids(stored)
    |> Enum.reduce(%{}, fn step, acc ->
      case {Pipelines.Step.id(step), Pipelines.Step.description(step)} do
        {step_id, description} when is_binary(step_id) and is_binary(description) ->
          Map.put_new(acc, step_id, description)

        _without ->
          acc
      end
    end)
  end

  # A read-only editor (the member may not write pipelines) renders its fields
  # disabled and has no Save, so none of the editing events can come from the
  # page itself. One pushed by hand changes nothing, not even the form state.
  @impl true
  def handle_event(event, _params, %{assigns: %{read_only: true}} = socket)
      when event not in @read_only_events do
    {:noreply, refuse_write(socket, event, read_only_access(socket))}
  end

  def handle_event("update_new_label", %{"field" => "key", "value" => value}, socket) do
    {:noreply, assign(socket, :new_label_key, value)}
  end

  def handle_event("update_new_label", %{"field" => "value", "value" => value}, socket) do
    {:noreply, assign(socket, :new_label_value, value)}
  end

  def handle_event("add_label", params, socket) do
    # Accept both the phx-click path (values tracked in assigns via
    # update_new_label) and a legacy form-submit payload, if any.
    key = params["key"] || socket.assigns.new_label_key || ""
    value = params["value"] || socket.assigns.new_label_value || ""
    trimmed_key = String.trim(key)

    if trimmed_key == "" do
      {:noreply, socket}
    else
      pipeline = socket.assigns.pipeline
      updated_labels = Map.put(pipeline.labels || %{}, trimmed_key, value)
      updated_pipeline = Map.put(pipeline, :labels, updated_labels)

      {:noreply,
       socket
       |> assign(:pipeline, updated_pipeline)
       |> assign(:new_label_key, "")
       |> assign(:new_label_value, "")}
    end
  end

  def handle_event("remove_label", %{"key" => key}, socket) do
    pipeline = socket.assigns.pipeline
    updated_labels = Map.delete(pipeline.labels || %{}, key)
    updated_pipeline = Map.put(pipeline, :labels, updated_labels)

    {:noreply, assign(socket, :pipeline, updated_pipeline)}
  end

  def handle_event("update_label_value", %{"key" => key, "value" => value}, socket) do
    pipeline = socket.assigns.pipeline
    updated_labels = Map.put(pipeline.labels || %{}, key, value)
    updated_pipeline = Map.put(pipeline, :labels, updated_labels)
    {:noreply, assign(socket, :pipeline, updated_pipeline)}
  end

  @impl true
  def handle_event("validate", %{"pipeline" => pipeline_params}, socket) do
    # Merge the current conditions with params
    pipeline = socket.assigns.pipeline

    updated_params = Map.put(pipeline_params, "conditions", pipeline.conditions)

    changeset =
      pipeline
      |> build_changeset(updated_params)
      |> Map.put(:action, :validate)

    # DON'T update the pipeline in the socket - this causes Ash to not see changes
    # Only update the form to show validation errors. The typed params are
    # kept so a condition or label edit rebuilds the form with them
    # (`rebuild_form/2`) instead of the values the editor opened with.
    {:noreply,
     socket
     |> assign(:form, to_form(changeset))
     |> assign(:form_params, Map.delete(pipeline_params, "conditions"))
     |> refresh_preview()}
  end

  # Fallback for validate events that don't have pipeline params
  # (e.g., when a condition dropdown changes)
  def handle_event("validate", _params, socket) do
    {:noreply, socket}
  end

  @impl true
  def handle_event("save", %{"pipeline" => pipeline_params} = params, socket) do
    # The role is read again: the editor can have been open since before the
    # user's role changed.
    case PipelineWriteAccess.check(socket.assigns.current_user, socket.assigns.tenant_id) do
      :granted ->
        # Include the current conditions and steps from the component state
        pipeline = socket.assigns.pipeline

        # A step id or description typed just before Save may not have
        # arrived as its own change yet; the submitted form carries it.
        steps =
          socket.assigns.steps
          |> with_typed(:step_id, submitted(params, "step_id"))
          |> with_typed(:description, submitted(params, "step_description"))

        complete_params =
          pipeline_params
          |> Map.put("conditions", pipeline.conditions)
          |> Map.put("steps", steps_with_ids(steps, pipeline.steps))
          |> Map.put("labels", pipeline.labels || %{})

        save_pipeline(assign(socket, :steps, steps), pipeline.id, complete_params)

      access ->
        {:noreply, refuse_write(socket, "save", access)}
    end
  end

  # The Add step picker. Only an installed plugin this installation may use
  # is added: the picker offers no other, so anything else came from outside
  # the page.
  @impl true
  def handle_event("add_step", %{"step_plugin" => id}, socket) when id not in ["", nil] do
    case Plugins.fetch(id) do
      {:ok, plugin} ->
        if Plugins.licensed?(plugin) do
          %{steps: steps, pipeline: pipeline} = socket.assigns
          taken = steps |> effective_ids(Map.get(pipeline, :steps)) |> Enum.reject(&is_nil/1)
          step_id = Pipelines.Step.default_id(id, taken)

          {settings, starter} =
            with_starter(
              socket,
              id,
              initial_settings(id, socket.assigns.preview_exchange),
              length(steps)
            )

          steps = steps ++ [id |> new_step(settings, step_id) |> Map.put(:generated, starter)]

          {:noreply,
           socket |> assign(:steps, steps) |> assign(:step_errors, %{}) |> refresh_preview()}
        else
          Logger.warning("PipelinesLive.Editor refused to add a #{id} step: not licensed")
          {:noreply, socket}
        end

      :error ->
        Logger.warning("PipelinesLive.Editor refused to add a step: no plugin #{inspect(id)}")
        {:noreply, socket}
    end
  end

  def handle_event("add_step", _params, socket), do: {:noreply, socket}

  # A step's Id or Description field: the form's change, `_target` naming
  # the field (`step_id[<step key>]`, `step_description[<step key>]`). Kept
  # as typed; save trims it.
  def handle_event("set_step_id", params, socket),
    do: set_step_field(socket, params, "step_id", :step_id)

  def handle_event("set_step_description", params, socket),
    do: set_step_field(socket, params, "step_description", :description)

  # A step's Enabled switch, by the step's key (it stays with the step when
  # it moves).
  def handle_event("toggle_step_enabled", %{"key" => key}, socket) do
    if Enum.any?(socket.assigns.steps, &(&1.key == key)) do
      steps =
        Enum.map(socket.assigns.steps, fn
          %{key: ^key} = step -> Map.put(step, :enabled, not step_enabled?(step))
          step -> step
        end)

      {:noreply,
       socket |> assign(:steps, steps) |> assign(:step_errors, %{}) |> refresh_preview()}
    else
      Logger.warning("PipelinesLive.Editor ignored toggle_step_enabled #{inspect(key)}")
      {:noreply, socket}
    end
  end

  # Collapsing is the editor's own state, on the step (`:collapsed`), so it
  # moves with the step; save never stores it.
  def handle_event("toggle_step_collapsed", %{"key" => key}, socket) do
    if Enum.any?(socket.assigns.steps, &(&1.key == key)) do
      steps =
        Enum.map(socket.assigns.steps, fn
          %{key: ^key} = step -> Map.put(step, :collapsed, not Map.get(step, :collapsed, false))
          step -> step
        end)

      {:noreply, assign(socket, :steps, steps)}
    else
      Logger.warning("PipelinesLive.Editor ignored toggle_step_collapsed #{inspect(key)}")
      {:noreply, socket}
    end
  end

  def handle_event("move_step", %{"index" => index, "direction" => direction}, socket) do
    steps = socket.assigns.steps

    with {from, ""} <- Integer.parse(to_string(index)),
         to = if(direction == "up", do: from - 1, else: from + 1),
         true <- direction in ["up", "down"],
         true <- from in 0..(length(steps) - 1)//1 and to in 0..(length(steps) - 1)//1 do
      step = Enum.at(steps, from)
      steps = steps |> List.delete_at(from) |> List.insert_at(to, step)

      {:noreply,
       socket |> assign(:steps, steps) |> assign(:step_errors, %{}) |> refresh_preview()}
    else
      _ ->
        Logger.warning("PipelinesLive.Editor ignored move_step #{index} #{direction}")
        {:noreply, socket}
    end
  end

  def handle_event("remove_step", %{"index" => index}, socket) do
    steps = socket.assigns.steps

    case Integer.parse(to_string(index)) do
      {at, ""} when at >= 0 and at < length(steps) ->
        {:noreply,
         socket
         |> assign(:steps, List.delete_at(steps, at))
         |> assign(:step_errors, %{})
         |> refresh_preview()}

      _ ->
        Logger.warning("PipelinesLive.Editor ignored remove_step #{inspect(index)}")
        {:noreply, socket}
    end
  end

  @impl true
  def handle_event("add_condition", %{"condition_type" => condition_type}, socket)
      when condition_type != "" do
    pipeline = socket.assigns.pipeline

    # Handle both list and map formats
    conditions = list_to_map_for_ui(Map.get(pipeline, :conditions))

    new_condition = default_condition(condition_type)

    new_key = "cond_#{System.unique_integer([:positive])}"
    new_conditions = Map.put(conditions, new_key, new_condition)

    updated_pipeline = Map.put(pipeline, :conditions, new_conditions)
    changeset = build_changeset(updated_pipeline, socket.assigns.form_params)

    {:noreply,
     socket
     |> assign(:pipeline, updated_pipeline)
     |> assign(:form, to_form(changeset))
     |> refresh_preview()}
  end

  @impl true
  def handle_event("add_condition", _params, socket) do
    # Ignore when no selection
    {:noreply, socket}
  end

  @impl true
  def handle_event("remove_condition", %{"key" => key}, socket) do
    pipeline = socket.assigns.pipeline

    # Handle both list and map formats
    conditions =
      case Map.get(pipeline, :conditions) do
        nil ->
          %{}

        [] ->
          %{}

        list when is_list(list) ->
          list
          |> Enum.with_index()
          |> Enum.into(%{}, fn {item, idx} -> {"cond_#{idx}", item} end)

        map when is_map(map) ->
          map
      end

    new_conditions = Map.delete(conditions, key)

    updated_pipeline = Map.put(pipeline, :conditions, new_conditions)
    changeset = build_changeset(updated_pipeline, socket.assigns.form_params)

    {:noreply,
     socket
     |> assign(form: to_form(changeset), pipeline: updated_pipeline)
     |> refresh_preview()}
  end

  # The proxy user select names itself after its condition: a change event
  # carries the input's own name and value, not its phx-value-* attributes.
  @impl true
  def handle_event("update_condition", %{"proxy_user_condition" => _} = params, socket) do
    {key, value} = ProxyUserCondition.changed(params)

    handle_event(
      "update_condition",
      %{"key" => key, "field" => "value", "value" => value},
      socket
    )
  end

  @impl true
  def handle_event(
        "update_condition",
        %{"key" => key, "field" => field, "value" => value},
        socket
      ) do
    pipeline = socket.assigns.pipeline

    # Get current conditions as a map
    conditions = list_to_map_for_ui(Map.get(pipeline, :conditions))

    # Update the specific field of the condition
    updated_condition =
      Map.get(conditions, key, %{})
      |> Map.put(field, value)

    new_conditions = Map.put(conditions, key, updated_condition)

    updated_pipeline = Map.put(pipeline, :conditions, new_conditions)
    changeset = build_changeset(updated_pipeline, socket.assigns.form_params)

    {:noreply,
     socket
     |> assign(form: to_form(changeset), pipeline: updated_pipeline)
     |> refresh_preview()}
  end

  @impl true
  def handle_event(
        "update_condition_form",
        %{"key" => key, "field" => field, "value" => value},
        socket
      ) do
    pipeline = socket.assigns.pipeline

    # Get current conditions as a map
    conditions = list_to_map_for_ui(Map.get(pipeline, :conditions))

    # Update the specific field of the condition
    updated_condition =
      Map.get(conditions, key, %{})
      |> Map.put(field, value)

    new_conditions = Map.put(conditions, key, updated_condition)

    updated_pipeline = Map.put(pipeline, :conditions, new_conditions)
    changeset = build_changeset(updated_pipeline, socket.assigns.form_params)

    {:noreply,
     socket
     |> assign(form: to_form(changeset), pipeline: updated_pipeline)
     |> refresh_preview()}
  end

  @impl true
  def handle_event(
        "update_condition",
        %{"key" => key, "field" => field} = params,
        socket
      )
      when not is_map_key(params, "value") do
    # Handle select dropdown change events which send the value differently
    # The value comes directly in params with the name attribute as key
    value = Map.get(params, "operator") || ""

    pipeline = socket.assigns.pipeline

    # Get current conditions as a map
    conditions = list_to_map_for_ui(Map.get(pipeline, :conditions))

    # Update the specific field of the condition
    updated_condition =
      Map.get(conditions, key, %{})
      |> Map.put(field, value)

    new_conditions = Map.put(conditions, key, updated_condition)

    updated_pipeline = Map.put(pipeline, :conditions, new_conditions)
    changeset = build_changeset(updated_pipeline, socket.assigns.form_params)

    {:noreply,
     socket
     |> assign(form: to_form(changeset), pipeline: updated_pipeline)
     |> refresh_preview()}
  end

  @impl true
  def handle_event("update_condition_operator", params, socket) do
    case extract_operator_key_value(params) do
      {nil, _} ->
        {:noreply, socket}

      {_, nil} ->
        {:noreply, socket}

      {key, value} ->
        updated_pipeline = update_condition_operator(socket.assigns.pipeline, key, value)
        changeset = build_changeset(updated_pipeline, socket.assigns.form_params)

        {:noreply,
         socket
         |> assign(form: to_form(changeset), pipeline: updated_pipeline)
         |> refresh_preview()}
    end
  end

  @impl true
  def handle_event("update_condition_method", %{"key" => key, "value" => method_value}, socket) do
    pipeline = socket.assigns.pipeline

    # Get current conditions as a map
    conditions = list_to_map_for_ui(Map.get(pipeline, :conditions))

    # Update the method value of the condition
    updated_condition =
      Map.get(conditions, key, %{})
      |> Map.put("value", method_value)

    new_conditions = Map.put(conditions, key, updated_condition)

    updated_pipeline = Map.put(pipeline, :conditions, new_conditions)
    changeset = build_changeset(updated_pipeline, socket.assigns.form_params)

    {:noreply,
     socket
     |> assign(form: to_form(changeset), pipeline: updated_pipeline)
     |> refresh_preview()}
  end

  @impl true
  def handle_event("update_condition", params, socket) do
    # Fallback handler for unmatched update_condition events
    require Logger
    Logger.debug("Ignoring update_condition event: #{inspect(params)}")
    {:noreply, socket}
  end

  def handle_event("toggle_history", _params, socket) do
    {:noreply, assign(socket, :show_history, !socket.assigns.show_history)}
  end

  # Refresh: reads the exchange again (it may have been deleted since the
  # editor opened) and re-runs the preview. With "Last match" selected it
  # first looks for the last match again, so the preview moves to a newer
  # one.
  def handle_event("run_preview", _params, socket) do
    case socket.assigns.preview_kind do
      nil ->
        Logger.warning("PipelinesLive.Editor ignored run_preview: no exchange to preview against")
        {:noreply, socket}

      kind ->
        socket =
          if kind == :last,
            do: assign(socket, :last_match, fetch_last_match(socket)),
            else: socket

        {:noreply,
         socket
         |> assign_preview_target()
         |> assign(:preview_exchange, nil)
         |> refresh_preview()}
    end
  end

  # The preview selector. The choice goes into the URL through the page,
  # which hands it back as `preview_choice`.
  def handle_event("set_preview_source", %{"source" => choice}, socket)
      when choice in ["source", "last"] do
    send(self(), {:pipeline_editor_preview, choice})
    {:noreply, socket}
  end

  def handle_event("set_preview_source", params, socket) do
    Logger.warning("PipelinesLive.Editor ignored a preview choice: #{inspect(params)}")
    {:noreply, socket}
  end

  # The Linked Exchange box, as the Mock/Spy editor's: the pasted id, then
  # Update links it once it names an exchange the user can read in the
  # tenant; Clear removes the link. Both change the editor's state; Save
  # writes it.
  def handle_event("set_exchange_id_input", %{"exchange_id" => exchange_id}, socket) do
    {:noreply, assign(socket, :exchange_id_input, exchange_id)}
  end

  # Update, or Enter in the box (its own form's submit, which carries the
  # input's value).
  def handle_event("update_exchange_link", params, socket) do
    typed = Map.get(params, "exchange_id", socket.assigns.exchange_id_input)

    case String.trim(typed || "") do
      "" -> {:noreply, socket}
      exchange_id -> {:noreply, link_exchange(socket, exchange_id)}
    end
  end

  def handle_event("link_last_match", _params, socket) do
    case socket.assigns.last_match do
      {:ok, %{exchange_id: exchange_id}} when is_binary(exchange_id) ->
        {:noreply, link_exchange(socket, exchange_id)}

      other ->
        Logger.warning(
          "PipelinesLive.Editor ignored link_last_match: no last match (#{inspect(other)})"
        )

        {:noreply, socket}
    end
  end

  def handle_event("clear_exchange_link", _params, socket) do
    Logger.info("PipelinesLive.Editor cleared the linked exchange of #{pipeline_label(socket)}")

    {:noreply,
     socket
     |> assign(:linked_exchange_id, nil)
     |> assign_preview_target()
     |> refresh_preview()}
  end

  defp link_exchange(socket, exchange_id) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    with {:ok, uuid} <- cast_exchange_id(exchange_id),
         {:ok, _exchange} <- readable_exchange(uuid, user, tenant_id) do
      Logger.info("PipelinesLive.Editor linked #{pipeline_label(socket)} to exchange #{uuid}")

      socket
      |> assign(:linked_exchange_id, uuid)
      |> assign(:exchange_id_input, "")
      |> assign_preview_target()
      |> refresh_preview()
    else
      {:error, message} ->
        push_event(socket, "notification", %{type: "error", message: message})
    end
  end

  defp cast_exchange_id(exchange_id) do
    case Ecto.UUID.cast(exchange_id) do
      {:ok, uuid} ->
        {:ok, uuid}

      :error ->
        Logger.warning("PipelinesLive.Editor: #{inspect(exchange_id)} is not an exchange id")
        {:error, "#{exchange_id} is not an exchange id"}
    end
  end

  defp readable_exchange(uuid, user, tenant_id) do
    case Ash.get(HttpExchange, uuid, actor: user, tenant: tenant_id) do
      {:ok, exchange} ->
        {:ok, exchange}

      {:error, error} ->
        Logger.warning(
          "PipelinesLive.Editor: exchange #{uuid} not found or not readable in tenant " <>
            "#{tenant_id}: #{inspect(error)}"
        )

        {:error, "No exchange with id #{uuid} is recorded for this tenant"}
    end
  end

  defp pipeline_label(socket), do: "pipeline #{socket.assigns.pipeline.id || "(new)"}"

  # Re-runs the preview against the editor's current state, saved or not:
  # on open and after every change to the fields, the conditions or the
  # steps. The exchange is read on the first run only (`:preview_exchange`)
  # and kept until another is chosen or Refresh; the result is masked on
  # every run. Without an exchange to run against there is no preview.
  defp refresh_preview(socket) do
    case socket.assigns.preview_exchange_id do
      nil ->
        socket

      exchange_id ->
        %{current_user: user, tenant_id: tenant_id} = socket.assigns

        socket =
          case socket.assigns.preview_exchange do
            nil ->
              {exchange, copy_at} = load_preview_exchange(socket, exchange_id)

              socket
              |> assign(:preview_exchange, exchange)
              |> assign(:preview_copy_at, copy_at)
              |> assign(:json_paths, json_paths(exchange))
              |> assign(:name_hints, NameHints.of_exchange(exchange, user, tenant_id))

            _loaded ->
              socket
          end

        exchange = socket.assigns.preview_exchange
        preview = PreviewPanel.run(preview_pipeline(socket), exchange, user, tenant_id)
        assign(socket, :preview, preview)
    end
  end

  # The exchange the preview runs against, and the time of the copy when it
  # runs against the pipeline's copy of its linked exchange
  # (`linked_exchange_snapshot`): the linked exchange as saved, once it is
  # no longer stored. A link changed in the editor and not saved yet has no
  # copy.
  defp load_preview_exchange(socket, exchange_id) do
    %{current_user: user, tenant_id: tenant_id, given_pipeline: given} = socket.assigns

    case PreviewPanel.load_exchange(exchange_id, user, tenant_id) do
      :gone ->
        if socket.assigns.preview_kind == :source and not is_nil(Map.get(given, :id)) and
             Map.get(given, :source_exchange_id) == exchange_id do
          load_copy(given.id, exchange_id, user, tenant_id)
        else
          {:gone, nil}
        end

      state ->
        {state, nil}
    end
  end

  defp load_copy(pipeline_id, exchange_id, user, tenant_id) do
    Pipelines.Pipeline
    |> Ash.Query.filter(id == ^pipeline_id)
    |> Ash.Query.select([:linked_exchange_snapshot, :linked_exchange_snapshot_at])
    |> Ash.read_one(actor: user, tenant: tenant_id)
    |> case do
      {:ok,
       %{
         linked_exchange_snapshot: %{"exchange_id" => ^exchange_id} = copy,
         linked_exchange_snapshot_at: at
       }} ->
        Logger.info(
          "Pipeline preview: exchange #{exchange_id} is gone; pipeline #{pipeline_id} " <>
            "previews against its copy from #{inspect(at)}"
        )

        {{:ok, ExchangeSnapshot.as_exchange(copy, tenant_id)}, at}

      {:ok, _no_copy} ->
        {:gone, nil}

      {:error, error} ->
        Logger.error(
          "Pipeline preview: failed to read pipeline #{pipeline_id}'s copy of exchange " <>
            "#{exchange_id}: #{inspect(error)}"
        )

        {:gone, nil}
    end
  end

  # The pipeline `Preview.run/3` takes, from the editor's current state:
  # the host pattern and name as the form holds them (the last change
  # event), the conditions converted to the stored list as save converts
  # them, and the steps in their stored form.
  defp preview_pipeline(socket) do
    %{pipeline: pipeline, form: form, steps: steps, tenant_id: tenant_id} = socket.assigns
    params = prepare_params(%{"conditions" => pipeline.conditions}, tenant_id)

    %{
      id: pipeline.id,
      name: Ecto.Changeset.get_field(form.source, :name),
      tenant_id: tenant_id,
      host_pattern: Ecto.Changeset.get_field(form.source, :host_pattern),
      conditions: params["conditions"],
      steps: steps_with_ids(steps, pipeline.steps)
    }
  end

  # Why the editor is read-only, for the message: "not a tenant admin" and
  # "could not be determined" must not read the same.
  defp read_only_access(socket) do
    case PipelineWriteAccess.check(socket.assigns.current_user, socket.assigns.tenant_id) do
      :unknown -> :unknown
      _ -> :denied
    end
  end

  # Logs the refusal and hands the message to the page, which owns the
  # notification.
  defp refuse_write(socket, event, access) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns
    PipelineWriteAccess.log_refusal("PipelinesLive.Editor #{event}", user, tenant_id, access)
    message = PipelineWriteAccess.refusal_message(access, "change pipelines")
    send(self(), {:pipeline_write_refused, message})
    assign(socket, :form_error, message)
  end

  # The change event carries every `operator_<key>` select of the form (path
  # and body conditions both have one), so `_target` names the one that
  # changed; the first `operator_` key is the fallback when it is absent.
  defp extract_operator_key_value(%{"_target" => ["operator_" <> _ = field_name]} = params)
       when is_map_key(params, field_name) do
    {String.replace_prefix(field_name, "operator_", ""), Map.fetch!(params, field_name)}
  end

  defp extract_operator_key_value(params) do
    case Enum.find(params, fn {k, _v} -> String.starts_with?(k, "operator_") end) do
      {field_name, val} ->
        key = String.replace_prefix(field_name, "operator_", "")
        {key, val}

      nil ->
        {nil, nil}
    end
  end

  defp update_condition_operator(pipeline, key, value) do
    conditions = list_to_map_for_ui(Map.get(pipeline, :conditions))

    updated_condition =
      Map.get(conditions, key, %{})
      |> Map.put("operator", value)

    new_conditions = Map.put(conditions, key, updated_condition)
    Map.put(pipeline, :conditions, new_conditions)
  end

  defp save_pipeline(socket, nil, pipeline_params) do
    params = prepare_params(pipeline_params, socket.assigns.tenant_id)

    result =
      ReactiveProxy.Pipelines.Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: params["tenant_id"],
          name: params["name"],
          host_pattern: params["host_pattern"],
          description: params["description"],
          priority: params["priority"],
          enabled: params["enabled"],
          continue: params["continue"],
          conditions: params["conditions"] || [],
          steps: params["steps"] || [],
          labels: params["labels"] || %{},
          # The Linked Exchange box (a seed from an exchange starts
          # linked to it), never from the form.
          source_exchange_id: socket.assigns.linked_exchange_id
        },
        actor: socket.assigns.current_user
      )
      |> Ash.create()

    case result do
      {:ok, _pipeline} ->
        # Clear the pipelines cache for this tenant so changes are reflected immediately
        Pipelines.clear_cache(params["tenant_id"])
        send(self(), {:pipeline_saved, :created})
        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to create pipeline: #{inspect(error)}")
        {:noreply, assign_save_error(socket, error)}
    end
  end

  defp save_pipeline(socket, _id, pipeline_params) do
    params = prepare_params(pipeline_params, socket.assigns.tenant_id)

    update_attrs = %{
      name: params["name"],
      host_pattern: params["host_pattern"],
      description: params["description"],
      priority: params["priority"],
      enabled: params["enabled"],
      continue: params["continue"],
      conditions: params["conditions"] || [],
      steps: params["steps"] || [],
      labels: params["labels"] || %{},
      # The Linked Exchange box; `ValidateSourceExchange` checks a new link.
      source_exchange_id: socket.assigns.linked_exchange_id
    }

    # The changeset starts from the pipeline as the page handed it in, not
    # from `@pipeline`: label and condition edits are made on `@pipeline`
    # in place, and Ash writes only what differs from the changeset's data,
    # so an edited `@pipeline` would make those edits look like no change.
    result =
      socket.assigns.given_pipeline
      |> Ash.Changeset.for_update(:update, update_attrs, actor: socket.assigns.current_user)
      |> Ash.update()

    case result do
      {:ok, _updated_pipeline} ->
        # Clear the pipelines cache for this tenant so changes are reflected immediately
        Pipelines.clear_cache(params["tenant_id"])
        send(self(), {:pipeline_saved, :updated})
        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to update pipeline: #{inspect(error)}")
        {:noreply, assign_save_error(socket, error)}
    end
  end

  # The steps in their stored form, in list order. A blank step id or
  # description is left out: the resource gives the step its id. A
  # disabled step says so; an enabled one stores no `enabled`.
  defp stored_steps(steps) do
    Enum.map(steps, fn step ->
      %{"plugin" => step.plugin, "settings" => step.settings}
      |> put_typed("id", Map.get(step, :step_id))
      |> put_typed("description", Map.get(step, :description))
      |> put_disabled(step_enabled?(step))
    end)
  end

  defp put_disabled(stored, true = _enabled?), do: stored
  defp put_disabled(stored, false = _enabled?), do: Map.put(stored, "enabled", false)

  defp step_enabled?(step), do: Map.get(step, :enabled, true) != false

  defp put_typed(stored, key, value) do
    case String.trim(value || "") do
      "" -> stored
      _text -> Map.put(stored, key, value)
    end
  end

  defp set_step_field(socket, %{"_target" => [param, key]} = params, param, field) do
    value = get_in(params, [param, key])

    if is_binary(value) and Enum.any?(socket.assigns.steps, &(&1.key == key)) do
      steps = with_typed(socket.assigns.steps, field, %{key => value})

      {:noreply,
       socket |> assign(:steps, steps) |> assign(:step_errors, %{}) |> refresh_preview()}
    else
      Logger.warning("PipelinesLive.Editor ignored a #{param} change for #{inspect(key)}")
      {:noreply, socket}
    end
  end

  defp set_step_field(socket, params, param, _field) do
    Logger.warning(
      "PipelinesLive.Editor ignored a #{param} change: #{inspect(params["_target"])}"
    )

    {:noreply, socket}
  end

  # The steps with `field` set to the values typed into their fields, by
  # step key.
  defp with_typed(steps, _field, values) when map_size(values) == 0, do: steps

  defp with_typed(steps, field, values) do
    Enum.map(steps, fn step ->
      case Map.fetch(values, step.key) do
        {:ok, value} when is_binary(value) -> Map.put(step, field, value)
        _not_typed -> step
      end
    end)
  end

  # The fields `param` of a submitted form (`<param>[<step key>]`).
  defp submitted(params, param) do
    case Map.get(params, param) do
      %{} = values -> values
      _none -> %{}
    end
  end

  # A refused save: a message that names a step ("step N: …", from
  # `Changes.ValidateSteps`) goes to that step, everything else to the
  # message above the form.
  defp assign_save_error(socket, %Ash.Error.Invalid{errors: errors}) do
    {step_errors, other} =
      Enum.reduce(errors, {%{}, []}, fn error, {by_step, rest} ->
        case step_error(error) do
          {index, message} -> {Map.update(by_step, index, [message], &(&1 ++ [message])), rest}
          nil -> {by_step, rest ++ [error]}
        end
      end)

    form_error =
      cond do
        other != [] -> format_error(%Ash.Error.Invalid{errors: other})
        step_errors != %{} -> "The pipeline was not saved: a step needs attention."
        true -> nil
      end

    socket
    |> assign(:step_errors, step_errors)
    |> assign(:form_error, form_error)
  end

  defp assign_save_error(socket, error) do
    socket
    |> assign(:step_errors, %{})
    |> assign(:form_error, format_error(error))
  end

  defp step_error(%{field: :steps, message: message}) when is_binary(message) do
    case Regex.run(~r/^step (\d+): (.*)$/s, message, capture: :all_but_first) do
      [position, text] -> {String.to_integer(position) - 1, text}
      nil -> nil
    end
  end

  defp step_error(_error), do: nil

  defp build_changeset(pipeline, params \\ %{}) do
    # Simple changeset for form validation
    types = %{
      name: :string,
      description: :string,
      host_pattern: :string,
      priority: :integer,
      enabled: :boolean,
      continue: :boolean,
      conditions: :map
    }

    {pipeline, types}
    |> Ecto.Changeset.cast(params, Map.keys(types))
    |> Ecto.Changeset.validate_required([:name, :host_pattern, :priority])
    |> Ecto.Changeset.validate_number(:priority, greater_than: 0, less_than_or_equal_to: 1000)
  end

  defp prepare_params(params, tenant_id) do
    # The checkbox sends "on" when checked, nothing when unchecked (but the form ensures it's always present)
    enabled_value = Map.get(params, "enabled") in ["on", "true", true]
    continue_value = Map.get(params, "continue") in ["on", "true", true]

    params
    |> Map.put("tenant_id", tenant_id)
    |> Map.put("enabled", enabled_value)
    |> Map.put("continue", continue_value)
    |> Map.update("priority", 100, fn p ->
      case p do
        p when is_binary(p) -> String.to_integer(p)
        p when is_integer(p) -> p
        _ -> 100
      end
    end)
    |> Map.update("conditions", %{}, &convert_map_to_list/1)
    |> Map.update("labels", %{}, &prepare_labels/1)
  end

  defp prepare_labels(labels) when is_map(labels) do
    labels
    |> Enum.reject(fn {key, _value} -> is_nil(key) or key == "" end)
    |> Enum.map(fn {key, value} -> {to_string(key), to_string(value || "")} end)
    |> Map.new()
  end

  defp prepare_labels(_), do: %{}

  defp convert_map_to_list(value) when is_map(value) do
    # Convert map to list of values for Ash
    Map.values(value)
  end

  defp convert_map_to_list(value) when is_list(value), do: value

  defp convert_map_to_list(value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, parsed} when is_map(parsed) -> Map.values(parsed)
      {:ok, parsed} when is_list(parsed) -> parsed
      _ -> []
    end
  end

  defp convert_map_to_list(_), do: []

  defp format_error(%Ash.Error.Invalid{errors: errors}) do
    Enum.map_join(errors, ", ", fn
      %{field: field, message: message} when not is_nil(field) ->
        "#{Phoenix.Naming.humanize(to_string(field))}: #{message}"

      %{message: message} ->
        message

      error ->
        inspect(error)
    end)
  end

  defp format_error(error) when is_binary(error), do: error
  defp format_error(error), do: inspect(error)

  # The condition a new row of each type starts as.
  defp default_condition("path"),
    do: %{"type" => "path", "pattern" => "", "operator" => "equals"}

  defp default_condition("method"),
    do: %{"type" => "method", "value" => "GET"}

  defp default_condition("protocol"),
    do: %{"type" => "protocol", "value" => "https"}

  # Presence checks: the single text input writes the name into
  # "pattern"; a value can only be set through the API or import.
  defp default_condition("headers"),
    do: %{"type" => "headers", "pattern" => "", "operator" => "exists"}

  defp default_condition("query"),
    do: %{"type" => "query", "pattern" => "", "operator" => "exists"}

  defp default_condition("port"),
    do: %{"type" => "port", "value" => ""}

  defp default_condition("client_ip"),
    do: %{"type" => "client_ip", "pattern" => "", "operator" => "equals"}

  defp default_condition("proxy_user"),
    do: %{"type" => "proxy_user", "value" => ""}

  # The body types take the shape the tests editor writes, which is the
  # shape `Pipelines.Matcher` reads.
  defp default_condition("request_body"),
    do: %{"type" => "request_body", "operator" => "contains", "value" => ""}

  defp default_condition("request_body_json"),
    do: %{"type" => "request_body_json", "json_path" => "", "expected_value" => ""}

  defp default_condition("request_body_xml"),
    do: %{"type" => "request_body_xml", "xpath" => "", "expected_value" => ""}

  defp default_condition(type),
    do: %{"type" => type, "value" => ""}

  defp condition_types do
    [
      {"Path Pattern", "path"},
      {"Method", "method"},
      {"Protocol", "protocol"},
      {"Headers", "headers"},
      {"Query Parameters", "query"},
      {"Port", "port"},
      {"Client IP", "client_ip"},
      {"Proxy User", "proxy_user"},
      {"Request Body", "request_body"},
      {"Request Body JSON", "request_body_json"},
      {"Request Body XML", "request_body_xml"}
    ]
  end

  # The label in the "Add condition..." picker: the three body types say what
  # choosing them costs before they are chosen, as in the tests editor. The
  # condition rows keep the plain label.
  defp condition_picker_label(label, type) do
    if Pipelines.Matcher.body_condition?(%{"type" => type}),
      do: label <> " (holds the body in memory)",
      else: label
  end

  # The field a JSON or XML body condition names its location in.
  defp body_path_field("request_body_json"), do: "json_path"
  defp body_path_field("request_body_xml"), do: "xpath"

  # The cap as the note shows it: whole kilobytes when it is a multiple of
  # 1024 (the default 65,536 reads "64 KB"), one decimal otherwise.
  defp format_kb(bytes) when is_integer(bytes) and rem(bytes, 1024) == 0,
    do: "#{div(bytes, 1024)} KB"

  defp format_kb(bytes) when is_integer(bytes),
    do: "#{:erlang.float_to_binary(bytes / 1024, decimals: 1)} KB"

  @doc """
  The one note under a pipeline's match conditions when the pipeline has a
  body condition: that the condition never holds while the tenant has body
  matching off, or what evaluating it costs while it is on. Renders nothing
  without a body condition. The pipeline counterpart of
  `ReactiveProxyWeb.TestsLive.Editor.body_matching_note/1`, whose wording is
  about tests.
  """
  attr :conditions, :any, required: true
  attr :enabled, :boolean, required: true
  attr :max_bytes, :integer, required: true
  attr :tenant_id, :string, default: nil

  def pipeline_body_matching_note(assigns) do
    conditions =
      case assigns.conditions do
        map when is_map(map) -> Map.values(map)
        list when is_list(list) -> list
        _ -> []
      end

    assigns =
      assign(assigns, :body?, Enum.any?(conditions, &Pipelines.Matcher.body_condition?/1))

    ~H"""
    <div
      :if={@body? and not @enabled}
      id="pipeline-body-matching-off-note"
      role="alert"
      class="mt-3 p-3 bg-yellow-50 dark:bg-yellow-900/20 border border-yellow-300 dark:border-yellow-800 rounded-md"
    >
      <div class="flex">
        <div class="flex-shrink-0">
          <.icon
            name="hero-exclamation-triangle"
            class="h-5 w-5 text-yellow-600 dark:text-yellow-400"
          />
        </div>
        <div class="ml-3 text-xs text-yellow-800 dark:text-yellow-300 space-y-1">
          <p class="font-medium">
            Body matching is off for this tenant, so a body condition never holds and this pipeline never applies.
          </p>
          <p>
            Turn on
            <.link
              :if={@tenant_id}
              id="pipeline-body-matching-settings-link"
              navigate={~p"/tenants/#{@tenant_id}?tenants_tab=settings"}
              class="font-medium underline"
            >
              Allow body matching
            </.link>
            <span :if={!@tenant_id}>Allow body matching</span>
            in the tenant's Proxy Settings to use body conditions.
          </p>
        </div>
      </div>
    </div>
    <div
      :if={@body? and @enabled}
      id="pipeline-body-matching-cost-note"
      class="mt-3 p-3 bg-blue-50 dark:bg-blue-900/20 border border-blue-200 dark:border-blue-800 rounded-md"
    >
      <div class="flex">
        <div class="flex-shrink-0">
          <.icon name="hero-information-circle" class="h-5 w-5 text-blue-600 dark:text-blue-400" />
        </div>
        <div class="ml-3 text-xs text-blue-800 dark:text-blue-200 space-y-1">
          <p>
            To evaluate a body condition the proxy reads the request body, up to the tenant's body matching cap ({format_kb(
              @max_bytes
            )}), before it applies pipelines.
          </p>
          <p>
            This happens for every request that matches this pipeline's other conditions, and holds each of those requests until the client has sent the whole body, so keep those conditions narrow.
          </p>
        </div>
      </div>
    </div>
    """
  end

  # The one step that carries the note that body transformations are off
  # for the tenant: the first enabled Transform step with an action (a
  # disabled one does not hold a body). The note is the same for every
  # Transform step, so it is shown once.
  defp body_note_index(steps) do
    Enum.find_index(steps, fn step ->
      step_enabled?(step) and step.plugin == "transform" and
        match?([_ | _], (step.settings || %{})["actions"])
    end)
  end

  # The side a step works on, shown after its name in the step header: the
  # settings' `direction` (Rewrite and Transform), nil for a step whose
  # settings have none (Configuration) or an invalid one.
  defp step_side(%{"direction" => side}) when side in ["request", "response"], do: side
  defp step_side(_settings), do: nil

  # The ordered step list with the Add step picker. A step whose plugin is
  # installed and licensed mounts that plugin's editor; any other stored step
  # is shown read-only with a note, and can only be moved or removed.
  attr :steps, :list, required: true

  attr :stored_steps, :list,
    default: [],
    doc: "The pipeline's stored steps, for the step ids save gives"

  attr :step_errors, :map, required: true
  attr :tenant_id, :string, default: nil
  attr :read_only, :boolean, required: true
  attr :json_paths, :map, required: true
  attr :name_hints, :map, required: true
  attr :step_input?, :boolean, required: true
  attr :myself, :any, required: true

  defp pipeline_steps(assigns) do
    assigns =
      assigns
      |> assign(:available, Plugins.available())
      |> assign(:last, length(assigns.steps) - 1)
      |> assign(:body_note_index, body_note_index(assigns.steps))
      |> assign(:effective_ids, effective_ids(assigns.steps, assigns.stored_steps))
      |> assign_field_errors()

    ~H"""
    <div id="pipeline-steps">
      <div class={[column_header_class(), "mb-4"]} data-editor-header>
        <h4 class="text-sm font-medium text-gray-700 dark:text-gray-300">Steps</h4>
        <%!-- ResetPicker puts it back to "Add step..." after a choice: the
             server cannot, LiveView never patches a focused input. --%>
        <select
          id="pipeline-add-step-picker"
          phx-hook="ResetPicker"
          name="step_plugin"
          phx-change="add_step"
          phx-target={@myself}
          aria-label="Add step"
          class="ml-auto px-2 py-1 text-xs border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
        >
          <option value="" selected>Add step...</option>
          <option
            :for={plugin <- @available}
            value={plugin.__plugin__().id}
            title={plugin.__plugin__().description}
          >
            {plugin.__plugin__().name}
          </option>
        </select>
        <.column_collapse column="pipeline" label="Pipeline" icon="hero-chevron-double-right" />
      </div>

      <p :if={@steps == []} id="pipeline-steps-empty" class="text-sm text-gray-500 dark:text-gray-300">
        No steps. A pipeline without steps matches requests and changes nothing.
      </p>

      <div class="space-y-3">
        <div
          :for={{step, index} <- Enum.with_index(@steps)}
          id={"pipeline-step-#{index}"}
          data-pipeline-step
          data-plugin={step.plugin}
          data-disabled={not step_enabled?(step) && "true"}
          data-collapsed={step_collapsed?(step, index, @step_errors, @field_errors) && "true"}
          data-error={step_error?(index, @step_errors, @field_errors) && "true"}
          class={[
            "p-3 border rounded-md",
            cond do
              step_error?(index, @step_errors, @field_errors) ->
                "border-red-400 ring-1 ring-red-400 bg-red-50/40 dark:border-red-500 dark:ring-red-500 dark:bg-red-900/10"

              step_enabled?(step) ->
                "border-gray-200 dark:border-gray-700 bg-white dark:bg-gray-800"

              true ->
                "border-dashed border-gray-300 dark:border-gray-600 bg-gray-50 dark:bg-gray-900 opacity-70"
            end
          ]}
        >
          <div class={[
            "flex items-center justify-between gap-2",
            not step_collapsed?(step, index, @step_errors, @field_errors) && "mb-2"
          ]}>
            <span class="flex min-w-0 items-center gap-2 text-sm font-medium text-gray-800 dark:text-gray-200">
              <button
                type="button"
                id={"pipeline-step-#{index}-collapse"}
                phx-click="toggle_step_collapsed"
                phx-value-key={step.key}
                phx-target={@myself}
                aria-controls={"pipeline-step-#{index}-body"}
                aria-expanded={
                  to_string(not step_collapsed?(step, index, @step_errors, @field_errors))
                }
                aria-label={"Step #{index + 1} details"}
                title={
                  if step_collapsed?(step, index, @step_errors, @field_errors),
                    do: "Expand this step",
                    else: "Collapse this step"
                }
                class="p-0.5 -ml-0.5 text-gray-500 hover:text-gray-800 dark:text-gray-300 dark:hover:text-white"
              >
                <.icon
                  name="hero-chevron-right"
                  class={[
                    "w-3.5 h-3.5 transition-transform",
                    not step_collapsed?(step, index, @step_errors, @field_errors) && "rotate-90"
                  ]}
                />
              </button>
              <span id={"pipeline-step-#{index}-title"}>
                {index + 1}. {Enum.at(@effective_ids, index)} · {plugin_name(step.plugin)}
              </span>
              <span
                :if={not step_enabled?(step)}
                id={"pipeline-step-#{index}-disabled"}
                class="inline-flex items-center px-1.5 py-0.5 rounded text-xs font-medium bg-gray-200 text-gray-700 dark:bg-gray-700 dark:text-gray-200"
              >
                Disabled
              </span>
              <span
                :if={step_side(step.settings)}
                id={"pipeline-step-#{index}-side"}
                data-side={step_side(step.settings)}
                class="inline-flex items-center px-1.5 py-0.5 rounded text-xs font-medium bg-gray-100 text-gray-700 dark:bg-gray-700 dark:text-gray-200"
              >
                {String.capitalize(step_side(step.settings))}
              </span>
            </span>
            <%!-- Move up, move down, the on/off switch and remove, together. --%>
            <div class="flex items-center gap-1">
              <button
                type="button"
                id={"pipeline-step-#{index}-move-up"}
                phx-click="move_step"
                phx-value-index={index}
                phx-value-direction="up"
                phx-target={@myself}
                disabled={index == 0}
                aria-label={"Move step #{index + 1} up"}
                class="p-1 text-gray-600 hover:text-gray-900 disabled:opacity-30 dark:text-gray-300 dark:hover:text-white"
              >
                <.icon name="hero-arrow-up" class="h-3 w-3" />
              </button>
              <button
                type="button"
                id={"pipeline-step-#{index}-move-down"}
                phx-click="move_step"
                phx-value-index={index}
                phx-value-direction="down"
                phx-target={@myself}
                disabled={index == @last}
                aria-label={"Move step #{index + 1} down"}
                class="p-1 text-gray-600 hover:text-gray-900 disabled:opacity-30 dark:text-gray-300 dark:hover:text-white"
              >
                <.icon name="hero-arrow-down" class="h-3 w-3" />
              </button>
              <.step_enabled_switch index={index} step={step} myself={@myself} />
              <button
                type="button"
                id={"pipeline-step-#{index}-remove"}
                phx-click="remove_step"
                phx-value-index={index}
                phx-target={@myself}
                aria-label={"Remove step #{index + 1}"}
                class="p-1 text-red-600 hover:text-red-700 dark:text-red-400 dark:hover:text-red-300"
              >
                <.icon name="hero-trash" class="h-3 w-3" />
              </button>
            </div>
          </div>

          <%!-- An error about a From or To shows at its row instead. --%>
          <.step_errors
            index={index}
            errors={
              Enum.reject(settings_errors(@step_errors, index), &LocationPicker.role_of_error/1)
            }
          />

          <p
            :if={step_collapsed?(step, index, @step_errors, @field_errors) and step_description(step)}
            id={"pipeline-step-#{index}-summary"}
            class="mt-1 ml-5 truncate text-xs text-gray-500 dark:text-gray-300"
          >
            {step_description(step)}
          </p>

          <%!-- Collapsed, the body is hidden, not dropped: the step editor
               (a live component, with the Lua editor's hook) keeps its state. --%>
          <div
            id={"pipeline-step-#{index}-body"}
            class={step_collapsed?(step, index, @step_errors, @field_errors) && "hidden"}
          >
            <.step_meta index={index} error?={Map.has_key?(@field_errors, index)}>
              <.step_id_field
                index={index}
                step={step}
                placeholder={Enum.at(@effective_ids, index)}
                error={field_error(@field_errors, index, :id)}
                myself={@myself}
              />
              <.step_description_field
                index={index}
                step={step}
                error={field_error(@field_errors, index, :description)}
                myself={@myself}
              />
            </.step_meta>

            <%= case step_state(step.plugin) do %>
              <% {:ok, plugin} -> %>
                <.live_component
                  module={plugin.editor()}
                  id={"pipeline-step-editor-#{step.key}"}
                  index={index}
                  plugin={step.plugin}
                  settings={step.settings}
                  errors={settings_errors(@step_errors, index)}
                  tenant_id={@tenant_id}
                  read_only={@read_only}
                  json_paths={@json_paths}
                  name_hints={@name_hints}
                  step_input?={@step_input?}
                  starter={Map.get(step, :generated)}
                  body_note={index == @body_note_index}
                  notify={@myself}
                />
                <.skipped_entries index={index} skipped={step_skipped(step)} />
              <% {:unlicensed, plugin} -> %>
                <div id={"pipeline-step-#{index}-unlicensed"} class="text-sm space-y-1">
                  <p class="text-gray-700 dark:text-gray-300">{plugin.describe(step.settings)}</p>
                  <p class="text-xs text-gray-500 dark:text-gray-300">
                    This installation's licence does not include {plugin.__plugin__().name}, so this step is not applied. It is kept as it is when the pipeline is saved; remove it to drop it.
                  </p>
                </div>
              <% :unavailable -> %>
                <p
                  id={"pipeline-step-#{index}-unavailable"}
                  class="text-xs text-gray-500 dark:text-gray-300"
                >
                  The plugin "{step.plugin}" is not installed, so this step is not applied. Remove it to save the pipeline.
                </p>
            <% end %>
          </div>
        </div>
      </div>
    </div>
    """
  end

  # A step with an error to show: its own fields' (the live check) or the
  # last save's. The whole card is marked, so it can be found in a long
  # list.
  defp step_error?(index, step_errors, field_errors),
    do: Map.has_key?(step_errors, index) or Map.has_key?(field_errors, index)

  # A collapsed step shows only its header, unless it has an error to show:
  # a field's (the live check) or the last save's.
  defp step_collapsed?(step, index, step_errors, field_errors) do
    Map.get(step, :collapsed, false) and not Map.has_key?(step_errors, index) and
      not Map.has_key?(field_errors, index)
  end

  # The description a collapsed step shows under its header, nil for none.
  defp step_description(step) do
    case step |> Map.get(:description) |> to_string() |> String.trim() do
      "" -> nil
      description -> description
    end
  end

  # A step's Enabled switch: a button with the switch role (not a checkbox:
  # the cards sit inside the pipeline form, whose change event a checkbox
  # would also fire). It has no visible label: its accessible name says
  # which step it switches, and its tooltip what a click does.
  attr :index, :integer, required: true
  attr :step, :map, required: true
  attr :myself, :any, required: true

  defp step_enabled_switch(assigns) do
    assigns = assign(assigns, :enabled?, step_enabled?(assigns.step))

    ~H"""
    <button
      type="button"
      role="switch"
      id={"pipeline-step-#{@index}-enabled"}
      aria-checked={to_string(@enabled?)}
      aria-label={"Step #{@index + 1} enabled"}
      title={
        if @enabled?,
          do: "Enabled: click to disable this step",
          else: "Disabled: click to enable this step"
      }
      phx-click="toggle_step_enabled"
      phx-value-key={@step.key}
      phx-target={@myself}
      class="inline-flex items-center"
    >
      <span class={[
        "relative inline-flex h-4 w-7 shrink-0 rounded-full transition-colors",
        if(@enabled?, do: "bg-blue-600", else: "bg-gray-300 dark:bg-gray-600")
      ]}>
        <span class={[
          "absolute top-0.5 h-3 w-3 rounded-full bg-white shadow transition-transform",
          if(@enabled?, do: "translate-x-3.5", else: "translate-x-0.5")
        ]} />
      </span>
    </button>
    """
  end

  # The errors of each step's Id and Description fields, index =>
  # %{id: message | nil, description: message | nil}, only for a step with
  # one: the live check first, else what the last save was refused with.
  defp assign_field_errors(assigns) do
    %{steps: steps, step_errors: step_errors} = assigns
    id_errors = id_errors(steps)
    description_errors = description_errors(steps)

    field_errors =
      for index <- 0..(length(steps) - 1)//1,
          errors = %{
            id: Map.get(id_errors, index) || saved_error(step_errors, index, "id "),
            description:
              Map.get(description_errors, index) ||
                saved_error(step_errors, index, "description ")
          },
          errors.id || errors.description,
          into: %{},
          do: {index, errors}

    assign(assigns, :field_errors, field_errors)
  end

  defp field_error(field_errors, index, field),
    do: field_errors |> Map.get(index, %{}) |> Map.get(field)

  # A step's Id and Description fields, collapsed under a toggle
  # (`disclosure/1`) so a step shows its header (which names the step id)
  # and its settings; a section whose fields have an error is shown.
  attr :index, :integer, required: true
  attr :error?, :boolean, required: true
  slot :inner_block, required: true

  defp step_meta(assigns) do
    ~H"""
    <.disclosure
      id={"pipeline-step-#{@index}-meta"}
      label="Id & description"
      error?={@error?}
      class="mb-2"
    >
      {render_slot(@inner_block)}
    </.disclosure>
    """
  end

  @doc """
  A part of a step card behind a small chevron toggle, collapsed at first:
  the step's Id & description (`step_meta/1`) and a step editor's help
  (`Plugins.ScriptEditor`). The toggle flips `data-open` on the section
  (`<id>`) and `aria-expanded` on the button (`<id>-toggle`) with `JS`, on
  the client; LiveView keeps both through the re-render every edit brings.
  `error?` (the server's) shows the content whatever the toggle says, and a
  focused field inside keeps it shown while it is edited (`focus-within`
  on the content, `<id>-fields`, not the section: the toggle keeps focus
  after a click, and would hold it open). With `remember`, the
  `RememberCollapse` hook keeps the open or closed state per browser under
  that `localStorage` key and puts it back when the toggle is drawn.
  """
  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :error?, :boolean, default: false
  attr :remember, :string, default: nil
  attr :class, :string, default: nil
  slot :inner_block, required: true

  def disclosure(assigns) do
    ~H"""
    <div id={@id} data-error={@error? && "true"} class={["group/meta", @class]}>
      <div class="flex items-center justify-between gap-2">
        <button
          type="button"
          id={"#{@id}-toggle"}
          aria-controls={"#{@id}-fields"}
          aria-expanded={to_string(@error?)}
          phx-hook={@remember && "RememberCollapse"}
          data-remember={@remember}
          phx-click={
            JS.toggle_attribute({"data-open", "true"}, to: "##{@id}")
            |> JS.toggle_attribute({"aria-expanded", "true", "false"})
          }
          class="inline-flex items-center gap-1 text-xs font-medium text-gray-600 hover:text-gray-800 dark:text-gray-300 dark:hover:text-gray-100"
        >
          <.icon
            name="hero-chevron-right"
            class="w-3.5 h-3.5 transition-transform group-data-[open]/meta:rotate-90 group-data-[error]/meta:rotate-90"
          /> {@label}
        </button>
      </div>
      <div
        id={"#{@id}-fields"}
        class="hidden mt-1 group-data-[open]/meta:block group-data-[error]/meta:block focus-within:block"
      >
        {render_slot(@inner_block)}
      </div>
    </div>
    """
  end

  @doc """
  A step editor's direction (`<prefix>-direction`): labelled **Runs on**,
  with a note after it saying when that is, before the request is
  forwarded or before the response is returned. It reports through
  `event` on `target`, as the editor's own select did.
  """
  attr :prefix, :string, required: true
  attr :value, :string, required: true
  attr :event, :string, required: true
  attr :target, :any, required: true

  def direction_field(assigns) do
    ~H"""
    <div class="flex flex-wrap items-center gap-2">
      <label
        for={"#{@prefix}-direction"}
        class="text-xs font-medium text-gray-700 dark:text-gray-300"
      >
        Runs on
      </label>
      <select
        id={"#{@prefix}-direction"}
        name={"#{@prefix}-direction"}
        phx-change={@event}
        phx-target={@target}
        class="px-2 py-1 text-xs border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
      >
        <option value="request" selected={@value == "request"}>Request</option>
        <option value="response" selected={@value == "response"}>Response</option>
      </select>
      <span id={"#{@prefix}-direction-hint"} class="text-xs text-gray-500 dark:text-gray-300">
        {if @value == "response",
          do: "before the response is returned to the client",
          else: "before the request is forwarded upstream"}
      </span>
    </div>
    """
  end

  @doc """
  The toggle of a step editor's Configuration section (a Transform or
  Rewrite step's direction and list, a Script step's direction and code, a
  Configuration step's overrides), open at first: a chevron, and the inner
  block as its text. It flips `data-collapsed` on the section
  (`<id>`, which carries `group/code`) and `aria-expanded` on itself
  (`<id>-toggle`) with `JS`, on the client, so LiveView keeps both through
  the re-render every edit brings. The section's content (`<id>-content`)
  hides with `group-data-[collapsed]/code:hidden`.
  """
  attr :id, :string, required: true
  attr :aria_label, :string, default: nil
  attr :class, :string, default: nil
  slot :inner_block

  def section_toggle(assigns) do
    ~H"""
    <button
      type="button"
      id={"#{@id}-toggle"}
      aria-controls={"#{@id}-content"}
      aria-expanded="true"
      aria-label={@aria_label}
      phx-click={
        JS.toggle_attribute({"data-collapsed", "true"}, to: "##{@id}")
        |> JS.toggle_attribute({"aria-expanded", "false", "true"})
      }
      class={[
        "inline-flex items-center gap-1 text-xs font-medium text-gray-700 hover:text-gray-900 dark:text-gray-300 dark:hover:text-white",
        @class
      ]}
    >
      <.icon
        name="hero-chevron-right"
        class="w-3.5 h-3.5 transition-transform rotate-90 group-data-[collapsed]/code:rotate-0"
      />
      {render_slot(@inner_block)}
    </button>
    """
  end

  # A save error about a step's id ("id …", `Changes.ValidateSteps`) shows
  # under its Id field, one about its description ("description …") under
  # that field; the others under its settings.
  @own_field_prefixes ["id ", "description "]

  defp saved_error(step_errors, index, prefix) do
    step_errors
    |> Map.get(index, [])
    |> Enum.find(&String.starts_with?(&1, prefix))
    |> case do
      nil -> nil
      message -> sentence(message)
    end
  end

  # "id …" as a sentence: only the first letter changes.
  defp sentence(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest

  defp settings_errors(step_errors, index) do
    step_errors
    |> Map.get(index, [])
    |> Enum.reject(&String.starts_with?(&1, @own_field_prefixes))
  end

  # A step's Id field. Its own `phx-change` (`set_step_id`) inside the
  # pipeline form, which names the field in `_target`; save reads it from
  # the submitted form too.
  attr :index, :integer, required: true
  attr :step, :map, required: true
  attr :placeholder, :string, default: nil
  attr :error, :string, default: nil
  attr :myself, :any, required: true

  defp step_id_field(assigns) do
    assigns = assign(assigns, :max_length, Pipelines.Step.max_id_length())

    ~H"""
    <div class="mb-2">
      <label
        for={"pipeline-step-#{@index}-id"}
        class="block text-xs font-medium text-gray-600 dark:text-gray-300"
      >
        Id
      </label>
      <input
        type="text"
        id={"pipeline-step-#{@index}-id"}
        name={"step_id[#{@step.key}]"}
        value={@step.step_id}
        placeholder={@placeholder}
        maxlength={@max_length}
        autocomplete="off"
        spellcheck="false"
        phx-change="set_step_id"
        phx-target={@myself}
        phx-debounce="300"
        aria-invalid={to_string(@error != nil)}
        aria-describedby={@error && "pipeline-step-#{@index}-id-error"}
        class={[
          "mt-1 w-full px-2 py-1 text-sm font-mono border rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:text-white",
          if(@error,
            do: "border-red-500 dark:border-red-400",
            else: "border-gray-300 dark:border-gray-600"
          )
        ]}
      />
      <p
        :if={@error}
        id={"pipeline-step-#{@index}-id-error"}
        role="alert"
        class="mt-1 text-xs text-red-600 dark:text-red-400"
      >
        {@error}
      </p>
    </div>
    """
  end

  # A step's Description field, under its Id: `set_step_description`, as
  # the Id field.
  attr :index, :integer, required: true
  attr :step, :map, required: true
  attr :error, :string, default: nil
  attr :myself, :any, required: true

  defp step_description_field(assigns) do
    assigns = assign(assigns, :max_length, Pipelines.Step.max_description_length())

    ~H"""
    <div class="mb-2">
      <label
        for={"pipeline-step-#{@index}-description"}
        class="block text-xs font-medium text-gray-600 dark:text-gray-300"
      >
        Description <span class="font-normal text-gray-500 dark:text-gray-400">(optional)</span>
      </label>
      <textarea
        id={"pipeline-step-#{@index}-description"}
        name={"step_description[#{@step.key}]"}
        rows="2"
        maxlength={@max_length}
        phx-change="set_step_description"
        phx-target={@myself}
        phx-debounce="300"
        aria-invalid={to_string(@error != nil)}
        aria-describedby={@error && "pipeline-step-#{@index}-description-error"}
        class={[
          "mt-1 w-full px-2 py-1 text-sm border rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:text-white",
          if(@error,
            do: "border-red-500 dark:border-red-400",
            else: "border-gray-300 dark:border-gray-600"
          )
        ]}
      >{Phoenix.HTML.Form.normalize_value("textarea", @step.description)}</textarea>
      <p
        :if={@error}
        id={"pipeline-step-#{@index}-description-error"}
        role="alert"
        class="mt-1 text-xs text-red-600 dark:text-red-400"
      >
        {@error}
      </p>
    </div>
    """
  end

  @doc """
  The save errors of one step's settings, in a red box under the step's
  header (the pipeline editor renders it there, for every plugin), so the
  message is the first thing in the marked step, however long its editor.
  """
  attr :index, :integer, required: true
  attr :errors, :list, required: true

  def step_errors(assigns) do
    ~H"""
    <div
      :if={@errors != []}
      id={"pipeline-step-#{@index}-errors"}
      role="alert"
      class="mb-2 flex items-start gap-2 p-2 rounded border border-red-300 bg-red-50 text-sm text-red-800 dark:border-red-700 dark:bg-red-900/30 dark:text-red-200"
    >
      <.icon name="hero-exclamation-triangle" class="mt-0.5 h-4 w-4 shrink-0" />
      <ul class="space-y-1 break-words">
        <li :for={error <- @errors}>{error}</li>
      </ul>
    </div>
    """
  end

  # The entries of a stored step that traffic skips, under the step.
  attr :index, :integer, required: true
  attr :skipped, :list, required: true

  defp skipped_entries(assigns) do
    ~H"""
    <div
      :if={@skipped != []}
      id={"pipeline-step-#{@index}-skipped"}
      class="mt-2 text-xs text-amber-700 dark:text-amber-300"
    >
      <p>
        {length(@skipped)} {if length(@skipped) == 1,
          do: "entry is not applied",
          else: "entries are not applied"}: {Enum.join(@skipped, "; ")}
      </p>
      <p class="text-gray-500 dark:text-gray-300">
        The step's other entries apply. Fix or remove the entry to save a change to this step.
      </p>
    </div>
    """
  end

  defp step_state(id) do
    case Plugins.fetch(id) do
      {:ok, plugin} ->
        if Plugins.licensed?(plugin), do: {:ok, plugin}, else: {:unlicensed, plugin}

      :error ->
        :unavailable
    end
  end

  defp plugin_name(id) do
    case Plugins.fetch(id) do
      {:ok, plugin} -> plugin.__plugin__().name
      :error -> id
    end
  end

  # The time of the saved pipeline's copy of its linked exchange, while the
  # editor still links that exchange.
  defp linked_copy_at(given, linked_exchange_id) do
    if linked_exchange_id && Map.get(given, :source_exchange_id) == linked_exchange_id,
      do: Map.get(given, :linked_exchange_snapshot_at)
  end

  defp last_match_exchange_id({:ok, %{exchange_id: id}}) when is_binary(id), do: id
  defp last_match_exchange_id(_last_match), do: nil

  # The Linked Exchange box: markup and classes as the Mock/Spy editor's
  # (`TestsLive.Editor.basic_fields_section/1`), plus Link to last match.
  attr :linked_exchange_id, :string, default: nil
  attr :exchange_id_input, :string, default: ""
  attr :saved?, :boolean, required: true
  attr :last_match_exchange_id, :string, default: nil
  attr :myself, :any, required: true

  defp linked_exchange_box(assigns) do
    ~H"""
    <div
      id="pipeline-linked-exchange"
      class="bg-gray-50 dark:bg-gray-800 rounded-lg p-3 border border-gray-200 dark:border-gray-700"
    >
      <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-2">
        Linked Exchange
      </label>
      <%= if @linked_exchange_id do %>
        <div class="flex items-center gap-2 mb-2">
          <span
            id="pipeline-linked-exchange-id"
            class="text-sm text-gray-600 dark:text-gray-300 font-mono flex-1 truncate"
          >
            {@linked_exchange_id}
          </span>
          <button
            type="button"
            phx-hook="CopyContent"
            id={"copy-exchange-id-#{@linked_exchange_id}"}
            data-copy-text={@linked_exchange_id}
            class="inline-flex items-center p-1 text-gray-500 hover:text-gray-700 dark:text-gray-300 dark:hover:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700 rounded transition-colors duration-150"
            title="Copy exchange ID"
          >
            <.icon name="hero-clipboard-document" class="w-4 h-4" />
          </button>
        </div>
      <% else %>
        <p id="pipeline-linked-exchange-none" class="text-sm text-gray-500 dark:text-gray-300 mb-2">
          No exchange linked
        </p>
      <% end %>
      <div class="flex flex-col sm:flex-row gap-2">
        <%!-- Belongs to its own form (`form`), not the pipeline form it
          sits in: Enter here submits that one, which links the id as Update
          does, instead of saving the pipeline. --%>
        <input
          type="text"
          id="exchange_id_input"
          form="pipeline-linked-exchange-form"
          placeholder="Paste Exchange ID"
          value={@exchange_id_input}
          phx-change="set_exchange_id_input"
          phx-target={@myself}
          name="exchange_id"
          class="flex-1 px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-1 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
        />
        <div class="flex gap-2">
          <button
            type="button"
            id="pipeline-linked-exchange-update"
            phx-click="update_exchange_link"
            phx-target={@myself}
            class="flex-1 sm:flex-none px-3 py-1 text-sm bg-blue-600 text-white rounded hover:bg-blue-700 transition-colors"
          >
            Update
          </button>
          <button
            :if={@saved?}
            type="button"
            id="pipeline-linked-exchange-last-match"
            phx-click="link_last_match"
            phx-target={@myself}
            disabled={is_nil(@last_match_exchange_id)}
            title={
              if @last_match_exchange_id,
                do: "Link the exchange this pipeline last matched",
                else: "No match in the last hour"
            }
            class="flex-1 sm:flex-none px-3 py-1 text-sm bg-blue-600 text-white rounded hover:bg-blue-700 transition-colors whitespace-nowrap disabled:opacity-50 disabled:cursor-not-allowed disabled:hover:bg-blue-600"
          >
            Link to last match
          </button>
          <%= if @linked_exchange_id do %>
            <button
              type="button"
              id="pipeline-linked-exchange-clear"
              phx-click="clear_exchange_link"
              phx-target={@myself}
              data-confirm="Clear the link to this exchange? The preview and the step editors' suggestions will no longer use it."
              class="flex-1 sm:flex-none px-3 py-1 text-sm bg-gray-500 text-white rounded hover:bg-gray-600 transition-colors"
            >
              Clear
            </button>
          <% end %>
        </div>
      </div>
    </div>
    """
  end

  # The header row each editor column opens with: tall enough for the two
  # activity lines (linked exchange, last match), content at its foot, so
  # the first box of every column starts at the same height. It sticks to
  # the top of what scrolls the column, opaque on the modal's background:
  # under the editor heading (`top-12`, the heading's h-12) where the modal
  # body scrolls, at the top of the column where the column scrolls on its
  # own (xl with a preview; the colocated style sets `top: 0` there). z-10
  # keeps it over the content scrolling under it; the editor heading is
  # z-20, a select's list and CodeMirror's tooltips draw above both.
  defp column_header_class,
    do: "min-h-11 flex items-end gap-2 sticky top-12 z-10 bg-white dark:bg-gray-800"

  # The editor heading: stays at the top of the modal body while it scrolls.
  defp heading_row_class,
    do: "sticky top-0 z-20 h-12 mb-2 flex items-center gap-3 bg-white dark:bg-gray-800"

  # Collapsible columns. The `EditorColumns` hook on `#pipeline-editor`
  # keeps the collapsed set in its `data-collapsed` attribute (out of
  # patches, remembered per browser); the rules in `render/1`'s colocated
  # style decide, per breakpoint, which control shows and what the grids
  # look like. Both controls are spans with role="button", not buttons:
  # the Details and Pipeline columns sit inside the fieldset a read-only
  # member gets disabled, and a disabled fieldset disables every button
  # in it, so a <button> could not be pressed to collapse a column that
  # is only being read. Each control has a fixed aria-expanded: only the
  # one that matches the column's state is displayed.
  attr :column, :string, required: true
  attr :label, :string, required: true
  attr :icon, :string, required: true
  attr :class, :string, default: nil

  defp column_collapse(assigns) do
    ~H"""
    <span
      id={"pipeline-editor-collapse-#{@column}"}
      role="button"
      tabindex="0"
      data-editor-toggle={@column}
      data-editor-collapse={@column}
      aria-expanded="true"
      aria-controls={"pipeline-editor-#{@column}-content"}
      aria-label={"Collapse #{@label}"}
      title={"Collapse #{@label}"}
      class={[
        "shrink-0 items-center justify-center w-7 h-7 rounded cursor-pointer text-gray-500 hover:bg-gray-100 hover:text-gray-800 focus:outline-none focus-visible:ring-2 focus-visible:ring-blue-500 dark:text-gray-400 dark:hover:bg-gray-700 dark:hover:text-gray-100",
        @class
      ]}
    >
      <.icon name={@icon} class="w-4 h-4" />
    </span>
    """
  end

  attr :column, :string, required: true
  attr :label, :string, required: true
  attr :icon, :string, required: true

  defp column_strip(assigns) do
    ~H"""
    <span
      id={"pipeline-editor-expand-#{@column}"}
      role="button"
      tabindex="0"
      data-editor-toggle={@column}
      data-editor-strip={@column}
      aria-expanded="false"
      aria-controls={"pipeline-editor-#{@column}-content"}
      aria-label={"Expand #{@label}"}
      title={"Expand #{@label}"}
      class="sticky top-12 z-10 w-9 h-[min(24rem,calc(100dvh-20rem))] min-h-32 flex-col items-center gap-3 py-3 rounded-md border cursor-pointer border-gray-200 bg-gray-50 text-gray-600 hover:bg-gray-100 hover:text-gray-900 focus:outline-none focus-visible:ring-2 focus-visible:ring-blue-500 dark:border-gray-700 dark:bg-gray-800 dark:text-gray-300 dark:hover:bg-gray-700 dark:hover:text-white"
    >
      <.icon name={@icon} class="w-4 h-4 shrink-0" />
      <span class="text-xs font-medium tracking-wide [writing-mode:vertical-rl]">{@label}</span>
    </span>
    """
  end

  # The collapsible columns' rules (`column_collapse/1`, `column_strip/1`,
  # the EditorColumns hook). A component of its own so the <style> is the
  # template's top level: nested in markup, the formatter re-indents a
  # phx-no-format block on every run.
  defp editor_columns_style(assigns) do
    ~H"""
    <style :type={ReactiveProxyWeb.ColocatedCSS} phx-no-format>/* Collapsible editor columns (`column_collapse/1`, `column_strip/1`).
       * `data-collapsed` on #pipeline-editor is the EditorColumns hook's,
       * never every column. A collapsed column applies only
       * where it sits beside another one, so each rule below is bound to
       * the breakpoints of that layout; stacked, every column shows.
       * Columns: Details (settings and conditions), Pipeline (the steps),
       * Preview.
       * The Preview column is always there (empty without an exchange) and
       * the modal is "full" wide whatever is collapsed.
       *   Details | Pipeline (2fr | 3fr) above Preview from lg to xl, form | Preview
       *   from xl (Details over Pipeline in the form, or beside each other
       *   when Preview is collapsed), all three from 2xl.
       * Not in a layer: these must beat the grid utilities on the same
       * elements. 2.25rem is the strip's w-9; 6.5rem two strips, the
       * fieldset's gap-6 and the form column's pr-2. */
      [data-editor-collapse], [data-editor-strip] { display: none; }

      @media (64rem <= width < 80rem), (width >= 96rem) {
        #pipeline-editor [data-editor-collapse="details"],
        #pipeline-editor [data-editor-collapse="pipeline"] { display: inline-flex; }
      }

      @media (80rem <= width < 96rem) {
        #pipeline-editor[data-collapsed~="preview"] [data-editor-collapse="details"],
        #pipeline-editor[data-collapsed~="preview"] [data-editor-collapse="pipeline"] { display: inline-flex; }
        #pipeline-editor[data-collapsed~="preview"] #pipeline-editor-fields {
          grid-template-columns: minmax(0, 2fr) minmax(0, 3fr);
        }
      }

      /* Details and Pipeline, wherever they sit side by side. */
      @media (64rem <= width < 80rem), (width >= 96rem) {
        #pipeline-editor[data-collapsed~="details"] #pipeline-editor-fields {
          grid-template-columns: 2.25rem minmax(0, 1fr);
        }
        #pipeline-editor[data-collapsed~="pipeline"] #pipeline-editor-fields {
          grid-template-columns: minmax(0, 1fr) 2.25rem;
        }
        #pipeline-editor[data-collapsed~="details"][data-collapsed~="pipeline"] #pipeline-editor-fields {
          grid-template-columns: 2.25rem 2.25rem;
        }
        #pipeline-editor[data-collapsed~="details"] [data-editor-content="details"],
        #pipeline-editor[data-collapsed~="pipeline"] [data-editor-content="pipeline"] { display: none; }
        #pipeline-editor[data-collapsed~="details"] [data-editor-strip="details"],
        #pipeline-editor[data-collapsed~="pipeline"] [data-editor-strip="pipeline"] { display: flex; }
      }

      @media (80rem <= width < 96rem) {
        #pipeline-editor[data-collapsed~="preview"][data-collapsed~="details"] #pipeline-editor-fields {
          grid-template-columns: 2.25rem minmax(0, 1fr);
        }
        #pipeline-editor[data-collapsed~="preview"][data-collapsed~="pipeline"] #pipeline-editor-fields {
          grid-template-columns: minmax(0, 1fr) 2.25rem;
        }
        #pipeline-editor[data-collapsed~="preview"][data-collapsed~="details"] [data-editor-content="details"],
        #pipeline-editor[data-collapsed~="preview"][data-collapsed~="pipeline"] [data-editor-content="pipeline"] { display: none; }
        #pipeline-editor[data-collapsed~="preview"][data-collapsed~="details"] [data-editor-strip="details"],
        #pipeline-editor[data-collapsed~="preview"][data-collapsed~="pipeline"] [data-editor-strip="pipeline"] { display: flex; }
      }

      /* Preview, beside the form from xl; the form column follows. */
      @media (width >= 80rem) {
        #pipeline-editor [data-editor-collapse="preview"] { display: inline-flex; }
        #pipeline-editor[data-collapsed~="preview"] [data-editor-content="preview"] { display: none; }
        #pipeline-editor[data-collapsed~="preview"] [data-editor-strip="preview"] { display: flex; }
      }

      @media (width >= 96rem) {
        #pipeline-editor[data-collapsed~="details"] #pipeline-editor-with-preview,
        #pipeline-editor[data-collapsed~="pipeline"] #pipeline-editor-with-preview {
          grid-template-columns: minmax(0, 1fr) minmax(0, 1fr);
        }
        #pipeline-editor[data-collapsed~="details"][data-collapsed~="pipeline"] #pipeline-editor-with-preview {
          grid-template-columns: 6.5rem minmax(0, 1fr);
        }
      }

      /* After the 2xl rules: with the preview collapsed, the form takes the row. */
      @media (width >= 80rem) {
        #pipeline-editor[data-collapsed~="preview"] #pipeline-editor-with-preview {
          grid-template-columns: minmax(0, 1fr) 2.25rem;
        }
      }

      /* The last expanded column cannot be collapsed. */
      #pipeline-editor[data-collapsed~="details"][data-collapsed~="preview"] [data-editor-collapse="pipeline"],
      #pipeline-editor[data-collapsed~="pipeline"][data-collapsed~="preview"] [data-editor-collapse="details"],
      #pipeline-editor[data-collapsed~="details"][data-collapsed~="pipeline"] [data-editor-collapse="preview"] { display: none; }

    /* Where the form and the preview each scroll on their own, the
       column header rows and the strips stick to the top of their own
       column; below, under the editor heading (`top-12`). */
    @media (width >= 80rem) {
      #pipeline-editor [data-editor-header],
      #pipeline-editor [data-editor-strip] { top: 0; }
    }</style>
    """
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div
      id="pipeline-editor"
      class="mt-3"
      phx-hook="EditorColumns"
    >
      <.editor_columns_style />
      <div id="pipeline-editor-heading" class={heading_row_class()}>
        <h3 class="text-lg font-bold text-gray-900 dark:text-white">
          {cond do
            @read_only -> "Pipeline"
            @pipeline.id -> "Edit Pipeline"
            true -> "Create New Pipeline"
          end}
          <.help_link topic={:pipeline_editor} />
        </h3>
        <%= if @pipeline.id && ReactiveProxy.Licensing.feature_enabled?(:version_history) do %>
          <button
            type="button"
            phx-click="toggle_history"
            phx-target={@myself}
            class={[
              "inline-flex items-center px-2 py-1 text-xs font-medium rounded-md transition-colors",
              @show_history && "bg-indigo-100 text-indigo-700 dark:bg-indigo-900 dark:text-indigo-300",
              !@show_history &&
                "bg-gray-100 text-gray-600 hover:bg-gray-200 dark:bg-gray-700 dark:text-gray-300 dark:hover:bg-gray-600"
            ]}
          >
            <.icon name="hero-clock" class="w-3.5 h-3.5 mr-1" /> History
          </button>
        <% end %>
      </div>

      <p
        :if={@read_only}
        id="pipeline-editor-read-only-note"
        class="text-sm text-gray-600 dark:text-gray-300 mb-4"
      >
        Read-only: changing pipelines needs the tenant admin role.
      </p>

      <%= if @form_error do %>
        <div class="bg-red-50 border border-red-400 text-red-700 px-4 py-3 rounded mb-4">
          {@form_error}
        </div>
      <% end %>

      <%!-- The preview sits to the right of the form on wide screens, each
           column scrolling on its own so the preview stays in view while
           the form scrolls; below xl it stacks under the form. Without an
           exchange to preview against it holds an empty state. --%>
      <div
        id="pipeline-editor-with-preview"
        class="flex flex-col gap-6 xl:grid xl:grid-cols-[minmax(0,3fr)_minmax(0,2fr)] xl:items-start"
      >
        <div class="min-w-0 xl:max-h-[calc(100dvh-15rem)] xl:overflow-y-auto xl:pr-2">
          <%!-- The Linked Exchange box's own form, empty: its input sits in
            the pipeline form below and names this one, since forms cannot
            nest. --%>
          <form
            id="pipeline-linked-exchange-form"
            phx-submit="update_exchange_link"
            phx-target={@myself}
            class="hidden"
          >
          </form>
          <form
            id="pipeline-editor-form"
            phx-target={@myself}
            phx-change="validate"
            phx-submit="save"
            class="space-y-4"
          >
            <%!-- Two-column layout on large screens, single column on mobile.
             A fieldset so that one attribute disables every field and button
             in it for a member who may only read the pipeline. --%>
            <fieldset
              id="pipeline-editor-fields"
              disabled={@read_only}
              class={[
                "grid grid-cols-1 gap-6 min-w-0 border-0 p-0 m-0",
                "lg:grid-cols-[minmax(0,2fr)_minmax(0,3fr)] xl:grid-cols-1 2xl:grid-cols-[minmax(0,2fr)_minmax(0,3fr)]"
              ]}
            >
              <%!-- Left Column: Basic Fields + Conditions. Each column opens
                    with a header row of one height (`column_header_class/0`):
                    the source exchange and last match here, Steps beside
                    it, the preview selector in the third, so the boxes
                    under them start level. --%>
              <div id="pipeline-editor-column-details" data-editor-column="details" class="min-w-0">
                <.column_strip column="details" label="Details" icon="hero-chevron-double-right" />
                <div
                  id="pipeline-editor-details-content"
                  data-editor-content="details"
                  class="min-w-0 space-y-4"
                >
                  <div class={column_header_class()} data-editor-header>
                    <%!-- Read once the editor is connected. --%>
                    <.live_component
                      :if={@pipeline.id}
                      module={ReactiveProxyWeb.PipelinesLive.ActivityLinks}
                      id={"pipeline-editor-activity-#{@pipeline.id}"}
                      id_prefix="pipeline-editor-activity"
                      pipeline_id={@pipeline.id}
                      source_exchange_id={@linked_exchange_id}
                      copy_at={linked_copy_at(@given_pipeline, @linked_exchange_id)}
                      tenant_id={@tenant_id}
                      current_user={@current_user}
                    />
                    <.column_collapse
                      column="details"
                      class="ml-auto"
                      label="Details"
                      icon="hero-chevron-double-left"
                    />
                  </div>
                  <.linked_exchange_box
                    linked_exchange_id={@linked_exchange_id}
                    exchange_id_input={@exchange_id_input}
                    saved?={not is_nil(@pipeline.id)}
                    last_match_exchange_id={last_match_exchange_id(@last_match)}
                    myself={@myself}
                  />
                  <div>
                    <label
                      for="pipeline_name"
                      class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                    >
                      Name
                    </label>
                    <input
                      type="text"
                      id="pipeline_name"
                      name="pipeline[name]"
                      value={@form[:name].value}
                      required
                      class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                      placeholder="Enter pipeline name"
                    />
                  </div>

                  <div>
                    <label
                      for="pipeline_description"
                      class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                    >
                      Description (Optional)
                    </label>
                    <textarea
                      id="pipeline_description"
                      name="pipeline[description]"
                      rows="2"
                      class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                      placeholder="Enter pipeline description"
                    >{@form[:description].value}</textarea>
                  </div>

                  <div>
                    <label
                      for="pipeline_host_pattern"
                      class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                    >
                      Host Pattern
                    </label>
                    <input
                      type="text"
                      id="pipeline_host_pattern"
                      name="pipeline[host_pattern]"
                      value={@form[:host_pattern].value}
                      required
                      class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                      placeholder="*.example.com or localhost:8082"
                    />
                  </div>

                  <div>
                    <label
                      for="pipeline_priority"
                      class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                    >
                      Priority (lower = higher priority)
                    </label>
                    <input
                      type="number"
                      id="pipeline_priority"
                      name="pipeline[priority]"
                      value={@form[:priority].value}
                      min="1"
                      max="1000"
                      required
                      class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                      placeholder="100"
                    />
                  </div>

                  <.input
                    field={@form[:enabled]}
                    type="checkbox"
                    label="Enabled"
                  />

                  <div>
                    <.input
                      field={@form[:continue]}
                      type="checkbox"
                      label="Continue Processing"
                    />
                    <p class="mt-1 text-sm text-gray-500 dark:text-gray-300">
                      When enabled, matching pipelines with lower priority will also be evaluated and applied
                    </p>
                  </div>

                  <%!-- Labels Section --%>
                  <div class="border-t border-gray-200 dark:border-gray-700 pt-4">
                    <div class="flex items-center justify-between mb-3">
                      <h4 class="text-sm font-medium text-gray-700 dark:text-gray-300">
                        Labels
                      </h4>
                      <span class="text-xs text-gray-500 dark:text-gray-300">
                        Key-value pairs to organize and filter pipelines
                      </span>
                    </div>

                    <div class="space-y-2">
                      <div
                        :for={{key, value} <- Enum.sort(Map.get(@pipeline, :labels, %{}))}
                        class="flex items-center gap-2 p-2 bg-gray-50 dark:bg-gray-800 rounded"
                      >
                        <span class="text-sm font-medium text-gray-700 dark:text-gray-300 min-w-0 flex-shrink-0">
                          {key}:
                        </span>
                        <input
                          type="text"
                          name={"label_value_#{key}"}
                          value={value}
                          phx-blur="update_label_value"
                          phx-value-key={key}
                          phx-target={@myself}
                          class="flex-1 px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                        />
                        <button
                          type="button"
                          phx-click="remove_label"
                          phx-value-key={key}
                          phx-target={@myself}
                          class="text-red-600 hover:text-red-700 dark:text-red-400 dark:hover:text-red-300 flex-shrink-0"
                          aria-label={"Remove label #{key}"}
                        >
                          <.icon name="hero-trash" class="h-3 w-3" />
                        </button>
                      </div>

                      <%!-- Not a <form>: nesting forms is invalid HTML and would break
                      the parent pipeline form's submit. Track field values via phx-blur
                      and add the label with a phx-click button. --%>
                      <div class="flex items-center gap-2">
                        <input
                          type="text"
                          name="key"
                          value={@new_label_key}
                          phx-blur="update_new_label"
                          phx-value-field="key"
                          phx-target={@myself}
                          placeholder="Key (e.g., env)"
                          class="flex-1 px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                        />
                        <input
                          type="text"
                          name="value"
                          value={@new_label_value}
                          phx-blur="update_new_label"
                          phx-value-field="value"
                          phx-target={@myself}
                          placeholder="Value (e.g., prod)"
                          class="flex-1 px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                        />
                        <button
                          type="button"
                          phx-click="add_label"
                          phx-target={@myself}
                          class="inline-flex items-center px-3 py-1 text-xs font-medium rounded-md bg-blue-600 text-white hover:bg-blue-700 focus:outline-none focus:ring-2 focus:ring-blue-500"
                        >
                          <.icon name="hero-plus" class="w-3 h-3 mr-1" /> Add
                        </button>
                      </div>
                    </div>
                  </div>

                  <%!-- Conditions Section --%>
                  <div class="border-t border-gray-200 dark:border-gray-700 pt-4">
                    <div class="flex items-center justify-between mb-3">
                      <h4 class="text-sm font-medium text-gray-700 dark:text-gray-300">
                        Match Conditions
                      </h4>
                      <select
                        id="pipeline-add-condition-picker"
                        phx-change="add_condition"
                        phx-target={@myself}
                        name="condition_type"
                        aria-label="Add match condition"
                        class="px-2 py-1 text-xs border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                      >
                        <option value="">Add condition...</option>
                        <option :for={{label, value} <- @condition_types} value={value}>
                          {condition_picker_label(label, value)}
                        </option>
                      </select>
                    </div>

                    <div class="space-y-2">
                      <div
                        :for={{key, condition} <- Map.get(@pipeline, :conditions, %{})}
                        id={"pipeline-condition-#{key}"}
                        data-condition-type={condition["type"]}
                        class="p-2 bg-gray-50 dark:bg-gray-800 rounded"
                      >
                        <div class="flex items-center justify-between mb-2">
                          <span class="text-xs font-medium text-gray-700 dark:text-gray-300">
                            <%= case condition["type"] do %>
                              <% "path" -> %>
                                Path Pattern
                              <% "method" -> %>
                                Method
                              <% "protocol" -> %>
                                Protocol
                              <% "headers" -> %>
                                Headers
                              <% "query" -> %>
                                Query Parameters
                              <% "port" -> %>
                                Port
                              <% "client_ip" -> %>
                                Client IP
                              <% "proxy_user" -> %>
                                Proxy User
                              <% "request_body" -> %>
                                Request Body
                              <% "request_body_json" -> %>
                                Request Body JSON
                              <% "request_body_xml" -> %>
                                Request Body XML
                              <% _ -> %>
                                {condition["type"] || "Condition"}
                            <% end %>
                          </span>
                          <button
                            aria-label="Remove condition"
                            type="button"
                            phx-click="remove_condition"
                            phx-value-key={key}
                            phx-target={@myself}
                            class="text-red-600 hover:text-red-700 dark:text-red-400 dark:hover:text-red-300"
                          >
                            <.icon name="hero-trash" class="h-3 w-3" />
                          </button>
                        </div>

                        <%= case condition["type"] do %>
                          <% "method" -> %>
                            <div class="flex flex-wrap gap-2">
                              <div
                                :for={
                                  method <- [
                                    "GET",
                                    "POST",
                                    "PUT",
                                    "PATCH",
                                    "DELETE",
                                    "HEAD",
                                    "OPTIONS"
                                  ]
                                }
                                class="flex items-center"
                              >
                                <label class="flex items-center cursor-pointer">
                                  <input
                                    type="radio"
                                    name={"method_condition_#{key}"}
                                    value={method}
                                    checked={Map.get(condition, "value") == method}
                                    phx-click="update_condition"
                                    phx-value-key={key}
                                    phx-value-field="value"
                                    phx-value-value={method}
                                    phx-target={@myself}
                                    class="mr-1"
                                  />
                                  <span class="text-sm text-gray-700 dark:text-gray-300">{method}</span>
                                </label>
                              </div>
                            </div>
                          <% "protocol" -> %>
                            <div class="flex items-center space-x-2">
                              <label class="flex items-center">
                                <input
                                  type="radio"
                                  name={"protocol_condition_#{key}"}
                                  value="http"
                                  checked={Map.get(condition, "value") == "http"}
                                  phx-click="update_condition"
                                  phx-value-key={key}
                                  phx-value-field="value"
                                  phx-value-value="http"
                                  phx-target={@myself}
                                  class="mr-1"
                                /> HTTP
                              </label>
                              <label class="flex items-center">
                                <input
                                  type="radio"
                                  name={"protocol_condition_#{key}"}
                                  value="https"
                                  checked={Map.get(condition, "value") == "https"}
                                  phx-click="update_condition"
                                  phx-value-key={key}
                                  phx-value-field="value"
                                  phx-value-value="https"
                                  phx-target={@myself}
                                  class="mr-1"
                                /> HTTPS
                              </label>
                            </div>
                          <% "path" -> %>
                            <div>
                              <div class="text-xs text-gray-600 dark:text-gray-300 mb-1">
                                Pattern & Operator
                              </div>
                              <div class="flex space-x-2">
                                <input
                                  type="text"
                                  id={"pipeline-condition-#{key}-pattern"}
                                  phx-blur="update_condition"
                                  phx-value-key={key}
                                  phx-value-field="pattern"
                                  phx-target={@myself}
                                  value={Map.get(condition, "pattern", "")}
                                  placeholder="e.g., /api/* or /orders-sapi/v1/ping"
                                  class="flex-1 px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                                />
                                <select
                                  id={"pipeline-condition-#{key}-operator"}
                                  name={"operator_#{key}"}
                                  aria-label="Path match operator"
                                  phx-change="update_condition_operator"
                                  phx-target={@myself}
                                  value={Map.get(condition, "operator", "equals")}
                                  class="px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                                >
                                  <option
                                    value="equals"
                                    selected={Map.get(condition, "operator") == "equals"}
                                  >
                                    Equals
                                  </option>
                                  <option
                                    value="starts_with"
                                    selected={Map.get(condition, "operator") == "starts_with"}
                                  >
                                    Starts with
                                  </option>
                                  <option
                                    value="contains"
                                    selected={Map.get(condition, "operator") == "contains"}
                                  >
                                    Contains
                                  </option>
                                  <option
                                    value="regex"
                                    selected={Map.get(condition, "operator") == "regex"}
                                  >
                                    Regex
                                  </option>
                                </select>
                              </div>
                            </div>
                          <% "port" -> %>
                            <input
                              type="number"
                              phx-blur="update_condition"
                              phx-value-key={key}
                              phx-value-field="value"
                              phx-target={@myself}
                              value={Map.get(condition, "value", "")}
                              placeholder="e.g., 8080, 443"
                              class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                            />
                          <% "client_ip" -> %>
                            <div class="space-y-2">
                              <div class="grid grid-cols-2 gap-2">
                                <select
                                  aria-label="Client IP match operator"
                                  phx-change="update_condition"
                                  phx-value-key={key}
                                  phx-value-field="operator"
                                  phx-target={@myself}
                                  class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                                >
                                  <option
                                    value="equals"
                                    selected={Map.get(condition, "operator") == "equals"}
                                  >
                                    Equals
                                  </option>
                                  <option
                                    value="starts_with"
                                    selected={Map.get(condition, "operator") == "starts_with"}
                                  >
                                    Starts with
                                  </option>
                                  <option
                                    value="contains"
                                    selected={Map.get(condition, "operator") == "contains"}
                                  >
                                    Contains
                                  </option>
                                  <option
                                    value="regex"
                                    selected={Map.get(condition, "operator") == "regex"}
                                  >
                                    Regex
                                  </option>
                                  <option
                                    value="in_list"
                                    selected={Map.get(condition, "operator") == "in_list"}
                                  >
                                    In List
                                  </option>
                                </select>
                                <input
                                  type="text"
                                  phx-blur="update_condition"
                                  phx-value-key={key}
                                  phx-value-field="pattern"
                                  phx-target={@myself}
                                  value={Map.get(condition, "pattern", "")}
                                  placeholder="e.g., 192.168.1.100"
                                  class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                                />
                              </div>
                            </div>
                          <% "proxy_user" -> %>
                            <ProxyUserCondition.select
                              key={key}
                              value={Map.get(condition, "value")}
                              options={@proxy_user_options}
                              target={@myself}
                              class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                            />
                          <% "request_body" -> %>
                            <div class="flex space-x-2">
                              <select
                                id={"pipeline-condition-#{key}-operator"}
                                name={"operator_#{key}"}
                                aria-label="Request body match operator"
                                phx-change="update_condition_operator"
                                phx-target={@myself}
                                class="px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                              >
                                <option
                                  value="contains"
                                  selected={Map.get(condition, "operator", "contains") == "contains"}
                                >
                                  Contains
                                </option>
                                <option
                                  value="equals"
                                  selected={Map.get(condition, "operator") == "equals"}
                                >
                                  Equals (exact match)
                                </option>
                                <option
                                  value="regex"
                                  selected={Map.get(condition, "operator") == "regex"}
                                >
                                  Regex
                                </option>
                              </select>
                              <input
                                type="text"
                                id={"pipeline-condition-#{key}-value"}
                                aria-label="Text to match in the request body"
                                phx-blur="update_condition"
                                phx-value-key={key}
                                phx-value-field="value"
                                phx-target={@myself}
                                value={Map.get(condition, "value", "")}
                                placeholder="Text to match in request body"
                                class="flex-1 px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                              />
                            </div>
                          <% type when type in ["request_body_json", "request_body_xml"] -> %>
                            <div class="space-y-2">
                              <input
                                type="text"
                                id={"pipeline-condition-#{key}-#{body_path_field(type)}"}
                                aria-label={
                                  if type == "request_body_json",
                                    do: "JSON path",
                                    else: "XPath"
                                }
                                phx-blur="update_condition"
                                phx-value-key={key}
                                phx-value-field={body_path_field(type)}
                                phx-target={@myself}
                                value={Map.get(condition, body_path_field(type), "")}
                                placeholder={
                                  if type == "request_body_json",
                                    do: "JSON path (e.g., $.user.role)",
                                    else:
                                      "XPath (e.g., //user/@role or //*[local-name()='identifier'])"
                                }
                                class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                              />
                              <input
                                type="text"
                                id={"pipeline-condition-#{key}-expected_value"}
                                aria-label="Expected value"
                                phx-blur="update_condition"
                                phx-value-key={key}
                                phx-value-field="expected_value"
                                phx-target={@myself}
                                value={Map.get(condition, "expected_value", "")}
                                placeholder="Expected value (leave empty to check existence)"
                                class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono"
                              />
                            </div>
                          <% _ -> %>
                            <input
                              type="text"
                              phx-blur="update_condition"
                              phx-value-key={key}
                              phx-value-field={
                                if Map.get(condition, "type") == "port", do: "value", else: "pattern"
                              }
                              phx-target={@myself}
                              value={
                                Map.get(
                                  condition,
                                  if(Map.get(condition, "type") == "port",
                                    do: "value",
                                    else: "pattern"
                                  ),
                                  ""
                                )
                              }
                              placeholder={
                                case Map.get(condition, "type") do
                                  "headers" -> "e.g., Authorization"
                                  "query" -> "e.g., api_key"
                                  _ -> "Pattern"
                                end
                              }
                              class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                            />
                        <% end %>
                      </div>
                    </div>
                    <.pipeline_body_matching_note
                      conditions={Map.get(@pipeline, :conditions, %{})}
                      enabled={@body_matching_enabled}
                      max_bytes={@body_match_max_bytes}
                      tenant_id={@tenant_id}
                    />
                  </div>
                </div>
              </div>

              <%!-- Right Column: the steps --%>
              <div id="pipeline-editor-column-pipeline" data-editor-column="pipeline" class="min-w-0">
                <.column_strip column="pipeline" label="Pipeline" icon="hero-chevron-double-left" />
                <div
                  id="pipeline-editor-pipeline-content"
                  data-editor-content="pipeline"
                  class="min-w-0 space-y-4"
                >
                  <.pipeline_steps
                    steps={@steps}
                    stored_steps={Map.get(@pipeline, :steps) || []}
                    step_errors={@step_errors}
                    tenant_id={@tenant_id}
                    read_only={@read_only}
                    json_paths={@json_paths}
                    name_hints={@name_hints}
                    step_input?={not is_nil(@preview_exchange_id)}
                    myself={@myself}
                  />
                </div>
              </div>
            </fieldset>
          </form>
        </div>

        <aside
          id="pipeline-editor-preview-column"
          data-editor-column="preview"
          class="min-w-0 xl:max-h-[calc(100dvh-15rem)] xl:overflow-y-auto"
        >
          <.column_strip column="preview" label="Preview" icon="hero-chevron-double-left" />
          <div id="pipeline-editor-preview-content" data-editor-content="preview" class="min-w-0">
            <div class={[column_header_class(), "mb-4"]} data-editor-header>
              <PreviewPanel.selector
                :if={@pipeline.id && @preview_exchange_id}
                options={@preview_options}
                selected={@preview_kind}
                copy_at={@preview_copy_at}
                current_user={@current_user}
                target={@myself}
              />
              <.column_collapse
                column="preview"
                class="ml-auto"
                label="Preview"
                icon="hero-chevron-double-right"
              />
            </div>
            <ReactiveDetailsView.details_empty
              :if={is_nil(@preview_exchange_id)}
              id="pipeline-preview-empty"
              icon="hero-eye-slash"
              message={
                if @pipeline.id,
                  do:
                    "No exchange to preview against. Link an exchange in Details, or send a request this pipeline matches; a match from the last hour is used automatically.",
                  else: "Link an exchange in Details to preview the pipeline against it."
              }
              class="rounded-md border border-dashed border-gray-300 dark:border-gray-600 px-4"
            />
            <PreviewPanel.panel
              :if={@preview_exchange_id}
              exchange_id={@preview_exchange_id}
              preview={@preview}
              copy_at={@preview_copy_at}
              current_user={@current_user}
              descriptions={step_descriptions(@steps, Map.get(@pipeline, :steps))}
              target={@myself}
            />
          </div>
        </aside>
      </div>

      <%!-- Version History Panel --%>
      <%= if @show_history && Map.get(@pipeline, :id) && ReactiveProxy.Licensing.feature_enabled?(:version_history) do %>
        <div class="mt-6 border-t border-gray-200 dark:border-gray-700 pt-6">
          <.live_component
            module={ReactiveProxyWeb.Components.VersionHistory}
            id={"pipeline-history-#{Map.get(@pipeline, :id)}"}
            version_module={ReactiveProxy.Pipelines.Pipeline.Version}
            resource_id={Map.get(@pipeline, :id)}
            tenant_id={@tenant_id}
            resource_label="Pipeline"
            current_user={@current_user}
            can_restore={not @read_only}
          />
        </div>
      <% end %>
    </div>
    """
  end
end
