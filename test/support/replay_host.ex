defmodule AlterneraWeb.ReplayHost do
  @moduledoc """
  Draws `Components.ReplayModal` for a test of the component alone, with the
  id `replay-modal`. This page does what a Workbench tab does for it
  (`Workbench.ReplayItem`): it says what the component opens on, and hands
  back what its tasks finished. One mount opens one request, as one tab does.
  """

  use AlterneraWeb, :live_view

  import Phoenix.LiveViewTest, only: [live_isolated: 3]

  alias AlterneraWeb.Components.ReplayModal

  # Read by `live_isolated/3`.
  @endpoint AlterneraWeb.Endpoint

  @doc """
  The component as `user` in `tenant`, opened on `opening` (`[open_exchange:
  id]`, `[open_copy: copy]`, `[open_request: request]`). Options:

    * `:pipeline`, `:draft?`, `:through_draft?` - as the tab passes them;
    * `:settings` - the test's settings cache
      (`SettingsCache.instance_pdict_entries/0`), read by this process;
    * `:masking` - the masking attributes to draw it with.
  """
  def open_replay(tenant, user, opening, opts \\ []) do
    {:ok, view, _html} =
      live_isolated(Phoenix.ConnTest.build_conn(), __MODULE__,
        session: %{
          "tenant_id" => tenant.id,
          "user" => user,
          "opening" => opening,
          "opts" => Map.new(opts)
        }
      )

    # What the component sent itself while it opened has come back.
    Phoenix.LiveViewTest.render(view)
    view
  end

  @doc "The component's assigns."
  def replay_assigns(view) do
    {cid_to_component, _id_to_cid, _uuids} = :sys.get_state(view.pid).components

    Enum.find_value(cid_to_component, fn
      {_cid, {_module, "replay-modal", assigns, _private, _prints}} -> assigns
      _other -> nil
    end)
  end

  @impl true
  def mount(_params, session, socket) do
    opts = session["opts"]
    Enum.each(opts[:settings] || [], fn {key, value} -> Process.put(key, value) end)

    {:ok,
     assign(socket,
       tenant_id: session["tenant_id"],
       user: session["user"],
       opening: session["opening"],
       pipeline: opts[:pipeline],
       draft?: opts[:draft?] || false,
       through_draft?: opts[:through_draft?] || false,
       pipelines_rev: 0,
       masking: opts[:masking] || %{}
     )}
  end

  # What the tab passes anew, as after a release: `send(view.pid, {:assign, …})`.
  @impl true
  def handle_info({:assign, assigns}, socket), do: {:noreply, assign(socket, assigns)}

  def handle_info({:workbench_item, _key, {ReplayModal, :finished, name, ref, result}}, socket) do
    send_update(ReplayModal, id: "replay-modal", inbox: [{name, ref, result}])
    {:noreply, socket}
  end

  # What the tab would keep, and what it would open.
  def handle_info(_message, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <.live_component
      module={ReplayModal}
      id="replay-modal"
      embedded="replay:test"
      tenant_id={@tenant_id}
      current_user={@user}
      pipeline={@pipeline}
      draft?={@draft?}
      through_draft?={@through_draft?}
      pipelines_rev={@pipelines_rev}
      opening={@opening}
      {@masking}
    />
    """
  end
end
