defmodule AlterneraWeb.GuestLive.TurnedOff do
  @moduledoc """
  Where a guest lands while every tenant they are a guest of has Requests
  turned off (`Alternera.TenantFeatures`): the guest pages are part of it
  (`AlterneraWeb.GuestAuth`).
  """

  use AlterneraWeb, :live_view

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_optional}

  @impl true
  def mount(_params, _session, %{assigns: %{current_user: nil}} = socket),
    do: {:ok, redirect(socket, to: "/sign-in")}

  def mount(_params, _session, socket),
    do: {:ok, assign(socket, :page_title, "Turned off")}

  @impl true
  def render(assigns) do
    ~H"""
    <main class="min-h-screen bg-gray-100 dark:bg-slate-900">
      <div class="alternera-gate">
        <div class="alternera-card alternera-gate-box" id="guest-turned-off">
          <div class="alternera-gate-brand">
            <img src="/images/alternera-logo.svg" class="w-7 h-7" alt="" /> Alternera
          </div>
          <h1>These pages are turned off</h1>
          <p>
            Nothing has been deleted. Ask whoever invited you if you still need them.
          </p>
          <.link
            navigate={~p"/guest"}
            class="alternera-btn alternera-btn-secondary"
            id="guest-try-again"
          >
            Try again
          </.link>
        </div>
      </div>
    </main>
    """
  end
end
