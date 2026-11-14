defmodule AlterneraProxyWeb.PipelinesLive.OtherPipelines do
  @moduledoc """
  Keeps what an open editor read from the tenant's other pipelines up to
  date: the pipeline editor's Call targets, nesting lists, Outer pipeline
  names, shared names and "Set by Configuration steps" list
  (`PipelinesLive.Editor`), and the flow's step and container editors'
  (`FlowStepEditor`, `FlowContainerEditor`).

  The editors are LiveComponents and hear nothing on their own. Their
  hosts (the Pipelines page, the flow page, the Workbench's pipeline and
  flow tabs) are subscribed to the tenant's `"pipelines:<tenant_id>"`,
  which carries `{:pipeline_changed, tenant_id, id, meta}` after every
  create or update and `{:pipelines_deleted, tenant_id, ids, meta}` after
  a destroy (`Pipelines.Changes.ClearCacheAfterChange`). A host hands each
  to its open editors (`tell/3`); the editor notes it (`note/3`) and reads
  the lists again `@refresh_ms` later, once for every change that arrived
  in between, so an import of a thousand pipelines reads them a few times
  a second rather than a thousand times. A change of the editor's own
  pipeline alone is skipped: the lists leave it out.

  A release (`{:pipelines_released, …}`) changes what is live, not the
  stored pipelines the lists are read from, and is not handed on.
  """

  alias AlterneraProxyWeb.PipelinesLive.Editor
  alias AlterneraProxyWeb.PipelinesLive.FlowContainerEditor
  alias AlterneraProxyWeb.PipelinesLive.FlowParallel
  alias AlterneraProxyWeb.PipelinesLive.FlowStepEditor

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [send_update: 2, send_update_after: 3]

  @refresh_ms 300

  # The node kinds `FlowContainerEditor` is drawn for (`FlowComponents`).
  @container_kinds [:choice, :try, :cache, :throttle, :circuit_breaker]

  @doc "How long after a change the lists are read again, in milliseconds."
  @spec refresh_ms() :: pos_integer()
  def refresh_ms, do: @refresh_ms

  @doc """
  The ids of the pipelines a message of the tenant's topic changed, when it
  is one an editor of `tenant_id` reads its lists again for; else nil.
  """
  @spec changed_ids(term(), String.t() | nil) :: [String.t()] | nil
  def changed_ids({:pipeline_changed, tenant_id, id, _meta}, own_tenant),
    do: if(same?(tenant_id, own_tenant), do: [to_string(id)])

  def changed_ids({:pipelines_deleted, tenant_id, ids, _meta}, own_tenant) when is_list(ids),
    do: if(same?(tenant_id, own_tenant), do: Enum.map(ids, &to_string/1))

  def changed_ids(_message, _own_tenant), do: nil

  defp same?(tenant_id, own_tenant),
    do: not is_nil(own_tenant) and to_string(tenant_id) == to_string(own_tenant)

  @doc """
  Tells the component `module` with `id`, in this process, that the
  pipelines `ids` changed. A component not drawn just now is not there to
  hear it, which LiveView logs at debug level.
  """
  @spec tell(module(), term(), [String.t()]) :: :ok
  def tell(module, id, ids) do
    send_update(module, id: id, other_pipelines_changed: ids)
    :ok
  end

  @doc """
  Tells a flow's open editor (`flow_id`: its DOM id), as `tell/3`: the
  Parallel and Text layouts' pipeline editor, else the details' step
  editor while a step is picked or its container editor while a container
  is.
  """
  @spec tell_flow(map(), String.t(), [String.t()]) :: :ok
  def tell_flow(flow, flow_id, ids) do
    cond do
      FlowParallel.parallel?(flow) ->
        tell(Editor, FlowParallel.editor_id(flow), ids)

      match?(%{selected: %{kind: :step}}, flow) ->
        tell(FlowStepEditor, flow_id <> "-step-editor", ids)

      match?(%{selected: %{kind: kind}} when kind in @container_kinds, flow) ->
        tell(FlowContainerEditor, flow_id <> "-container-editor", ids)

      true ->
        :ok
    end
  end

  @doc """
  The component's side of `tell/3`: unless only `own_id` changed or a read
  is already due, a read is asked for `@refresh_ms` from now, which reaches
  the component as an update with `refresh_other_pipelines: true`.
  """
  @spec note(Phoenix.LiveView.Socket.t(), [String.t()], term()) :: Phoenix.LiveView.Socket.t()
  def note(socket, ids, own_id) do
    own = to_string(own_id)

    cond do
      Enum.all?(ids, &(&1 == own)) ->
        socket

      socket.assigns[:other_pipelines_pending] ->
        socket

      true ->
        send_update_after(socket.assigns.myself, %{refresh_other_pipelines: true}, @refresh_ms)
        assign(socket, :other_pipelines_pending, true)
    end
  end

  @doc "The read asked for by `note/3` is being done: the next change asks again."
  @spec refreshed(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def refreshed(socket), do: assign(socket, :other_pipelines_pending, false)
end
