defmodule AlterneraWeb.QuantumReadinessLive do
  @moduledoc """
  The Quantum readiness page, `/quantum-readiness`, the third view under
  Systems: the tenant's crypto inventory, which systems and hosts still
  agree a classical key exchange, read from the recorded connections of the
  last seven days (`Landscape.KeyExchangeInventory`).

  Four figures head it (the share of connections that were post-quantum,
  the upstream hosts that were not, the clients whose hello offered no
  post-quantum group, and the tenant's key exchange policy with the hosts it
  marked as would refuse), then one row per system and direction, a host no
  system claims on a row of its own, each with the policy its hosts have
  (`Inventory.with_policy/2`). The rows can be filtered and exported
  as CSV or JSON. The figures are read once connected, off the process; a
  failed read says so and shows none.
  """

  use AlterneraWeb, :live_view

  require Logger

  alias Alternera.ExportImport.Picks
  alias Alternera.Landscape.KeyExchangeInventory, as: Inventory
  alias Alternera.Landscape.Overview
  alias Alternera.Landscape.People
  alias Alternera.Landscape.Systems
  alias Alternera.Proxy.SiteCache
  alias Alternera.Settings
  alias Alternera.SSL.KeyExchange
  alias Alternera.SSL.KeyExchangePolicy
  alias AlterneraWeb.SystemsLive.Components, as: SystemsComponents

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_required}
  on_mount AlterneraWeb.Components.ListTabs

  import AlterneraWeb.Components.ListTabs, only: [list_tabs: 1]

  @days 7
  @hosts_shown 3
  @empty_filters %{"find" => "", "direction" => "", "kind" => "", "named" => ""}

  @impl true
  def mount(params, _session, socket) do
    user = socket.assigns.current_user
    tenant_id = user && user.current_tenant_id

    tenant_query =
      if socket.assigns[:tenant_from_url] && tenant_id, do: %{"tenant_id" => tenant_id}, else: %{}

    {:ok,
     socket
     |> assign(:page_title, "Quantum readiness")
     |> assign(:current_scope, user)
     |> assign(:tenant_id, tenant_id)
     |> assign(:tenant_query, tenant_query)
     |> assign(:systems, [])
     |> assign(:people_count, 0)
     |> assign(:list_error, nil)
     |> assign(:inventory, :loading)
     |> assign(:filters, Map.put(@empty_filters, "find", find_param(params)))
     |> assign(
       :can_export,
       Picks.may_export?(user, tenant_id, socket.assigns[:mount_memberships])
     )
     |> assign(
       :can_admin,
       SystemsComponents.can_admin?(user, tenant_id, socket.assigns[:mount_memberships])
     )
     |> load_registry()
     |> read_inventory()}
  end

  # `?find=` from a system's page, which links here found to that system.
  defp find_param(%{"find" => find}) when is_binary(find), do: String.slice(find, 0, 200)
  defp find_param(_params), do: ""

  defp load_registry(%{assigns: %{tenant_id: nil}} = socket),
    do: assign(socket, list_error: "Pick a tenant to see its key exchange.")

  defp load_registry(socket) do
    %{tenant_id: tenant_id, current_user: actor} = socket.assigns

    with {:ok, systems} <- Systems.list(tenant_id, actor),
         {:ok, people} <- People.list(tenant_id, actor) do
      assign(socket, systems: systems, people_count: length(people), list_error: nil)
    else
      {:error, error} ->
        Logger.error(
          "Quantum readiness: failed to read the systems of #{tenant_id}: #{inspect(error)}"
        )

        assign(socket, systems: [], list_error: "The systems could not be read.")
    end
  end

  defp read_inventory(%{assigns: %{tenant_id: nil}} = socket), do: socket

  defp read_inventory(socket) do
    if connected?(socket) do
      tenant_id = socket.assigns.tenant_id
      systems = socket.assigns.systems
      {from, to} = Overview.window(@days)

      socket
      |> assign(:inventory, :loading)
      |> start_async(:inventory, fn -> inventory(tenant_id, systems, from, to) end)
    else
      socket
    end
  end

  defp inventory(tenant_id, systems, from, to) do
    with {:ok, rows} <- Inventory.read(tenant_id, from, to),
         {:ok, clients} <- Inventory.clients(tenant_id, from, to) do
      names = Map.new(systems, &{&1.id, &1.name})
      settings = Settings.get_settings(tenant_id)

      entries =
        rows
        |> Inventory.entries(Systems.matcher_of(systems), names)
        |> Inventory.with_policy(settings, &tenant_site(tenant_id, &1))

      {:ok,
       %{
         entries: entries,
         totals: Inventory.totals(rows),
         clients: clients,
         policy: policy_summary(settings, rows)
       }}
    end
  end

  # The reverse site of this tenant that serves `host`, for its own key
  # exchange setting; nil when none does.
  defp tenant_site(tenant_id, host) do
    case SiteCache.match(host) do
      {:ok, %{tenant_id: ^tenant_id} = entry} -> entry
      _ -> nil
    end
  end

  # The tile's figures: each direction's own setting (an exception sets a
  # host, not the direction), the exceptions, and the hosts the rows list
  # with connections marked as would refuse in the window, by direction:
  # counted from the same rows as the list, so the tile and the rows agree.
  defp policy_summary(settings, rows) do
    marked = Enum.filter(rows, &(&1.would_refuse > 0))

    %{
      upstream: KeyExchangePolicy.mode_for(settings, :upstream, nil),
      client: KeyExchangePolicy.mode_for(settings, :client, nil),
      exceptions: length(Map.get(settings, :key_exchange_exceptions, [])),
      marked_upstream: Enum.count(marked, &(&1.direction == :upstream)),
      marked_client: Enum.count(marked, &(&1.direction == :inbound))
    }
  end

  @impl true
  def handle_async(:inventory, {:ok, {:ok, inventory}}, socket),
    do: {:noreply, assign(socket, :inventory, {:ok, inventory})}

  def handle_async(:inventory, {:ok, {:error, error}}, socket) do
    Logger.error(
      "Quantum readiness: failed to read the key exchange of #{socket.assigns.tenant_id}: #{inspect(error)}"
    )

    {:noreply, assign(socket, :inventory, :failed)}
  end

  def handle_async(:inventory, {:exit, reason}, socket) do
    Logger.error(
      "Quantum readiness: the key exchange read of #{socket.assigns.tenant_id} exited: #{inspect(reason)}"
    )

    {:noreply, assign(socket, :inventory, :failed)}
  end

  @impl true
  def handle_event("filters", %{"filters" => filters}, socket),
    do:
      {:noreply,
       assign(
         socket,
         :filters,
         Map.merge(@empty_filters, Map.take(filters, Map.keys(@empty_filters)))
       )}

  def handle_event("clear_filters", _params, socket),
    do: {:noreply, assign(socket, :filters, @empty_filters)}

  def handle_event("refresh", _params, socket),
    do: {:noreply, socket |> load_registry() |> read_inventory()}

  def handle_event("export", %{"format" => format}, socket) when format in ~w(csv json) do
    %{current_user: user, tenant_id: tenant_id, inventory: inventory} = socket.assigns

    case Picks.may_export?(user, tenant_id) && inventory do
      false ->
        Logger.warning(
          "Quantum readiness: export of tenant #{inspect(tenant_id)} refused for user " <>
            inspect(user && user.id)
        )

        {:noreply, put_flash(socket, :error, Picks.export_refusal())}

      {:ok, inventory} ->
        format = String.to_existing_atom(format)
        entries = keep(inventory.entries, socket.assigns.filters)
        date = Date.to_iso8601(Date.utc_today())

        {:noreply,
         push_event(socket, "download", %{
           filename: "key-exchange-inventory-#{date}.#{format}",
           content: Base.encode64(Inventory.export(entries, format)),
           content_type: if(format == :csv, do: "text/csv", else: "application/json")
         })}

      _ ->
        {:noreply, put_flash(socket, :error, "The inventory has not been read yet.")}
    end
  end

  # The menu sends only csv or json; anything else is a crafted event.
  def handle_event("export", params, socket) do
    Logger.warning("Quantum readiness: export with an unknown format: #{inspect(params)}")
    {:noreply, put_flash(socket, :error, "That export format is not offered.")}
  end

  # ── filters ─────────────────────────────────────────────────────────

  @doc """
  The entries that pass `filters`: a text found in a system's name or one
  of its hosts, a direction, a key exchange (Classical takes TLS 1.2 too, as
  in the Monitor), and named or not.
  """
  def keep(entries, filters) do
    needle = (filters["find"] || "") |> String.trim() |> String.downcase()

    Enum.filter(entries, fn entry ->
      found?(entry, needle) and direction?(entry, filters["direction"]) and
        kind?(entry, filters["kind"]) and named?(entry, filters["named"])
    end)
  end

  defp found?(_entry, ""), do: true

  defp found?(entry, needle) do
    names = [entry.system && entry.system.name | Enum.map(entry.hosts, & &1.host)]
    Enum.any?(names, &(is_binary(&1) and String.contains?(String.downcase(&1), needle)))
  end

  defp direction?(_entry, value) when value in [nil, ""], do: true
  defp direction?(entry, value), do: Atom.to_string(entry.direction) == value

  defp kind?(_entry, value) when value in [nil, ""], do: true
  defp kind?(entry, "classical"), do: entry.kind in [:classical, :tls12]
  defp kind?(entry, value), do: Atom.to_string(entry.kind) == value

  defp named?(_entry, value) when value in [nil, ""], do: true
  defp named?(entry, "named"), do: entry.system != nil
  defp named?(entry, "unnamed"), do: entry.system == nil

  defp filter_count(filters),
    do: Enum.count(filters, fn {_key, value} -> value not in [nil, ""] end)

  defp entries(:loading), do: []
  defp entries(:failed), do: []
  defp entries({:ok, inventory}), do: inventory.entries

  # ── presentation ───────────────────────────────────────────────────

  @doc false
  def kind_label(:post_quantum), do: "Post-quantum"
  def kind_label(:mixed), do: "Mixed"
  def kind_label(:classical), do: "Classical"
  def kind_label(:tls12), do: "TLS 1.2"
  def kind_label(:unrecorded), do: "Not recorded"

  @doc """
  The pill colour of a kind: sky for post-quantum, orange for classical and
  TLS 1.2, with the word in the pill (`ObservatoryLive.StatusColours`'s
  colour-blind-safe pair). The system page's facts strip uses it too.
  """
  def kind_color(:post_quantum), do: "sky"
  def kind_color(:mixed), do: "indigo"
  def kind_color(:classical), do: "orange"
  def kind_color(:tls12), do: "orange"
  def kind_color(:unrecorded), do: "gray"

  @doc """
  A policy mode in words, as the tenant's Key exchange tab names them.
  """
  def mode_label(:prefer), do: "Prefer"
  def mode_label(:report), do: "Require, report only"
  def mode_label(:require), do: "Require, enforced"
  def mode_label(:classical_only), do: "Classical only"

  # A host's policy: its mode, or what the exception that sets it does.
  defp policy_label(%{mode: :prefer, exception: pattern}) when is_binary(pattern),
    do: "Allow classical"

  defp policy_label(%{mode: :not_covered}), do: "Not covered"
  defp policy_label(%{mode: mode}), do: mode_label(mode)

  @doc """
  A row's policy lines: one per label, with the exception patterns that set
  it (two hosts allowed classical by two exceptions read as one line).
  """
  def policy_lines(policies) do
    policies
    |> Enum.group_by(&{policy_label(&1), is_binary(&1.exception)}, & &1.exception)
    |> Enum.map(fn {{label, exception?}, patterns} ->
      %{label: label, exceptions: if(exception?, do: Enum.sort(patterns), else: [])}
    end)
    |> Enum.sort_by(&{&1.label == "Not covered", &1.label})
  end

  # The tile's sentence: what each side does, each side named when they
  # differ, so an enforced side is not hidden behind a report-only one.
  defp policy_note(policy) do
    sides = [
      {"Upstream", side_note(policy.upstream, policy.marked_upstream)},
      {"Clients", side_note(policy.client, policy.marked_client)}
    ]

    case Enum.reject(sides, fn {_side, note} -> is_nil(note) end) do
      [] ->
        "Nothing is refused"

      # Both sides alike, and no count that would read as one side's.
      [{_, note}, {_, note}] when policy.marked_upstream + policy.marked_client == 0 ->
        String.capitalize(note, :ascii)

      notes ->
        Enum.map_join(notes, "; ", fn {side, note} -> "#{side}: #{note}" end)
    end
  end

  defp side_note(_mode, marked) when marked > 0,
    do: "#{marked} #{plural(marked, "host")} would have been refused"

  defp side_note(:report, _marked), do: "nothing would have been refused"
  defp side_note(:require, _marked), do: "not post-quantum is refused"
  defp side_note(_mode, _marked), do: nil

  defp exceptions_note(0), do: nil
  defp exceptions_note(count), do: "#{count} #{plural(count, "exception")} by host"

  @doc "`word`, in the plural unless `count` is 1."
  def plural(1, word), do: word
  def plural(_count, word), do: word <> "s"

  defp direction_label(:upstream), do: "Upstream"
  defp direction_label(:inbound), do: "Inbound"

  @doc false
  def share(0, whole) when whole > 0, do: "0%"

  def share(part, whole) when whole > 0 do
    case part / whole * 100 do
      value when value < 1 -> "<1%"
      value when value > 99 and part < whole -> ">99%"
      value -> "#{round(value)}%"
    end
  end

  def share(_part, _whole), do: "-"

  defp width(part, whole) when whole > 0, do: "width:#{Float.round(part / whole * 100, 2)}%"
  defp width(_part, _whole), do: "width:0"

  defp versions(versions),
    do:
      versions
      |> Enum.map(&String.replace(&1, "TLSv", ""))
      |> Enum.map(&String.replace(&1, "TLS ", ""))
      |> Enum.uniq()
      |> Enum.join(", ")

  defp best(entry), do: Inventory.best_group(entry)

  defp hosts_shown, do: @hosts_shown

  defp number(value), do: SystemsComponents.compact(value)

  defp group_title(groups), do: Enum.join(groups, ", ")

  defp post_quantum_group?(group), do: KeyExchange.post_quantum?(group)
end
