defmodule AlterneraWeb.GuestLive.Requests do
  @moduledoc """
  A guest's requests (plan 072 phase 9), at `/guest/requests`: the
  requests that name a system they decide about or look after, and those
  they asked for, newest first, read through `GuestLive.Scope`.
  `live_action` `:new` is "Ask for something" (`/guest/requests/new`),
  copied from the member start of a request (`RequestLive.New`): the need
  in their own words and the type of request, plus which of their systems
  it is about (`?system=` picks one). It goes straight to the team as a
  submitted request with the text kept (`Intake` action `:ask`): a guest
  has no assistant and does not edit drafts.
  """

  use AlterneraWeb, :live_view

  require Logger

  alias Alternera.ErrorMessage
  alias Alternera.Intakes.Flow
  alias AlterneraWeb.Components.RecordPage
  alias AlterneraWeb.GuestLive.{Scope, System}
  alias AlterneraWeb.HomeLive

  on_mount {AlterneraWeb.GuestAuth, :guest_required}

  @impl true
  def mount(params, _session, socket) do
    %{tenant_id: tenant_id, person: person, current_user: user} = socket.assigns

    socket =
      case socket.assigns.live_action do
        :new ->
          types = Scope.types(tenant_id)

          assign(socket,
            page_title: "Ask for something",
            types: types,
            type_id: types |> List.first() |> then(&(&1 && &1.id)),
            systems: Scope.systems(person),
            picked: List.wrap(params["system"]),
            text: "",
            error: nil
          )

        _index ->
          requests = Scope.requests(tenant_id, person, user.id)
          waiting = MapSet.new(Scope.waiting(requests, person), & &1.request.id)
          assign(socket, page_title: "Requests", requests: requests, waiting: waiting)
      end

    {:ok, socket}
  end

  @impl true
  def handle_event("type", %{"type" => id}, socket), do: {:noreply, assign(socket, :type_id, id)}

  def handle_event("change", params, socket),
    do:
      {:noreply,
       assign(socket, text: params["text"] || "", picked: params["systems"] || [], error: nil)}

  def handle_event("send", params, socket) do
    case AlterneraWeb.GuestAuth.current_person(socket) do
      {:ok, person} ->
        send_request(params, assign(socket, :person, person))

      :gone ->
        {:noreply,
         socket
         |> put_flash(:error, "Your view was taken away.")
         |> push_navigate(to: "/guest")}
    end
  end

  # The person was just read again, so a part taken away while the page
  # was open no longer counts.
  defp send_request(params, socket) do
    %{tenant_id: tenant_id, person: person, current_user: user, type_id: type_id} = socket.assigns
    text = params["text"] || ""
    picked = params["systems"] || []

    case Scope.ask(tenant_id, person, user.id, text, type_id, picked) do
      {:ok, request} ->
        {:noreply,
         socket
         |> put_flash(:info, "Sent. The team has your request and answers in its conversation.")
         |> push_navigate(to: "/guest/requests/#{request.id}")}

      {:error, error} ->
        Logger.error("Guest requests: asking for something failed: #{inspect(error)}")
        message = if is_binary(error), do: error, else: ErrorMessage.human(error)
        {:noreply, assign(socket, text: text, picked: picked, error: message)}
    end
  end

  @impl true
  def render(%{live_action: :new} = assigns) do
    ~H"""
    <Layouts.guest
      flash={@flash}
      current_user={@current_user}
      person={@person}
      tenants={@guest_tenants}
      tenant_id={@tenant_id}
      clients={@guest_clients}
      active={:requests}
    >
      <div class="alternera-page alternera-request-start" id="guest-ask-page">
        <h1 class="alternera-page-title">What do you need?</h1>
        <p class="alternera-page-lede">
          Describe it in your own words, or paste the mail where it was asked for. It goes to the team, who make a request of it and answer you in its conversation.
        </p>

        <.callout :if={@error} kind={:error} id="guest-ask-error" class="mb-3">{@error}</.callout>

        <form id="guest-ask-form" phx-change="change" phx-submit="send">
          <RecordPage.prose_field
            id="guest-ask-text"
            name="text"
            value={@text}
            label="What you need"
            empty="For example: we want orders from the web shop to end up in the ERP by themselves …"
            composer
            send="sends it"
            debounce="300"
          />

          <div :if={@systems != []} class="mt-4" id="guest-ask-systems">
            <p class="text-sm font-medium mb-2">Which of your systems is it about?</p>
            <input type="hidden" name="systems[]" value="" />
            <label :for={{system, _part} <- @systems} class="flex items-center gap-2 text-sm py-1">
              <input
                type="checkbox"
                name="systems[]"
                value={system.id}
                checked={system.id in @picked}
                class="alternera-check"
                id={"guest-ask-system-#{system.id}"}
              />
              {system.name}
            </label>
          </div>

          <p :if={@types != []} class="text-sm font-medium mt-4 mb-2">What kind of request is it?</p>
          <div class="flex flex-wrap items-center gap-3">
            <div
              :if={@types != []}
              class="alternera-segmented"
              role="radiogroup"
              aria-label="Type of request"
            >
              <button
                :for={type <- @types}
                type="button"
                id={"guest-ask-type-#{type.key}"}
                class="alternera-segment px-3"
                role="radio"
                aria-checked={to_string(@type_id == type.id)}
                phx-click="type"
                phx-value-type={type.id}
              >
                {type.name}
              </button>
            </div>
          </div>

          <div class="flex gap-2 mt-4">
            <button type="submit" id="guest-ask-send" class="alternera-btn alternera-btn-primary">Send it to the team</button>
            <.link navigate="/guest" class="alternera-btn alternera-btn-secondary">Not now</.link>
          </div>
        </form>
      </div>
    </Layouts.guest>
    """
  end

  def render(assigns) do
    ~H"""
    <Layouts.guest
      flash={@flash}
      current_user={@current_user}
      person={@person}
      tenants={@guest_tenants}
      tenant_id={@tenant_id}
      clients={@guest_clients}
      active={:requests}
    >
      <div class="alternera-page" id="guest-requests">
        <div class="alternera-page-titlebar">
          <div>
            <h1 class="alternera-page-title">Requests</h1>
            <p class="alternera-page-lede">
              The requests that name the systems you decide about or look after, and those you asked for.
            </p>
          </div>
          <div class="alternera-page-actions">
            <.link
              navigate="/guest/requests/new"
              class="alternera-btn alternera-btn-primary"
              id="guest-requests-ask"
            >
              Ask for something
            </.link>
          </div>
        </div>
        <p :if={@requests == []} class="alternera-page-note" id="guest-requests-none">
          No requests yet.
        </p>
        <div :if={@requests != []} class="alternera-card overflow-hidden mt-4">
          <table class="alternera-table">
            <thead>
              <tr>
                <th>Request</th><th>Asked by</th><th>When</th><th>State</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={request <- @requests} id={"guest-request-row-#{request.id}"}>
                <td>
                  <.link navigate={"/guest/requests/#{request.id}"} class="alternera-row-link">{request.title}</.link>
                </td>
                <td>{System.asked_by(request, @current_user)}</td>
                <td>{HomeLive.day(request.submitted_at || request.inserted_at)}</td>
                <td>
                  <%= if MapSet.member?(@waiting, request.id) do %>
                    <.alternera_badge color="amber">Waiting for your yes</.alternera_badge>
                  <% else %>
                    <.alternera_badge color={Flow.color(request.status)}>
                      {Flow.label(request.status)}
                    </.alternera_badge>
                  <% end %>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </div>
    </Layouts.guest>
    """
  end
end
