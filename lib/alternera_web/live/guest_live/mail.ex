defmodule AlterneraWeb.GuestLive.Mail do
  @moduledoc """
  What a guest is sent by mail (`stakeholder-login-page.html` screen 10),
  at `/guest/mail`, under "What I am sent by mail" in the menu under their
  name: each kind of mail at once, in the morning summary or not by mail,
  the three-day reminder, and what is always sent
  (`Components.MailChoices`).

  The settings are on the guest's `Landscape.Person`, written with their
  own login through the `:set_mail` action, whose policy lets the person
  whose login it is write them; the admin sees them on the person's page.
  Each change saves at once. `Landscape.PersonMail` sends by them.
  """

  use AlterneraWeb, :live_view

  require Logger

  alias Alternera.Accounts.GuestLogins
  alias Alternera.Landscape.People
  alias AlterneraWeb.Components.MailChoices

  on_mount {AlterneraWeb.GuestAuth, :guest_required}

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "What you are sent by mail")
     |> assign(:invited_by, GuestLogins.invited_by_name(socket.assigns.guest_login))
     |> assign(:saved, false)
     |> assign(:error, nil)}
  end

  @impl true
  def handle_event("set_mail", %{"mail" => params}, socket),
    do: save(socket, MailChoices.parse(params))

  def handle_event("toggle_mail_reminder", _params, socket),
    do: save(socket, %{mail_reminder: !socket.assigns.person.mail_reminder})

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp save(socket, attrs) when attrs == %{}, do: {:noreply, socket}

  defp save(socket, attrs) do
    %{person: person, current_user: user} = socket.assigns

    case People.set_mail(person, user, attrs) do
      {:ok, person} ->
        {:noreply, assign(socket, person: person, saved: true, error: nil)}

      {:error, error} ->
        Logger.error("Guest mail: saving what #{person.id} is sent failed: #{inspect(error)}")

        {:noreply,
         assign(socket, saved: false, error: "That could not be saved. Try again in a moment.")}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.guest
      flash={@flash}
      current_user={@current_user}
      person={@person}
      tenants={@guest_tenants}
      tenant_id={@tenant_id}
      clients={@guest_clients}
      active={:mail}
    >
      <div class="alternera-page" id="guest-mail">
        <div class="alternera-page-titlebar">
          <div>
            <h1 class="alternera-page-title">What you are sent by mail</h1>
            <p class="alternera-page-lede" id="guest-mail-lede">
              <%= if @person.email do %>
                Mail goes to <b>{@person.email}</b>.
              <% else %>
                No mail address is set for you, so nothing is sent. Ask whoever invited you.
              <% end %>
              You can answer any of them by replying: the answer lands where the question was asked.
            </p>
          </div>
        </div>

        <.callout :if={@error} kind={:error} class="mb-4" id="guest-mail-error">
          {@error}
        </.callout>

        <div class="mt-5">
          <MailChoices.mail_choices id="guest-mail-choices" person={@person} saved={@saved} />
        </div>

        <p class="alternera-page-note mt-4 max-w-[70ch]" id="guest-mail-note">
          {@invited_by || "Whoever invited you"} chose this to begin with. What you change here they can see on your page, so that they know what reaches you.
        </p>
      </div>
    </Layouts.guest>
    """
  end
end
