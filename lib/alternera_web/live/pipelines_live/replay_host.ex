defmodule AlterneraWeb.PipelinesLive.ReplayHost do
  @moduledoc """
  Replay on a pipeline's pages. `ask/2` is the door: an ask opens a Workbench
  tab (`Workbench.ReplayItem`), on one of five things: `:exchange_id`, a stored
  exchange; `:copy`, the pipeline's copy of its connected exchange; `:request`,
  a new request (`PipelinesLive.ReplayRequest`); `:example`, an API example's
  **Try** (`ReplayRequest.read_example/4`), from a pipeline or from the API view
  (no `:pipeline`); `:saved`, a saved request's id (`Testing.SavedRequest`),
  about no pipeline.

  `attrs/3` is what the tab opens the form with. It reads the viewer's masking;
  the form reads the role itself when it opens and on every send.
  """

  use AlterneraWeb, :html

  alias Alternera.MaskingAccess
  alias Alternera.Settings
  alias AlterneraWeb.PipelinesLive.ReplayRequest
  alias AlterneraWeb.Workbench
  alias AlterneraWeb.Workbench.ReplayItem

  @type ask :: %{
          optional(:exchange_id) => String.t(),
          optional(:copy) => %{
            pipeline_id: String.t(),
            exchange_id: String.t(),
            direction: :forward | :reverse
          },
          optional(:request) => ReplayRequest.t(),
          optional(:example) => %{example_id: String.t()},
          optional(:saved) => String.t(),
          optional(:pipeline) => %{
            id: String.t(),
            name: String.t(),
            revision: pos_integer() | nil
          }
        }

  @doc "Opens `ask` as a Workbench tab."
  @spec ask(Phoenix.LiveView.Socket.t(), ask()) :: Phoenix.LiveView.Socket.t()
  def ask(socket, ask), do: Workbench.open_or_queue(socket, ReplayItem.key_for(ask))

  @doc "What the form is opened with, for `ask` as `user` in `tenant_id`."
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
end
