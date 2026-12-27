defmodule AlterneraWeb.ReplaySimulatorHost do
  @moduledoc """
  A page that holds the Replay form (`Components.ReplayModal`) as a Workbench
  tab does (`AlterneraWeb.ReplayHost`), its masking read at mount, and what the tests of Replay with the
  tenant's Simulator on share: the tenant, exchanges, private pipelines and
  saved requests, and the dialog opened on them.
  """

  use Boundary, top_level?: true, check: [in: false, out: false]
  use AlterneraWeb, :live_view

  import Phoenix.ConnTest, only: [build_conn: 0]

  import Phoenix.LiveViewTest,
    only: [element: 2, form: 3, render_change: 2, render_click: 1, render_hook: 3]

  alias Alternera.Pipelines.Pipeline
  alias Alternera.Proxy.HttpExchange
  alias Alternera.SettingsCache
  alias Alternera.SystemActor
  alias Alternera.TenantFeatures
  alias Alternera.Testing.SavedRequest
  alias AlterneraWeb.Components.ReplayModal
  alias AlterneraWeb.PipelinesLive.ReplayHost

  @continue %{"id" => "go", "type" => "continue"}

  @impl true
  def mount(_params, %{"tenant_id" => tenant_id, "user" => user}, socket) do
    {:ok,
     assign(socket,
       tenant_id: tenant_id,
       user: user,
       masking: ReplayHost.attrs(%{}, user, tenant_id)
     )}
  end

  @impl true
  def handle_event("open", opening, socket) do
    opening = for {key, value} <- opening, do: {String.to_existing_atom(key), value}
    send_update(ReplayModal, [id: "replay-modal"] ++ opening)
    {:noreply, socket}
  end

  # The page reads the masking again, as on a change of the member's access.
  def handle_event("read_masking", _params, socket) do
    %{user: user, tenant_id: tenant_id} = socket.assigns
    {:noreply, assign(socket, :masking, ReplayHost.attrs(%{}, user, tenant_id))}
  end

  @impl true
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
      masking_enabled={@masking.masking_enabled}
      masking_permitted={@masking.masking_permitted}
      mask_headers={@masking.mask_headers}
      mask_query_params={@masking.mask_query_params}
    />
    """
  end

  @doc "A tenant with `attrs` and the Simulator on, in the test's settings cache."
  def simulating_tenant(attrs \\ %{}) do
    tenant = Alternera.TestHelpers.create_tenant(attrs)
    switch(tenant, :simulator, true)
  end

  @doc "Turns the tenant's `feature` on or off."
  def switch(tenant, feature, on?) do
    {:ok, tenant} = TenantFeatures.put(tenant, feature, on?, SystemActor.new())
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    tenant
  end

  @doc "A recorded exchange of `tenant`."
  def exchange(tenant, attrs \\ %{}) do
    HttpExchange
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          method: "POST",
          url: "http://192.0.2.10/orders?page=2",
          status_code: 200,
          request_headers: %{"Host" => "192.0.2.10", "X-Order" => "recorded"},
          response_headers: %{},
          request_storage_type: :inline_text,
          request_text_body: ~s({"number":1}),
          client_ip: "127.0.0.1",
          requested_at: DateTime.utc_now()
        },
        attrs
      )
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  @doc "A private pipeline of `tenant` with the steps `before`."
  def private_pipeline(tenant, before, attrs \\ %{}) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "Prepare order",
          host_pattern: "192.0.2.10",
          private: true,
          before: before,
          implementation: [@continue]
        },
        attrs
      ),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!()
  end

  @doc "A Set step that writes `value` to the request header `name`."
  def set_header(name, value),
    do: set("set-#{name}", %{"in" => "request_headers", "name" => name}, value)

  @doc "A Set step that writes `value` to `location`."
  def set(id, location, value) do
    %{
      "id" => id,
      "plugin" => "set",
      "settings" => %{"values" => [%{"to" => location, "value" => value}]}
    }
  end

  @doc "A saved request of `tenant`; `content` as `SavedRequest` takes it."
  def saved_request(tenant, attrs \\ %{}) do
    %{
      tenant_id: tenant.id,
      name: "Order #{System.unique_integer([:positive])}",
      method: "POST",
      content: %{
        url: "http://192.0.2.10/orders?page=2",
        headers: [
          %{name: "X-Order", value: "saved", enabled: true},
          %{name: "X-Off", value: "off", enabled: false}
        ],
        body: ~s({"number":1})
      }
    }
    |> Map.merge(attrs)
    |> SavedRequest.create!(actor: SystemActor.new(), tenant: tenant.id)
  end

  defmacro host(ctx) do
    quote do
      {:ok, view, _html} =
        Phoenix.LiveViewTest.live_isolated(
          unquote(__MODULE__).conn(),
          unquote(__MODULE__),
          session: %{"tenant_id" => unquote(ctx).tenant.id, "user" => unquote(ctx).user}
        )

      view
    end
  end

  @doc false
  def conn, do: build_conn()

  @doc "Opens the dialog on `open_exchange` or `open_saved`, an id."
  def open(view, opening) do
    render_hook(view, "open", opening)
    Phoenix.LiveViewTest.render(view)
    view
  end

  @doc "Changes the form, `target` as the browser's phx-change has it."
  def change(view, fields, target) do
    view |> form("#replay-modal-form", fields) |> render_change(%{"_target" => target})
    view
  end

  @doc "Chooses Prepared by a pipeline, and `pipeline` in the picker."
  def prepare_by(view, pipeline) do
    view |> element("#replay-modal-mode-prepared") |> render_click()
    change(view, %{"prepare_pipeline" => pipeline.id}, ["prepare_pipeline"])
  end

  @doc "Pushes `event` to the dialog with no control drawn for it."
  def forge(view, event, params \\ %{}) do
    view |> Phoenix.LiveViewTest.with_target("#replay-modal") |> render_hook(event, params)
    view
  end

  @doc "The dialog's assigns."
  def modal(view) do
    {components, _ids, _uuids} = :sys.get_state(view.pid).components

    Enum.find_value(components, fn
      {_cid, {_module, "replay-modal", assigns, _private, _prints}} -> assigns
      _other -> nil
    end)
  end

  @doc "Waits for the preview that runs."
  def previewed(view), do: wait(view, &(not &1.preview_running and &1.preview != nil))

  @doc "Waits for the send that runs."
  def sent(view), do: wait(view, &(not &1.sending))

  defp wait(view, done?, tries \\ 250) do
    cond do
      view |> modal() |> done?.() ->
        Phoenix.LiveViewTest.render(view)
        view

      tries == 0 ->
        raise "the dialog never got there: #{inspect(Map.take(modal(view), [:sending, :preview]))}"

      true ->
        Process.sleep(20)
        wait(view, done?, tries - 1)
    end
  end
end
