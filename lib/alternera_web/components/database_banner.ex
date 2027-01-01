defmodule AlterneraWeb.Components.DatabaseBanner do
  @moduledoc """
  The banner over every page while the database is offline or only reads
  (`Alternera.Proxy.DatabaseHealth`). It cannot be closed.

  Drawn again when `current_user` changes, which `AlterneraWeb.OfflineGuard`
  sees to when the health does.
  """
  use Phoenix.Component

  import AlterneraWeb.Components.Icon, only: [icon: 1]

  alias Alternera.Proxy.DatabaseHealth
  alias AlterneraWeb.Settings.Shared.TimezoneHelpers

  attr :current_user, :map, default: nil
  attr :link, :boolean, default: true, doc: "to the page that says what works, for members"

  def banner(assigns) do
    assigns = assign(assigns, :said, said(DatabaseHealth.status(), assigns.current_user))

    ~H"""
    <div
      :if={@said}
      id="database-banner"
      role="status"
      class="px-4 py-3 flex items-center justify-between border-b bg-white dark:bg-gray-800 border-gray-200 dark:border-gray-700 border-l-4 border-l-amber-500 dark:border-l-amber-500"
    >
      <div class="flex items-center gap-2 min-w-0">
        <.icon
          name="hero-exclamation-triangle"
          class="w-5 h-5 flex-shrink-0 text-amber-600 dark:text-amber-400"
        />
        <span class="text-sm text-gray-900 dark:text-gray-100">
          <strong>{elem(@said, 0)}</strong>
          {elem(@said, 1)}
        </span>
        <.link
          :if={@link}
          navigate="/database-outage"
          class="text-sm underline flex-shrink-0 text-amber-700 dark:text-amber-300"
        >
          See what works
        </.link>
      </div>
    </div>
    """
  end

  defp said(%{state: :online}, _user), do: nil

  defp said(%{state: :cannot_save, since: since}, user) do
    {"The database is read-only since #{clock(since, user)}.",
     "You can look at everything, but changes cannot be saved."}
  end

  defp said(%{declared: %{by: by, at: at}}, user) do
    {"#{by} declared the database offline at #{clock(at, user)}.",
     "Traffic goes on. Nothing can be changed here until it is back online."}
  end

  defp said(%{since: since}, user) do
    {"The database is offline since #{clock(since, user)}.",
     "Traffic goes on. Nothing can be changed here until it is back."}
  end

  @doc "A time as `HH:MM` for `user`, with the date when it is not today's."
  @spec clock(DateTime.t() | nil, map() | nil) :: String.t()
  def clock(nil, _user), do: "a moment ago"

  def clock(at, user) do
    zone = TimezoneHelpers.user_timezone(user)
    at = local(at, zone)

    if DateTime.to_date(at) == DateTime.to_date(local(DateTime.utc_now(), zone)),
      do: Calendar.strftime(at, "%H:%M"),
      else: Calendar.strftime(at, "%Y-%m-%d %H:%M")
  end

  defp local(at, zone) do
    case DateTime.shift_zone(at, zone) do
      {:ok, local} -> local
      {:error, _unknown_zone} -> at
    end
  end
end
