defmodule AlterneraWeb.SignInLinkLive do
  @moduledoc """
  Where a sign-in link by mail lands (plan 072 phase 9), at
  `/sign-in/link/:token`: one button that posts the token to the
  `:magic_link` strategy's sign-in route. The strategy asks for this click
  (`require_interaction?`) so that a mail scanner that opens every link
  does not use the link up. A link that has run out comes back to
  `/sign-in?link=expired` (`AuthController.failure/3`).
  """

  use AlterneraWeb, :live_view

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_optional}

  @impl true
  def mount(%{"token" => token}, _session, socket),
    do: {:ok, assign(socket, page_title: "Sign in", token: token)}

  @impl true
  def render(assigns) do
    ~H"""
    <main class="min-h-screen bg-gray-100 dark:bg-slate-900">
      <div class="alternera-gate">
        <div class="alternera-card alternera-gate-box" id="sign-in-link">
          <div class="alternera-gate-brand">
            <img src="/images/alternera-logo.svg" class="w-7 h-7" alt="" /> Alternera
          </div>
          <h1>Sign in</h1>
          <p>Your link is good. Press the button to come in.</p>
          <.form for={%{}} id="sign-in-link-go" action={~p"/auth/user/magic_link"} method="post">
            <input type="hidden" name="token" value={@token} />
            <button type="submit" class="alternera-btn alternera-btn-primary w-full">
              Sign in
            </button>
          </.form>
        </div>
      </div>
    </main>
    """
  end
end
