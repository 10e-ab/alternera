defmodule Alternera.SSL.TrustStoreApi do
  @moduledoc """
  The trust store (`Alternera.SSL.TrustStore`) over the JSON:API and
  MCP. `SSL.TrustedRoot`'s and `SSL.TenantCertificateDistrust`'s generic
  actions and `Mcp.TrustStoreTools` call this module, so the routes and the
  tools answer the same, and it writes through `TrustStore` as the screens
  do: every write rebuilds the snapshot and retires the pools whose trust
  it takes away.

  Every function takes the action's arguments and its context (`:actor`,
  `:tenant`) and answers `{:ok, map}` or `{:error, exception}`, an
  exception both surfaces render.

    * **The installation's roots** (Admin → Trusted roots): the roots of
      the host's store, marked where Mozilla removed one, for a super
      admin.
      The actions' policies hold that; nothing here checks it again.
    * **A tenant's own narrowing** (its SSL Verification tab): members
      read, a tenant admin writes, as the tab.
    * **Applying an update** takes the SHA-256 that `check_update/2`
      answered, and is refused when the list downloaded again differs:
      what is applied is what the caller reviewed.
  """

  require Logger

  alias Alternera.Accounts.MemberName
  alias Alternera.Licensing
  alias Alternera.SSL.{MozillaRemovedRoots, RootCertificate, TrustStore}
  alias Ash.Error.Changes.InvalidArgument
  alias Ash.Error.Unknown.UnknownError

  @type result :: {:ok, map()} | {:error, term()}

  @statuses ~w(enabled disabled)
  @intervals ~w(off daily weekly monthly)
  @policies ~w(flag disable)
  @tenant_policies ~w(inherit disable)
  @decisions ~w(disable keep)

  ## ── the installation's list ─────────────────────────────────────────

  @doc """
  The roots of the host's store (of the node that answers), each with its
  status, whether it is blocked, and `removed_by_mozilla` (with
  `mozilla_removed_in` and `mozilla_removal_ref`); and the settings. `status`
  (`enabled` or `disabled`; `in_use`, the value from before roots could be
  removed, means every root) and `search` narrow the roots.
  """
  @spec list_roots(map(), map()) :: result()
  def list_roots(args, _context) do
    with {:ok, status} <- status_filter(args[:status]),
         {:ok, roots} <- read(TrustStore.store_roots()),
         {:ok, settings} <- read(TrustStore.settings()) do
      views =
        roots
        |> Enum.filter(&(status_shown?(&1.status, status) and matches?(&1, args[:search])))
        |> Enum.map(&root_view/1)

      {:ok,
       %{
         roots: views,
         count: length(views),
         counts: counts(roots),
         blocked_count: Enum.count(roots, & &1.blocked?),
         removed_still_trusted: Enum.count(roots, &flagged?/1),
         settings: settings_view(settings)
       }}
    end
  end

  @doc """
  Sets a root `enabled` or `disabled` (not trusted), by `fingerprint` (its
  SHA-256): a root of the host's store, or
  one Mozilla's removed list names. `removed`, a status that no longer
  exists, is taken as `disabled`, which trusts exactly as it did.
  """
  @spec set_root_status(map(), map()) :: result()
  def set_root_status(args, context) do
    with {:ok, status} <- one_of(legacy_status(args[:status]), @statuses, :status),
         {:ok, fp} <- required_fingerprint(args[:fingerprint]),
         {:ok, root} <-
           wrap(
             TrustStore.set_root_status(fp, String.to_existing_atom(status),
               note: args[:note],
               changed_by: who(context)
             )
           ) do
      {:ok,
       %{
         fingerprint: root.fingerprint_sha256,
         label: root.label,
         status: root.status,
         removed_by_mozilla: root.mozilla_removed,
         status_note: root.status_note,
         status_changed_by: root.status_changed_by,
         status_changed_at: root.status_changed_at
       }}
    end
  end

  @doc """
  Decides about roots Mozilla removed, by `fingerprints`: `decision`
  `disable` turns them off for every tenant, `keep` keeps trusting them and
  stops flagging them. Every fingerprint must name a removed root.
  `changed` lists the roots it changed.
  """
  @spec review_removed(map(), map()) :: result()
  def review_removed(args, context) do
    with {:ok, decision} <- one_of(args[:decision], @decisions, :decision),
         {:ok, fps} <- fingerprints(args[:fingerprints]),
         {:ok, labels} <-
           wrap(
             TrustStore.review_removed(fps, String.to_existing_atom(decision),
               note: args[:note],
               changed_by: who(context)
             )
           ) do
      {:ok, %{decision: decision, changed: labels}}
    end
  end

  @doc "The installation's blocklist, newest first."
  @spec list_blocked(map(), map()) :: result()
  def list_blocked(_args, _context) do
    with {:ok, blocked} <- read(TrustStore.list_blocked()) do
      views = Enum.map(blocked, &block_view/1)
      {:ok, %{blocked: views, count: length(views)}}
    end
  end

  @doc """
  Blocks a certificate for every tenant: `certificate` is a PEM certificate
  or a SHA-256 fingerprint, `label` and `note` optional.
  """
  @spec block(map(), map()) :: result()
  def block(args, context) do
    with {:ok, record} <- wrap(TrustStore.block(block_params(args, context))) do
      {:ok, block_view(record)}
    end
  end

  @doc "Takes an entry off the installation's blocklist, by its `id`."
  @spec unblock(map(), map()) :: result()
  def unblock(%{id: id}, context) do
    with :ok <- wrap(TrustStore.unblock(id, changed_by: who(context))) do
      {:ok, %{id: id, unblocked: true}}
    end
  end

  @doc """
  Downloads Mozilla's list of removed roots and compares it with what is
  marked: `removed`, the roots it newly names (each with `trusted`, whether
  this node's dials trust it now), and `restored`, the fingerprints it no
  longer names. Nothing is written.
  """
  @spec check_update(map(), map()) :: result()
  def check_update(_args, _context) do
    with {:ok, %{list: list, diff: diff}} <- wrap(TrustStore.check_for_update()) do
      {:ok,
       %{
         sha256: list.sha256,
         source_url: MozillaRemovedRoots.source_url(),
         total: length(list.roots),
         current: diff.removed == [] and diff.restored == [],
         removed: Enum.map(diff.removed, &removed_view/1),
         restored: diff.restored
       }}
    end
  end

  @doc """
  Downloads Mozilla's list of removed roots again and applies it, when its
  SHA-256 is `sha256`, the one `check_update/2` answered. Adds nothing to
  what a dial trusts: the roots it names are marked, and flagged or turned
  off as the removed-root policies say (`disabled` lists the ones turned
  off for every tenant, `tenants_disabled` those turned off per tenant).
  """
  @spec apply_update(map(), map()) :: result()
  def apply_update(%{sha256: expected}, context) do
    with {:ok, %{list: list}} <- wrap(TrustStore.check_for_update()),
         :ok <- same_list(list, expected),
         {:ok, summary} <- wrap(TrustStore.apply_removed_list(list, changed_by: who(context))) do
      {:ok,
       %{
         sha256: list.sha256,
         total: summary.total,
         removed: Enum.map(summary.removed, &removed_view/1),
         restored: summary.restored,
         disabled: summary.disabled,
         tenants_disabled: summary.tenants_disabled
       }}
    end
  end

  @doc """
  Sets the options: `dropped_policy` (`flag`: a root Mozilla removed stays
  trusted and is raised as a notification; `disable`: it is turned off)
  and `check_interval` (`off`, `daily`, `weekly`, `monthly`: a check that
  applies a changed list of removed roots; it needs the
  `scheduled_trust_updates` licence).
  Either may be left out.
  """
  @spec set_options(map(), map()) :: result()
  def set_options(args, context) do
    with :ok <- maybe_policy(args[:dropped_policy], context),
         :ok <- maybe_interval(args[:check_interval], context),
         {:ok, settings} <- read(TrustStore.settings()) do
      {:ok, settings_view(settings)}
    end
  end

  ## ── a tenant's own narrowing ────────────────────────────────────────

  @doc """
  The tenant's view: every root of the host's store with whether
  this tenant trusts it and, when not, why; its own blocklist; and the
  installation's, which it cannot change.
  """
  @spec tenant_view(map(), map()) :: result()
  def tenant_view(_args, context) do
    with {:ok, roots} <- read(TrustStore.store_roots()),
         {:ok, distrusts} <- read(TrustStore.list_tenant_distrusts(context.tenant)),
         {:ok, blocked} <- read(TrustStore.list_blocked()),
         {:ok, settings} <- read(TrustStore.settings()),
         {:ok, policy} <- read(TrustStore.tenant_dropped_policy(context.tenant)) do
      everywhere = MapSet.new(blocked, & &1.fingerprint_sha256)

      here =
        for d <- distrusts, d.kind == :certificate, into: MapSet.new(), do: d.fingerprint_sha256

      off_here = for d <- distrusts, d.kind == :root, into: MapSet.new(), do: d.fingerprint_sha256

      views =
        for root <- roots do
          reason = tenant_off_reason(root, everywhere, here, off_here)

          %{
            fingerprint: root.fingerprint_sha256,
            label: root.label,
            organization: root.organization,
            not_after: root.not_after,
            trusted: reason == nil,
            off_reason: reason,
            removed_by_mozilla: root.mozilla_removed,
            mozilla_removed_in: root.mozilla_removed_in,
            kept_trusted: root.mozilla_kept
          }
        end

      {:ok,
       %{
         roots: views,
         removed_still_trusted:
           Enum.count(views, &(&1.removed_by_mozilla and &1.trusted and not &1.kept_trusted)),
         dropped_policy: policy,
         installation_dropped_policy: settings.trusted_roots_dropped_policy,
         blocked: for(d <- distrusts, d.kind == :certificate, do: block_view(d)),
         installation_blocked: Enum.map(blocked, &block_view/1)
       }}
    end
  end

  @doc """
  Turns a root of the host's store off (`trusted: false`) or back on
  for this tenant alone, by `fingerprint`. A root the installation turned
  off or blocked, or one this tenant blocked, is refused: that is undone
  where it was made.
  """
  @spec set_tenant_root_trusted(map(), map()) :: result()
  def set_tenant_root_trusted(%{fingerprint: fingerprint, trusted: trusted?}, context) do
    tenant_id = context.tenant

    with {:ok, root} <- find_root(fingerprint),
         {:ok, distrusts} <- read(TrustStore.list_tenant_distrusts(tenant_id)),
         :ok <- root_switchable(root, distrusts),
         :ok <-
           set_trusted(
             root,
             Enum.find(distrusts, &(&1.fingerprint_sha256 == root.fingerprint_sha256)),
             trusted?,
             context
           ) do
      {:ok, %{fingerprint: root.fingerprint_sha256, label: root.label, trusted: trusted?}}
    end
  end

  @doc """
  Sets what happens, for this tenant, to a root Mozilla removed:
  `dropped_policy` `inherit` (as the installation) or `disable` (turned off
  here; switching to it turns off the removed roots this tenant trusts).
  """
  @spec set_tenant_options(map(), map()) :: result()
  def set_tenant_options(args, context) do
    with {:ok, policy} <- one_of(args[:dropped_policy], @tenant_policies, :dropped_policy),
         :ok <-
           wrap(
             TrustStore.set_tenant_dropped_policy(
               context.tenant,
               String.to_existing_atom(policy),
               changed_by: who(context)
             )
           ) do
      {:ok, %{dropped_policy: policy}}
    end
  end

  @doc "Blocks a certificate for this tenant alone; takes what `block/2` takes."
  @spec tenant_block(map(), map()) :: result()
  def tenant_block(args, context) do
    params = Map.put(block_params(args, context), :kind, :certificate)

    with {:ok, record} <- wrap(TrustStore.tenant_distrust(context.tenant, params)) do
      {:ok, block_view(record)}
    end
  end

  @doc "Takes an entry off this tenant's blocklist, by its `id`."
  @spec tenant_unblock(map(), map()) :: result()
  def tenant_unblock(%{id: id}, context) do
    with {:ok, distrusts} <- read(TrustStore.list_tenant_distrusts(context.tenant)),
         %{kind: :certificate} <- Enum.find(distrusts, &(&1.id == id)) || :not_found,
         :ok <- wrap(TrustStore.tenant_trust(context.tenant, id, changed_by: who(context))) do
      {:ok, %{id: id, unblocked: true}}
    else
      :not_found -> invalid(:id, "is not on this tenant's blocklist")
      %{kind: :root} -> invalid(:id, "is a root turned off here, not a blocked certificate")
      {:error, _} = error -> error
    end
  end

  ## ── helpers ─────────────────────────────────────────────────────────

  # Already as asked: nothing to write.
  defp set_trusted(_root, nil, true, _context), do: :ok
  defp set_trusted(_root, %{kind: :root}, false, _context), do: :ok

  defp set_trusted(root, nil, false, context) do
    TrustStore.tenant_distrust(context.tenant, %{
      kind: :root,
      fingerprint: root.fingerprint_sha256,
      label: root.label,
      subject: root.subject,
      created_by: who(context)
    })
    |> wrap()
    |> case do
      {:ok, _record} -> :ok
      error -> error
    end
  end

  defp set_trusted(_root, %{kind: :root} = distrust, true, context),
    do: wrap(TrustStore.tenant_trust(context.tenant, distrust.id, changed_by: who(context)))

  defp root_switchable(root, distrusts) do
    cond do
      root.status != :enabled ->
        invalid(:fingerprint, "is turned off for every tenant; a super admin turns it back on")

      MapSet.member?(TrustStore.distrusted(nil), root.fingerprint_sha256) ->
        invalid(:fingerprint, "is blocked for every tenant; a super admin unblocks it")

      Enum.any?(
        distrusts,
        &(&1.kind == :certificate and &1.fingerprint_sha256 == root.fingerprint_sha256)
      ) ->
        invalid(:fingerprint, "is on this tenant's blocklist; unblock it instead")

      true ->
        :ok
    end
  end

  defp tenant_off_reason(root, everywhere, here, off_here) do
    fp = root.fingerprint_sha256

    cond do
      root.status != :enabled -> "turned_off_for_every_tenant"
      MapSet.member?(everywhere, fp) -> "blocked_for_every_tenant"
      MapSet.member?(here, fp) -> "blocked_for_this_tenant"
      MapSet.member?(off_here, fp) -> "turned_off_for_this_tenant"
      true -> nil
    end
  end

  defp find_root(fingerprint) do
    with {:ok, fp} <- required_fingerprint(fingerprint),
         {:ok, roots} <- read(TrustStore.store_roots()) do
      case Enum.find(roots, &(&1.fingerprint_sha256 == fp)) do
        nil -> invalid(:fingerprint, "is not a root of the host's store")
        root -> {:ok, root}
      end
    end
  end

  defp required_fingerprint(text) when is_binary(text), do: fingerprint(text)
  defp required_fingerprint(_missing), do: invalid(:fingerprint, "is required")

  defp fingerprints(list) when is_list(list) and list != [] do
    Enum.reduce_while(list, {:ok, []}, fn text, {:ok, acc} ->
      case RootCertificate.normalize_fingerprint(to_string(text)) do
        {:ok, fp} -> {:cont, {:ok, [fp | acc]}}
        :error -> {:halt, invalid(:fingerprints, "holds #{text}, not a SHA-256 fingerprint")}
      end
    end)
    |> case do
      {:ok, fps} -> {:ok, Enum.reverse(fps)}
      error -> error
    end
  end

  defp fingerprints(_missing), do: invalid(:fingerprints, "names at least one root")

  defp fingerprint(text) do
    case RootCertificate.normalize_fingerprint(text) do
      {:ok, fp} -> {:ok, fp}
      :error -> invalid(:fingerprint, "is a SHA-256 fingerprint, 64 hex digits")
    end
  end

  defp same_list(list, expected) when is_binary(expected) do
    if String.downcase(String.trim(expected)) == list.sha256 do
      :ok
    else
      Logger.warning(
        "[TrustStoreApi] refused to apply Mozilla's removed list: it is #{list.sha256} now, " <>
          "the caller reviewed #{expected}"
      )

      invalid(:sha256, "differs from the list downloaded now (#{list.sha256}); check again")
    end
  end

  defp same_list(_list, _missing), do: invalid(:sha256, "is required")

  defp maybe_policy(nil, _context), do: :ok

  defp maybe_policy(policy, context) do
    with {:ok, policy} <- one_of(policy, @policies, :dropped_policy) do
      wrap(
        TrustStore.set_dropped_policy(String.to_existing_atom(policy), changed_by: who(context))
      )
    end
  end

  defp maybe_interval(nil, _context), do: :ok

  defp maybe_interval(interval, context) do
    with {:ok, interval} <- one_of(interval, @intervals, :check_interval),
         :ok <- interval_licensed(interval) do
      wrap(
        TrustStore.set_check_interval(String.to_existing_atom(interval), changed_by: who(context))
      )
    end
  end

  defp interval_licensed("off"), do: :ok

  defp interval_licensed(interval) do
    if Licensing.feature_enabled?(:scheduled_trust_updates) do
      :ok
    else
      Logger.warning("[TrustStoreApi] refused a #{interval} check: not licensed")
      invalid(:check_interval, "needs the scheduled_trust_updates licence; only off is allowed")
    end
  end

  # Callers written before roots could no longer be removed: `in_use` (every
  # root not removed) is every root now, and `removed` trusts as `disabled`.
  defp status_filter(status) when status in [nil, "in_use"], do: {:ok, nil}
  defp status_filter(status), do: one_of(status, @statuses, :status)

  defp legacy_status("removed"), do: "disabled"
  defp legacy_status(status), do: status

  defp status_shown?(_status, nil), do: true
  defp status_shown?(status, wanted), do: Atom.to_string(status) == wanted

  defp matches?(_root, search) when search in [nil, ""], do: true

  defp matches?(root, search) do
    needle = search |> String.trim() |> String.downcase()

    Enum.any?(
      [root.label, root.organization, root.subject, root.fingerprint_sha256],
      &(is_binary(&1) and String.contains?(String.downcase(&1), needle))
    )
  end

  defp one_of(value, allowed, field) do
    text = to_string(value)

    if text in allowed,
      do: {:ok, text},
      else: invalid(field, "is one of #{Enum.join(allowed, ", ")}")
  end

  defp block_params(args, context) do
    text = String.trim(args[:certificate] || "")
    source = if String.contains?(text, "-----BEGIN"), do: %{pem: text}, else: %{fingerprint: text}
    Map.merge(source, %{label: args[:label], note: args[:note], created_by: who(context)})
  end

  defp counts(roots) do
    Enum.reduce(roots, %{enabled: 0, disabled: 0}, fn root, acc ->
      Map.update!(acc, root.status, &(&1 + 1))
    end)
  end

  defp flagged?(root),
    do:
      root.mozilla_removed and not root.mozilla_kept and root.status == :enabled and
        not root.blocked?

  defp root_view(root) do
    %{
      fingerprint: root.fingerprint_sha256,
      label: root.label,
      organization: root.organization,
      subject: root.subject,
      not_before: root.not_before,
      not_after: root.not_after,
      status: root.status,
      blocked: root.blocked?,
      removed_by_mozilla: root.mozilla_removed,
      mozilla_removed_in: root.mozilla_removed_in,
      mozilla_removal_ref: root.mozilla_removal_ref,
      kept_trusted: root.mozilla_kept,
      kept_by: root.mozilla_kept_by,
      status_note: root.status_note,
      status_changed_by: root.status_changed_by,
      status_changed_at: root.status_changed_at
    }
  end

  defp block_view(entry) do
    %{
      id: entry.id,
      fingerprint: entry.fingerprint_sha256,
      label: entry.label,
      subject: entry.subject,
      note: entry.note,
      created_by: entry.created_by,
      inserted_at: entry.inserted_at
    }
  end

  defp removed_view(root) do
    %{
      fingerprint: root.fingerprint_sha256,
      label: root.label,
      removed_in: root.removed_in,
      removal_ref: root.removal_ref,
      trusted: root.trusted
    }
  end

  defp settings_view(settings) do
    %{
      removed_list_sha256: settings.trusted_roots_removed_list_sha256,
      removed_list_applied_at: settings.trusted_roots_removed_list_applied_at,
      dropped_policy: settings.trusted_roots_dropped_policy,
      check_interval: settings.trusted_roots_check_interval,
      check_licensed: Licensing.feature_enabled?(:scheduled_trust_updates),
      last_checked_at: settings.trusted_roots_last_checked_at,
      last_check_result: settings.trusted_roots_last_check_result
    }
  end

  defp who(%{actor: %{email: email} = user}) when not is_nil(email), do: MemberName.shown(user)
  defp who(_context), do: nil

  # `TrustStore`'s reads answer `:error`, logged there.
  defp read({:ok, rows}), do: {:ok, rows}

  defp read(:error),
    do: {:error, UnknownError.exception(error: "the database could not be read")}

  # `TrustStore`'s writes log their own failure; the reason goes back in words.
  defp wrap({:ok, _} = ok), do: ok
  defp wrap(:ok), do: :ok

  defp wrap({:error, reason}),
    do: invalid(:request, TrustStore.describe_error(reason))

  defp invalid(field, message),
    do: {:error, InvalidArgument.exception(field: field, message: message)}
end
