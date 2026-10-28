defmodule AlterneraProxyWeb.PipelinesLive.FlowState do
  @moduledoc """
  What the flow view of a pipeline shows, read once: the pipeline's flow
  (`PipelinesLive.FlowGraph`), the pipelines that may wrap it
  (`Pipelines.Nesting.wrappers/2`, outermost first, each with its own
  flow), the names of the pipelines its Call steps run, and what the
  viewer has picked (the step whose details are open, whether the wrappers
  are drawn). The flow page (`PipelinesLive.Flow`) and the Workbench's flow
  tab (`Workbench.PipelineFlowItem`) both hold one and draw it with
  `PipelinesLive.FlowComponents`.

  The wrappers are the save's static answer: a `:matches` wrapper takes
  every request this pipeline takes, a `:may_match` one some of them (a
  header or query condition, a regex). Which actually run is the request's
  (`Pipelines.Runner`).
  """

  require Ash.Query
  require Logger

  alias AlterneraProxy.Accounts.EffectiveRole
  alias AlterneraProxy.Editing.Document
  alias AlterneraProxy.Editing.Session
  alias AlterneraProxy.Editing.Sessions
  alias AlterneraProxy.Partition.UUIDv7
  alias AlterneraProxy.Pipelines.ExchangeExecutions
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Nesting
  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Revisions
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxyWeb.Components.ExchangeChanges
  alias AlterneraProxyWeb.PipelinesLive.FlowGraph
  alias AlterneraProxyWeb.PipelinesLive.LastMatch
  alias AlterneraProxyWeb.PipelinesLive.PreviewSetup
  alias AlterneraProxyWeb.PipelineWriteAccess

  @type wrapper :: %{
          pipeline: map(),
          class: :matches | :may_match,
          scope: String.t(),
          flow: FlowGraph.t()
        }
  @typedoc """
  The exchange the Preview tab shows, chosen as the editor's preview
  chooses it: the exchange the flow was opened from (`:opened`, the
  editor's preview exchange or an exchange's executions, `build/3`'s
  `exchange:`), else the pipeline's linked exchange (`:source`), else its
  last match in the hour (`:last`); and every execution recorded for it,
  read once (`ExchangeExecutions.load/3`), the wrappers' among them.
  """
  @type preview :: %{
          kind: :opened | :source | :last,
          exchange_id: String.t(),
          at: DateTime.t() | nil,
          exchange: term(),
          executions: [struct()]
        }

  @typedoc """
  A Call step's callee drawn inside it (the Called pipelines switch):
  the called pipeline, its flow under a scope of its own (`"c0"`, …, one
  per Call step, so a pipeline called twice is drawn twice), and the
  order it was found in (a caller before its callees).
  """
  @type call_frame :: %{pipeline: map(), scope: String.t(), flow: FlowGraph.t(), index: integer()}

  @typedoc """
  The saved state a flow opened at a revision draws (`read_revision/5`):
  the revision asked for (`number`), the pipeline's revision now
  (`current`, nil when it was deleted), when that save happened
  (`saved_at`), and `missing?` when no version holds the revision and the
  flow shows the pipeline as it is now instead. While `number` is
  `current` the flow is the ordinary one; once a save moves the pipeline
  on, it stays at `number` (`refresh/2`) and is read only
  (`historical?/1`).
  """
  @type revision :: %{
          number: pos_integer(),
          current: pos_integer() | nil,
          saved_at: DateTime.t() | nil,
          missing?: boolean()
        }

  @type t :: %{
          pipeline: map(),
          tenant_id: String.t(),
          flow: FlowGraph.t(),
          wrappers: [wrapper()],
          called: %{String.t() => String.t()},
          can_write?: boolean(),
          show_wrappers?: boolean(),
          draft: %{session: pid(), client_id: String.t(), dirty?: boolean()} | nil,
          details_tab: :configuration | :preview,
          calls: %{String.t() => call_frame()},
          show_calls?: boolean(),
          last_match: {:ok, map()} | :none | :error | nil,
          preview_choice: :opened | :source | :last | nil,
          drawn_from: map(),
          opened_exchange_id: String.t() | nil,
          preview: preview() | :none | nil,
          selected: FlowGraph.view_node() | nil,
          deleted?: boolean(),
          follow_timer: reference() | nil,
          revision: revision() | nil
        }

  @doc """
  Reads pipeline `id` as `user` in `tenant_id` and builds its state.
  `{:error, :not_found}` when there is none the user may read there.
  """
  @spec read(String.t(), term(), String.t() | nil, keyword()) :: {:ok, t()} | {:error, term()}
  def read(id, user, tenant_id, opts \\ []) do
    case Ash.get(Pipeline, id, actor: user, tenant: tenant_id) do
      {:ok, pipeline} ->
        {:ok, build(pipeline, user, opts)}

      {:error, error} ->
        if not_found?(error) do
          {:error, :not_found}
        else
          Logger.error("Pipeline flow: failed to read pipeline #{id}: #{inspect(error)}")
          {:error, error}
        end
    end
  end

  @doc """
  Pipeline `id` as it was at `revision` (`Pipelines.Revisions`), read as
  `user` in `tenant_id`: what an exchange's pipeline ran as, so its flow is
  the one that ran and not the one saved since. At the pipeline's current
  revision this is `read/4`. Otherwise the flow is read only: no draft, no
  step edits, and a save of the pipeline does not redraw it. With
  `exchange:` the wrappers and callees are drawn at the revisions that
  exchange recorded for them too (`applied_pipeline_revisions`), the
  others as they are now.

  A deleted pipeline is drawn from its versions when `user` may read the
  tenant (`deleted?`). A revision no version holds (a pipeline saved before
  its versions were kept) draws the pipeline as it is now, with `missing?`.
  `{:error, :not_found}` when there is neither.
  """
  @spec read_revision(String.t(), pos_integer(), term(), String.t() | nil, keyword()) ::
          {:ok, t()} | {:error, term()}
  def read_revision(id, revision, user, tenant_id, opts \\ []) do
    case Ash.get(Pipeline, id, actor: user, tenant: tenant_id) do
      {:ok, %{revision: ^revision} = pipeline} ->
        marker = %{number: revision, current: revision, saved_at: nil, missing?: false}
        revisions = exchange_revisions(Keyword.get(opts, :exchange), user, pipeline.tenant_id)
        {:ok, build(pipeline, user, Keyword.merge(opts, revision: marker, revisions: revisions))}

      {:ok, pipeline} ->
        at_revision(id, revision, pipeline, user, pipeline.tenant_id, opts)

      {:error, error} ->
        cond do
          not not_found?(error) ->
            Logger.error("Pipeline flow: failed to read pipeline #{id}: #{inspect(error)}")
            {:error, error}

          is_binary(tenant_id) and EffectiveRole.at_least?(user, tenant_id, :log_viewer) ->
            at_revision(id, revision, nil, user, tenant_id, opts)

          true ->
            {:error, :not_found}
        end
    end
  end

  # The pipeline at `revision` drawn from its version; `live` is the
  # pipeline as it is now, nil when it was deleted.
  defp at_revision(id, revision, live, user, tenant_id, opts) do
    case Revisions.fetch(tenant_id, id, revision) do
      {:ok, pipeline, saved_at} ->
        marker = %{
          number: revision,
          current: live && live.revision,
          saved_at: saved_at,
          missing?: false
        }

        revisions = exchange_revisions(Keyword.get(opts, :exchange), user, tenant_id)

        state =
          build(pipeline, user, Keyword.merge(opts, revision: marker, revisions: revisions))

        {:ok, %{state | deleted?: is_nil(live)}}

      {:error, :not_found} when not is_nil(live) ->
        marker = %{number: revision, current: live.revision, saved_at: nil, missing?: true}
        {:ok, build(live, user, Keyword.put(opts, :revision, marker))}

      {:error, :not_found} ->
        {:error, :not_found}

      {:error, error} ->
        {:error, error}
    end
  end

  # The revisions exchange `id` recorded for the pipelines that ran on it,
  # `%{}` without one (or when it cannot be read, which is logged).
  defp exchange_revisions(id, user, tenant_id) when is_binary(id) do
    case Ash.get(HttpExchange, id, actor: user, tenant: tenant_id) do
      {:ok, exchange} ->
        Map.get(exchange, :applied_pipeline_revisions) || %{}

      {:error, error} ->
        Logger.warning(
          "Pipeline flow: the pipeline revisions of exchange #{id} not read, its wrappers " <>
            "and callees are drawn as they are now: #{inspect(error)}"
        )

        %{}
    end
  end

  defp exchange_revisions(_id, _user, _tenant_id), do: %{}

  @doc "The state of a pipeline already read, as `user` sees it."
  @spec build(map(), term(), keyword()) :: t()
  def build(pipeline, user, opts \\ []) do
    tenant_id = pipeline.tenant_id
    revision = Keyword.get(opts, :revision)
    # A revision that is not the saved one is read only: nobody edits it.
    historical? = historical?(revision)
    draft = if historical?, do: nil, else: open_draft(pipeline, user)
    drawn_from = if draft, do: draft.document, else: pipeline
    flow = FlowGraph.build(drawn_from)

    others =
      pipeline
      |> tenant_pipelines(user)
      |> at_revisions(Keyword.get(opts, :revisions, %{}), tenant_id)

    wrappers =
      pipeline
      |> Nesting.wrappers(others)
      |> Enum.with_index()
      |> Enum.map(fn {%{pipeline: wrapper, class: class}, index} ->
        scope = "w#{index}"

        %{
          pipeline: wrapper,
          class: class,
          scope: scope,
          flow: FlowGraph.build(wrapper, scope: scope)
        }
      end)

    {calls, called} = calls_and_called(pipeline, flow, wrappers, others, user)

    state = %{
      pipeline: pipeline,
      tenant_id: tenant_id,
      flow: flow,
      wrappers: wrappers,
      called: called,
      can_write?:
        not historical? and
          PipelineWriteAccess.granted?(PipelineWriteAccess.check(user, tenant_id)),
      show_wrappers?: false,
      selected: nil,
      deleted?: false,
      draft: draft && Map.delete(draft, :document),
      details_tab: :configuration,
      preview: nil,
      calls: calls,
      show_calls?: false,
      opened_exchange_id: Keyword.get(opts, :exchange),
      last_match: nil,
      preview_choice: nil,
      drawn_from: drawn_from,
      follow_timer: nil,
      revision: revision
    }

    # The Preview's exchange, read now: the toolbar's Preview is offered
    # only when there is one. A refresh hands over the one it has.
    state =
      case Keyword.fetch(opts, :preview) do
        {:ok, preview} -> %{state | preview: preview}
        :error -> load_preview(state, user)
      end

    # `view: :preview`: opened from another flow's Preview, on its own.
    if Keyword.get(opts, :view) == :preview, do: show_preview(state), else: state
  end

  # The callees drawn inside the Call steps (`callee_frames/2`) and the
  # names of every pipeline a drawn Call step calls, id => name.
  defp calls_and_called(pipeline, flow, wrappers, others, user) do
    calls =
      callee_frames(
        [{pipeline, flow} | Enum.map(wrappers, &{&1.pipeline, &1.flow})],
        Map.new(others, &{to_string(&1.id), &1})
      )

    called_ids =
      [flow | Enum.map(wrappers, & &1.flow) ++ Enum.map(Map.values(calls), & &1.flow)]
      |> Enum.flat_map(&FlowGraph.called_ids/1)
      |> Enum.uniq()

    {calls, called_names(called_ids, pipeline.tenant_id, user)}
  end

  # The pipelines the drawn flows' Call steps call, and theirs in turn,
  # each under its own scope, by the full path of the Call step that calls
  # it (`call_frame()`). A callee already on the way down (a pipeline that
  # calls itself, or back) and anything past @max_call_depth levels is
  # not drawn: its Call step stays a plain step.
  @max_call_depth 4

  defp callee_frames(roots, pipelines) do
    queue =
      Enum.flat_map(roots, fn {pipeline, flow} ->
        for {path, id} <- FlowGraph.call_nodes(flow), do: {path, id, [to_string(pipeline.id)], 1}
      end)

    expand_calls(queue, pipelines, %{}, 0)
  end

  defp expand_calls([], _pipelines, frames, _next), do: frames

  defp expand_calls([{path, id, above, depth} | rest], pipelines, frames, next) do
    case Map.fetch(pipelines, to_string(id)) do
      {:ok, callee} when depth <= @max_call_depth ->
        if to_string(id) in above do
          expand_calls(rest, pipelines, frames, next)
        else
          scope = "c#{next}"
          flow = FlowGraph.build(callee, scope: scope)
          frame = %{pipeline: callee, scope: scope, flow: flow, index: next}

          inner =
            for {inner_path, inner_id} <- FlowGraph.call_nodes(flow),
                do: {inner_path, inner_id, [to_string(id) | above], depth + 1}

          expand_calls(rest ++ inner, pipelines, Map.put(frames, path, frame), next + 1)
        end

      _missing_or_too_deep ->
        expand_calls(rest, pipelines, frames, next)
    end
  end

  # The pipeline's draft when `user` has it open in an editor
  # (`Editing.Session.client_of/2`, on this instance): the editor's client
  # (`client_id`) the flow's step edits are applied as, whether the draft
  # has unsaved changes (`dirty?`), and its document in the stored shape.
  # Nil when nobody, or somebody else, has it open, and when the session
  # does not answer within @draft_read_ms: the flow (a page mounting, the
  # Workbench) draws the saved pipeline rather than wait on a busy one.
  @draft_read_ms 1_000

  defp open_draft(pipeline, user) do
    key = Sessions.key(pipeline.tenant_id, :pipeline, to_string(pipeline.id))

    with pid when is_pid(pid) <- Sessions.lookup(key),
         client_id when is_binary(client_id) <- Session.client_of(pid, user, @draft_read_ms) do
      snapshot = Session.snapshot(pid, @draft_read_ms)

      %{
        session: pid,
        client_id: client_id,
        dirty?: snapshot.dirty == true,
        document: Document.to_stored(snapshot.document)
      }
    else
      _none -> nil
    end
  catch
    :exit, reason ->
      Logger.warning(
        "Pipeline flow: the draft of pipeline #{pipeline.id} could not be read: #{inspect(reason)}"
      )

      nil
  end

  @doc """
  Whether a flow's `revision` (`t:revision/0`) is an earlier saved state
  than the pipeline's: drawn from its version, read only, no draft.
  """
  @spec historical?(revision() | t() | nil) :: boolean()
  def historical?(%{revision: revision}), do: historical?(revision)
  def historical?(%{missing?: true}), do: false
  def historical?(%{number: number, current: current}), do: number != current
  def historical?(_none), do: false

  # The other pipelines at the revisions an exchange recorded for them
  # (`read_revision/5`), each read from its version; one whose revision is
  # its current one, or whose version is not kept, stays as it is now.
  defp at_revisions(others, revisions, _tenant_id) when map_size(revisions) == 0, do: others

  defp at_revisions(others, revisions, tenant_id) do
    Enum.map(others, fn other ->
      case Map.get(revisions, to_string(other.id)) do
        revision when is_integer(revision) and revision != other.revision ->
          case Revisions.fetch(tenant_id, to_string(other.id), revision) do
            {:ok, earlier, _saved_at} -> earlier
            {:error, _not_kept_or_logged} -> other
          end

        _same_or_none ->
          other
      end
    end)
  end

  @doc """
  The state read again for the same pipeline, keeping what the viewer
  picked: the wrappers drawn or not, and the open step while it is still
  there. A flow at a revision reads that revision again.
  """
  @spec refresh(t(), term()) :: t()
  def refresh(state, user) do
    opts = [exchange: state.opened_exchange_id, preview: state.preview]

    reread =
      case state.revision do
        %{number: number} ->
          read_revision(to_string(state.pipeline.id), number, user, state.tenant_id, opts)

        nil ->
          read(state.pipeline.id, user, state.tenant_id, opts)
      end

    case reread do
      {:ok, fresh} ->
        fresh =
          %{
            fresh
            | show_wrappers?: state.show_wrappers?,
              show_calls?: state.show_calls?,
              last_match: state.last_match,
              preview_choice: state.preview_choice,
              details_tab: state.details_tab,
              preview: state.preview,
              follow_timer: state.follow_timer
          }
          |> redo_dry_run(user)

        if state.selected, do: select(fresh, state.selected.path, user), else: fresh

      {:error, :not_found} ->
        %{state | deleted?: true}

      {:error, _logged} ->
        state
    end
  end

  @doc """
  Puts new settings on the step `node` (`select/2`'s node: its `path`,
  `pipeline_id`, `step_id` and `plugin`), as `user`, and nothing else.

    * With the pipeline's draft open in `user`'s editor (`draft`), the
      change goes into that draft as a `set_settings` operation applied as
      the editor's client: the editor shows it as the user's own unsaved
      edit, and saving stays the editor's. `{:ok, :draft}`.
    * Otherwise the pipeline is read again and written with
      `expected_updated_at` set to the time it had when this flow read
      it, so a pipeline changed since (a save in the editor, an import)
      is refused rather than overwritten: `{:error, :changed}`. The
      resource's own checks run as on any save; their refusal comes back
      as one sentence. `{:ok, :saved}`.

  A directional plugin's `direction` is the section's and is not stored.
  """
  @spec save_step(t(), map(), map(), term()) ::
          {:ok, :draft | :saved} | {:error, :changed | String.t()}
  def save_step(%{draft: %{} = draft} = state, %{step_id: step_id} = node, settings, user)
      when is_binary(step_id) do
    if node.pipeline_id == to_string(state.pipeline.id) do
      op = %{
        "type" => "set_settings",
        "id" => step_id,
        "settings" => stored_settings(node.plugin, settings)
      }

      case apply_to_draft(draft, op) do
        {:ok, _rev} ->
          {:ok, :draft}

        {:error, :gone} ->
          Logger.warning(
            "Pipeline flow: step #{step_id} not put in the draft of #{state.pipeline.id}: " <>
              "it is no longer there"
          )

          {:error, "This step is no longer in your draft: someone removed it in the editor."}

        {:error, :gone, reason} ->
          Logger.warning(
            "Pipeline flow: the draft of #{state.pipeline.id} is gone: #{inspect(reason)}"
          )

          {:error, "The editor's draft closed. Open the flow again to save the step."}

        {:error, reason} ->
          Logger.warning(
            "Pipeline flow: step #{step_id} not put in the draft of " <>
              "#{state.pipeline.id}: #{inspect(reason)}"
          )

          {:error, "The draft refused the change (#{inspect(reason)})."}
      end
    else
      write_step(state, node.pipeline_id, node.path, settings, node.plugin, user)
    end
  end

  def save_step(state, node, settings, user),
    do: write_step(state, node.pipeline_id, node.path, settings, node.plugin, user)

  # The draft's editing session may have stopped since the flow read it.
  defp apply_to_draft(draft, op) do
    Session.apply(draft.session, draft.client_id, op)
  catch
    :exit, reason -> {:error, :gone, reason}
  end

  defp write_step(state, pipeline_id, path, settings, plugin_id, user) do
    {_scope, local} =
      split_scope(path)

    [section | _rest] = String.split(local, "/", parts: 2)
    seen = drawn_pipeline(state, pipeline_id)

    with %{} <- seen || {:error, "that pipeline is not in this flow"},
         key when is_atom(key) <- section_key(section),
         {:ok, pipeline} <- Ash.get(Pipeline, pipeline_id, actor: user, tenant: state.tenant_id),
         :ok <- unchanged(pipeline, seen),
         {:ok, list} <- put_settings(Flow.get(pipeline, key), section, local, settings, plugin_id) do
      pipeline
      |> Ash.Changeset.for_update(
        :update,
        %{key => list, expected_updated_at: seen.updated_at},
        actor: user,
        tenant: state.tenant_id
      )
      |> Ash.update()
      |> case do
        {:ok, _saved} ->
          AlterneraProxy.Pipelines.clear_cache(state.tenant_id)
          {:ok, :saved}

        {:error, error} ->
          Logger.warning(
            "Pipeline flow: the save of step #{path} of pipeline #{pipeline_id} was refused: " <>
              inspect(error)
          )

          {:error, AlterneraProxy.ErrorMessage.human(error)}
      end
    else
      {:error, :changed} = changed ->
        changed

      {:error, message} when is_binary(message) ->
        Logger.warning(
          "Pipeline flow: step #{path} of pipeline #{pipeline_id} not saved: #{message}"
        )

        {:error, message}

      other ->
        Logger.error(
          "Pipeline flow: step #{path} of pipeline #{pipeline_id} not saved: #{inspect(other)}"
        )

        {:error, "The step could not be saved."}
    end
  end

  defp drawn_pipeline(state, pipeline_id) do
    [state.pipeline | Enum.map(drawn_frames(state), & &1.pipeline)]
    |> Enum.find(&(to_string(&1.id) == to_string(pipeline_id)))
  end

  # The wrappers' and the callees' frames, each with its scope.
  defp drawn_frames(state), do: state.wrappers ++ Map.values(state.calls)

  defp drawn_flows(state), do: [state.flow | Enum.map(drawn_frames(state), & &1.flow)]

  defp section_key("before"), do: :before
  defp section_key("implementation"), do: :implementation
  defp section_key("after"), do: :after
  defp section_key("on_error"), do: :on_error
  defp section_key(_other), do: {:error, "not a section of the flow"}

  defp unchanged(pipeline, seen) do
    if pipeline.updated_at == seen.updated_at, do: :ok, else: {:error, :changed}
  end

  # The section's stored nodes with the step at `path` holding `settings`
  # (its direction left out); `{:error, _}` when no step is there.
  defp put_settings(nodes, section, path, settings, plugin_id) do
    if Enum.any?(Node.flatten(nodes, section), fn {node, node_path} ->
         node_path == path and Node.type(node) == :step
       end) do
      {:ok,
       Node.map_tree(nodes, section, fn node, node_path ->
         if node_path == path,
           do: Map.put(node, "settings", stored_settings(plugin_id, settings)),
           else: node
       end)}
    else
      {:error, "the step is no longer there"}
    end
  end

  defp stored_settings(plugin_id, settings) do
    case AlterneraProxy.Plugins.fetch(plugin_id) do
      {:ok, plugin} ->
        if Map.get(plugin.__plugin__(), :directional, false) == true,
          do: Map.delete(settings, "direction"),
          else: settings

      :error ->
        settings
    end
  end

  @doc """
  The flow previewing another opened exchange (a Flow link with an
  exchange to a tab already open): the Preview is read again when shown.
  """
  @spec open_exchange(t(), String.t() | nil) :: t()
  def open_exchange(%{opened_exchange_id: id} = state, id), do: state

  def open_exchange(state, id),
    do: %{state | opened_exchange_id: id, preview: nil, preview_choice: nil}

  @doc """
  Shows the Preview tab, unless there is nothing to preview. It reads
  nothing: a Preview not read yet is read by `ensure_preview/2` as the
  tab is shown.
  """
  @spec show_preview(t()) :: t()
  def show_preview(%{preview: :none} = state), do: state
  def show_preview(state), do: %{state | details_tab: :preview}

  @doc """
  Shows the details' Configuration or Preview tab (`"preview"`); the
  Preview's exchange and its executions are read the first time.
  """
  @spec show_details_tab(t(), String.t(), term()) :: t()
  def show_details_tab(state, "preview", user) do
    state = if state.preview == nil, do: load_preview(state, user), else: state
    %{state | details_tab: :preview}
  end

  def show_details_tab(state, _configuration, _user), do: %{state | details_tab: :configuration}

  @doc """
  The editor's "Preview against" options for this flow
  (`PipelinesLive.PreviewPanel.selector/1`): the exchange the flow was
  opened with (`:opened`, unless it is the linked one), the linked
  exchange (`:source`, disabled and labelled none without one) and the
  last match in the hour (`:last`), each `%{kind, exchange_id, at}`.
  """
  @spec preview_options(t()) :: [map()]
  def preview_options(state) do
    linked = Map.get(state.pipeline, :source_exchange_id)

    opened =
      case state.opened_exchange_id do
        nil -> []
        ^linked -> []
        id -> [%{kind: :opened, exchange_id: id, at: exchange_time(id)}]
      end

    source =
      case linked do
        id when is_binary(id) -> [%{kind: :source, exchange_id: id, at: exchange_time(id)}]
        _none -> [%{kind: :source, exchange_id: nil, at: nil, disabled: true}]
      end

    last =
      case state.last_match do
        {:ok, %{exchange_id: id, at: at}} when is_binary(id) ->
          [%{kind: :last, exchange_id: id, at: at}]

        _none ->
          []
      end

    opened ++ source ++ last
  end

  # The Preview's exchange, as the editor chooses it: the option picked
  # (`preview_choice`) while it is offered, else the first offered; and
  # every execution recorded for it. The last match is read the first time.
  defp load_preview(state, user) do
    state =
      if state.last_match == nil,
        do: %{
          state
          | last_match: LastMatch.fetch(to_string(state.pipeline.id), user, state.tenant_id)
        },
        else: state

    offered = Enum.reject(preview_options(state), &Map.get(&1, :disabled, false))
    chosen = Enum.find(offered, &(&1.kind == state.preview_choice)) || List.first(offered)

    preview = if(chosen, do: read_exchange(chosen, state, user), else: :none)
    # Nothing to preview: the Preview tab is not offered.
    details_tab = if(preview == :none, do: :configuration, else: state.details_tab)

    %{state | preview: preview, preview_choice: chosen && chosen.kind, details_tab: details_tab}
  end

  defp read_exchange(%{kind: kind, exchange_id: id, at: at}, state, user) do
    tenant_id = state.tenant_id

    read =
      case ExchangeExecutions.load(id, user, tenant_id) do
        {:ok, read} ->
          read

        {:error, error} ->
          Logger.error(
            "Pipeline flow: the executions of exchange #{id} not read: #{inspect(error)}"
          )

          %{exchange: :error, executions: []}
      end

    setup = PreviewSetup.load(id, preview_pipeline(state), user, tenant_id)

    dry_run(
      %{
        kind: kind,
        exchange_id: id,
        at: at,
        exchange: read.exchange,
        executions: read.executions,
        setup: setup,
        dry: nil
      },
      state,
      user
    )
  end

  # What a dry run takes of the pipeline as the flow draws it: the draft
  # when the user has it open, else the saved one (`PreviewSetup.pipeline/2`).
  defp preview_pipeline(state), do: PreviewSetup.pipeline(state.drawn_from, state.pipeline)

  # The pipeline as drawn run against the Preview's exchange, as the
  # editor's preview runs it (`PreviewSetup.run/4`): again on every change
  # to the draft; the exchange and its inputs are read once.
  defp dry_run(preview, state, user) do
    declared = Enum.flat_map(state.wrappers, &(Map.get(&1.pipeline, :context) || []))

    %{
      preview
      | dry:
          PreviewSetup.run(
            preview_pipeline(state),
            preview.setup,
            user,
            state.tenant_id,
            declared
          )
    }
  end

  defp redo_dry_run(%{preview: %{setup: _} = preview} = state, user),
    do: %{state | preview: dry_run(preview, state, user)}

  defp redo_dry_run(state, _user), do: state

  @doc "The Preview's exchange read, when it is not (a flow switched to another exchange)."
  @spec ensure_preview(t(), term()) :: t()
  def ensure_preview(%{preview: nil} = state, user), do: load_preview(state, user)
  def ensure_preview(state, _user), do: state

  @doc "Previews against another option: `opened`, `source` or `last`, as sent."
  @spec set_preview_source(t(), String.t(), term()) :: t()
  def set_preview_source(state, source, user) do
    kind =
      case source do
        "opened" -> :opened
        "source" -> :source
        "last" -> :last
        _other -> state.preview_choice
      end

    load_preview(%{state | preview_choice: kind}, user)
  end

  @doc """
  Reads the last match again (the ↻ after it). A Preview on the last
  match, or with nothing to preview, follows it; any other stays.
  """
  @spec refresh_last_match(t(), term()) :: t()
  def refresh_last_match(state, user) do
    state = %{
      state
      | last_match: LastMatch.fetch(to_string(state.pipeline.id), user, state.tenant_id)
    }

    if state.preview_choice in [:last, nil], do: load_preview(state, user), else: state
  end

  defp exchange_time(id) do
    case UUIDv7.to_datetime(id) do
      {:ok, at} -> at
      _not_v7 -> nil
    end
  end

  @doc """
  What the Preview's exchange recorded of `node` (`select/2`'s): `:no_run`
  when it recorded no run of the node's pipeline, else `{:ran, execution,
  steps}` with the recorded entries of the node and of the nodes inside it
  (an empty list: the step did not run on that exchange).
  """
  @spec recorded_steps(t(), map()) :: :no_run | {:ran, struct(), [map()]}
  def recorded_steps(%{preview: %{}} = state, node) do
    {scope, local} = split_scope(node.path)
    prefix = if scope, do: scope <> ":", else: ""

    case Map.get(scope_runs(state), prefix) do
      nil ->
        :no_run

      {execution, recorded} ->
        steps =
          Enum.filter(recorded, fn step ->
            path = to_string(step_field(step, :path))
            path == local or String.starts_with?(path, local <> "/")
          end)

        {:ran, execution, steps}
    end
  end

  def recorded_steps(_state, _node), do: :no_run

  @doc """
  The exchange a link from this flow to another pipeline's flow carries
  (a Call step's callee, a wrapper): the one the Preview shows, else the
  one the flow was opened with.
  """
  @spec link_exchange(t()) :: String.t() | nil
  def link_exchange(%{preview: %{exchange_id: id}}), do: id
  def link_exchange(state), do: state.opened_exchange_id

  # The run behind every drawn scope, by its path prefix (`""`, `"w0:"`,
  # `"c0:"`): `{execution | :dry, steps}`. The pipeline's own is the dry
  # run of it as drawn (`:dry`, the editor's preview); each wrapper's is
  # its recorded run (`run_of/2`); a callee drawn in a Call step
  # (`calls`) is what that Call step recorded of it, in its caller's run,
  # so a caller comes before its callees (`call_frame()`'s `index`).
  defp scope_runs(%{preview: %{executions: executions}} = state) do
    own =
      case state.preview do
        %{dry: {:ok, result}} -> [{"", {:dry, PreviewSetup.outcomes(result)}}]
        _no_dry_run -> recorded_root("", state.pipeline, executions)
      end

    roots =
      state.wrappers
      |> Enum.flat_map(&recorded_root(&1.scope <> ":", &1.pipeline, executions))
      |> Kernel.++(own)
      |> Map.new()

    state.calls
    |> Enum.sort_by(fn {_path, frame} -> frame.index end)
    |> Enum.reduce(roots, fn {call_path, frame}, runs ->
      {caller_scope, local} = split_scope(call_path)
      caller = if caller_scope, do: caller_scope <> ":", else: ""

      with {execution, steps} <- Map.get(runs, caller),
           %{} = call <- Enum.find(steps, &(to_string(step_field(&1, :path)) == local)),
           [_ | _] = calls <- call |> step_field(:calls) |> List.wrap() |> Enum.filter(&is_map/1) do
        Map.put(runs, frame.scope <> ":", {execution, calls})
      else
        _not_recorded -> runs
      end
    end)
  end

  defp scope_runs(_state), do: %{}

  defp recorded_root(prefix, pipeline, executions) do
    case run_of(executions, pipeline.id) do
      nil -> []
      run -> [{prefix, run}]
    end
  end

  # The recorded run of `pipeline_id` on the exchange and its steps: its
  # own execution, else a Call step's that called it (a called pipeline is
  # recorded under the Call step, `calls`, at any depth of calls).
  defp run_of(executions, pipeline_id) do
    pipeline_id = to_string(pipeline_id)

    case Enum.find(executions, &(to_string(&1.pipeline_id) == pipeline_id)) do
      nil ->
        Enum.find_value(executions, fn execution ->
          case called_steps(execution_steps(execution), pipeline_id) do
            nil -> nil
            steps -> {execution, steps}
          end
        end)

      execution ->
        {execution, execution_steps(execution)}
    end
  end

  defp called_steps(steps, pipeline_id) do
    Enum.find_value(steps, fn step ->
      calls = step |> step_field(:calls) |> List.wrap() |> Enum.filter(&is_map/1)
      summary = step_field(step, :summary)

      called =
        to_string(step_field(step, :plugin)) == "call" and is_map(summary) and
          to_string(step_field(summary, :pipeline_id)) == pipeline_id

      cond do
        called and calls != [] -> calls
        calls != [] -> called_steps(calls, pipeline_id)
        true -> nil
      end
    end)
  end

  @doc """
  The outcome every drawn node recorded on the Preview's exchange, by the
  node's flow path (`%{outcome, label}`: the label says which branch a
  choice took), and the scopes (`""` for the pipeline, `"w0:"`, …)
  whose pipeline has a recorded run there: a node of such a scope that is
  missing from the map did not run. Empty unless the Preview tab shows.
  """
  @spec outcomes(t()) :: {%{String.t() => %{outcome: String.t(), label: String.t()}}, MapSet.t()}
  def outcomes(%{details_tab: :preview, preview: %{}} = state) do
    state
    |> scope_runs()
    |> Enum.reduce({%{}, MapSet.new()}, fn {prefix, {_execution, steps}}, {map, scopes} ->
      map =
        Enum.reduce(steps, map, fn step, map ->
          Map.update(map, prefix <> to_string(step_field(step, :path)), shown_outcome(step), fn
            %{outcome: "skipped"} -> shown_outcome(step)
            shown -> shown
          end)
        end)

      {map, MapSet.put(scopes, prefix)}
    end)
  end

  def outcomes(_state), do: {%{}, MapSet.new()}

  # A step records an outcome per phase: the head's, and the response
  # head's and each body's beside it. The one the diagram shows is the
  # first that did something: a Respond skipped on the head that answered
  # in the body phase is "responded". A dry run lists the step once per
  # phase instead (`PreviewSetup.outcomes/1`): `outcomes/1` keeps the first
  # of those that was not skipped the same way.
  defp shown_outcome(step) do
    outcome = phase_outcome(step)
    %{outcome: outcome, label: outcome_label(outcome, step)}
  end

  # A choice says which branch it took, as the executions do: none held
  # is why everything in it is faded.
  defp outcome_label("branched", step) do
    case step_field(step, :branch) do
      index when is_integer(index) -> "branch #{index + 1}"
      "otherwise" -> "otherwise"
      nil -> "no branch held"
      other -> to_string(other)
    end
  end

  defp outcome_label(outcome, _step), do: outcome

  defp phase_outcome(step) do
    phases =
      [step_field(step, :response) | Enum.map([:request, :response], &body_outcome(step, &1))]
      |> Enum.filter(&is_map/1)
      |> Enum.map(&step_field(&1, :outcome))

    [step_field(step, :outcome) | phases]
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&to_string/1)
    |> Enum.find(&(&1 != "skipped"))
    |> Kernel.||(to_string(step_field(step, :outcome) || "unknown"))
  end

  defp body_outcome(step, side),
    do: ExchangeChanges.step_body_outcome(step, side)

  defp execution_steps(execution) do
    summary = Map.get(execution, :summary) || %{}

    summary
    |> Map.get("steps", Map.get(summary, :steps))
    |> List.wrap()
    |> Enum.filter(&is_map/1)
  end

  defp step_field(step, key), do: Map.get(step, Atom.to_string(key), Map.get(step, key))

  @doc """
  A flow path's scope (a wrapper's `w<n>`, a callee's `c<n>`) and its
  path in that pipeline: `"w0:before/1"` is `{"w0", "before/1"}`,
  `"before/0/branch:1/0"` is `{nil, "before/0/branch:1/0"}`. Only such a
  prefix is a scope: a branch's or a catch's segment has a colon of its
  own.
  """
  @spec split_scope(String.t()) :: {String.t() | nil, String.t()}
  def split_scope(path) do
    case Regex.run(~r/\A([wc]\d+):(.*)\z/s, path) do
      [_all, scope, local] -> {scope, local}
      nil -> {nil, path}
    end
  end

  @doc """
  The key of the pipeline's editing session (`Editing.Sessions.key/3`):
  what an `{:editing_observed, key}` names. Takes the state or the
  pipeline itself.
  """
  @spec draft_key(t() | map()) :: Sessions.key()
  def draft_key(%{pipeline: pipeline}), do: draft_key(pipeline)
  def draft_key(pipeline), do: Sessions.key(pipeline.tenant_id, :pipeline, to_string(pipeline.id))

  @doc """
  Has `pid` (default the caller) told when the pipeline's draft changes
  (`Editing.Session.observe/2`), when an editing session runs for it.
  `:none` when none does: a draft opened later is seen when the flow is
  read again (a save, a Workbench tab shown again).
  """
  @spec observe_draft(t() | map(), pid()) :: :ok | :none
  def observe_draft(state, pid \\ self()) do
    # A flow at an earlier revision draws no draft.
    if historical?(state), do: :none, else: observe_session(state, pid)
  end

  defp observe_session(state, pid) do
    case Sessions.lookup(draft_key(state)) do
      nil -> :none
      session -> Session.observe(session, pid)
    end
  end

  @doc "Stops `observe_draft/2`."
  @spec unobserve_draft(t(), pid()) :: :ok
  def unobserve_draft(state, pid \\ self()) do
    case Sessions.lookup(draft_key(state)) do
      nil -> :ok
      session -> Session.unobserve(session, pid)
    end
  end

  @doc """
  The flow drawn again from `user`'s draft as it is now (or from the
  saved pipeline when they no longer have it open), keeping the rest and
  the step picked: what an `{:editing_observed, key}` asks for. No read
  of the database; a save is followed by `refresh/2`, on the tenant's
  topic or when a Workbench tab is shown.
  """
  @spec follow_draft(t(), term()) :: t()
  def follow_draft(state, user) do
    if historical?(state), do: state, else: draw_draft(state, user)
  end

  defp draw_draft(state, user) do
    draft = open_draft(state.pipeline, user)

    drawn_from = if draft, do: draft.document, else: state.pipeline
    flow = FlowGraph.build(drawn_from)

    state =
      %{state | flow: flow, drawn_from: drawn_from, draft: draft && Map.delete(draft, :document)}
      |> follow_calls(FlowGraph.call_nodes(state.flow), user)
      |> redo_dry_run(user)

    if state.selected, do: select(state, state.selected.path, user), else: state
  end

  # The callees are drawn by the path of the Call step that runs them: a
  # draft that moved, added or changed a Call step draws them again (the
  # tenant's pipelines read for it); any other change keeps them.
  defp follow_calls(state, calls_before, user) do
    if FlowGraph.call_nodes(state.flow) == calls_before do
      state
    else
      others = tenant_pipelines(state.pipeline, user)
      {calls, called} = calls_and_called(state.pipeline, state.flow, state.wrappers, others, user)
      %{state | calls: calls, called: called}
    end
  end

  @follow_draft_ms Application.compile_env(:alternera_proxy, :flow_follow_draft_ms, 300)

  @doc """
  Has the caller sent `{:flow_follow_draft, key}` a moment from now,
  unless one is already on its way: a draft changes once per keystroke,
  and the flow (a dry run with it) is drawn again once they stop
  (`follow_scheduled/2`). Answers an `{:editing_observed, key}`.
  """
  @spec schedule_follow(t()) :: t()
  def schedule_follow(%{follow_timer: ref} = state) when is_reference(ref), do: state

  def schedule_follow(state) do
    wait = Application.get_env(:alternera_proxy, :flow_follow_draft_ms, @follow_draft_ms)
    ref = Process.send_after(self(), {:flow_follow_draft, draft_key(state)}, wait)
    %{state | follow_timer: ref}
  end

  @doc "The `schedule_follow/1` message taken: the flow drawn from the draft as it is now."
  @spec follow_scheduled(t(), term()) :: t()
  def follow_scheduled(state, user), do: follow_draft(%{state | follow_timer: nil}, user)

  @doc "The ids of the pipelines drawn: this one, its wrappers and its callees."
  @spec pipeline_ids(t()) :: [String.t()]
  def pipeline_ids(state),
    do:
      Enum.map([state.pipeline | Enum.map(drawn_frames(state), & &1.pipeline)], &to_string(&1.id))

  @doc """
  Opens the details of the node at `path` (this pipeline's or a
  wrapper's). The node carries, beside `FlowGraph`'s keys, the
  `pipeline_id` and `pipeline_name` it belongs to, its `section` (a
  `FlowGraph` section key) and its `side` (the one a step editor takes:
  `"request"`, `"answer"`, `"response"` or `"on_error"`).
  """
  @spec select(t(), String.t(), term()) :: t()
  def select(state, path, user \\ nil)

  # The flow's Request or Response end: what the preview exchange
  # received and sent (`FlowExchangeDetails`), so the exchange is read now.
  def select(state, path, user) when path in ["request", "response"] do
    state = if state.preview == nil and user, do: load_preview(state, user), else: state
    side = if path == "request", do: :request, else: :response
    %{state | selected: %{kind: :terminal, path: path, side: side}}
  end

  def select(state, path, user) do
    # Read now, so the details know whether the Preview has anything.
    state =
      if state.preview == nil and user, do: load_preview(state, user), else: state

    {scope, local} =
      split_scope(path)

    pipeline =
      case Enum.find(drawn_frames(state), &(&1.scope == scope)) do
        nil -> state.pipeline
        frame -> frame.pipeline
      end

    node = Enum.find_value(drawn_flows(state), &FlowGraph.find(&1, path))

    %{state | selected: node && Map.merge(node, node_place(pipeline, local))}
  end

  # The side a step editor works on (`EditorTree.section_side/2`'s
  # vocabulary): Implementation's own steps make the answer; beside a
  # Continue or Upstream they run on the response.
  defp side(:before, _pipeline), do: "request"
  defp side(:after, _pipeline), do: "response"
  defp side(:on_error, _pipeline), do: "on_error"

  defp side(:implementation, pipeline),
    do: if(Flow.pivot_kind(pipeline), do: "response", else: "answer")

  defp node_place(pipeline, local_path) do
    section =
      case local_path |> String.split("/", parts: 2) |> hd() do
        "before" -> :before
        "implementation" -> :implementation
        "after" -> :after
        _on_error -> :on_error
      end

    %{
      pipeline_id: to_string(pipeline.id),
      pipeline_name: pipeline.name,
      section: section,
      side: side(section, pipeline)
    }
  end

  @doc "Closes the details."
  @spec deselect(t()) :: t()
  def deselect(state), do: %{state | selected: nil}

  @doc """
  Draws the wrappers around the pipeline, or not. Hiding them closes the
  details of a wrapper's step.
  """
  @spec toggle_wrappers(t()) :: t()
  def toggle_wrappers(%{show_wrappers?: true} = state) do
    selected =
      case state.selected && split_scope(state.selected.path) do
        {"w" <> _index, _local} -> nil
        _other -> state.selected
      end

    %{state | show_wrappers?: false, selected: selected}
  end

  def toggle_wrappers(state), do: %{state | show_wrappers?: true}

  @doc """
  Draws the called pipelines inside their Call steps, or not. Hiding them
  closes the details of a callee's step.
  """
  @spec toggle_calls(t()) :: t()
  def toggle_calls(%{show_calls?: true} = state) do
    selected =
      case state.selected && split_scope(state.selected.path) do
        {"c" <> _index, _local} -> nil
        _other -> state.selected
      end

    %{state | show_calls?: false, selected: selected}
  end

  def toggle_calls(state), do: %{state | show_calls?: true}

  # The tenant's other pipelines, with what `Nesting.wrappers/2` reads and
  # the sections a wrapper's flow is drawn from.
  defp tenant_pipelines(pipeline, user) do
    Pipeline
    |> Ash.Query.filter(id != ^pipeline.id)
    |> Ash.Query.select(
      [
        :id,
        :name,
        :tenant_id,
        :revision,
        :host_pattern,
        :priority,
        :enabled,
        :conditions,
        :context,
        :parameters
      ] ++
        Flow.keys()
    )
    |> Ash.read(actor: user, tenant: pipeline.tenant_id)
    |> case do
      {:ok, pipelines} ->
        pipelines

      {:error, error} ->
        Logger.error(
          "Pipeline flow: failed to read the pipelines of tenant #{pipeline.tenant_id} " <>
            "for the wrappers of #{pipeline.id}: #{inspect(error)}"
        )

        []
    end
  end

  # The pipelines the Call steps run that the user can read, id => name: a
  # Call step links to the callee's flow only while it exists.
  defp called_names([], _tenant_id, _user), do: %{}

  defp called_names(ids, tenant_id, user) do
    Pipeline
    |> Ash.Query.filter(id in ^ids)
    |> Ash.Query.select([:id, :name])
    |> Ash.read(actor: user, tenant: tenant_id)
    |> case do
      {:ok, pipelines} ->
        Map.new(pipelines, &{to_string(&1.id), &1.name})

      {:error, error} ->
        Logger.error(
          "Pipeline flow: failed to read the called pipelines #{inspect(ids)}: #{inspect(error)}"
        )

        %{}
    end
  end

  defp not_found?(error) do
    case Ash.Error.to_error_class(error) do
      %{errors: errors} -> Enum.any?(errors, &match?(%Ash.Error.Query.NotFound{}, &1))
      _other -> false
    end
  end
end
