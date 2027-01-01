defmodule AlterneraWeb.NotificationHelpers do
  @moduledoc """
  Helper functions for displaying consistent notifications across the application.
  Each function shows both a traditional flash message (for persistence) and a
  modern toast notification (for immediate visual feedback).
  """

  import Phoenix.LiveView

  alias Alternera.Proxy.DatabaseHealth

  @doc """
  Show a success notification with green styling.
  """
  def notify_success(socket, message) do
    socket
    |> put_flash(:info, message)
    |> push_event("notification", %{
      type: "success",
      message: message
    })
  end

  @doc """
  Show an error notification with red styling. While the database is offline or
  read-only, a message that something failed is followed by that reason, which
  the caller may not know.
  """
  def notify_error(socket, message) do
    message = with_database(message)

    socket
    |> put_flash(:error, message)
    |> push_event("notification", %{
      type: "error",
      message: message
    })
  end

  defp with_database(message) when is_binary(message) do
    cond do
      message =~ "database is" -> message
      not (message =~ ~r/failed|could not|cannot|unable|was not/i) -> message
      DatabaseHealth.offline?() -> message <> " (the database is offline)"
      DatabaseHealth.cannot_save?() -> message <> " (the database is read-only)"
      true -> message
    end
  end

  defp with_database(message), do: message

  @doc """
  Show an info notification with blue styling.
  """
  def notify_info(socket, message) do
    socket
    |> put_flash(:info, message)
    |> push_event("notification", %{
      type: "info",
      message: message
    })
  end

  @doc """
  Show a warning notification with yellow styling.
  """
  def notify_warning(socket, message) do
    socket
    |> put_flash(:warning, message)
    |> push_event("notification", %{
      type: "warning",
      message: message
    })
  end

  @doc """
  Show a toast on this page only, without the flash message the `notify_*`
  helpers also set. For news about other people's work that matters only to
  whoever is looking at the page now, such as a record another user deleted
  from an open list (`AlterneraWeb.ListChanges`, spec 061). Nothing is
  stored and a user on another page is not told. `id:` replaces a toast
  with the same id in place instead of adding one.
  """
  def toast(socket, type, message, opts \\ [])
      when type in [:success, :error, :info, :warning] do
    payload =
      case Keyword.get(opts, :id) do
        nil -> %{type: Atom.to_string(type), message: message}
        id -> %{type: Atom.to_string(type), message: message, id: id}
      end

    push_event(socket, "notification", payload)
  end

  @doc """
  Renders an Ash error as one human-readable sentence for a flash message.

  `Alternera.ErrorMessage` is the single implementation, shared with the
  MCP tools, so a toast and an MCP client suppress exactly the same things
  (policy breakdowns, bread crumbs, stacktraces) — see its moduledoc.
  """
  @spec format_ash_error(term()) :: String.t()
  defdelegate format_ash_error(error), to: Alternera.ErrorMessage, as: :human

  @doc "One error's message, prefixed with its field when it has one."
  @spec error_message(term()) :: String.t()
  defdelegate error_message(error), to: Alternera.ErrorMessage, as: :human

  @doc """
  The one sentence a surface shows when it refuses to do something because
  outbound email is off (`Alternera.SystemSettings.email_enabled?/0`).
  `subject` names what was not sent — "nothing", "no invitation" — and is
  read straight into "so \#{subject} was sent".

  Every such refusal is worded here so the surfaces cannot drift apart. What
  they must NOT share is the remedy: only a super admin can reach Admin →
  System, so pointing a tenant admin at it would be an instruction they
  cannot follow. `email_off_message_for_admin/1` adds it; this one states
  the fact and stops.
  """
  @spec email_off_message(String.t()) :: String.t()
  def email_off_message(subject \\ "nothing"),
    do: "Email is off on this installation, so #{subject} was sent."

  @doc "The same, for a page only a super admin reaches; names the remedy."
  @spec email_off_message_for_admin(String.t()) :: String.t()
  def email_off_message_for_admin(subject \\ "nothing"),
    do: email_off_message(subject) <> " Turn it on under Admin → Email to send mail."
end
