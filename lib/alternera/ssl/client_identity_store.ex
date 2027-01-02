defmodule Alternera.SSL.ClientIdentityStore do
  @moduledoc """
  Per-node ETS cache of connect-ready upstream client identities
  (feature 028; contracts/identity_selection.md §1, §5; research R7).

  The dial path calls `select/2` on every outbound TLS connect — it must
  be a pure ETS read: no DB, no Vault. All expensive work (Ash read,
  PEM→DER decode, Vault decrypt) happens at REFRESH time:

    * `refresh_tenant/1` runs IN THE CALLING PROCESS and writes the ETS
      entry directly. The resource write-hook
      (`Changes.RefreshClientIdentityStore`) calls it after commit, which
      makes cache coherence synchronous on the writing node (FR-009) and
      — deliberately unlike `Proxy.SiteCache.refresh/0`, which
      reads from its GenServer — visible under the test sandbox, because
      the DB read happens on the test's own connection.
    * The GenServer only OWNS the table and runs the periodic reload
      that covers other nodes and drift (disabled in test config).

  Fail-closed poisoning (FR-011): a row whose `key_pem_encrypted` cannot
  be Vault-decrypted is cached as `key: :poisoned` — `select/2` then
  returns `{:error, :poisoned}` for hosts it matches. It must NEVER be
  silently skipped: skipping would let the dial proceed identity-less
  and reproduce the upstream's "no required SSL certificate" rejection
  with a far more confusing symptom.

  Selection precedence (FR-007): exact pattern > longer `*.suffix`
  pattern (more labels, then more bytes) > shorter suffix > newest
  `inserted_at` (id as final deterministic tiebreak). A tie at
  the winning specificity logs a warning naming the host. Patterns are
  `Alternera.HostPattern` exact and suffix patterns, parsed once at
  refresh time: a suffix matches every host below it at any depth, never
  the suffix itself, and both sides compare case-insensitively.
  """

  use GenServer

  require Ash.Query
  require Logger

  alias Alternera.HostPattern
  alias Alternera.KeptReads
  alias Alternera.SSL.HostnameMatcher
  alias Alternera.SSL.UpstreamClientCertificate

  @table :upstream_client_identities
  @default_refresh_interval_ms 30_000

  @typedoc "Connect-ready identity, as cached."
  @type identity :: %{
          id: binary(),
          fingerprint_sha256: binary(),
          patterns: [binary()],
          parsed_patterns: [HostPattern.parsed()],
          cert_ders: [binary()],
          key: {atom(), binary()} | :poisoned,
          inserted_at: DateTime.t()
        }

  ## ── public API ─────────────────────────────────────────────────────

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Fold the identity selected for `host` into a dial's option list.

  The single place every dial path resolves an upstream client identity —
  H1 pool, H2 holder and both bridges previously hand-rolled this match,
  which had already drifted (one copy logged nothing on a poisoned
  identity). Returns the options unchanged when no identity matches, with
  `:client_identity_fp` added when one does, and FAILS CLOSED when the
  selected identity is poisoned: dialing identity-less there would
  reproduce the upstream's mTLS rejection with a worse symptom (FR-011).

  Only `:https` dials carry an identity. `caller` names the dial path in
  the fail-closed log line.
  """
  @spec acquire_opts(binary() | nil, binary(), :http | :https, keyword(), String.t()) ::
          {:ok, keyword()} | {:error, {:client_identity_unavailable, :poisoned}}
  def acquire_opts(tenant_id, host, scheme, base_opts \\ [], caller)

  def acquire_opts(_tenant_id, _host, :http, base_opts, _caller), do: {:ok, base_opts}

  def acquire_opts(tenant_id, host, :https, base_opts, caller) do
    case select(tenant_id, host) do
      :none ->
        {:ok, base_opts}

      {:ok, identity} ->
        {:ok, Keyword.put(base_opts, :client_identity_fp, identity.fingerprint_sha256)}

      {:error, :poisoned} ->
        Logger.error(
          "[#{caller}] refusing dial to #{host}: selected client certificate " <>
            "is poisoned (stored key unrecoverable) — fail closed"
        )

        {:error, {:client_identity_unavailable, :poisoned}}
    end
  end

  @doc """
  Select the client identity to present to `hostname` for `tenant_id`.

  Pure ETS read. `nil` tenant carries no identity context → `:none`.
  """
  @spec select(binary() | nil, binary()) ::
          {:ok, identity()} | :none | {:error, :poisoned}
  def select(nil, _hostname), do: :none

  def select(tenant_id, hostname) when is_binary(tenant_id) and is_binary(hostname) do
    entries =
      case :ets.lookup(@table, tenant_id) do
        [{^tenant_id, cached}] -> cached
        [] -> []
      end

    host = HostPattern.normalize(hostname)

    entries
    |> Enum.map(&{specificity(&1, host), &1})
    |> Enum.filter(fn {spec, _} -> spec != nil end)
    |> case do
      [] ->
        :none

      candidates ->
        {top_spec, _} = Enum.max_by(candidates, fn {spec, _} -> spec end)
        top = for {^top_spec, entry} <- candidates, do: entry

        winner =
          Enum.max_by(top, fn entry ->
            {DateTime.to_unix(entry.inserted_at, :microsecond), entry.id}
          end)

        if length(top) > 1 do
          Logger.warning(
            "[ClientIdentityStore] #{length(top)} client certificates match " <>
              "#{hostname} at the same specificity for tenant #{tenant_id}; " <>
              "using newest (#{winner.id}). Narrow host_patterns to silence this."
          )
        end

        case winner.key do
          :poisoned ->
            Logger.error(
              "[ClientIdentityStore] selected client certificate #{winner.id} for " <>
                "#{hostname} is poisoned (stored key undecryptable) — failing closed"
            )

            {:error, :poisoned}

          _key ->
            {:ok, winner}
        end
    end
  rescue
    # Table missing (store not started) — treat as no identities rather
    # than crashing the dial path, but say so: silently returning :none
    # forever would be undebuggable.
    ArgumentError ->
      Logger.error("[ClientIdentityStore] ETS table missing — is the store supervised?")
      :none
  end

  @doc """
  Reload `tenant_id`'s ACTIVE certificates from the DB into ETS.

  Runs in the calling process on purpose (see moduledoc). Always
  returns `:ok` — individual bad rows poison their own entry and are
  logged, they never abort the refresh of the healthy rows.
  """
  @spec refresh_tenant(binary()) :: :ok
  def refresh_tenant(tenant_id) when is_binary(tenant_id) do
    case load_entries(tenant_id) do
      {:ok, []} ->
        :ets.delete(@table, tenant_id)
        :ok

      {:ok, entries} ->
        :ets.insert(@table, {tenant_id, entries})
        :ok

      {:error, reason} ->
        # Keep whatever is cached — a failed refresh must not tear down a
        # working identity set (same doctrine as SettingsCache).
        Logger.error(
          "[ClientIdentityStore] refresh failed for tenant #{tenant_id}: #{inspect(reason)}"
        )

        :ok
    end
  rescue
    ArgumentError ->
      Logger.error("[ClientIdentityStore] ETS table missing — is the store supervised?")
      :ok
  end

  ## ── GenServer (table owner + periodic reload) ──────────────────────

  @impl true
  def init(_opts) do
    _ =
      :ets.new(@table, [
        :named_table,
        :set,
        :public,
        read_concurrency: true,
        write_concurrency: true
      ])

    interval = refresh_interval_ms()

    if is_integer(interval), do: Process.send_after(self(), :reload_all, interval)

    # Boot load via handle_continue: an empty store between boot and the
    # FIRST periodic tick would make every matching dial go out
    # identity-less for up to one interval (observed live 2026-08-13:
    # active certs not presented for ~30s after a server restart,
    # requests failing {:client_cert_required, _}). The continue runs
    # after init returns, so the supervisor is never blocked on the DB.
    {:ok, %{interval: interval}, {:continue, :initial_load}}
  end

  @impl true
  def handle_continue(:initial_load, %{interval: interval} = state) do
    # Gated exactly like the periodic timer: with the reload :disabled
    # (test env) there is no sandbox owner at app boot, and tests refresh
    # their own data through the write hooks. Failures inside
    # reload_all_tenants/0 are logged and retried at the next tick.
    if is_integer(interval), do: reload_all_tenants()
    {:noreply, state}
  end

  @impl true
  def handle_info(:reload_all, %{interval: interval} = state) do
    reload_all_tenants()
    if is_integer(interval), do: Process.send_after(self(), :reload_all, interval)
    {:noreply, state}
  end

  # Drift/other-node coverage. Any failure is logged and retried next
  # tick — the write-hook path is the primary coherence mechanism.
  defp reload_all_tenants do
    import Ecto.Query, only: [from: 2]

    tenant_ids =
      KeptReads.read({:client_identities}, fn ->
        Alternera.Repo.all(
          from(c in "upstream_client_certificates", distinct: true, select: c.tenant_id)
        )
      end)

    Enum.each(tenant_ids, fn raw_id ->
      case Ecto.UUID.load(raw_id) do
        {:ok, tenant_id} -> refresh_tenant(tenant_id)
        :error -> Logger.error("[ClientIdentityStore] unloadable tenant id in reload")
      end
    end)
  rescue
    error ->
      Logger.error("[ClientIdentityStore] periodic reload failed: #{inspect(error)}")
  end

  ## ── loading ────────────────────────────────────────────────────────

  defp load_entries(tenant_id) do
    query = Ash.Query.filter(UpstreamClientCertificate, active == true)

    read = fn -> Ash.read(query, tenant: tenant_id, actor: Alternera.SystemActor.new()) end

    case KeptReads.read({:client_identities, tenant_id}, read) do
      {:ok, certs} -> {:ok, Enum.map(certs, &to_entry/1)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp to_entry(cert) do
    %{
      id: cert.id,
      fingerprint_sha256: cert.fingerprint_sha256,
      patterns: cert.host_patterns,
      parsed_patterns: parse_patterns(cert),
      cert_ders: cert_ders(cert),
      key: decrypt_key(cert),
      inserted_at: cert.inserted_at
    }
  end

  defp cert_ders(cert) do
    leaf = pem_to_cert_ders(cert.cert_pem)
    chain = pem_to_cert_ders(cert.chain_pem || "")
    leaf ++ chain
  end

  defp pem_to_cert_ders(pem) do
    for {:Certificate, der, :not_encrypted} <- :public_key.pem_decode(pem), do: der
  end

  defp decrypt_key(cert) do
    with {:ok, plaintext_pem} <- Alternera.Vault.safe_decrypt(cert.key_pem_encrypted),
         [{key_type, key_der, :not_encrypted} | _] <- :public_key.pem_decode(plaintext_pem) do
      {key_type, key_der}
    else
      unexpected ->
        Logger.error(
          "[ClientIdentityStore] cannot recover private key for client certificate " <>
            "#{cert.id} (tenant #{cert.tenant_id}): #{poison_reason(unexpected)} — " <>
            "entry poisoned, dials to matching hosts will FAIL CLOSED until re-upload"
        )

        :poisoned
    end
  end

  # Never leak decrypted material into logs — render only the failure class.
  defp poison_reason({:error, reason}), do: "vault decrypt failed (#{inspect(reason)})"
  defp poison_reason(:error), do: "vault decrypt failed"
  defp poison_reason([]), do: "decrypted material is not a private-key PEM"
  defp poison_reason(list) when is_list(list), do: "decrypted material is not a private-key PEM"
  defp poison_reason(_other), do: "unrecognized stored key material"

  # A pattern that is not exact or suffix (only possible for a row written
  # before validation was tightened) is logged by `HostnameMatcher.parse/1`
  # and left out: it matches nothing, as it did before.
  defp parse_patterns(%{host_patterns: patterns}) do
    for pattern <- patterns || [],
        {:ok, parsed} <- [HostnameMatcher.parse(pattern)],
        do: parsed
  end

  ## ── matching ───────────────────────────────────────────────────────

  # The entry's best matching pattern as a comparable tuple, or nil when
  # none matches: `{2, 0, 0}` for an exact host, `{1, labels, bytes}` for a
  # suffix, so exact beats every suffix and a longer suffix (more labels,
  # then more bytes) beats a shorter one — the order `HostPattern.Index`
  # and `AuthHostMatcher` use. Poisoned entries participate fully — they
  # must WIN selection to fail closed, not vanish.
  defp specificity(_entry, nil), do: nil

  defp specificity(entry, host) do
    entry
    |> parsed_patterns()
    |> Enum.filter(&HostPattern.match_normalized?(&1, host, nil))
    |> Enum.map(&pattern_specificity/1)
    |> Enum.max(fn -> nil end)
  end

  # An entry cached by code older than `parsed_patterns` (a hot reload
  # before the next refresh) is parsed here rather than crashing the dial.
  defp parsed_patterns(%{parsed_patterns: parsed}), do: parsed
  defp parsed_patterns(entry), do: parse_patterns(%{host_patterns: entry.patterns})

  defp pattern_specificity({:exact, _host, _port}), do: {2, 0, 0}

  defp pattern_specificity({:suffix, suffix, _port}),
    do: {1, length(:binary.matches(suffix, ".")) + 1, byte_size(suffix)}

  defp refresh_interval_ms do
    :alternera
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:refresh_interval_ms, @default_refresh_interval_ms)
  end
end
