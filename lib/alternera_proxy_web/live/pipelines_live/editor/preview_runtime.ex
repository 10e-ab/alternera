defmodule AlterneraProxyWeb.PipelinesLive.Editor.PreviewRuntime do
  @moduledoc """
  The socket side of the pipeline editor's preview (`PipelinesLive.Editor`):
  the exchange it runs on (the last match, `assign_last_match/1`; the
  exchange the editor was opened from, `assign_opened_exchange/1`; the
  choice between them and the linked exchange, `assign_preview_target/1`),
  reading that exchange and the step editors' `json_paths` and Script
  starters from it, running the preview (`refresh_preview/2`, in the
  background for a large body), the steps' saved outputs and recorded
  calls, and what the render reads of a preview (`card_outputs/2`,
  `recorded_at/1`, `preview_upstream/1`). The rows the preview panel
  lists are worked out in `Editor.PreviewFields`. The editor's
  `handle_async/3` stays the callback and calls in here. It logs through
  `Editor.log/2`, so a level the editor's tests set for the editor covers
  it.

  ## The preview's exchange

  The preview (`PreviewPanel`) runs against the exchange the editor was
  opened from, the linked exchange or the pipeline's last match
  (`PipelinesLive.LastMatch`), whichever the selector names
  (`preview_choice`: "opened", "source" or "last"); without a choice, the
  opened exchange when there is one, else the linked exchange, else the
  last match.

  The opened exchange (`opened_from_exchange_id`, the page's `exchange=`
  param, which every Edit Pipeline link on an execution or an exchange
  carries through `PipelineExecutionComponents.pipeline_edit_path/4`) is
  checked once the editor connects, as Update checks a pasted id: an
  exchange the user can read in the tenant. It is preview-only: choosing it
  changes neither the link nor the draft. One the user cannot read is not
  offered; the Preview column says so in a line
  (`pipeline-preview-opened-unavailable`). One that is the linked exchange
  is not offered twice. While it differs from the linked exchange, the
  Connected Exchange box offers it under the box ("Opened from exchange …
  Link it", `link_opened_exchange`), which links it as Update does. The last match
  is read once, when the editor connects, and kept until Refresh with
  "Last match" selected. The preview runs when the editor opens and after
  every change; the exchange is read on the first run and kept, and
  Refresh reads it again. Once the saved linked exchange is no longer
  stored, the preview runs against the pipeline's copy of it
  (`linked_exchange_snapshot`). The exchange also gives the step editors
  their `json_paths` and `name_hints`, and Script steps their starter. A
  choice in the selector is sent to the page as
  `{:pipeline_editor_preview, choice}`.

  In the Workbench the editor tells its tab its draft
  (`{:pipeline_editor_draft, draft}`: `%{name, pipeline}` with
  `Editor.Save.preview_pipeline/2`, nil while the draft has no unsaved changes or the
  pipeline is not stored yet) and the ids of the pipelines its preview runs
  on the way out, once per change, and takes `called_drafts` (pipeline id
  => draft) from it: the drafts of the pipeline editors open beside it
  that its pipeline calls, at any depth, or that it runs inside
  (`Workbench.PipelineEditorItem.sync_called_drafts/2`). The preview runs
  those in place of the saved pipelines (`Preview`'s `:called_drafts`)
  and names them in a note (`pipeline-preview-called-drafts`,
  `pipeline-preview-wrapper-drafts`). On the
  Pipelines page it is given none, and calls run the saved pipelines.

  Under the header, a saved pipeline shows its linked exchange and its
  last match in the last day (`PipelinesLive.ActivityLinks`). The header
  shows the editor's own `last_match` (`editor_last_match`), the one the
  selector and Link to last match use, so the three agree. The refresh
  button after it (`pipeline-last-match-refresh`, `refresh_last_match`)
  reads the last match again; a preview on the last match runs again
  against it, any other stays where it is.

  A saved pipeline with no link still lists the linked exchange in the
  selector, disabled ("Linked exchange · none"); it is never chosen, and
  `preview=source` without a link falls back to the first offered option.
  """

  require Ash.Query

  import Phoenix.Component, only: [assign: 2, assign: 3]
  import Phoenix.LiveView, only: [connected?: 1, start_async: 3]

  alias AlterneraProxy.Partition.UUIDv7
  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Pipelines.ApiActions
  alias AlterneraProxy.Pipelines.BodySample
  alias AlterneraProxy.Pipelines.CallInputs
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.JsonPaths
  alias AlterneraProxy.Pipelines.PreviewInputs
  alias AlterneraProxy.Pipelines.PreviewUpstream
  alias AlterneraProxy.Pipelines.SavedStepOutputs
  alias AlterneraProxy.Pipelines.StepEditing
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxyWeb.PipelinesLive.Editor
  alias AlterneraProxyWeb.PipelinesLive.Editor.Draft
  alias AlterneraProxyWeb.PipelinesLive.Editor.PreviewFields
  alias AlterneraProxyWeb.PipelinesLive.Editor.Save
  alias AlterneraProxyWeb.PipelinesLive.Editor.SessionBridge
  alias AlterneraProxyWeb.PipelinesLive.EditorTree
  alias AlterneraProxyWeb.PipelinesLive.LastMatch
  alias AlterneraProxyWeb.PipelinesLive.NameHints
  alias AlterneraProxyWeb.PipelinesLive.PreviewPanel
  alias AlterneraProxyWeb.PipelinesLive.PreviewSetup
  alias AlterneraProxyWeb.PipelinesLive.TestsPanel

  @no_json_paths %{request: [], response: []}

  # Above this body size the preview runs in the background
  # (`background_preview?/2`).
  @background_preview_bytes 262_144

  @doc """
  The pipeline's last match, read once when the editor connects (a saved
  pipeline only) and kept until Refresh re-reads it.
  """
  def assign_last_match(socket) do
    pipeline_id = socket.assigns.pipeline.id

    cond do
      Map.has_key?(socket.assigns, :last_match) -> socket
      is_nil(pipeline_id) or not connected?(socket) -> assign(socket, :last_match, nil)
      true -> assign(socket, :last_match, fetch_last_match(socket))
    end
  end

  @doc "The pipeline's last match (`LastMatch.fetch/3`), read for the viewer."
  def fetch_last_match(socket) do
    %{pipeline: pipeline, current_user: user, tenant_id: tenant_id} = socket.assigns
    LastMatch.fetch(pipeline.id, user, tenant_id)
  end

  @doc """
  The exchange the editor was opened from (`opened_from_exchange_id`,
  the page's `exchange=`), checked once the editor connects as Update
  checks a pasted id, and again only when another one is given:
  `:opened_exchange` is nil (none given), `:pending` (not connected yet),
  `{:ok, id}`, or `:unavailable` (not an exchange the user can read in
  the tenant: not offered, the Preview column says so).
  """
  def assign_opened_exchange(socket) do
    requested = socket.assigns.opened_from_exchange_id

    cond do
      Map.has_key?(socket.assigns, :opened_exchange) and
          Map.get(socket.assigns, :opened_exchange_for) == requested ->
        socket

      is_nil(requested) ->
        socket
        |> assign(:opened_exchange, nil)
        |> assign(:opened_exchange_for, nil)

      not connected?(socket) ->
        socket
        |> assign(:opened_exchange, :pending)
        |> assign(:opened_exchange_for, :pending)

      true ->
        socket
        |> assign(:opened_exchange, check_opened_exchange(socket, requested))
        |> assign(:opened_exchange_for, requested)
    end
  end

  defp check_opened_exchange(socket, requested) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    with {:ok, uuid} <- cast_exchange_id(requested),
         {:ok, _exchange} <- readable_exchange(uuid, user, tenant_id) do
      {:ok, uuid}
    else
      {:error, message} ->
        Editor.log(
          :warning,
          "PipelinesLive.Editor does not offer the exchange #{pipeline_label(socket)} " <>
            "was opened from: #{message}"
        )

        :unavailable
    end
  end

  @doc "The exchange the editor was opened from, once it was checked readable; nil otherwise."
  def opened_exchange_id(%{opened_exchange: {:ok, id}}), do: id
  def opened_exchange_id(_assigns), do: nil

  # What the preview selector offers, in the order shown: the linked
  # exchange, the exchange the editor was opened from (unless it is the
  # linked one), then the last match when it ran on a recorded exchange. Each with its time,
  # the opened and the linked exchange's from its UUIDv7 id. A saved
  # pipeline with no link still lists the linked exchange, `disabled: true`
  # (shown greyed as "Linked exchange · none", never chosen).
  defp preview_options(assigns) do
    opened =
      case opened_exchange_id(assigns) do
        nil -> []
        id when id == assigns.linked_exchange_id -> []
        id -> [opened_option(assigns, id)]
      end

    linked =
      case {assigns.linked_exchange_id, assigns.pipeline.id} do
        {nil, nil} -> []
        {nil, _saved} -> [%{kind: :source, exchange_id: nil, at: nil, disabled: true}]
        {id, _} -> [%{kind: :source, exchange_id: id, at: exchange_time(id)}]
      end

    last =
      case assigns.last_match do
        {:ok, %{exchange_id: id, at: at}} when is_binary(id) ->
          [%{kind: :last, exchange_id: id, at: at}]

        _ ->
          []
      end

    linked ++ opened ++ last
  end

  defp exchange_time(exchange_id) do
    case UUIDv7.to_datetime(exchange_id) do
      {:ok, at} ->
        at

      {:error, reason} ->
        Editor.log(
          :warning,
          "Pipeline preview: no time in exchange id #{exchange_id}: #{inspect(reason)}"
        )

        nil
    end
  end

  # The flow's Selected execution reaches the editor as its opened exchange.
  defp opened_option(assigns, id) do
    %{
      kind: :opened,
      exchange_id: id,
      at: exchange_time(id),
      selection?: Map.get(assigns, :opened_is_selection, false)
    }
  end

  # The option the preview runs against: the one `preview_choice` names when it is
  # offered, else the first offered (the opened exchange, then the linked
  # exchange, then the last match), else none.
  defp chosen_option(options, requested) do
    kind =
      case requested do
        "opened" -> :opened
        "source" -> :source
        "last" -> :last
        _ -> nil
      end

    offered = Enum.reject(options, &Map.get(&1, :disabled, false))

    Enum.find(offered, &(&1.kind == kind)) ||
      Enum.find_value([:opened, :source, :last], fn kind ->
        Enum.find(offered, &(&1.kind == kind))
      end)
  end

  @doc """
  Settles which exchange the preview runs against. The exchange is read
  once per editor session (`:preview_exchange`, nil until the first run
  reads it) and kept; it is read again only for another exchange or on
  Refresh.
  """
  def assign_preview_target(socket) do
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
    |> assign(:recorded_calls, read_recorded_calls(socket.assigns, exchange_id))
    |> assign(:preview_exchange, nil)
    |> assign(:preview_copy_at, nil)
    |> assign(:preview, nil)
    |> assign(:preview_inputs, PreviewInputs.none())
    |> assign(:preview_input_edits, Editor.no_input_edits())
    |> assign(:preview_parameters, [])
    |> assign(:preview_parameters_for, nil)
    |> assign(:preview_parameter_edits, %{})
    |> assign(:preview_context, nil)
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

  @doc """
  The step editors' JSON paths: the preview exchange's, the response's
  taken from a call from the preview when the pipeline keeps one, since
  the response side runs on that body (a recording cut short has none).
  While sampling, the response's paths come from the sample, as the
  steps see it in the preview.
  The response's paths are kept with the key they were computed under
  (`response_paths_key/1`): reading a kept body's file and decoding a
  large body twice is work worth doing once per call, not per change.
  """
  def assign_json_paths(socket) do
    exchange_state = Map.get(socket.assigns, :preview_exchange)
    key = response_paths_key(socket)

    {response_paths, cache} =
      case Map.get(socket.assigns, :response_paths_cache) do
        {^key, paths} -> {paths, {key, paths}}
        _other -> response_paths(socket, exchange_state, key)
      end

    paths =
      case response_paths do
        nil -> json_paths(exchange_state)
        paths -> Map.put(json_paths(exchange_state), :response, paths)
      end

    socket
    |> assign(:response_paths_cache, cache)
    |> assign(:json_paths, paths)
  end

  # What the response's paths depend on: the exchange, the kept call (its
  # `ran_at` changes with every call) and the sampling in force.
  defp response_paths_key(socket) do
    kept = Map.get(socket.assigns[:step_outputs] || %{}, PreviewUpstream.key())

    {Map.get(socket.assigns, :preview_exchange_id), kept && Map.get(kept, "ran_at"),
     sample_opts(socket)}
  end

  defp response_paths(socket, exchange_state, key) do
    response =
      case called_body(socket) do
        {:ok, body} -> body
        _none -> recorded_response_text(exchange_state)
      end

    paths =
      case response && sampled_for_steps(socket, response) do
        body when is_binary(body) -> JsonPaths.paths(body)
        _none -> nil
      end

    {paths, {key, paths}}
  end

  # The larger of the recorded size and the text the exchange holds: a
  # row written without a size (an import, a copy) has only the text.
  defp recorded_response_size(exchange) do
    text =
      case Map.get(exchange, :response_text_body) do
        text when is_binary(text) -> byte_size(text)
        _none -> 0
      end

    case Map.get(exchange, :response_body_size) do
      n when is_integer(n) -> max(n, text)
      _none -> text
    end
  end

  defp recorded_response_text({:ok, exchange}), do: Map.get(exchange, :response_text_body)
  defp recorded_response_text(_state), do: nil

  # The body as the step editors take it: its sample while sampling is on
  # and it is large enough, the body otherwise.
  defp sampled_for_steps(socket, body) when is_binary(body) do
    case Map.get(socket.assigns, :preview_sampling) && sample_opts(socket) do
      %{} = opts ->
        case BodySample.sample(body, opts) do
          {:sampled, sample, _cut} -> sample
          :as_is -> body
        end

      _off ->
        body
    end
  end

  defp called_body(socket) do
    %{pipeline: pipeline, tenant_id: tenant_id} = socket.assigns

    with %{} = entry <- Map.get(socket.assigns[:step_outputs] || %{}, PreviewUpstream.key()),
         %{body: body} <-
           PreviewUpstream.saved_response(
             entry,
             PreviewUpstream.body_file(tenant_id, pipeline.id)
           ) do
      body
    end
  end

  @doc """
  The plugin's starter for the step `key`, built from its side's body as
  the enabled steps the walk visits before it leave it, run on the
  preview exchange with the preview's own body phase
  (`Pipelines.Preview.step_input/4`). `{:ok, starter}`
  (`Plugin.Provisional.Editing.starter/3`) or `{:none, why}`.
  """
  def step_input_starter(socket, sections, key, mode \\ :full_body, source \\ :step_input)

  # The exchange's body as recorded, for a step on its own side.
  def step_input_starter(socket, sections, key, mode, source)
      when source in [:request, :response] do
    side = Draft.side_atom(EditorTree.side_of(sections, key))
    field = if source == :request, do: :request_text_body, else: :response_text_body

    with {:ok, exchange} <- recorded_exchange(socket),
         body when is_binary(body) and body != "" <- Map.get(exchange, field),
         {:ok, starter} <- StepEditing.starter(plugin_at(sections, key), body, side, mode) do
      {:ok, starter}
    else
      {:none, why} -> {:none, why}
      _empty -> {:none, "the recorded #{source} body is empty or not stored as text"}
    end
  end

  def step_input_starter(socket, sections, key, mode, :step_input) do
    side = Draft.side_atom(EditorTree.side_of(sections, key))

    case step_input_pipeline(socket, sections, key) do
      {:ok, pipeline, exchange} ->
        with {:ok, body, _content_type} <-
               Pipelines.Preview.step_input(pipeline, exchange, side, sample: sample_opts(socket)),
             {:ok, starter} <- StepEditing.starter(plugin_at(sections, key), body, side, mode) do
          {:ok, starter}
        else
          {:error, reason} -> {:none, reason}
          :error -> {:none, "the #{side} body is empty"}
        end

      {:none, why} ->
        {:none, why}
    end
  end

  defp plugin_at(sections, key) do
    {:ok, %{plugin: plugin}, _list, _index} = EditorTree.find(sections, key)
    plugin
  end

  defp recorded_exchange(socket) do
    case socket.assigns.preview_exchange do
      {:ok, exchange} -> {:ok, exchange}
      _no_exchange -> {:none, "no exchange to preview against"}
    end
  end

  @doc """
  The pipeline a step's input is run on: the editor's, cut to the
  enabled steps the walk visits before the step `key`, with the preview
  exchange. `{:none, why}` without an exchange.
  """
  def step_input_pipeline(socket, sections, key) do
    case socket.assigns.preview_exchange do
      {:ok, exchange} ->
        section = EditorTree.section_of(sections, key)
        before = EditorTree.steps_before(sections, section, key)

        {:ok, Save.preview_pipeline(socket, truncated_sections(sections, section, before)),
         exchange}

      _no_exchange ->
        {:none, "no exchange to preview against"}
    end
  end

  # The sections a step of `section` sees run before it: the sections
  # above its own whole, its own cut to `before`, the ones below empty. A
  # Before step keeps the pivot, so the steps before it run on the request
  # as they do in the whole pipeline; an Implementation or After step has
  # what makes the response above it.
  defp truncated_sections(sections, section, before) do
    empty = Map.new(sections, fn {name, _list} -> {name, []} end)

    case section do
      "before" ->
        implementation =
          if EditorTree.pivot_index(sections),
            do: Map.get(sections, "implementation", []),
            else: []

        Map.merge(empty, %{"before" => before, "implementation" => implementation})

      "implementation" ->
        Map.merge(empty, %{
          "before" => Map.get(sections, "before", []),
          "implementation" => before
        })

      "after" ->
        Map.merge(empty, %{
          "before" => Map.get(sections, "before", []),
          "implementation" => Map.get(sections, "implementation", []),
          "after" => before
        })

      other ->
        Map.put(empty, other, before)
    end
  end

  @doc "A typed exchange id as a UUID (`{:ok, uuid}`), else `{:error, message}`, logged."
  def cast_exchange_id(exchange_id) do
    case Ecto.UUID.cast(exchange_id) do
      {:ok, uuid} ->
        {:ok, uuid}

      :error ->
        Editor.log(
          :warning,
          "PipelinesLive.Editor: #{inspect(exchange_id)} is not an exchange id"
        )

        {:error, "#{exchange_id} is not an exchange id"}
    end
  end

  @doc "The exchange `uuid` when `user` may read it in `tenant_id`, else `{:error, message}`, logged."
  def readable_exchange(uuid, user, tenant_id) do
    case Ash.get(HttpExchange, uuid, actor: user, tenant: tenant_id) do
      {:ok, exchange} ->
        {:ok, exchange}

      {:error, error} ->
        Editor.log(
          :warning,
          "PipelinesLive.Editor: exchange #{uuid} not found or not readable in tenant " <>
            "#{tenant_id}: #{inspect(error)}"
        )

        {:error, "No exchange with id #{uuid} is recorded for this tenant"}
    end
  end

  @doc "The pipeline as a log line names it: its id, or \"(new)\"."
  def pipeline_label(socket), do: "pipeline #{socket.assigns.pipeline.id || "(new)"}"

  @doc """
  A change to the draft outside an event (`handle_event/3` tells
  auto-test itself): a step editor's change, another client's
  operations. The preview runs again, and auto-test is told.
  """
  def draft_changed(socket), do: socket |> refresh_preview() |> TestsPanel.draft_changed()

  @doc """
  Re-runs the preview against the editor's current state, saved or not:
  on open and after every change to the fields, the conditions or the
  steps. The exchange is read on the first run only (`:preview_exchange`)
  and kept until another is chosen or Refresh; the result is masked on
  every run. Without an exchange to run against there is no preview.
  """
  def refresh_preview(socket, full? \\ false),
    do: socket |> run_preview(full?) |> SessionBridge.tell_draft()

  defp run_preview(socket, full?) do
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
              |> assign(:preview_inputs, load_preview_inputs(socket, exchange_id, copy_at))
              |> assign(
                :preview_recorded_outputs,
                load_recorded_outputs(socket, exchange_id, copy_at)
              )
              |> assign_json_paths()
              |> assign(:name_hints, NameHints.of_exchange(exchange, user, tenant_id))

            _loaded ->
              socket
          end

        socket = sync_preview_parameters(socket, exchange_id)
        exchange = socket.assigns.preview_exchange
        socket = assign(socket, :preview_large, large_response?(socket))

        cond do
          # A run is in flight: this change only marks it stale, whatever
          # the size, and the re-run that follows is the one that lands.
          socket.assigns.preview_running ->
            assign(socket, preview_stale: true, preview_stale_full: full?)

          background_preview?(socket, exchange) ->
            start_background_preview(socket, exchange, full?)

          true ->
            # A change previews on a sample again after a full run.
            socket = assign(socket, :preview_full, full?)
            opts = preview_opts(socket)

            preview =
              PreviewPanel.run(Save.preview_pipeline(socket), exchange, user, tenant_id, opts)

            assign(socket, :preview, preview)
        end
    end
  end

  # The inputs of the pipeline on the previewed exchange, read with it:
  # none for a pipeline not stored yet (no execution names it) or the copy
  # of a deleted exchange (its executions went with it).
  defp load_preview_inputs(_socket, _exchange_id, %DateTime{}), do: PreviewInputs.none()

  defp load_preview_inputs(socket, exchange_id, _copy_at) do
    %{pipeline: pipeline, form: form, current_user: user, tenant_id: tenant_id} = socket.assigns
    priority = Ecto.Changeset.get_field(form.source, :priority)
    PreviewSetup.load_inputs(exchange_id, pipeline.id, priority, user, tenant_id)
  end

  # The calls the steps that reach outside made on the exchange, theirs and
  # those of the pipelines they call (`ApiActions.recorded_outputs/4`): read
  # once with the exchange, they stand in for the steps with no saved
  # output. None for the copy of a deleted exchange: its executions went
  # with it.
  defp load_recorded_outputs(_socket, _exchange_id, %DateTime{}), do: %{}

  defp load_recorded_outputs(socket, exchange_id, _copy_at) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    PreviewSetup.load_recorded_outputs(
      Save.preview_pipeline(socket),
      exchange_id,
      user,
      tenant_id
    )
  end

  # The fields of the preview of a pipeline another calls (spec 059
  # FR-009), read again when what they come from changed: the declaration
  # as the editor holds it, or, for a pipeline declaring nothing, the
  # inputs its steps read. The copy of a deleted exchange has no
  # executions: the declaration's defaults alone.
  defp sync_preview_parameters(socket, exchange_id) do
    pipeline = PreviewFields.call_preview_pipeline(socket.assigns)

    source =
      case pipeline.parameters do
        [] -> {:reads, pipeline |> Map.take(Flow.keys()) |> CallInputs.refs()}
        parameters -> {:declared, parameters}
      end

    if source == socket.assigns.preview_parameters_for do
      socket
    else
      %{current_user: user, tenant_id: tenant_id} = socket.assigns
      exchange_id = if socket.assigns.preview_copy_at, do: nil, else: exchange_id

      socket
      |> assign(
        :preview_parameters,
        PreviewInputs.load_parameters(exchange_id, pipeline, user, tenant_id)
      )
      |> assign(:preview_parameters_for, source)
    end
  end

  # The options a preview run takes (`PreviewSetup.opts/4`, the flow
  # view's too): the sample, the inputs as typed over, and the pipelines
  # outside this one with their recorded variables.
  defp preview_opts(socket) do
    socket.assigns.preview_inputs
    |> PreviewSetup.opts(
      preview_input_values(socket),
      Map.get(socket.assigns, :preview_recorded_outputs, %{}),
      sample_opts(socket)
    )
    |> Keyword.put(
      :called_drafts,
      Map.new(called_drafts(socket.assigns), fn {id, d} -> {id, d.pipeline} end)
    )
  end

  # The drafts the Workbench gave this preview (`called_drafts`, pipeline
  # id => `%{name, pipeline, role}`): of the pipelines it calls (`:call`)
  # and of those it runs inside (`:wrapper`); none on the Pipelines page.
  defp called_drafts(assigns), do: Map.get(assigns, :called_drafts) || %{}

  @doc """
  Their names by role, for the preview's note.
  """
  def draft_names(assigns, role) do
    for(%{role: ^role, name: name} <- Map.values(called_drafts(assigns)), do: name)
    |> Enum.sort()
  end

  # What the preview runs with (`Preview`'s `:inputs`): the recorded values
  # with the ones typed over them that read back (`PreviewInputs.parse/2`),
  # and a caller's values for a pipeline previewed as a call.
  defp preview_input_values(socket) do
    values = recorded_input_values(socket)

    values =
      case PreviewFields.preview_context_values(socket.assigns) do
        context when map_size(context) == 0 -> values
        context -> Map.put(values, :context, context)
      end

    case PreviewFields.preview_call(socket.assigns) do
      nil -> values
      call -> Map.put(values, :call, call)
    end
  end

  defp recorded_input_values(socket) do
    %{preview_inputs: inputs, preview_input_edits: edits} = socket.assigns

    parsed =
      Map.new(edits, fn {group, typed} ->
        recorded = Map.new(Map.fetch!(inputs, group), &{&1.name, &1.value})

        values =
          for {name, text} <- typed,
              Map.has_key?(recorded, name),
              {:ok, value} <- [PreviewInputs.parse(text, Map.fetch!(recorded, name))],
              into: %{},
              do: {name, value}

        {group, values}
      end)

    PreviewInputs.values(inputs, parsed)
  end

  # What the preview samples (`Preview`'s `:sample`): the editor session's
  # sampling settings, none while they are off or for a full run.
  defp sample_opts(%{assigns: %{preview_full: true}}), do: nil
  defp sample_opts(%{assigns: %{preview_sampling: %{enabled: false}}}), do: nil

  defp sample_opts(%{assigns: %{preview_sampling: sampling}}),
    do: %{max_items: sampling.max_items, max_bytes: sampling.max_kb * 1024}

  defp sample_opts(_socket), do: nil

  @doc "The preview's body sampling before the user changes it: on, at `BodySample`'s defaults."
  def default_sampling,
    do: %{
      enabled: true,
      max_items: BodySample.default_max_items(),
      max_kb: div(BodySample.default_max_bytes(), 1024)
    }

  # Whether the response the preview runs on is over the sampling size
  # (`BodySample.threshold_bytes/0`). The sampling control is shown only then.
  defp large_response?(socket),
    do: response_size(socket) > BodySample.threshold_bytes()

  # The size of the response the preview runs on: a call kept from the
  # preview when there is one, else the recorded one (`recorded_response_size/1`),
  # none for a recording that kept only part of the body: the preview runs
  # no body step on that (`Proxy.RecordedBody`'s `:truncated`), so there is
  # nothing to sample until Call upstream now gets the whole answer.
  defp response_size(socket) do
    case kept_response_size(socket) do
      n when is_integer(n) ->
        n

      _none ->
        case socket.assigns[:preview_exchange] do
          {:ok, %{response_is_truncated: true}} -> 0
          {:ok, exchange} -> recorded_response_size(exchange)
          _state -> 0
        end
    end
  end

  # The size of a called response's kept body, nil without one.
  defp kept_response_size(socket) do
    get_in(socket.assigns, [
      Access.key(:step_outputs, %{}),
      PreviewUpstream.key(),
      "record",
      "response",
      "body",
      "size"
    ])
  end

  # A preview against a body over `@background_preview_bytes` (the
  # exchange's request or response, or a call kept from the preview) runs
  # in the background (`start_async(:preview, …)`), so typing and the other
  # events never wait for it; `preview_running` shows the panel's
  # indicator. A change while one runs only marks the result stale
  # (`preview_stale`), and one more run with the editor as it then is
  # follows when it ends. A smaller one runs in the event, as before.
  defp background_preview?(socket, {:ok, exchange}) do
    [Map.get(exchange, :request_body_size), response_size(socket)]
    |> Enum.any?(&(is_integer(&1) and &1 > @background_preview_bytes))
  end

  defp background_preview?(_socket, _exchange), do: false

  # Each run carries the generation it started under; a result from an
  # older generation (a run that was in flight when the exchange or the
  # outputs changed) is dropped in `handle_async`.
  defp start_background_preview(socket, exchange, full?) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns
    socket = assign(socket, :preview_full, full?)
    opts = preview_opts(socket)
    pipeline = Save.preview_pipeline(socket)
    generation = socket.assigns.preview_generation + 1

    socket
    |> assign(preview_running: true, preview_stale: false, preview_generation: generation)
    |> start_async(:preview, fn ->
      # A step past its timeout is stopped with this task
      # (`Pipelines.StepWatchdog`): `handle_async` marks the preview failed.
      Pipelines.StepWatchdog.enable()
      {generation, PreviewPanel.run(pipeline, exchange, user, tenant_id, opts)}
    end)
  end

  @doc """
  A background preview has answered: the editor is no longer waiting,
  and a change made meanwhile (`preview_stale`) runs the preview once
  more on the editor as it now is.
  """
  def background_preview_done(socket) do
    socket = assign(socket, :preview_running, false)

    if socket.assigns.preview_stale,
      do: refresh_preview(socket, socket.assigns.preview_stale_full),
      else: socket
  end

  @doc "A step's Run, Forget or Use the recorded call that failed: logged, and its message (`run_error`) on the step's card."
  def run_step_failed(socket, step_id, what, error) do
    Editor.log(
      :error,
      "PipelinesLive.Editor: failed to #{what} step #{step_id} of #{pipeline_label(socket)}: " <>
        inspect(error)
    )

    assign(socket, :run_error, %{step_id: step_id, message: run_error_message(error)})
  end

  defp run_error_message(%Ash.Error.Forbidden{}),
    do: "Only someone who may edit this pipeline can run its steps or change their outputs."

  defp run_error_message(error), do: Save.format_error(error)

  @doc "The steps' saved outputs read again, with the JSON paths and the preview that follow from them."
  def reload_step_outputs(socket) do
    socket
    |> assign(:step_outputs, read_step_outputs(socket.assigns.pipeline, %{}, socket))
    |> assign_json_paths()
    |> refresh_preview()
  end

  @doc """
  The outputs the pipeline saved of its steps' runs
  (`Pipelines.SavedStepOutputs`), a private attribute the page's read does not
  select. A new pipeline has none.
  """
  def read_step_outputs(%{id: id}, assigns, socket) when is_binary(id) do
    user = Map.get(assigns, :current_user) || socket.assigns[:current_user]
    tenant_id = Map.get(assigns, :tenant_id) || socket.assigns[:tenant_id]

    Pipelines.Pipeline
    |> Ash.Query.filter(id == ^id)
    |> Ash.Query.select([:step_outputs])
    |> Ash.read_one(actor: user, tenant: tenant_id)
    |> case do
      {:ok, %{step_outputs: %{} = outputs}} ->
        outputs

      {:ok, _none} ->
        %{}

      {:error, error} ->
        Editor.log(
          :error,
          "PipelinesLive.Editor: failed to read the step outputs of pipeline #{id}: " <>
            inspect(error)
        )

        %{}
    end
  end

  # A new pipeline has only what the editor holds of an upstream call.
  def read_step_outputs(_pipeline, _assigns, socket),
    do: Map.get(socket.assigns, :unsaved_outputs) || %{}

  # The calls the pipeline's steps made when the preview's exchange went
  # through it on live traffic, for "Use the recorded call".
  defp read_recorded_calls(%{pipeline: %{id: id}} = assigns, exchange_id)
       when is_binary(id) and is_binary(exchange_id),
       do: ApiActions.recorded_calls(id, exchange_id, assigns.current_user, assigns.tenant_id)

  defp read_recorded_calls(_assigns, _exchange_id), do: %{}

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

  defp load_copy(pipeline_id, exchange_id, user, tenant_id),
    do: PreviewSetup.linked_copy(pipeline_id, exchange_id, user, tenant_id)

  @doc """
  The recorded response the upstream node says is in use: its status (the
  response side's before) and when the exchange was recorded.
  """
  def recorded_status({:ok, %{response: %{before: %{status: status}}}}), do: status
  def recorded_status(_preview), do: nil

  @doc """
  A recorded response body the recording kept only part of, while On
  send runs on the recording (`Preview`'s `cut_bodies`): the bytes kept,
  the size it had, and the host and tenant for how to record it whole;
  nil otherwise.
  """
  def recorded_cut({:ok, %{cut_bodies: %{response: cut}} = result}, {:ok, exchange}) do
    kept =
      case Map.get(exchange, :response_text_body) do
        text when is_binary(text) -> byte_size(text)
        _none -> 0
      end

    %{
      kept: kept,
      size: recorded_response_size(exchange),
      host: cut.host,
      tenant_id: Map.get(result, :tenant_id)
    }
  end

  def recorded_cut(_preview, _exchange), do: nil

  @doc "When the previewed exchange was recorded: its request time, else when it was stored; nil without one."
  def recorded_at({:ok, exchange}),
    do: Map.get(exchange, :requested_at) || Map.get(exchange, :inserted_at)

  def recorded_at(_exchange), do: nil

  @doc """
  The preview's upstream node, nil before a preview has run.
  """
  def preview_upstream({:ok, %{upstream: %{} = upstream}}), do: upstream
  def preview_upstream(_preview), do: nil

  @doc """
  Each run step's saved output for its card, `step id => shown output`
  (`SavedStepOutputs.shown/2`): as the last preview run judged it (stale or
  not), across the request, response and body steps; a stored entry the
  preview did not reach (or before it ran) without a stale verdict.
  """
  def card_outputs(preview, step_outputs) do
    stored =
      (step_outputs || %{})
      |> Map.delete(PreviewUpstream.key())
      |> Map.new(fn {step_id, entry} ->
        {step_id, entry |> SavedStepOutputs.shown(%{}) |> Map.put(:stale?, nil)}
      end)

    Map.merge(stored, previewed_outputs(preview))
  end

  defp previewed_outputs({:ok, result}) do
    [
      Map.get(result, :request_outcomes),
      result |> Map.get(:response) |> outcomes_of(),
      result |> Map.get(:bodies, %{}) |> Map.get(:request) |> outcomes_of(),
      result |> Map.get(:bodies, %{}) |> Map.get(:response) |> outcomes_of()
    ]
    |> Enum.flat_map(&List.wrap/1)
    |> Enum.reduce(%{}, fn
      %{id: id, summary: %{saved_output: %{} = saved}}, acc when is_binary(id) ->
        Map.put_new(acc, id, saved)

      _outcome, acc ->
        acc
    end)
  end

  defp previewed_outputs(_preview), do: %{}

  defp outcomes_of(%{outcomes: outcomes}) when is_list(outcomes), do: outcomes
  defp outcomes_of(_none), do: []

  @doc "The exchange a last match ran on (`fetch_last_match/1`), nil without one."
  def last_match_exchange_id({:ok, %{exchange_id: id}}) when is_binary(id), do: id
  def last_match_exchange_id(_last_match), do: nil
end
