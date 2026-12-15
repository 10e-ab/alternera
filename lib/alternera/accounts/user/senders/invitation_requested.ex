defmodule Alternera.Accounts.User.Senders.InvitationRequested do
  @moduledoc """
  The sender of the `:invitation` strategy on `Alternera.Accounts.User`.

  An invitation is made only by `Accounts.GuestLogins`, which asks the
  strategy for the token and mails it with the admin's text. A request
  through the strategy's request route, which `auth_routes` mounts with
  every magic link strategy, therefore sends nothing: nobody can have an
  invitation sent to an address by asking for one.
  """

  use AshAuthentication.Sender

  require Logger

  @impl true
  def send(_user_or_identity, _token, _opts) do
    Logger.warning("An invitation was asked for through the request route; nothing was sent")
    :ok
  end
end
