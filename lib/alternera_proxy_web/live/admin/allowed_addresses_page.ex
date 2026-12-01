defmodule AlterneraProxyWeb.Admin.AllowedAddressesPage do
  @moduledoc """
  Admin → Allowed addresses: the hosts the SSRF guard lets through
  (`AlterneraProxy.SsrfAllowlist`).

  **From the environment** shows the configured list read-only, with where
  it came from. **Added here** is a textarea of the saved list, read from the
  database on mount (`SystemSettings.read_ssrf_allowlist/0`), checked entry
  by entry on change with `SsrfAllowlist.normalize/1` and saved with
  `SystemSettings.put_ssrf_allowlist/1`, which applies it on every node at
  once.

  The page edits in place: the field carries the blue edge while it differs
  from what is stored, and the save bar (`AlterneraProxyWeb.Components.SaveBar`)
  counts it, saves and discards. `AdminLive` is told the count
  (`{:admin_page_dirty, count}`) so its side navigation asks before leaving.

  Rendered only with the `:multi_user` gate (`AdminLive`); a save that
  arrives anyway is refused by the facade and logged here.
  `AdminLive.mount/3` is the authorization boundary.

  A component's own flash is dropped, so every message is a `notify_*`
  toast.
  """

  use AlterneraProxyWeb, :live_component

  import AlterneraProxyWeb.NotificationHelpers
  import AlterneraProxyWeb.Components.SettingRow, only: [setting_row: 1, settings_section: 1]
  import AlterneraProxyWeb.Components.SaveBar, only: [save_bar: 1]

  require Logger

  alias AlterneraProxy.ErrorMessage
  alias AlterneraProxy.SsrfAllowlist
  alias AlterneraProxy.SystemSettings
  alias AlterneraProxyWeb.UserDocs.Help

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:initialized, false)
     |> assign(:reported_dirty, 0)}
  end

  @impl true
  def update(assigns, socket) do
    socket =
      socket
      |> assign(:current_user, assigns.current_user)
      |> assign(:leave_to, assigns[:leave_to])

    socket =
      if socket.assigns.initialized do
        socket
      else
        socket
        |> assign(:initialized, true)
        |> load()
      end

    {:ok, socket}
  end

  @impl true
  # Checks the entries as typed; stores nothing.
  def handle_event("validate", %{"ssrf_allowlist" => %{"hosts" => text}}, socket)
      when is_binary(text) do
    errors =
      case SsrfAllowlist.normalize(text) do
        {:ok, _hosts} -> []
        {:error, errors} -> errors
      end

    {:noreply, socket |> assign_form(text, errors) |> report_dirty()}
  end

  def handle_event("save", %{"ssrf_allowlist" => %{"hosts" => text}}, socket)
      when is_binary(text) do
    user_id = socket.assigns.current_user.id

    case SystemSettings.put_ssrf_allowlist(text) do
      {:ok, hosts} ->
        Logger.info("[Admin.AllowedAddressesPage] saved by #{user_id}: #{inspect(hosts)}")
        saved = Enum.join(hosts, "\n")

        {:noreply,
         socket
         |> assign(:read_error?, false)
         |> assign(:saved_text, saved)
         |> assign_form(saved, [])
         |> report_dirty()
         |> notify_success("Saved; applies now on every instance")}

      {:error, {:invalid, errors}} ->
        Logger.warning("[Admin.AllowedAddressesPage] rejected for #{user_id}: #{inspect(errors)}")

        {:noreply,
         socket
         |> assign_form(text, errors)
         |> notify_error("Allowed upstream addresses were not saved — check the listed entries")}

      {:error, :not_licensed} ->
        Logger.warning(
          "[Admin.AllowedAddressesPage] not saved for #{user_id}: " <>
            "the multi_user licensing gate is off"
        )

        {:noreply,
         socket
         |> assign_form(text, [])
         |> notify_error("Allowed upstream addresses are gated by licensing and were not saved")}

      {:error, error} ->
        Logger.error("[Admin.AllowedAddressesPage] not saved for #{user_id}: #{inspect(error)}")

        {:noreply,
         socket
         |> assign_form(text, [])
         |> notify_error(
           "Allowed upstream addresses were not saved: " <> ErrorMessage.human(error)
         )}
    end
  end

  def handle_event("discard", _params, socket) do
    {:noreply,
     socket
     |> assign_form(socket.assigns.saved_text, [])
     |> report_dirty()}
  end

  # The saved list is read from the database, not the snapshot, so the form
  # shows what is stored even when this node's snapshot lags. When the read
  # fails (`read_ssrf_allowlist/0` logs it) the form falls back to the
  # snapshot and the page says so.
  defp load(socket) do
    {saved, read_error?} =
      case SystemSettings.read_ssrf_allowlist() do
        {:ok, hosts} ->
          {hosts, false}

        :error ->
          Logger.error(
            "[Admin.AllowedAddressesPage] saved SSRF allowlist could not be read; " <>
              "showing this node's snapshot"
          )

          {SsrfAllowlist.saved(), true}
      end

    text = Enum.join(saved, "\n")

    socket
    |> assign(:configured, SsrfAllowlist.configured())
    |> assign(:source, SsrfAllowlist.configured_source())
    |> assign(:read_error?, read_error?)
    |> assign(:saved_text, text)
    |> assign_form(text, [])
  end

  defp assign_form(socket, text, errors) do
    configured = socket.assigns.configured

    changed =
      if canonical(text) == canonical(socket.assigns.saved_text), do: [], else: ["hosts"]

    socket
    |> assign(:form, to_form(%{"hosts" => text}, as: :ssrf_allowlist))
    |> assign(:errors, errors)
    |> assign(:changed, changed)
    # By meaning, not by spelling: `mule.local:8081` adds nothing to a
    # configured `mule.local`.
    |> assign(
      :in_env,
      Enum.filter(SsrfAllowlist.entries(text), &SsrfAllowlist.covered_by?(&1, configured))
    )
  end

  # Line endings, blank lines and spacing are not changes; the entries are.
  defp canonical(text), do: SsrfAllowlist.entries(text)

  # `AdminLive` asks before leaving while this is above zero.
  defp report_dirty(socket) do
    count = length(socket.assigns.changed)

    if count != socket.assigns.reported_dirty do
      send(self(), {:admin_page_dirty, count})
      assign(socket, :reported_dirty, count)
    else
      socket
    end
  end
end
