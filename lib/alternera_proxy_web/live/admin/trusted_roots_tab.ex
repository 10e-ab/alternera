defmodule AlterneraProxyWeb.Admin.TrustedRootsTab do
  @moduledoc """
  The installation's trusted roots (`AlterneraProxy.SSL.TrustStore`): the
  roots of the host's store, which every tenant's upstream TLS dials verify
  against in `:verify_peer` mode, marked where Mozilla removed them from
  its root store, and the certificates refused in every verifying mode.

  Rendered on Admin → Trusted roots, and on a tenant's SSL Verification
  tab for a super admin on an installation without `:super_admin_bypass`
  (the Free edition), who cannot open the admin panel. Every event checks
  that the user is a super admin again: the page that renders it is not
  the only way an event arrives.

  Four parts:

    * **Removed by Mozilla**: when Mozilla's list of removed roots was
      applied, **Check for update** (downloads and applies it in a task:
      a mark adds and takes no trust, so it needs no confirmation; the
      policy then flags or turns off the newly removed roots), what
      happens to a root Mozilla removed (flag or turn off), and the
      scheduled check (`:scheduled_trust_updates`). A callout counts the
      removed roots still trusted and opens the review. A root Mozilla
      adds is never shown: only a root that is no longer trusted matters.
    * **Roots**: this node's host store, searchable, filtered by status
      or to the roots Mozilla removed, each with a switch (enabled /
      disabled), Remove / Restore, and a "Removed by Mozilla" badge. A
      root is keyed by its fingerprint: one no decision was made about
      and Mozilla did not remove has no row. Under **Removed by Mozilla**
      each row has a checkbox and the selection is turned off, or kept
      trusted (`TrustStore.review_removed/3`), which stops its flag.
    * **Blocklist**: certificates refused anywhere in a chain.

  Every write goes through `TrustStore`, which rebuilds this node's
  snapshot before it returns, tells the other nodes, and retires the pools
  whose trust it takes away.
  """

  use AlterneraProxyWeb, :live_component

  require Logger

  import AlterneraProxyWeb.NotificationHelpers
  import AlterneraProxyWeb.Components.EnabledSwitch, only: [switch_button: 1]

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.SSL.TrustStore
  alias AlterneraProxyWeb.Components.TrustedRoots

  @filters ~w(in_use enabled disabled removed mozilla_removed)

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:filter, "in_use")
     |> assign(:search, "")
     |> assign(:update, nil)
     |> assign(:checking?, false)
     |> assign(:selected, MapSet.new())
     |> assign(:block_form, TrustedRoots.block_form())
     |> assign(:block_error, nil)}
  end

  @impl true
  def update(assigns, socket) do
    socket =
      socket
      |> assign(:id, assigns.id)
      |> assign(:current_user, assigns.current_user)
      |> assign(:timezone, assigns[:timezone] || "UTC")

    {:ok, if(socket.assigns[:roots], do: socket, else: load(socket))}
  end

  defp load(socket) do
    {roots, read_error?} = ok_or_empty(TrustStore.store_roots())
    {blocked, blocked_error?} = ok_or_empty(TrustStore.list_blocked())

    settings =
      case TrustStore.settings() do
        {:ok, settings} -> settings
        :error -> nil
      end

    socket
    |> assign(:roots, roots)
    |> assign(:blocked, blocked)
    |> assign(:settings, settings)
    |> assign(:read_error?, read_error? or blocked_error? or settings == nil)
    |> assign(:schedule_licensed?, Licensing.feature_enabled?(:scheduled_trust_updates))
    |> assign(:counts, counts(roots))
    |> assign(:flagged, Enum.filter(roots, &flagged?/1))
    |> keep_selection()
    |> refilter()
  end

  # Removed by Mozilla, still trusted here, and not kept on purpose.
  defp flagged?(root),
    do:
      root.mozilla_removed and not root.mozilla_kept and root.status == :enabled and
        not root.blocked?

  # A selection holds only roots Mozilla removed that are still listed.
  defp keep_selection(socket) do
    removed = for root <- socket.assigns.roots, root.mozilla_removed, do: root.fingerprint_sha256
    assign(socket, :selected, MapSet.intersection(socket.assigns.selected, MapSet.new(removed)))
  end

  # The rows the table shows, kept as an assign: a template variable would
  # switch off change tracking and resend every row on every render.
  defp refilter(socket) do
    %{roots: roots, filter: filter, search: search} = socket.assigns
    assign(socket, :visible_roots, visible_roots(roots, filter, search))
  end

  defp ok_or_empty({:ok, rows}), do: {rows, false}
  defp ok_or_empty(:error), do: {[], true}

  defp counts(roots) do
    Enum.reduce(roots, %{enabled: 0, disabled: 0, removed: 0, blocked: 0}, fn root, acc ->
      acc
      |> Map.update!(root.status, &(&1 + 1))
      |> Map.update!(:blocked, &if(root.blocked?, do: &1 + 1, else: &1))
    end)
  end

  ## ── events ──────────────────────────────────────────────────────────

  @impl true
  def handle_event(event, params, socket) do
    if socket.assigns.current_user.is_super_admin == true do
      handle(event, params, socket)
    else
      Logger.warning(
        "[TrustedRootsTab] refused #{event} from user #{socket.assigns.current_user.id}: " <>
          "not a super admin"
      )

      {:noreply, notify_error(socket, "Only a super admin can change the trusted roots.")}
    end
  end

  defp handle("filter", %{"filter" => filter}, socket) when filter in @filters,
    do: {:noreply, socket |> assign(:filter, filter) |> refilter()}

  # Opens the review on the flagged roots, all selected.
  defp handle("review_flagged", _params, socket) do
    {:noreply,
     socket
     |> assign(:filter, "mozilla_removed")
     |> assign(:search, "")
     |> assign(:selected, MapSet.new(socket.assigns.flagged, & &1.fingerprint_sha256))
     |> refilter()}
  end

  defp handle("toggle_select", %{"fingerprint" => fp}, socket) do
    selected = socket.assigns.selected

    selected =
      if MapSet.member?(selected, fp),
        do: MapSet.delete(selected, fp),
        else: MapSet.put(selected, fp)

    {:noreply, socket |> assign(:selected, selected) |> keep_selection()}
  end

  defp handle("select_visible", _params, socket) do
    visible =
      for root <- socket.assigns.visible_roots, root.mozilla_removed, do: root.fingerprint_sha256

    {:noreply, assign(socket, :selected, MapSet.new(visible))}
  end

  defp handle("clear_selection", _params, socket),
    do: {:noreply, assign(socket, :selected, MapSet.new())}

  defp handle("review", %{"decision" => decision}, socket) when decision in ~w(disable keep) do
    decision = String.to_existing_atom(decision)
    fingerprints = MapSet.to_list(socket.assigns.selected)

    case TrustStore.review_removed(fingerprints, decision, changed_by: who(socket)) do
      {:ok, labels} ->
        {:noreply,
         socket
         |> assign(:selected, MapSet.new())
         |> load()
         |> notify_success(review_message(decision, labels))}

      {:error, error} ->
        Logger.error("[TrustedRootsTab] reviewing removed roots failed: #{inspect(error)}")

        {:noreply, notify_error(socket, "Not saved: " <> TrustStore.describe_error(error) <> ".")}
    end
  end

  defp handle("search", %{"search" => search}, socket),
    do: {:noreply, socket |> assign(:search, search) |> refilter()}

  # Keeps the server's copy of the form in step with what is typed, so the
  # reset after a block is a change the browser receives.
  defp handle("block_change", %{"block" => params}, socket),
    do: {:noreply, socket |> assign(:block_form, TrustedRoots.block_form(params))}

  defp handle("toggle_root", %{"fingerprint" => fp}, socket) do
    with_root(socket, fp, fn socket, root ->
      set_status(socket, root, if(root.status == :enabled, do: :disabled, else: :enabled))
    end)
  end

  defp handle("remove_root", %{"fingerprint" => fp}, socket),
    do: with_root(socket, fp, &set_status(&1, &2, :removed))

  defp handle("restore_root", %{"fingerprint" => fp}, socket),
    do: with_root(socket, fp, &set_status(&1, &2, :enabled))

  # A mark adds and takes no trust, so the check applies the list at once;
  # the removed-root policy then decides what a newly removed root becomes.
  defp handle("check_update", _params, socket) do
    changed_by = who(socket)

    {:noreply,
     socket
     |> assign(:checking?, true)
     |> assign(:update, nil)
     |> start_async(:check_update, fn ->
       with {:ok, %{list: list}} <- TrustStore.check_for_update() do
         TrustStore.apply_removed_list(list, changed_by: changed_by)
       end
     end)}
  end

  defp handle("dismiss_update", _params, socket), do: {:noreply, assign(socket, :update, nil)}

  defp handle("set_dropped_policy", %{"policy" => policy}, socket)
       when policy in ~w(flag disable) do
    policy = String.to_existing_atom(policy)

    case TrustStore.set_dropped_policy(policy, changed_by: who(socket)) do
      :ok ->
        message =
          if policy == :disable,
            do: "A root Mozilla removed is now turned off.",
            else: "A root Mozilla removed now stays trusted and is flagged."

        {:noreply, socket |> load() |> notify_success(message)}

      {:error, error} ->
        Logger.error(
          "[TrustedRootsTab] setting the removed-root policy failed: #{inspect(error)}"
        )

        {:noreply, notify_error(socket, "The setting could not be saved.")}
    end
  end

  defp handle("set_schedule", %{"interval" => interval}, socket)
       when interval in ~w(off daily weekly monthly) do
    interval = String.to_existing_atom(interval)

    if interval != :off and not socket.assigns.schedule_licensed? do
      Logger.warning("[TrustedRootsTab] refused a #{interval} check: not licensed")
      {:noreply, notify_error(socket, "A scheduled check needs a licence.")}
    else
      case TrustStore.set_check_interval(interval, changed_by: who(socket)) do
        :ok ->
          {:noreply, load(socket)}

        {:error, error} ->
          Logger.error("[TrustedRootsTab] setting the check interval failed: #{inspect(error)}")
          {:noreply, notify_error(socket, "The schedule could not be saved.")}
      end
    end
  end

  defp handle("block", %{"block" => params}, socket) do
    case TrustStore.block(TrustedRoots.block_params(params, who(socket))) do
      {:ok, record} ->
        {:noreply,
         socket
         |> load()
         |> assign(:block_form, TrustedRoots.block_form())
         |> assign(:block_error, nil)
         |> notify_success("#{record.label} is blocked for every tenant.")}

      {:error, error} ->
        Logger.warning("[TrustedRootsTab] blocking a certificate was refused: #{inspect(error)}")

        {:noreply,
         socket
         |> assign(:block_form, TrustedRoots.block_form(params))
         |> assign(:block_error, "Not blocked: " <> TrustStore.describe_error(error) <> ".")}
    end
  end

  defp handle("unblock", %{"id" => id}, socket) do
    case TrustStore.unblock(id, changed_by: who(socket)) do
      :ok ->
        {:noreply, socket |> load() |> notify_success("Unblocked.")}

      {:error, error} ->
        Logger.error("[TrustedRootsTab] unblocking #{id} failed: #{inspect(error)}")
        {:noreply, notify_error(socket, "The certificate could not be unblocked.")}
    end
  end

  defp handle(event, params, socket) do
    Logger.warning("[TrustedRootsTab] unexpected event #{event}: #{inspect(params)}")
    {:noreply, socket}
  end

  @impl true
  def handle_async(:check_update, {:ok, {:ok, summary}}, socket) do
    socket = socket |> assign(:checking?, false) |> assign(:update, {:ok, summary}) |> load()

    # What the check marked is shown at once, under its own filter.
    socket =
      if summary.removed != [],
        do: socket |> assign(:filter, "mozilla_removed") |> refilter(),
        else: socket

    {:noreply, socket}
  end

  def handle_async(:check_update, {:ok, {:error, reason}}, socket) do
    Logger.error("[TrustedRootsTab] checking Mozilla's removed list failed: #{inspect(reason)}")

    {:noreply,
     socket
     |> assign(:checking?, false)
     |> assign(:update, {:error, TrustStore.describe_error(reason)})}
  end

  def handle_async(:check_update, {:exit, reason}, socket) do
    Logger.error("[TrustedRootsTab] checking for an update crashed: #{inspect(reason)}")

    {:noreply,
     socket
     |> assign(:checking?, false)
     |> assign(:update, {:error, "the check stopped unexpectedly"})}
  end

  defp with_root(socket, fp, fun) do
    case Enum.find(socket.assigns.roots, &(&1.fingerprint_sha256 == fp)) do
      nil -> {:noreply, socket}
      root -> fun.(socket, root)
    end
  end

  defp set_status(socket, root, status) do
    case TrustStore.set_root_status(root.fingerprint_sha256, status, changed_by: who(socket)) do
      {:ok, _root} ->
        {:noreply, socket |> load() |> notify_success(status_message(root.label, status))}

      {:error, error} ->
        Logger.error(
          "[TrustedRootsTab] setting #{root.label} #{status} failed: #{inspect(error)}"
        )

        {:noreply, notify_error(socket, "#{root.label} could not be changed.")}
    end
  end

  defp status_message(label, :enabled), do: "#{label} is trusted again."
  defp status_message(label, :disabled), do: "#{label} is no longer trusted by any tenant."
  defp status_message(label, :removed), do: "#{label} is removed from the view and not trusted."

  defp review_message(_decision, []), do: "Nothing needed changing."

  defp review_message(:disable, labels),
    do: "No tenant trusts #{Enum.join(labels, ", ")} any more."

  defp review_message(:keep, labels),
    do:
      "#{Enum.join(labels, ", ")} #{if length(labels) == 1, do: "stays", else: "stay"} " <>
        "trusted and no longer flagged."

  defp who(socket), do: socket.assigns.current_user.email |> to_string()

  ## ── helpers for the template ────────────────────────────────────────

  @doc false
  def visible_roots(roots, filter, search) do
    needle = search |> String.trim() |> String.downcase()

    Enum.filter(roots, &(status_shown?(&1, filter) and matches?(&1, needle)))
  end

  defp status_shown?(root, "in_use"), do: root.status != :removed
  defp status_shown?(root, "enabled"), do: root.status == :enabled and not root.blocked?
  defp status_shown?(root, "disabled"), do: root.status == :disabled or root.blocked?
  defp status_shown?(root, "removed"), do: root.status == :removed
  defp status_shown?(root, "mozilla_removed"), do: root.mozilla_removed

  defp matches?(_root, ""), do: true

  defp matches?(root, needle) do
    Enum.any?(
      [root.label, root.organization, root.subject, root.fingerprint_sha256],
      &(is_binary(&1) and String.contains?(String.downcase(&1), needle))
    )
  end

  @doc false
  # Mozilla's removal, as a short text: the releases, when the list says.
  def removed_title(root) do
    case root.mozilla_removed_in do
      nil -> "Mozilla removed this root from its root store"
      releases -> "Mozilla removed this root from its root store in " <> releases
    end
  end

  @doc false
  # The removal's reference as a link when it is one (a Bugzilla URL);
  # otherwise nil and the template shows it as text.
  def removal_link("http" <> _ = url), do: url
  def removal_link(_ref), do: nil
end
