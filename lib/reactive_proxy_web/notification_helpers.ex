defmodule ReactiveProxyWeb.NotificationHelpers do
  @moduledoc """
  Helper functions for displaying consistent notifications across the application.
  Each function shows both a traditional flash message (for persistence) and a
  modern toast notification (for immediate visual feedback).
  """

  import Phoenix.LiveView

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
  Show an error notification with red styling.
  """
  def notify_error(socket, message) do
    socket
    |> put_flash(:error, message)
    |> push_event("notification", %{
      type: "error",
      message: message
    })
  end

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
  Clear all flash messages from the socket.
  """
  def clear_notifications(socket) do
    socket
    |> clear_flash()
  end

  @doc """
  Show notification based on result tuple.
  Useful for handling {:ok, _} and {:error, _} results consistently.
  """
  def notify_result(socket, {:ok, _}, success_message) do
    notify_success(socket, success_message)
  end

  def notify_result(socket, {:error, %{errors: errors}}, _success_message) when is_list(errors) do
    error_messages = Enum.map_join(errors, ", ", &format_error/1)

    notify_error(socket, error_messages)
  end

  def notify_result(socket, {:error, error}, _success_message) do
    notify_error(socket, format_error(error))
  end

  @doc """
  Renders an Ash error as one human-readable sentence for a flash message.

  `ReactiveProxy.ErrorMessage` is the single implementation, shared with the
  MCP tools, so a toast and an MCP client suppress exactly the same things
  (policy breakdowns, bread crumbs, stacktraces) — see its moduledoc.
  """
  @spec format_ash_error(term()) :: String.t()
  defdelegate format_ash_error(error), to: ReactiveProxy.ErrorMessage, as: :human

  @doc "One error's message, prefixed with its field when it has one."
  @spec error_message(term()) :: String.t()
  defdelegate error_message(error), to: ReactiveProxy.ErrorMessage, as: :human

  @doc """
  The one sentence a surface shows when it refuses to do something because
  outbound email is off (`ReactiveProxy.SystemSettings.email_enabled?/0`).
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
    do: email_off_message(subject) <> " Turn it on under Admin → System to send mail."

  # Helper to format various error types
  defp format_error(%{message: message}), do: message
  defp format_error(%{error: error}), do: to_string(error)
  defp format_error(error) when is_binary(error), do: error
  defp format_error(error), do: inspect(error)
end
