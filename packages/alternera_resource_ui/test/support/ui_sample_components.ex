defmodule AlterneraProxy.Resource.UISample.Screen do
  @moduledoc false
  use AlterneraProxy.Resource.UI, :surface

  @impl true
  # Counts deliveries, so a test sees a message arrive once.
  def update(%{message: {"pings", n}}, socket),
    do: {:ok, assign(socket, pinged: n, pings: (socket.assigns[:pings] || 0) + 1)}

  def update(assigns, socket) do
    socket = assign(socket, assigns)
    {:ok, records} = Records.list(socket.assigns.ctx, sort: [code: :asc])
    {:ok, assign(socket, records: records.records, pinged: socket.assigns[:pinged])}
  end

  @impl true
  def handle_event("subscribe", _params, socket) do
    UI.subscribe(socket, "pings")
    {:noreply, socket}
  end

  def handle_event("ping", _params, socket) do
    UI.broadcast(socket.assigns.ctx, "pings", 7)
    {:noreply, socket}
  end

  def handle_event("tab", %{"tab" => tab}, socket) do
    UI.put_params(socket.assigns.ctx, %{tab: tab})
    UI.set_title(socket.assigns.ctx, "Gadgets: #{tab}")
    {:noreply, socket}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id}>
      <p id={@prefix <> "tab"}>{@params["tab"] || "all"}</p>
      <p :if={@pinged} id={@prefix <> "pinged"}>{@pinged} ({@pings})</p>
      <button id={@prefix <> "subscribe"} phx-click="subscribe" phx-target={@myself}>Sub</button>
      <button id={@prefix <> "ping"} phx-click="ping" phx-target={@myself}>Ping</button>
      <button id={@prefix <> "tab-b"} phx-click="tab" phx-value-tab="b" phx-target={@myself}>B</button>
      <.actions ctx={@ctx} on="resource" />
      <.record_table id={@prefix <> "table"} records={@records} ctx={@ctx}>
        <:cell :let={{field, record}}>
          <%= if field == :active do %>
            <.actions ctx={@ctx} record={record} />
          <% else %>
            <.value value={Map.get(record, field)} />
          <% end %>
        </:cell>
      </.record_table>
    </div>
    """
  end
end

defmodule AlterneraProxy.Resource.UISample.Overview do
  @moduledoc false
  use AlterneraProxy.Resource.UI, :surface

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id}><.card><:title>Overview</:title>Hello</.card></div>
    """
  end
end

defmodule AlterneraProxy.Resource.UISample.WeightCell do
  @moduledoc false
  use AlterneraProxy.Resource.UI, :slot

  def render(assigns), do: ~H"<span>{@value} kg</span>"
end

defmodule AlterneraProxy.Resource.UISample.SummaryPanel do
  @moduledoc false
  use AlterneraProxy.Resource.UI, :component

  @impl true
  def render(assigns), do: ~H|<div id={@id}>{@record.name}</div>|
end

defmodule AlterneraProxy.Resource.UISample.CardsView do
  @moduledoc false
  use AlterneraProxy.Resource.UI, :component

  @impl true
  def render(assigns),
    do: ~H|<div id={@id}><.card :for={r <- @records}>{r.code}</.card></div>|
end

defmodule AlterneraProxy.Resource.UISample.Stocktake do
  @moduledoc false
  use AlterneraProxy.Resource.UI, :handler

  @impl true
  def handle_action(:stocktake, :resource, %{note: note} = input, ctx) do
    # Asked from the action's task: the runner passes it on afterwards.
    UI.notify(ctx, :info, "Counting #{note}")

    if note == "fail",
      do: {:error, "The store is closed"},
      else: {:ok, "Counted #{input[:count]}: #{note}", download: {"stock.csv", "code\n"}}
  end

  # A handler whose task dies (an exit is not rescued): the runner still
  # reports, and tells the host its records may have changed.
  def handle_action(:recount, :resource, _input, _ctx), do: exit(:lost)
end
