defmodule Alternera.SSL.TrustStore do
  @moduledoc """
  The roots an upstream TLS dial trusts, and the certificates it refuses.

  ## What a dial trusts

  A tenant in `:verify_peer` mode verifies the upstream against the
  installation's **anchors**:

    * the roots of the host's store (`:public_key.cacerts_get/0`: the
      operating system's, or the file OTP was pointed at), each node its
      own;
    * less every root an operator set `:disabled`
      (`Alternera.SSL.TrustedRoot`);
    * less every certificate on the installation's blocklist
      (`Alternera.SSL.BlockedCertificate`);
    * less, for one tenant, the certificates it distrusts itself
      (`Alternera.SSL.TenantCertificateDistrust`).

  ## Roots Mozilla removed

  Mozilla's list of the roots it removed from its root store
  (`Alternera.SSL.MozillaRemovedRoots`, from the CCADB) marks the
  `TrustedRoot` rows it names `mozilla_removed` (`apply_removed_list/2`, by
  hand or by `Alternera.Workers.TrustedRootsUpdateChecker`). It adds
  nothing to what a dial trusts; a root Mozilla adds is of no interest. What
  happens to a removed root the host's store still holds is the
  installation's `trusted_roots_dropped_policy`:

    * `:flag` (the default): it stays trusted, and an installation-wide
      `:error` notification (`dropped_notification_reference/0`) lists it
      while it does. Turning the root off, or blocking it, resolves it.
    * `:disable`: it is set `:disabled` when the list newly names it, as
      "Mozilla's list", and a `:warning` notification
      (`disabled_notification_reference/0`) says which roots went. An
      operator may turn one back on.

  A tenant narrows that for itself (`Tenant.trusted_roots_dropped_policy`):
  `:inherit` follows the installation, `:disable` turns a removed root off
  for that tenant alone (a `TenantCertificateDistrust` of kind `:root`, made
  by "Mozilla's list", which a tenant admin may drop again). Each tenant
  that still trusts a removed root carries the same `:error` notification,
  scoped to it (`reconcile_dropped_notification/2`).

  **Distrusted** certificates (`distrusted/1`: the installation's blocklist
  plus the tenant's own entries) are refused wherever they stand in a chain,
  in every verifying mode, by `Alternera.SSL.CertificateVerifier`.

  ## The snapshot

  Every dial reads these lists, so they are a `:persistent_term` snapshot
  with each tenant's anchors worked out in advance, never a database read.
  `Loader` builds it at boot, rebuilds it every `Loader.reload_interval_ms/0`
  and when another node announces a change on `pubsub_topic/0`. A write
  through this module rebuilds this node's snapshot before it returns, then
  announces the change. A rebuild that takes trust away retires the upstream
  pools whose connections were verified under it, on each node (`Loader`).

  Before the loader has read the database a dial trusts the host's store
  as it stands, which is what it trusted before this module.

  ## Writes

  The functions below write as the system actor; the web layer authorizes
  the operator first (a super admin for the installation's list, a tenant
  admin for a tenant's own entries). Every error is logged.
  """

  require Ash.Query
  require Logger

  alias Alternera.Accounts.{InstallationSettings, Tenant}
  alias Alternera.KeptReads
  alias Alternera.Monitoring.SystemNotifications
  alias Alternera.Repo
  alias Alternera.SSL.{BlockedCertificate, MozillaRemovedRoots, RootCertificate}
  alias Alternera.SSL.{TenantCertificateDistrust, TrustedRoot, X509}
  alias Alternera.SSL.TrustStore.Loader
  alias Alternera.SystemActor

  @snapshot_key {__MODULE__, :snapshot}
  @pubsub_topic "trust_store"
  @dropped_notification "trusted_roots_dropped"
  @disabled_notification "trusted_roots_auto_disabled"
  @mozilla_actor "Mozilla's list"
  @link "/admin?admin_tab=trusted_roots"

  # An anchor as `:public_key.cacerts_get/0` hands it out: the DER with its
  # decoded form beside it, so a handshake does not decode the list again.
  @type anchor :: {:cert, binary(), tuple()}

  @type snapshot :: %{
          source: :database | :host,
          anchors: [anchor()],
          anchor_fingerprints: MapSet.t(String.t()),
          store_fingerprints: MapSet.t(String.t()),
          blocked: MapSet.t(String.t()),
          tenants: %{
            optional(String.t()) => %{
              anchors: [anchor()],
              anchor_fingerprints: MapSet.t(String.t()),
              distrusted: MapSet.t(String.t())
            }
          },
          flagged: [%{fingerprint_sha256: String.t(), label: String.t()}]
        }

  ## ── reads on the dial path ──────────────────────────────────────────

  @doc """
  The certificates a `:verify_peer` dial of `tenant_id` (or of no tenant,
  `nil`) takes as trust anchors, each already decoded (`t:anchor/0`), as
  the `:cacerts` option takes them. `anchor_ders/1` for the DER alone.
  """
  @spec anchors(String.t() | nil) :: [anchor()]
  def anchors(tenant_id) do
    case snapshot() do
      nil -> host_anchors()
      snapshot -> tenant_view(snapshot, tenant_id).anchors
    end
  end

  @doc "The DER of each of `anchors/1`."
  @spec anchor_ders(String.t() | nil) :: [binary()]
  def anchor_ders(tenant_id), do: Enum.map(anchors(tenant_id), fn {:cert, der, _otp} -> der end)

  @doc """
  The fingerprints a dial of `tenant_id` refuses wherever they stand in the
  chain: the installation's blocklist and the tenant's own entries. Empty
  when there are none, and before the loader has run.
  """
  @spec distrusted(String.t() | nil) :: MapSet.t(String.t())
  def distrusted(tenant_id) do
    case snapshot() do
      nil -> MapSet.new()
      snapshot -> tenant_view(snapshot, tenant_id).distrusted
    end
  end

  @doc "The snapshot, or `nil` before the loader has run."
  @spec snapshot() :: snapshot() | nil
  def snapshot, do: :persistent_term.get(@snapshot_key, nil)

  @doc """
  Replaces the snapshot. Rewriting a persistent term makes the VM scan
  every process, so an equal snapshot is not written again. Returns the
  snapshot it replaced.
  """
  @spec put_snapshot(snapshot()) :: snapshot() | nil
  def put_snapshot(snapshot) do
    previous = snapshot()
    if previous != snapshot, do: :persistent_term.put(@snapshot_key, snapshot)
    previous
  end

  @doc "Drops the snapshot (tests)."
  @spec clear_snapshot() :: :ok
  def clear_snapshot do
    :persistent_term.erase(@snapshot_key)
    :ok
  end

  defp tenant_view(snapshot, nil),
    do: %{anchors: snapshot.anchors, distrusted: snapshot.blocked}

  defp tenant_view(snapshot, tenant_id) do
    case snapshot.tenants do
      %{^tenant_id => view} -> view
      _ -> %{anchors: snapshot.anchors, distrusted: snapshot.blocked}
    end
  end

  @doc """
  The roots of the host's store, decoded, `[]` when they cannot be read:
  `:public_key.cacerts_get/0`, or the DER list in
  `:trust_store_host_roots` when it is set (tests stand in a store of their
  own with it).
  """
  @spec host_anchors() :: [anchor()]
  def host_anchors do
    source =
      case Application.get_env(:alternera, :trust_store_host_roots) do
        ders when is_list(ders) -> ders
        nil -> :public_key.cacerts_get()
      end

    source
    |> Enum.flat_map(fn
      {:cert, _der, _otp} = anchor -> [anchor]
      der when is_binary(der) -> List.wrap(anchor(der))
    end)
    |> Enum.uniq_by(fn {:cert, der, _otp} -> der end)
  rescue
    error ->
      Logger.error("[TrustStore] the host's root store could not be read: #{inspect(error)}")
      []
  end

  ## ── building the snapshot ───────────────────────────────────────────

  @doc """
  Builds a snapshot of the host's store from the database. `:error`
  (logged) when the database cannot be read.
  """
  @spec load() :: {:ok, snapshot()} | :error
  def load, do: KeptReads.read({:trust_store}, &load_from_database/0)

  defp load_from_database do
    with {:ok, roots} <- read_query(TrustedRoot, "trusted roots"),
         {:ok, blocked} <- read_query(BlockedCertificate, "blocked certificates"),
         {:ok, distrusts} <- read_query(TenantCertificateDistrust, "tenant distrusts") do
      {:ok, build(host_anchors(), roots, blocked, distrusts)}
    end
  end

  @doc """
  The host's store with nothing turned off: what a node trusts until its
  first database read succeeds.
  """
  @spec host_snapshot() :: snapshot()
  def host_snapshot, do: %{build(host_anchors(), [], [], []) | source: :host}

  @doc """
  Builds a snapshot: `store` is the host's roots (anchors or DERs),
  `roots` the `TrustedRoot` rows (`:fingerprint_sha256`, `:status`, and
  `:mozilla_removed` and `:label` for the removed-root flag), `blocked` and
  `distrusts` with `:fingerprint_sha256` (`distrusts` also `:tenant_id`).
  """
  @spec build([anchor() | binary()], [map()], [map()], [map()]) :: snapshot()
  def build(store, roots, blocked, distrusts) do
    blocked_fps = MapSet.new(blocked, & &1.fingerprint_sha256)

    turned_off =
      for %{status: status, fingerprint_sha256: fp} <- roots,
          status != :enabled,
          into: MapSet.new(),
          do: fp

    store =
      for entry <- store,
          anchor = to_anchor(entry),
          anchor != nil,
          {:cert, der, _otp} = anchor,
          do: {X509.fingerprint(der), anchor}

    instance =
      store
      |> Enum.uniq_by(&elem(&1, 0))
      |> Enum.reject(fn {fp, _anchor} ->
        MapSet.member?(turned_off, fp) or MapSet.member?(blocked_fps, fp)
      end)

    instance_fps = MapSet.new(instance, &elem(&1, 0))

    tenants =
      distrusts
      |> Enum.group_by(& &1.tenant_id, & &1.fingerprint_sha256)
      |> Map.new(fn {tenant_id, fps} ->
        own = MapSet.new(fps)
        anchors = Enum.reject(instance, fn {fp, _anchor} -> MapSet.member?(own, fp) end)

        {tenant_id,
         %{
           anchors: Enum.map(anchors, &elem(&1, 1)),
           anchor_fingerprints: MapSet.new(anchors, &elem(&1, 0)),
           distrusted: MapSet.union(blocked_fps, own)
         }}
      end)

    flagged =
      for %{mozilla_removed: true, fingerprint_sha256: fp} = root <- roots,
          not Map.get(root, :mozilla_kept, false),
          MapSet.member?(instance_fps, fp),
          do: %{fingerprint_sha256: fp, label: Map.get(root, :label, fp)}

    %{
      source: :database,
      anchors: Enum.map(instance, &elem(&1, 1)),
      anchor_fingerprints: instance_fps,
      store_fingerprints: MapSet.new(store, &elem(&1, 0)),
      blocked: blocked_fps,
      tenants: tenants,
      flagged: Enum.sort_by(flagged, &String.downcase(&1.label))
    }
  end

  defp to_anchor({:cert, _der, _otp} = anchor), do: anchor
  defp to_anchor(der) when is_binary(der), do: anchor(der)

  defp anchor(der) do
    {:cert, der, :public_key.pkix_decode_cert(der, :otp)}
  rescue
    error ->
      Logger.error(
        "[TrustStore] left out a root that does not decode " <>
          "(#{X509.fingerprint(der)}): #{inspect(error)}"
      )

      nil
  end

  @doc """
  What the operator should know about a change from `old` to `new`: `:all`
  when the installation's trust shrank (every tenant's pools go), else the
  tenants whose own trust shrank. `[]` when nothing was taken away.
  """
  @spec trust_removed(snapshot() | nil, snapshot()) :: :all | [String.t()]
  def trust_removed(nil, _new), do: []

  def trust_removed(old, new) do
    if shrank?(old.anchor_fingerprints, new.anchor_fingerprints, old.blocked, new.blocked) do
      :all
    else
      (Map.keys(old.tenants) ++ Map.keys(new.tenants))
      |> Enum.uniq()
      |> Enum.filter(fn tenant_id ->
        o = full_view(old, tenant_id)
        n = full_view(new, tenant_id)
        shrank?(o.anchor_fingerprints, n.anchor_fingerprints, o.distrusted, n.distrusted)
      end)
    end
  end

  defp full_view(snapshot, tenant_id) do
    Map.get(snapshot.tenants, tenant_id, %{
      anchor_fingerprints: snapshot.anchor_fingerprints,
      distrusted: snapshot.blocked
    })
  end

  defp shrank?(old_anchors, new_anchors, old_distrusted, new_distrusted) do
    not MapSet.subset?(old_anchors, new_anchors) or
      not MapSet.subset?(new_distrusted, old_distrusted)
  end

  ## ── reads for the screens ───────────────────────────────────────────

  @doc """
  The trust store's settings: the removed-root policy, the copy of
  Mozilla's list of removed roots last applied, and the scheduled check.
  """
  @spec settings() :: {:ok, map()} | :error
  def settings, do: read_settings()

  @doc "Every known root (Mozilla's removals and the operator's decisions), by label."
  @spec list_roots() :: {:ok, [TrustedRoot.t()]} | :error
  def list_roots do
    TrustedRoot
    |> Ash.Query.sort(label: :asc)
    |> read_query("trusted roots")
  end

  @doc "The installation's blocklist, newest first."
  @spec list_blocked() :: {:ok, [BlockedCertificate.t()]} | :error
  def list_blocked do
    BlockedCertificate
    |> Ash.Query.sort(inserted_at: :desc)
    |> read_query("blocked certificates")
  end

  @doc "A tenant's own distrusted certificates, newest first."
  @spec list_tenant_distrusts(String.t()) :: {:ok, [TenantCertificateDistrust.t()]} | :error
  def list_tenant_distrusts(tenant_id) do
    TenantCertificateDistrust
    |> Ash.Query.filter(tenant_id == ^tenant_id)
    |> Ash.Query.sort(inserted_at: :desc)
    |> read_query("tenant distrusts")
  end

  @doc """
  The roots of this node's host store, each described from its certificate
  (`RootCertificate`) and merged with what is known of it: `:status` and its
  audit fields (`:enabled` when no decision was made, `:disabled` for any
  other status a row may still hold), `:mozilla_removed`
  with `:mozilla_removed_in` and `:mozilla_removal_ref`, `:blocked?`, and
  `:id`, the row's, or `nil`. By label. `:error` when the database cannot
  be read.
  """
  @spec store_roots() :: {:ok, [map()]} | :error
  def store_roots do
    with {:ok, rows} <- read_query(TrustedRoot, "trusted roots"),
         {:ok, blocked} <- read_query(BlockedCertificate, "blocked certificates") do
      by_fp = Map.new(rows, &{&1.fingerprint_sha256, &1})
      blocked_fps = MapSet.new(blocked, & &1.fingerprint_sha256)

      roots =
        host_anchors()
        |> Enum.flat_map(fn {:cert, der, _otp} ->
          case RootCertificate.describe_der(der) do
            {:ok, root} ->
              [store_root(root, Map.get(by_fp, root.fingerprint_sha256), blocked_fps)]

            :error ->
              []
          end
        end)
        |> Enum.sort_by(&String.downcase(&1.label))

      {:ok, roots}
    end
  end

  defp store_root(root, row, blocked_fps) do
    known =
      case row do
        nil ->
          %{
            id: nil,
            status: :enabled,
            status_note: nil,
            status_changed_by: nil,
            status_changed_at: nil,
            mozilla_removed: false,
            mozilla_removed_in: nil,
            mozilla_removal_ref: nil,
            mozilla_kept: false,
            mozilla_kept_by: nil,
            mozilla_kept_at: nil
          }

        row ->
          row
          |> Map.take([
            :id,
            :status_note,
            :status_changed_by,
            :status_changed_at,
            :mozilla_removed,
            :mozilla_removed_in,
            :mozilla_removal_ref,
            :mozilla_kept,
            :mozilla_kept_by,
            :mozilla_kept_at
          ])
          |> Map.put(:status, known_status(row.status))
      end

    root
    |> Map.delete(:der)
    |> Map.merge(known)
    |> Map.put(:blocked?, MapSet.member?(blocked_fps, root.fingerprint_sha256))
  end

  # The status a root is shown and counted with. A row written as
  # `:removed` (a status that no longer exists: a node on older code during a
  # rolling deploy, or a backup from before the migration) is not trusted,
  # as `build/4` already treats it, so it reads as `:disabled`.
  defp known_status(:enabled), do: :enabled
  defp known_status(:disabled), do: :disabled

  defp known_status(status) do
    Logger.warning(
      "[TrustStore] a trusted root has unknown status #{inspect(status)}; shown as disabled"
    )

    :disabled
  end

  ## ── writes ──────────────────────────────────────────────────────────

  @doc """
  Sets a root `:enabled` or `:disabled`, by its fingerprint: a
  root of the host's store, or one Mozilla's removed list names. Options: `:note` (why),
  `:changed_by` (who, for the list). `{:error, :unknown_root}` for a root
  neither holds.
  """
  @spec set_root_status(String.t(), :enabled | :disabled, keyword()) ::
          {:ok, TrustedRoot.t()} | {:error, term()}
  def set_root_status(fingerprint, status, opts \\ [])
      when status in [:enabled, :disabled] do
    case write_root_status(fingerprint, status, opts) do
      {:ok, root} ->
        Logger.warning(
          "[TrustStore] root #{root.label} (#{root.fingerprint_sha256}) set #{status}" <>
            by(opts)
        )

        changed()
        {:ok, root}

      {:error, error} = result ->
        Logger.error(
          "[TrustStore] setting root #{fingerprint} #{status} failed: #{inspect(error)}"
        )

        result
    end
  end

  defp write_root_status(fingerprint, status, opts) do
    params = %{status: status, status_note: opts[:note], changed_by: opts[:changed_by]}

    case TrustedRoot
         |> Ash.Query.filter(fingerprint_sha256 == ^fingerprint)
         |> read_query("trusted roots") do
      {:ok, [row]} ->
        row
        |> Ash.Changeset.for_update(:set_status, params, actor: actor(), authorize?: false)
        |> Ash.update()

      {:ok, []} ->
        decide(fingerprint, params)

      :error ->
        {:error, :database_unreadable}
    end
  end

  # A root of the host's store with no row yet: the decision makes it.
  defp decide(fingerprint, params) do
    with {:cert, der, _otp} <-
           Enum.find(host_anchors(), {:error, :unknown_root}, fn {:cert, der, _otp} ->
             X509.fingerprint(der) == fingerprint
           end),
         {:ok, root} <- RootCertificate.describe_der(der) do
      TrustedRoot
      |> Ash.Changeset.for_create(
        :decide,
        root
        |> Map.take([
          :fingerprint_sha256,
          :label,
          :subject,
          :organization,
          :not_before,
          :not_after,
          :cert_pem
        ])
        |> Map.merge(params),
        actor: actor(),
        authorize?: false
      )
      |> Ash.create()
    else
      {:error, _} = error -> error
      :error -> {:error, :unknown_root}
    end
  end

  @doc """
  Adds a certificate to the installation's blocklist, from `:pem` (a
  certificate) or `:fingerprint` (its SHA-256). Options: `:label` (required
  with a fingerprint alone), `:note`, `:created_by`.
  """
  @spec block(map()) :: {:ok, BlockedCertificate.t()} | {:error, term()}
  def block(params) do
    with {:ok, attrs} <- distrust_attrs(params),
         {:ok, record} <-
           BlockedCertificate
           |> Ash.Changeset.for_create(:create, attrs, actor: actor(), authorize?: false)
           |> Ash.create() do
      Logger.warning(
        "[TrustStore] blocked #{record.label} (#{record.fingerprint_sha256}) for every tenant" <>
          by(created_by: record.created_by)
      )

      changed()
      {:ok, record}
    else
      {:error, error} = result ->
        Logger.error("[TrustStore] blocking a certificate failed: #{inspect(error)}")
        result
    end
  end

  @doc "Takes a certificate off the installation's blocklist."
  @spec unblock(String.t(), keyword()) :: :ok | {:error, term()}
  def unblock(id, opts \\ []) do
    with {:ok, record} <- Ash.get(BlockedCertificate, id, actor: actor(), authorize?: false),
         :ok <- Ash.destroy(record, actor: actor(), authorize?: false) do
      Logger.warning(
        "[TrustStore] unblocked #{record.label} (#{record.fingerprint_sha256})" <> by(opts)
      )

      changed()
      :ok
    else
      {:error, error} = result ->
        Logger.error("[TrustStore] unblocking certificate #{id} failed: #{inspect(error)}")
        result
    end
  end

  @doc """
  Adds a certificate a tenant distrusts itself: `kind: :root` to turn off
  a root of the installation's list for the tenant, `kind: :certificate`
  for its blocklist. Takes `:pem` or `:fingerprint` as `block/1` does.
  """
  @spec tenant_distrust(String.t(), map()) ::
          {:ok, TenantCertificateDistrust.t()} | {:error, term()}
  def tenant_distrust(tenant_id, params) do
    kind = Map.get(params, :kind, :certificate)

    with {:ok, attrs} <- distrust_attrs(params),
         {:ok, record} <-
           TenantCertificateDistrust
           |> Ash.Changeset.for_create(
             :create,
             Map.merge(attrs, %{tenant_id: tenant_id, kind: kind}),
             actor: actor(),
             tenant: tenant_id,
             authorize?: false
           )
           |> Ash.create() do
      Logger.warning(
        "[TrustStore] tenant #{tenant_id} distrusts #{record.label} " <>
          "(#{record.fingerprint_sha256}, #{kind})" <> by(created_by: record.created_by)
      )

      changed()
      {:ok, record}
    else
      {:error, error} = result ->
        Logger.error(
          "[TrustStore] adding a distrusted certificate for tenant #{tenant_id} failed: " <>
            inspect(error)
        )

        result
    end
  end

  @doc "Drops one of a tenant's own distrusted certificates."
  @spec tenant_trust(String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def tenant_trust(tenant_id, id, opts \\ []) do
    with {:ok, record} <-
           Ash.get(TenantCertificateDistrust, id,
             actor: actor(),
             tenant: tenant_id,
             authorize?: false
           ),
         :ok <- Ash.destroy(record, actor: actor(), tenant: tenant_id, authorize?: false) do
      Logger.warning(
        "[TrustStore] tenant #{tenant_id} trusts #{record.label} " <>
          "(#{record.fingerprint_sha256}) again" <> by(opts)
      )

      changed()
      :ok
    else
      {:error, error} = result ->
        Logger.error(
          "[TrustStore] dropping distrusted certificate #{id} of tenant #{tenant_id} failed: " <>
            inspect(error)
        )

        result
    end
  end

  @doc """
  Sets what happens to a root of the host's store that Mozilla removed:
  `:flag` or `:disable`. Switching to `:disable` turns off the removed
  roots still trusted now, as a newly applied list would.
  """
  @spec set_dropped_policy(:flag | :disable, keyword()) :: :ok | {:error, term()}
  def set_dropped_policy(policy, opts \\ []) when policy in [:flag, :disable] do
    case InstallationSettings.set_trusted_roots_dropped_policy(
           %{trusted_roots_dropped_policy: policy},
           actor: actor(),
           authorize?: false
         ) do
      {:ok, _row} ->
        Logger.warning(
          "[TrustStore] a root Mozilla removed is now #{policy_word(policy)}" <> by(opts)
        )

        labels = if policy == :disable, do: disable_dropped(nil), else: []
        changed()
        notify_disabled(labels)
        :ok

      {:error, error} = result ->
        Logger.error("[TrustStore] setting the dropped-root policy failed: #{inspect(error)}")
        result
    end
  end

  defp policy_word(:flag), do: "flagged"
  defp policy_word(:disable), do: "turned off"

  @doc """
  Sets how often the scheduled check runs
  (`Alternera.Workers.TrustedRootsUpdateChecker`): `:off`, `:daily`,
  `:weekly` or `:monthly`. The checker also needs the
  `:scheduled_trust_updates` licensing gate; the caller checks it before a
  value other than `:off`.
  """
  @spec set_check_interval(:off | :daily | :weekly | :monthly, keyword()) ::
          :ok | {:error, term()}
  def set_check_interval(interval, opts \\ [])
      when interval in [:off, :daily, :weekly, :monthly] do
    case InstallationSettings.set_trusted_roots_check_interval(
           %{trusted_roots_check_interval: interval},
           actor: actor(),
           authorize?: false
         ) do
      {:ok, _row} ->
        Logger.info(
          "[TrustStore] scheduled check of Mozilla's removed roots: #{interval}" <> by(opts)
        )

        :ok

      {:error, error} = result ->
        Logger.error(
          "[TrustStore] setting the check interval #{interval} failed: #{inspect(error)}"
        )

        result
    end
  end

  @doc "Records when a check ran and what it found, in a sentence."
  @spec record_check(DateTime.t(), String.t()) :: :ok | {:error, term()}
  def record_check(at, result) do
    case InstallationSettings.set_trusted_roots_checked(
           %{trusted_roots_last_checked_at: at, trusted_roots_last_check_result: result},
           actor: actor(),
           authorize?: false
         ) do
      {:ok, _row} ->
        :ok

      {:error, error} = failure ->
        Logger.error("[TrustStore] recording a root list check failed: #{inspect(error)}")
        failure
    end
  end

  @doc "A sentence for a failed check, download or write, for the screen."
  @spec describe_error(term()) :: String.t()
  def describe_error({:http_status, status, url}), do: "#{url} answered HTTP #{status}"
  def describe_error({:download_failed, url, _reason}), do: "#{url} could not be reached"
  def describe_error({:too_large, url}), do: "#{url} answered with an unexpectedly large file"
  def describe_error(:no_entries), do: "the downloaded list names no root"
  def describe_error(:unparseable), do: "the downloaded file could not be read"
  def describe_error(:database_unreadable), do: "the database could not be read"
  def describe_error(:invalid_certificate), do: "the text holds no PEM certificate"
  def describe_error(:invalid_fingerprint), do: "a SHA-256 fingerprint is 64 hex digits"

  def describe_error(:unknown_root),
    do: "this node's store does not hold that root, and Mozilla's removed list does not name it"

  def describe_error(:certificate_or_fingerprint_required),
    do: "paste a PEM certificate or a SHA-256 fingerprint"

  def describe_error(:not_removed),
    do: "a fingerprint does not name a root Mozilla's list removed"

  def describe_error(:nothing_selected), do: "no root was selected"
  def describe_error(:write_failed), do: "the change could not be saved"

  def describe_error(:list_changed),
    do: "Mozilla's list changed since it was checked; check again"

  def describe_error(%Ash.Error.Invalid{} = error) do
    if duplicate_error?(error),
      do: "that certificate is on the list already",
      else: "the change was refused: #{Exception.message(error)}"
  end

  def describe_error(other), do: "an unexpected error (#{inspect(other)})"

  @doc """
  Whether a write was refused because the certificate is listed already:
  the unique fingerprint of the blocklist, or of a tenant's own rows, which
  hold one row per certificate whatever its kind.
  """
  @spec duplicate_error?(term()) :: boolean()
  def duplicate_error?(%Ash.Error.Invalid{errors: errors}),
    do: Enum.any?(errors, &match?(%{field: :fingerprint_sha256}, &1))

  def duplicate_error?(_error), do: false

  @doc """
  Downloads Mozilla's list of removed roots
  (`MozillaRemovedRoots.fetch/0`) and compares it with the rows: `removed`,
  the roots it newly names (each with `:trusted`, whether this node's dials
  trust it now), and `restored`, the fingerprints it no longer names.
  Nothing is written.
  """
  @spec check_for_update() ::
          {:ok, %{list: MozillaRemovedRoots.t(), diff: map()}} | {:error, term()}
  def check_for_update do
    with {:ok, list} <- MozillaRemovedRoots.fetch(),
         {:ok, rows} <- read_query(TrustedRoot, "trusted roots") do
      {:ok, %{list: list, diff: diff(list, rows)}}
    else
      :error -> {:error, :database_unreadable}
      {:error, _reason} = error -> error
    end
  end

  @doc "What applying `list` would change, against `rows`; see `check_for_update/0`."
  @spec diff(MozillaRemovedRoots.t(), [map()]) :: %{removed: [map()], restored: [String.t()]}
  def diff(list, rows) do
    marked =
      for %{mozilla_removed: true} = row <- rows, into: MapSet.new(), do: row.fingerprint_sha256

    named = MapSet.new(list.roots, & &1.fingerprint_sha256)

    trusted =
      case snapshot() do
        %{anchor_fingerprints: fps} -> fps
        nil -> MapSet.new()
      end

    removed =
      for root <- list.roots,
          not MapSet.member?(marked, root.fingerprint_sha256),
          do: Map.put(root, :trusted, MapSet.member?(trusted, root.fingerprint_sha256))

    %{removed: removed, restored: marked |> MapSet.difference(named) |> MapSet.to_list()}
  end

  @doc """
  Applies Mozilla's list of removed roots: the roots it names are marked
  removed, the rows it no longer names are cleared, and every decision is
  kept. A root it newly names is then flagged or turned off, for the
  installation (`trusted_roots_dropped_policy`) and for each tenant that
  turns removed roots off itself. Adds nothing to what a dial trusts. The
  summary: `removed` (the newly named roots, each with `:trusted`),
  `restored`, `total` (how many it names), `disabled` (labels turned off
  for every tenant) and `tenants_disabled` (tenant id => labels).
  """
  @spec apply_removed_list(MozillaRemovedRoots.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def apply_removed_list(list, opts \\ []) do
    case write_removed_list(list) do
      {:ok, summary} ->
        Logger.warning(
          "[TrustStore] applied Mozilla's list of removed roots (#{length(list.roots)} roots): " <>
            "#{length(summary.removed)} newly removed, #{length(summary.restored)} no longer named" <>
            by(opts)
        )

        newly = Enum.map(summary.removed, & &1.fingerprint_sha256)

        # Turned off for every tenant already, a root needs no tenant's own.
        {disabled, tenants_disabled} =
          case read_settings() do
            {:ok, %{trusted_roots_dropped_policy: :disable}} -> {disable_dropped(newly), %{}}
            _flag_or_unreadable -> {[], disable_for_tenants(newly)}
          end

        changed()
        notify_disabled(disabled)

        Enum.each(tenants_disabled, fn {tenant_id, labels} ->
          notify_disabled(labels, tenant_id)
        end)

        {:ok,
         Map.merge(summary, %{
           total: length(list.roots),
           disabled: disabled,
           tenants_disabled: tenants_disabled
         })}

      {:error, error} = result ->
        Logger.error(
          "[TrustStore] applying Mozilla's list of removed roots failed: #{inspect(error)}"
        )

        result
    end
  end

  @doc "What applying the list changed, in a sentence."
  @spec describe_applied(map()) :: String.t()
  def describe_applied(summary) do
    trusted = for root <- summary.removed, root.trusted, do: root.label

    parts =
      [
        summary.removed != [] &&
          "#{count(summary.removed, "root")} newly removed by Mozilla" <>
            if(trusted == [], do: "", else: ", trusted here: " <> Enum.join(trusted, ", ")),
        summary.disabled != [] && "turned off: " <> Enum.join(summary.disabled, ", ")
      ]
      |> Enum.filter(&is_binary/1)

    "Applied Mozilla's list of #{summary.total} removed roots" <>
      if(parts == [], do: "; nothing new.", else: ": " <> Enum.join(parts, "; ") <> ".")
  end

  defp count(list, noun) when is_list(list), do: count(length(list), noun)
  defp count(1, noun), do: "1 #{noun}"
  defp count(n, noun), do: "#{n} #{noun}s"

  # One transaction: a failure part-way leaves the marks as they were.
  defp write_removed_list(list) do
    Repo.transaction(fn ->
      case write_removed_rows(list) do
        {:ok, summary} -> summary
        {:error, error} -> Repo.rollback(error)
      end
    end)
  end

  defp write_removed_rows(list) do
    with {:ok, rows} <- read_query(TrustedRoot, "trusted roots"),
         diff = diff(list, rows),
         :ok <- record_removals(list.roots),
         :ok <- clear_removals(diff.restored),
         {:ok, _row} <-
           InstallationSettings.set_trusted_roots_removed_list(
             %{
               trusted_roots_removed_list_sha256: list.sha256,
               trusted_roots_removed_list_applied_at: DateTime.utc_now()
             },
             actor: actor(),
             authorize?: false
           ) do
      {:ok, %{removed: diff.removed, restored: diff.restored}}
    else
      :error -> {:error, :database_unreadable}
      {:error, _} = error -> error
    end
  end

  defp record_removals(roots) do
    inputs =
      Enum.map(roots, fn root ->
        %{
          fingerprint_sha256: root.fingerprint_sha256,
          label: root.label,
          organization: root.organization,
          mozilla_removed_in: root.removed_in,
          mozilla_removal_ref: root.removal_ref
        }
      end)

    result =
      Ash.bulk_create(inputs, TrustedRoot, :record_removal,
        actor: actor(),
        authorize?: false,
        return_errors?: true,
        stop_on_error?: true
      )

    case result do
      %Ash.BulkResult{status: :success} -> :ok
      %Ash.BulkResult{errors: errors} -> {:error, errors}
    end
  end

  defp clear_removals([]), do: :ok

  defp clear_removals(fingerprints) do
    result =
      TrustedRoot
      |> Ash.Query.filter(fingerprint_sha256 in ^fingerprints)
      |> Ash.bulk_update(:clear_removal, %{},
        actor: actor(),
        authorize?: false,
        return_errors?: true,
        strategy: [:atomic, :stream]
      )

    case result do
      %Ash.BulkResult{status: :success} -> :ok
      %Ash.BulkResult{errors: errors} -> {:error, errors}
    end
  end

  # Turns off the removed roots still enabled: those among `fingerprints`
  # (a list just applied), or every one (`nil`, the policy just switched).
  # A root an operator turned back on after an earlier list dropped it is
  # left alone by a later list. Returns the labels turned off.
  defp disable_dropped(fingerprints) do
    query =
      TrustedRoot
      |> Ash.Query.filter(mozilla_removed == true and status == :enabled)
      |> then(fn query ->
        if fingerprints,
          do: Ash.Query.filter(query, fingerprint_sha256 in ^fingerprints),
          else: query
      end)

    # A failed write halts the run but keeps the roots already turned off,
    # so the notification and the summary still name them.
    case read_query(query, "removed roots") do
      {:ok, rows} ->
        case disable_rows(rows, @mozilla_actor) do
          {:ok, labels} -> labels
          {:error, labels_so_far} -> labels_so_far
        end

      :error ->
        []
    end
  end

  defp disable_rows(rows, changed_by) do
    Enum.reduce_while(rows, {:ok, []}, fn row, {:ok, labels} ->
      row
      |> Ash.Changeset.for_update(
        :set_status,
        %{
          status: :disabled,
          status_note: "Removed from Mozilla's root store",
          changed_by: changed_by
        },
        actor: actor(),
        authorize?: false
      )
      |> Ash.update()
      |> case do
        {:ok, row} ->
          Logger.warning(
            "[TrustStore] turned off #{row.label} (#{row.fingerprint_sha256}): " <>
              "Mozilla removed it"
          )

          {:cont, {:ok, [row.label | labels]}}

        {:error, error} ->
          Logger.error(
            "[TrustStore] turning off removed root #{row.fingerprint_sha256} failed: " <>
              inspect(error)
          )

          {:halt, {:error, labels}}
      end
    end)
    |> case do
      {:ok, labels} -> {:ok, Enum.sort(labels)}
      {:error, labels} -> {:error, Enum.sort(labels)}
    end
  end

  defp distrust_attrs(params) do
    base = %{
      note: blank_to_nil(params[:note]),
      created_by: params[:created_by]
    }

    cond do
      is_binary(params[:pem]) and String.trim(params[:pem]) != "" ->
        case RootCertificate.describe_pem(params[:pem]) do
          {:ok, root} ->
            {:ok,
             Map.merge(base, %{
               fingerprint_sha256: root.fingerprint_sha256,
               label: blank_to_nil(params[:label]) || root.label,
               subject: root.subject,
               cert_pem: root.cert_pem
             })}

          :error ->
            {:error, :invalid_certificate}
        end

      is_binary(params[:fingerprint]) and String.trim(params[:fingerprint]) != "" ->
        with {:ok, fp} <- normalize_fp(params[:fingerprint]) do
          {:ok,
           Map.merge(base, %{
             fingerprint_sha256: fp,
             label: blank_to_nil(params[:label]) || "SHA-256 " <> String.slice(fp, 0, 16) <> "…",
             subject: params[:subject],
             cert_pem: params[:cert_pem]
           })}
        end

      true ->
        {:error, :certificate_or_fingerprint_required}
    end
  end

  defp normalize_fp(text) do
    case RootCertificate.normalize_fingerprint(text) do
      {:ok, fp} -> {:ok, fp}
      :error -> {:error, :invalid_fingerprint}
    end
  end

  defp blank_to_nil(nil), do: nil

  defp blank_to_nil(text) when is_binary(text) do
    case String.trim(text) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  @doc """
  The reference of the `:error` notification listing the roots Mozilla
  removed that are still trusted: installation-wide, and per tenant.
  """
  @spec dropped_notification_reference() :: String.t()
  def dropped_notification_reference, do: @dropped_notification

  @doc """
  The reference of the `:warning` notification saying which removed roots
  were turned off (`:disable` policy): installation-wide, and per tenant.
  """
  @spec disabled_notification_reference() :: String.t()
  def disabled_notification_reference, do: @disabled_notification

  @doc """
  The removed roots `tenant_id` (or the installation, `nil`) still trusts
  in `snapshot`.
  """
  @spec flagged(snapshot(), String.t() | nil) :: [map()]
  def flagged(snapshot, nil), do: snapshot.flagged

  def flagged(snapshot, tenant_id) do
    case snapshot.tenants do
      %{^tenant_id => %{anchor_fingerprints: fps}} ->
        Enum.filter(snapshot.flagged, &MapSet.member?(fps, &1.fingerprint_sha256))

      _ ->
        snapshot.flagged
    end
  end

  @doc """
  Keeps the removed-root notifications in step with `snapshot`: the
  installation's, raised while a root Mozilla removed is still trusted and
  resolved when none is, and each tenant's, for the removed roots that
  tenant still trusts. Only what differs from `previous` is written; when
  `previous` was not read from the database (a node's first read) every
  one is. A root flagged for the first time revives a notification an
  operator acknowledged.

  Each node reads its own host store, so nodes whose stores differ may
  disagree; each writes only when its own view changes.
  """
  @spec reconcile_dropped_notification(snapshot() | nil, snapshot()) :: :ok
  def reconcile_dropped_notification(previous, %{source: :database} = snapshot) do
    # `Map.get`: a snapshot built by an older release has no `flagged`.
    fresh? = not match?(%{source: :database}, previous) or Map.get(previous, :flagged) == nil

    if fresh? or previous.flagged != snapshot.flagged do
      raise_or_resolve_dropped(snapshot.flagged, nil)
    end

    tenant_ids =
      if fresh? or previous.flagged != snapshot.flagged do
        all_tenant_ids()
      else
        Enum.uniq(Map.keys(previous.tenants) ++ Map.keys(snapshot.tenants))
      end

    for tenant_id <- tenant_ids,
        now = flagged(snapshot, tenant_id),
        fresh? or now != flagged(previous, tenant_id) do
      raise_or_resolve_dropped(now, tenant_id)
    end

    :ok
  end

  def reconcile_dropped_notification(_previous, _snapshot), do: :ok

  defp all_tenant_ids do
    case Ash.read(Tenant, actor: actor(), authorize?: false) do
      {:ok, tenants} ->
        Enum.map(tenants, & &1.id)

      {:error, error} ->
        Logger.error(
          "[TrustStore] listing tenants for the removed-root notice failed: #{inspect(error)}"
        )

        []
    end
  end

  defp raise_or_resolve_dropped([], tenant_id) do
    _ = SystemNotifications.resolve(@dropped_notification, scope(tenant_id))
    :ok
  end

  defp raise_or_resolve_dropped(flagged, tenant_id) do
    fps = Enum.map(flagged, & &1.fingerprint_sha256)

    # An acknowledgement silenced the roots it saw; a root not among them
    # is news, so the row is resolved and the upsert revives it.
    case SystemNotifications.fetch(@dropped_notification, scope(tenant_id)) do
      %{metadata: %{"fingerprints" => known}} when is_list(known) ->
        if fps -- known != [],
          do: SystemNotifications.resolve(@dropped_notification, scope(tenant_id))

      _none_or_older ->
        :ok
    end

    one? = length(flagged) == 1
    it = if one?, do: "it", else: "them"
    who = if tenant_id, do: "this tenant's upstream dials", else: "upstream dials"

    _ =
      SystemNotifications.upsert(
        @dropped_notification,
        :error,
        if(one?,
          do: "A root Mozilla removed is still trusted",
          else: "#{length(flagged)} roots Mozilla removed are still trusted"
        ),
        "Mozilla no longer trusts #{Enum.map_join(flagged, ", ", & &1.label)}, " <>
          "and #{who} still trust #{it}. Turn #{it} off under Trusted roots, " <>
          "or acknowledge this to keep trusting #{it}.",
        scope(tenant_id) ++
          [
            link: link(tenant_id),
            link_text: "Review trusted roots",
            metadata: %{"fingerprints" => fps}
          ]
      )

    :ok
  end

  defp notify_disabled(labels, tenant_id \\ nil)
  defp notify_disabled([], _tenant_id), do: :ok

  defp notify_disabled(labels, tenant_id) do
    # Each run is news of its own: an earlier acknowledgement does not
    # silence it.
    _ = SystemNotifications.resolve(@disabled_notification, scope(tenant_id))
    one? = length(labels) == 1
    who = if tenant_id, do: "this tenant's upstream dials", else: "upstream dials"

    _ =
      SystemNotifications.upsert(
        @disabled_notification,
        :warning,
        if(one?,
          do: "A root Mozilla removed was turned off",
          else: "#{length(labels)} roots Mozilla removed were turned off"
        ),
        "Mozilla no longer trusts #{Enum.join(labels, ", ")}, so #{who} stopped trusting " <>
          "#{if one?, do: "it", else: "them"}. It can be turned back on under Trusted roots.",
        scope(tenant_id) ++ [link: link(tenant_id), link_text: "Review trusted roots"]
      )

    :ok
  end

  defp scope(tenant_id), do: [tenant_id: tenant_id, category: :security]

  defp link(nil), do: @link
  defp link(tenant_id), do: "/tenants/#{tenant_id}?tenants_tab=ssl_verification"

  ## ── reviewing removed roots ─────────────────────────────────────────

  @doc """
  An operator's decision about roots Mozilla removed, by fingerprint:
  `:disable` turns them off for every tenant, `:keep` keeps trusting them
  and stops flagging them. Every fingerprint must name a removed root
  (`{:error, :not_removed}` otherwise, and nothing is written). Options:
  `:changed_by`, `:note`. Returns the labels changed.
  """
  @spec review_removed([String.t()], :disable | :keep, keyword()) ::
          {:ok, [String.t()]} | {:error, term()}
  def review_removed(fingerprints, decision, opts \\ [])
      when decision in [:disable, :keep] and is_list(fingerprints) do
    with {:ok, rows} <- removed_rows(fingerprints),
         {:ok, labels} <- review_rows(rows, decision, opts) do
      Logger.warning(
        "[TrustStore] #{if decision == :keep, do: "kept trusting", else: "turned off"} " <>
          "roots Mozilla removed: #{Enum.join(labels, ", ")}" <> by(opts)
      )

      changed()
      {:ok, labels}
    else
      {:error, error} = result ->
        Logger.error(
          "[TrustStore] reviewing removed roots (#{decision}) failed: #{inspect(error)}"
        )

        result
    end
  end

  @doc """
  Turns roots Mozilla removed off for `tenant_id` alone, by fingerprint;
  the ones this tenant does not trust now are left as they are. Every
  fingerprint must name a removed root. Returns the labels turned off.
  """
  @spec tenant_disable_removed(String.t(), [String.t()], keyword()) ::
          {:ok, [String.t()]} | {:error, term()}
  def tenant_disable_removed(tenant_id, fingerprints, opts \\ []) when is_list(fingerprints) do
    case removed_rows(fingerprints) do
      {:ok, rows} ->
        trusted =
          case snapshot() do
            nil -> MapSet.new()
            snapshot -> full_view(snapshot, tenant_id).anchor_fingerprints
          end

        labels =
          for row <- rows,
              MapSet.member?(trusted, row.fingerprint_sha256),
              write_tenant_off(tenant_id, row, opts[:changed_by]) == :ok,
              do: row.label

        changed()
        {:ok, labels}

      {:error, error} = result ->
        Logger.error(
          "[TrustStore] tenant #{tenant_id}: turning off removed roots failed: #{inspect(error)}"
        )

        result
    end
  end

  defp removed_rows([]), do: {:error, :nothing_selected}

  defp removed_rows(fingerprints) do
    fingerprints = Enum.uniq(fingerprints)

    case TrustedRoot
         |> Ash.Query.filter(fingerprint_sha256 in ^fingerprints and mozilla_removed == true)
         |> read_query("removed roots") do
      {:ok, rows} when length(rows) == length(fingerprints) -> {:ok, rows}
      {:ok, _fewer} -> {:error, :not_removed}
      :error -> {:error, :database_unreadable}
    end
  end

  defp review_rows(rows, :disable, opts) do
    case disable_rows(Enum.filter(rows, &(&1.status == :enabled)), opts[:changed_by]) do
      {:ok, labels} -> {:ok, labels}
      {:error, _labels_so_far} -> {:error, :write_failed}
    end
  end

  defp review_rows(rows, :keep, opts) do
    Enum.reduce_while(rows, {:ok, []}, fn row, {:ok, labels} ->
      row
      |> Ash.Changeset.for_update(
        :keep_removed,
        %{status_note: opts[:note], changed_by: opts[:changed_by]},
        actor: actor(),
        authorize?: false
      )
      |> Ash.update()
      |> case do
        {:ok, row} -> {:cont, {:ok, [row.label | labels]}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
    |> case do
      {:ok, labels} -> {:ok, Enum.sort(labels)}
      error -> error
    end
  end

  ## ── a tenant's own policy ───────────────────────────────────────────

  @doc "A tenant's removed-root policy: `:inherit` or `:disable`."
  @spec tenant_dropped_policy(String.t()) :: {:ok, :inherit | :disable} | :error
  def tenant_dropped_policy(tenant_id) do
    case Ash.get(Tenant, tenant_id, actor: actor(), authorize?: false) do
      {:ok, tenant} ->
        {:ok, tenant.trusted_roots_dropped_policy}

      {:error, error} ->
        Logger.error(
          "[TrustStore] reading tenant #{tenant_id}'s policy failed: #{inspect(error)}"
        )

        :error
    end
  end

  @doc """
  Sets what happens, for `tenant_id` alone, to a root Mozilla removed:
  `:inherit` (as the installation) or `:disable` (turned off for this
  tenant). Switching to `:disable` turns off, for the tenant, the removed
  roots it still trusts.
  """
  @spec set_tenant_dropped_policy(String.t(), :inherit | :disable, keyword()) ::
          :ok | {:error, term()}
  def set_tenant_dropped_policy(tenant_id, policy, opts \\ [])
      when policy in [:inherit, :disable] do
    with {:ok, tenant} <- Ash.get(Tenant, tenant_id, actor: actor(), authorize?: false),
         {:ok, _tenant} <-
           tenant
           |> Ash.Changeset.for_update(:update_protocol, %{trusted_roots_dropped_policy: policy},
             actor: actor(),
             authorize?: false
           )
           |> Ash.update() do
      Logger.warning(
        "[TrustStore] tenant #{tenant_id}: a root Mozilla removed is now " <>
          if(policy == :disable, do: "turned off", else: "as the installation says") <> by(opts)
      )

      labels =
        if policy == :disable do
          case read_query(TrustedRoot, "trusted roots") do
            {:ok, rows} ->
              removed = for %{mozilla_removed: true} = row <- rows, do: row.fingerprint_sha256
              disable_for_tenant(tenant_id, removed)

            :error ->
              []
          end
        else
          []
        end

      changed()
      notify_disabled(labels, tenant_id)
      :ok
    else
      {:error, error} = result ->
        Logger.error(
          "[TrustStore] setting tenant #{tenant_id}'s removed-root policy failed: #{inspect(error)}"
        )

        result
    end
  end

  # For every tenant that turns removed roots off itself, the newly
  # removed roots it still trusts. Returns tenant id => labels turned off.
  defp disable_for_tenants([]), do: %{}

  defp disable_for_tenants(fingerprints) do
    case Tenant
         |> Ash.Query.filter(trusted_roots_dropped_policy == :disable)
         |> read_query("tenants") do
      {:ok, tenants} ->
        for tenant <- tenants,
            labels = disable_for_tenant(tenant.id, fingerprints),
            labels != [],
            into: %{},
            do: {tenant.id, labels}

      :error ->
        %{}
    end
  end

  # Writes a distrust row for each of `fingerprints` this tenant's dials
  # trust now (in the installation's anchors, not distrusted by it yet).
  defp disable_for_tenant(tenant_id, fingerprints) do
    view =
      case snapshot() do
        nil -> %{anchor_fingerprints: MapSet.new()}
        snapshot -> full_view(snapshot, tenant_id)
      end

    labels_by_fp =
      case TrustedRoot
           |> Ash.Query.filter(fingerprint_sha256 in ^fingerprints)
           |> read_query("trusted roots") do
        {:ok, rows} -> Map.new(rows, &{&1.fingerprint_sha256, &1})
        :error -> %{}
      end

    for fp <- fingerprints,
        MapSet.member?(view.anchor_fingerprints, fp),
        row = Map.get(labels_by_fp, fp),
        row != nil,
        write_tenant_off(tenant_id, row, @mozilla_actor) == :ok,
        do: row.label
  end

  defp write_tenant_off(tenant_id, row, created_by) do
    TenantCertificateDistrust
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant_id,
        kind: :root,
        fingerprint_sha256: row.fingerprint_sha256,
        label: row.label,
        subject: row.subject,
        note: "Removed from Mozilla's root store",
        created_by: created_by
      },
      actor: actor(),
      tenant: tenant_id,
      authorize?: false
    )
    |> Ash.create()
    |> case do
      {:ok, _record} ->
        Logger.warning(
          "[TrustStore] tenant #{tenant_id}: turned off #{row.label} " <>
            "(#{row.fingerprint_sha256}): Mozilla removed it"
        )

        :ok

      {:error, error} ->
        Logger.error(
          "[TrustStore] tenant #{tenant_id}: turning off removed root " <>
            "#{row.fingerprint_sha256} failed: #{inspect(error)}"
        )

        :error
    end
  end

  ## ── change propagation ──────────────────────────────────────────────

  @doc "PubSub topic on which a change is announced to the other nodes."
  @spec pubsub_topic() :: String.t()
  def pubsub_topic, do: @pubsub_topic

  # This node rebuilds first, so the next dial here sees the change, then
  # the others are told. A failed announcement only delays them until
  # their periodic re-read.
  defp changed do
    # Logged by `load/0` on failure; the periodic re-read picks it up.
    _ = Loader.rebuild()

    case Phoenix.PubSub.broadcast(
           Alternera.PubSub,
           @pubsub_topic,
           {:trust_store_changed, node()}
         ) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "[TrustStore] the change is saved, but announcing it to the other nodes failed: " <>
            inspect(reason)
        )
    end
  end

  ## ── database helpers ────────────────────────────────────────────────

  defp read_settings do
    row =
      KeptReads.read({:installation_settings}, fn ->
        Ash.read(InstallationSettings, actor: actor(), authorize?: false)
      end)

    case row do
      {:ok, [row | _]} ->
        {:ok, row}

      # No row until the first upsert: every field the trust store and its
      # screens read, at the resource's defaults.
      {:ok, []} ->
        {:ok,
         %{
           trusted_roots_dropped_policy: :flag,
           trusted_roots_removed_list_sha256: nil,
           trusted_roots_removed_list_applied_at: nil,
           trusted_roots_check_interval: :off,
           trusted_roots_last_checked_at: nil,
           trusted_roots_last_check_result: nil
         }}

      {:error, error} ->
        Logger.error("[TrustStore] reading the installation settings failed: #{inspect(error)}")
        :error
    end
  end

  defp read_query(query, what) do
    case Ash.read(query, actor: actor(), authorize?: false) do
      {:ok, rows} ->
        {:ok, rows}

      {:error, error} ->
        Logger.error("[TrustStore] reading #{what} failed: #{inspect(error)}")
        :error
    end
  end

  defp by(opts) do
    case opts[:changed_by] || opts[:created_by] do
      nil -> ""
      who -> " by #{who}"
    end
  end

  defp actor, do: SystemActor.new()
end
