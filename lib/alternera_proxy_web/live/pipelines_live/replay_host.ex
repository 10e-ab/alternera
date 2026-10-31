defmodule AlterneraProxyWeb.PipelinesLive.ReplayHost do
  @moduledoc """
  Replay on a pipeline's pages. `ask/4` is the door: with the Workbench on an
  ask opens a tab (`Workbench.ReplayItem`); off, the page keeps its dialog
  (`Components.ReplayModal`): what the flow page and the pipelines list pass
  it, and the component drawn only while it is open.

  An ask opens the dialog on one of three things (`opening/1`): `:exchange_id`,
  a stored exchange; `:copy`, the pipeline's copy of its connected exchange;
  `:request`, a new request (`PipelinesLive.ReplayRequest`).

  `attrs/3` reads the viewer's masking; the dialog reads the role itself when
  it opens and on every send.
  """

  use AlterneraProxyWeb, :html

  alias AlterneraProxy.MaskingAccess
  alias AlterneraProxy.Settings
  alias AlterneraProxyWeb.Components.ReplayModal
  alias AlterneraProxyWeb.PipelinesLive.ReplayRequest
  alias AlterneraProxyWeb.Workbench
  alias AlterneraProxyWeb.Workbench.ReplayItem

  @type ask :: %{
          optional(:exchange_id) => String.t(),
          optional(:copy) => %{
            pipeline_id: String.t(),
            exchange_id: String.t(),
            direction: :forward | :reverse
          },
          optional(:request) => ReplayRequest.t(),
          pipeline: %{id: String.t(), name: String.t(), revision: pos_integer() | nil},
          draft?: boolean()
        }

  @doc """
  Opens `ask` as `user` in `tenant_id`: a Workbench tab, or with the Workbench
  off the dialog `id`, to go in the socket's `:replay`.
  """
  @spec ask(Phoenix.LiveView.Socket.t(), String.t(), ask(), String.t()) ::
          Phoenix.LiveView.Socket.t()
  def ask(socket, id, ask, tenant_id) do
    if Workbench.enabled?() do
      Workbench.open_or_queue(socket, ReplayItem.key_for(ask))
    else
      open(socket, id, attrs(ask, socket.assigns.current_user, tenant_id))
    end
  end

  @doc "What the dialog is opened with, for `ask` as `user` in `tenant_id`."
  @spec attrs(ask(), term(), String.t()) :: map()
  def attrs(ask, user, tenant_id) do
    Map.merge(ask, %{
      tenant_id: tenant_id,
      tenant_admin: nil,
      masking_enabled: true,
      masking_permitted: MaskingAccess.unmasked?(user, tenant_id),
      mask_headers: Settings.get_mask_headers(tenant_id),
      mask_query_params: Settings.get_mask_query_params(tenant_id)
    })
  end

  @doc "What `send_update/3` opens the dialog on for `replay` (`attrs/3`)."
  @spec opening(map()) :: keyword()
  def opening(%{copy: copy}), do: [open_copy: copy]
  def opening(%{request: request}), do: [open_request: request]
  def opening(%{exchange_id: exchange_id}), do: [open_exchange: exchange_id]

  @doc """
  Opens the dialog `id` on `replay` (`attrs/3`), to go in the socket's
  `:replay`. The update reaches the component after the render that mounts it.
  """
  @spec open(Phoenix.LiveView.Socket.t(), String.t(), map()) :: Phoenix.LiveView.Socket.t()
  def open(socket, id, replay) do
    Phoenix.LiveView.send_update(
      ReplayModal,
      [
        id: id,
        current_user: socket.assigns.current_user,
        tenant_id: replay.tenant_id,
        masking_enabled: replay.masking_enabled,
        masking_permitted: replay.masking_permitted,
        mask_headers: replay.mask_headers,
        mask_query_params: replay.mask_query_params,
        pipeline: replay.pipeline,
        draft?: replay.draft?
      ] ++ opening(replay)
    )

    assign(socket, :replay, replay)
  end

  attr :id, :string, required: true
  attr :replay, :map, required: true
  attr :current_user, :any, required: true

  @doc "The dialog: render it while the socket's `:replay` is set."
  def dialog(assigns) do
    ~H"""
    <.live_component
      module={ReplayModal}
      id={@id}
      current_user={@current_user}
      tenant_admin={@replay.tenant_admin}
      tenant_id={@replay.tenant_id}
      masking_enabled={@replay.masking_enabled}
      masking_permitted={@replay.masking_permitted}
      mask_headers={@replay.mask_headers}
      mask_query_params={@replay.mask_query_params}
      notify_close={true}
      notify_run={true}
    />
    """
  end
end
