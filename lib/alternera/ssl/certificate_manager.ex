defmodule Alternera.SSL.CertificateManager do
  @moduledoc """
  Manages SSL certificates for MITM proxy functionality.
  Generates a root CA certificate and dynamically creates domain-specific certificates.
  Includes in-memory caching to avoid repeated disk reads.
  """

  require Logger
  use GenServer
  alias Alternera.KeptReads
  alias Alternera.Proxy.Streaming.H1Grammar
  alias Alternera.Settings
  alias Alternera.SSL.CaNotifications
  alias Alternera.SSL.CertificateHelper
  alias Alternera.SSL.MintQueue
  alias Alternera.SSL.OpenSSL
  alias Alternera.SSL.TenantCertificate

  # Isolation knobs (see `start_test_instance/1`). Everything global about this
  # manager — its registered name, its ETS table, and the on-disk locations it
  # reads/writes — is resolved through these, so a test can run its own instance
  # against its own temp directory instead of stopping and restarting the
  # singleton. Same pattern as `Alternera.SettingsCache.start_test_instance/1`.
  #
  # The process dictionary is the right scope here: the fast-path ETS reads and
  # the on-demand materialization helpers run in the *caller*, while
  # `get_or_generate_certificate/3` runs inside the GenServer — so both the
  # caller and the server keep their own copy (the server's is seeded from
  # `init/1` opts). Outside tests nothing writes these keys and every lookup
  # falls through to the module default / application env.
  @default_server __MODULE__
  @default_cert_cache_table :ssl_cert_path_cache
  @pdict_server_key :certificate_manager_server
  @pdict_table_key :certificate_manager_table
  @pdict_paths_key :certificate_manager_storage_paths
  @pdict_max_leaves_key :certificate_manager_max_leaves

  # How many tenants mint at once; each tenant mints one leaf at a time
  # (`Alternera.SSL.MintQueue`). A mint is a few `openssl` runs, about
  # one core for its duration.
  @max_concurrent_mints 4

  # How many leaves one CA keeps on disk. A leaf is minted for whatever
  # hostname a client writes after `CONNECT`, so without a ceiling a client
  # decides how many files a tenant leaves behind. Past it the oldest are
  # removed (`prune_leaves/2`); a removed leaf is minted again when asked for.
  @default_max_leaves 5_000

  # Cross-node leaf-cache invalidation (see `invalidate_tenant_everywhere/1`).
  @pubsub_topic "ssl:cert_cache"
  @subscribe_retry_ms 1_000

  @doc """
  How this process reaches its manager: the registered name of the
  application-wide singleton, or a test instance's pid. Either is a valid
  `GenServer` destination.
  """
  def server_name, do: Process.get(@pdict_server_key, @default_server)

  @doc """
  The ETS table this process uses for cert-path lookups: the named
  application-wide table, or a test instance's unnamed table reference. Both
  work with every `:ets` function except `:ets.whereis/1`.
  """
  def cache_table, do: Process.get(@pdict_table_key, @default_cert_cache_table)

  @doc """
  The process-dictionary entries that point a process at whichever instance the
  *calling* process is using, as `[{key, value}]`.

  `Task.async/1` and friends propagate `$callers` but not the process
  dictionary, so a task spawned by a test would resolve back to the global
  manager. Copying these entries into the task re-points it at the test's
  instance. Returns `[]` outside tests.
  """
  def instance_pdict_entries do
    for key <- [@pdict_server_key, @pdict_table_key, @pdict_paths_key],
        value = Process.get(key),
        do: {key, value}
  end

  defp max_leaves, do: Process.get(@pdict_max_leaves_key, @default_max_leaves)

  # Storage path helper functions
  defp storage_paths do
    case Process.get(@pdict_paths_key) do
      nil -> Application.get_env(:alternera, :storage_paths, [])
      paths -> paths
    end
  end

  defp ca_cert_file do
    storage_paths()[:ca_cert_file] || "priv/ssl/ca-cert.pem"
  end

  defp certs_dir do
    storage_paths()[:ssl_certs_dir] || "priv/ssl/certs"
  end

  # Certificate validity in days
  # 1 year
  @cert_validity_days 365

  @doc """
  Start the certificate manager GenServer.

  ## Options

  - `:name` - registered name (default `#{inspect(__MODULE__)}`)
  - `:table_name` - ETS table for cert-path lookups (default
    `#{inspect(@default_cert_cache_table)}`)
  - `:storage_paths` - overrides the `:storage_paths` application env for this
    instance
  - `:callers` - `$callers` chain to adopt. `GenServer.start_link/3` does not
    propagate it, and this server reads the tenant's active CA from the DB, so
    under the ExUnit SQL sandbox it must carry the owner chain to resolve a
    connection (same mechanism as `ConnectionRecorder`'s spawned writers).
    Set by `start_test_instance/1`; unused in production.
  - `:inherit_pdict` - `[{key, value}]` process-dictionary entries to adopt.
    The server resolves the active tenant CA through `SettingsCache`, which is
    itself per-process-resolvable, so an isolated instance must be pointed at
    the test's isolated cache. Set by `start_test_instance/1`; unused in
    production.
  """
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, @default_server))
  end

  @doc """
  Starts an isolated manager for the calling test: a uniquely named GenServer
  and ETS table, rooted at `storage_paths` (a keyword list in the same shape as
  the `:storage_paths` application env).

  The calling process is pointed at that instance via its process dictionary, so
  the whole public API works unchanged. Returns `{:ok, pid}`; the instance is
  linked to the caller and dies with it.

  Lets certificate tests run `async: true` — they used to stop and restart the
  global singleton and share one `test/tmp/ssl` directory, which forced the
  entire file to be serial.
  """
  def start_test_instance(storage_paths, opts \\ []) when is_list(storage_paths) do
    # Neither the server nor its cache table is registered under a name: the pid
    # and the table reference ARE the identity. Both used to be atoms built from
    # `phash2({self(), monotonic_time})`, which minted two atoms per test and
    # could collide with an instance a live test still owned, failing the start
    # with `{:error, {:already_started, _}}`.
    #
    # The table is created here rather than in `init/1` so this process can
    # record the reference before the server starts; it is owned by this process
    # and dies with it, as the instance does.
    table = :ets.new(@default_cert_cache_table, [:set, :public, {:read_concurrency, true}])

    Process.put(@pdict_table_key, table)
    Process.put(@pdict_paths_key, storage_paths)

    result =
      GenServer.start_link(__MODULE__,
        table_name: table,
        storage_paths: storage_paths,
        max_leaves: Keyword.get(opts, :max_leaves),
        callers: [self() | Process.get(:"$callers", [])],
        inherit_pdict: Alternera.SettingsCache.instance_pdict_entries()
      )

    case result do
      {:ok, pid} -> Process.put(@pdict_server_key, pid)
      _ -> :ok
    end

    result
  end

  @doc """
  Initialize the certificate manager.

  As of the CA-removal initiative (H5) there is **no installation-wide system
  CA**: the manager neither generates nor loads one at boot. Every MITM leaf is
  signed by the requesting tenant's own active CA (materialized on demand from
  the DB). A tenant with no active CA falls back to a blind passthrough tunnel;
  the tenant-less (nil) signing path is refused outright.
  """
  @impl true
  def init(opts) do
    # Mirror the caller-side isolation inside the server process: the
    # generation helpers below run here, not in the caller, so they need their
    # own view of the table name and storage paths.
    table_name = Keyword.get(opts, :table_name, @default_cert_cache_table)
    Process.put(@pdict_table_key, table_name)

    case Keyword.get(opts, :storage_paths) do
      nil -> :ok
      paths -> Process.put(@pdict_paths_key, paths)
    end

    case Keyword.get(opts, :max_leaves) do
      nil -> :ok
      max_leaves -> Process.put(@pdict_max_leaves_key, max_leaves)
    end

    case Keyword.get(opts, :callers) do
      nil -> :ok
      callers -> Process.put(:"$callers", callers)
    end

    for {key, value} <- Keyword.get(opts, :inherit_pdict, []) do
      Process.put(key, value)
    end

    # The production table is created by `init/0`, in the application process,
    # so it outlives this server. A server started on its own (no `init/0`
    # before it) still gets one; a test instance is handed its table
    # ready-made — a reference rather than a name — and is left alone.
    if is_atom(table_name), do: ensure_cache_table(table_name)

    # Ensure the SSL base + leaf-cert directories exist (tenant CA/leaf dirs
    # live under the same base). No system CA is created here anymore.
    File.mkdir_p!(Path.dirname(ca_cert_file()))
    File.mkdir_p!(certs_dir())

    # Listen for other nodes' leaf-cache invalidations. Only the production
    # singleton subscribes: a test instance owns its own table and must not
    # react to (or be counted in) another test's announcement — those tests
    # drive `handle_info/2` directly.
    #
    # Taken from `handle_info/2` rather than here, and retried there until the
    # registry exists: the supervisor starts this server after Phoenix.PubSub,
    # but a server started on its own has no such guarantee.
    if table_name == @default_cert_cache_table do
      send(self(), {:subscribe_invalidations, 1})
    end

    # `queue` orders the mints; `mints` maps the monitor of each running one
    # to the tenant it runs for and the caller waiting on it.
    {:ok, %{queue: MintQueue.new(@max_concurrent_mints), mints: %{}}}
  end

  @doc """
  Creates the leaf cache table. Called once from `Application.start/2`, before
  the supervision tree, so the table is owned by the application process and
  not by the manager.

  The manager itself is a child of `Alternera.Supervisor`. It used to be
  started here with a bare `start_link` and to own the table: a crash was
  never restarted (the application master ignores the exit of anything but
  its top supervisor) and took the table with it, after which every
  `get_certificate_for_domain/2` raised in `:ets.lookup/2` — no interception
  for any tenant until the node was restarted.
  """
  def init do
    ensure_cache_table(@default_cert_cache_table)
    :ok
  end

  # :set for unique keys, :public for access from any process, :named_table
  # for global access, :read_concurrency for fast concurrent reads.
  defp ensure_cache_table(table_name) do
    if :ets.whereis(table_name) == :undefined do
      :ets.new(table_name, [
        :set,
        :public,
        :named_table,
        {:read_concurrency, true}
      ])
    end

    :ok
  end

  @doc """
  Generate or retrieve a certificate for the given hostname
  Uses wildcard certificates for subdomains to reduce certificate count
  Includes in-memory caching to avoid repeated disk reads
  """
  def get_certificate_for_domain(hostname, tenant_id \\ nil) do
    start = System.monotonic_time(:microsecond)

    {result, ets_hit} =
      case leaf_name(hostname) do
        {:ok, normalized, cert_name} ->
          # The key is the leaf's name, not the hostname as written: every
          # spelling of a name, and every host one wildcard leaf covers, is
          # one row. Keyed by the raw hostname the table grew by a row for
          # each string a client could think of.
          cache_key = {cert_name, tenant_id}

          # Fast path: check ETS cache first (concurrent, no GenServer)
          # Trust the cache - files won't disappear during normal operation
          # If SSL handshake fails due to missing file, the error handling will recover
          case :ets.lookup(cache_table(), cache_key) do
            [{^cache_key, cert_file, key_file}] ->
              # Cache hit - return immediately without file system checks
              {{:ok, cert_file, key_file}, true}

            [] ->
              # Cache miss - the manager schedules the mint
              {generate_and_cache_cert(normalized, tenant_id, cache_key), false}
          end

        :error ->
          {{:error, :invalid_hostname}, false}
      end

    duration = System.monotonic_time(:microsecond) - start

    :telemetry.execute(
      [:alternera, :ssl, :cert_lookup],
      %{duration: duration},
      %{
        hostname: hostname,
        tenant_id: tenant_id,
        ets_hit: ets_hit,
        success: match?({:ok, _, _}, result)
      }
    )

    result
  end

  # The hostname a leaf is minted and cached for: lower case, without the
  # root dot, and only if it is a hostname at all. `get_cert_name_for_host/1`
  # raises on bytes that are not UTF-8, so the check comes first.
  defp leaf_name(hostname) when is_binary(hostname) and hostname != "" do
    normalized = normalize_hostname(hostname)

    if valid_hostname?(normalized) do
      {:ok, normalized, get_cert_name_for_host(normalized)}
    else
      :error
    end
  end

  defp leaf_name(_hostname), do: :error

  # DNS names compare without case and `example.com.` is `example.com`. Left
  # as written, each spelling was a leaf of its own.
  defp normalize_hostname(hostname) do
    hostname |> String.downcase(:ascii) |> String.replace_suffix(".", "")
  end

  @doc """
  Clear the ETS certificate cache. Useful when certificates are regenerated.
  """
  def clear_cache do
    :ets.delete_all_objects(cache_table())
    :ok
  end

  @doc """
  Drop every cached leaf-cert path belonging to one tenant, on this node.

  The ETS fast path in `get_certificate_for_domain/2` returns cached file paths
  without consulting the tenant's active CA — that check happens only on a
  cache miss, inside the manager. So a host already intercepted on this node
  kept being MITM'd with the old CA's leaf after the tenant deactivated its CA
  (the tenant page said "no active CA — HTTPS is 100% passthrough" while
  CONNECTs were still intercepted), and after a switch to another CA kept being
  served a leaf the new CA never signed. Every activation, deactivation and
  deletion therefore drops the tenant's entries, so the next lookup re-resolves
  the active CA.

  Local to this node; `invalidate_tenant_everywhere/1` also announces it to the
  rest of the cluster.
  """
  @spec invalidate_tenant(String.t()) :: :ok
  def invalidate_tenant(tenant_id) when is_binary(tenant_id) do
    # `:ets.info/2` rather than `:ets.whereis/1`: the latter raises on a test
    # instance's table, which is a reference rather than a registered name.
    table = cache_table()

    if :ets.info(table, :size) != :undefined do
      # Keys are `{leaf_name, tenant_id}`; the tenant id is the string UUID
      # that `build_tenant_cert_directory/2` puts in the leaf path.
      :ets.match_delete(table, {{:_, normalize_tenant_id(tenant_id)}, :_, :_})
    end

    :ok
  end

  @doc """
  `invalidate_tenant/1` on this node, plus an announcement so every other node
  in the cluster drops the same entries.

  Each node caches its own leaf paths, so a CA change made on one node leaves
  the others serving leaves signed by the previous CA — and, unlike the settings
  cache, nothing re-reads the fast path periodically, so they never converge on
  their own. Same shape as the licence-change announcement
  (`Alternera.Licensing.Loader`): tagged with the origin node, which
  ignores it because it has already invalidated locally.

  Instances that share a database without being an Erlang cluster do not
  receive this; their leaf cache still needs the operator to restart the node
  or re-request interception after their settings cache picks up the new active
  CA id.
  """
  @spec invalidate_tenant_everywhere(String.t()) :: :ok
  def invalidate_tenant_everywhere(tenant_id) when is_binary(tenant_id) do
    invalidate_tenant(tenant_id)

    case Phoenix.PubSub.broadcast(
           Alternera.PubSub,
           @pubsub_topic,
           {:invalidate_tenant_certs, tenant_id, node()}
         ) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error(
          "[cert] failed to announce leaf-cache invalidation for tenant #{tenant_id}: " <>
            "#{inspect(reason)}"
        )

        :ok
    end
  catch
    # The topic is broadcast on operator actions, and PubSub is not running in
    # every context that reaches here (tests, mix tasks). Never fail the
    # activation/deactivation over the announcement — the local purge is done.
    :exit, reason ->
      Logger.error(
        "[cert] leaf-cache invalidation announcement for tenant #{tenant_id} exited: " <>
          "#{inspect(reason)}"
      )

      :ok
  end

  # Mirrors `SettingsCache.normalize_tenant_id/1`: callers hand us either the
  # string UUID (what the cache keys hold) or a raw 16-byte one.
  defp normalize_tenant_id(tenant_id) when is_binary(tenant_id) do
    case byte_size(tenant_id) do
      16 -> Ecto.UUID.cast!(tenant_id)
      _ -> tenant_id
    end
  end

  @doc """
  Invalidate the ETS cache entries pointing at a specific leaf cert file, so the
  next lookup regenerates instead of serving a cached-but-broken path. Called
  when a TLS handshake fails with a cert-file error (e.g. `:no_certs` from a
  0-byte `.pem`): the ETS fast path trusts the cache and never re-checks the
  file, so without this a corrupt cert would fail every handshake until restart.
  """
  @spec invalidate_cert_file(String.t()) :: :ok
  def invalidate_cert_file(cert_file) when is_binary(cert_file) do
    # `:ets.info/2` rather than `:ets.whereis/1`: the latter raises on a test
    # instance's table, which is a reference rather than a registered name.
    table = cache_table()

    if :ets.info(table, :size) != :undefined do
      :ets.match_delete(table, {:_, cert_file, :_})
    end

    :ok
  end

  @doc """
  Get cache statistics.
  """
  def cache_stats do
    %{
      size: :ets.info(cache_table(), :size),
      memory: :ets.info(cache_table(), :memory)
    }
  end

  defp generate_and_cache_cert(hostname, tenant_id, cache_key) do
    result = GenServer.call(server_name(), {:get_certificate, hostname, tenant_id}, 30_000)

    # Cache successful results in ETS for future fast lookups
    case result do
      {:ok, cert_file, key_file} ->
        :ets.insert(cache_table(), {cache_key, cert_file, key_file})
        result

      error ->
        error
    end
  end

  @invalid_hostname_chars ["/", "\\", ":", "?", "\"", "<", ">", "|"]

  # GenServer callbacks for certificate retrieval. Neither mints here: the job
  # is queued, a process of its own runs it, and the caller is answered from
  # `handle_info/2` when that process ends. The manager only keeps the order,
  # so a slow mint holds up nothing but the tenant it is for.
  @impl true
  def handle_call({:get_certificate, hostname, tenant_id}, from, state)
      when is_binary(hostname) and hostname != "" do
    if valid_hostname?(hostname) do
      {:noreply, enqueue(state, tenant_id, from, {:active_ca, hostname, tenant_id})}
    else
      {:reply, {:error, :invalid_hostname}, state}
    end
  end

  # Handle invalid hostname inputs (empty string, nil, etc. that don't match the guard)
  def handle_call({:get_certificate, _hostname, _tenant_id}, _from, state) do
    {:reply, {:error, :invalid_hostname}, state}
  end

  # Generate a domain certificate using a specific CA certificate (not necessarily active)
  def handle_call({:get_certificate_for_cert, hostname, tenant_id, cert_id}, from, state)
      when is_binary(hostname) and hostname != "" do
    if valid_hostname?(hostname) do
      {:noreply, enqueue(state, tenant_id, from, {:for_cert, hostname, tenant_id, cert_id})}
    else
      {:reply, {:error, :invalid_hostname}, state}
    end
  end

  def handle_call({:get_certificate_for_cert, _hostname, _tenant_id, _cert_id}, _from, state) do
    {:reply, {:error, :invalid_hostname}, state}
  end

  defp enqueue(state, tenant_id, from, job) do
    dispatch(%{state | queue: MintQueue.push(state.queue, tenant_id, {from, job})})
  end

  # Starts every job the queue allows to start now.
  defp dispatch(state) do
    case MintQueue.pop(state.queue) do
      {:ok, tenant_id, {from, job}, queue} ->
        if caller_waiting?(from) do
          {_pid, ref} = start_mint(job)
          dispatch(%{state | queue: queue, mints: Map.put(state.mints, ref, {tenant_id, from})})
        else
          # The caller gave up (its call timed out, or its connection went
          # away) while the job waited; nobody would use the leaf.
          dispatch(%{state | queue: MintQueue.done(queue, tenant_id)})
        end

      :none ->
        state
    end
  end

  defp caller_waiting?({pid, _tag}), do: node(pid) != node() or Process.alive?(pid)

  # The mint runs in a process of its own and hands its result back as its
  # exit reason, so one `:DOWN` message says both that it ended and how. It
  # is monitored, not linked: a mint that dies takes nothing with it.
  defp start_mint(job) do
    entries = mint_pdict_entries()

    spawn_monitor(fn ->
      for {key, value} <- entries, do: Process.put(key, value)
      exit({:minted, run_mint(job)})
    end)
  end

  # What the generation helpers resolve through the process dictionary; see
  # the isolation notes at the top of the module.
  defp mint_pdict_entries do
    own =
      for key <- [@pdict_table_key, @pdict_paths_key, @pdict_max_leaves_key, :"$callers"],
          value = Process.get(key),
          do: {key, value}

    own ++ Alternera.SettingsCache.instance_pdict_entries()
  end

  defp run_mint({:active_ca, hostname, tenant_id}) do
    guard_generation(hostname, fn -> get_or_generate_certificate(hostname, tenant_id, %{}) end)
  end

  defp run_mint({:for_cert, hostname, tenant_id, cert_id}) do
    guard_generation(hostname, fn ->
      get_or_generate_certificate_for_cert(hostname, tenant_id, cert_id, %{})
    end)
  end

  # The hostname is whatever a client wrote after `CONNECT`. An exception
  # here is the caller's problem, so it becomes that caller's error.
  # `valid_hostname?/1` keeps the known raising input out; this is for the
  # input nobody thought of.
  defp guard_generation(hostname, fun) do
    fun.()
  rescue
    e ->
      Logger.error(
        "[cert] certificate generation for #{inspect(hostname)} raised: " <>
          Exception.format(:error, e, __STACKTRACE__)
      )

      {:error, {:generation_failed, e}}
  end

  # A leading `*.` is a wildcard request; what follows it must be a hostname.
  # The grammar is the one the CONNECT doors apply (`H1Grammar.connect_host?/1`),
  # which among other things refuses bytes that are not valid UTF-8 — those
  # raise in `String.to_charlist/1` further down. The explicit list stays for
  # `:`, which the grammar admits in an IPv6 literal and a file name cannot
  # carry.
  defp valid_hostname?("*." <> rest), do: plain_hostname?(rest)
  defp valid_hostname?(hostname), do: plain_hostname?(hostname)

  defp plain_hostname?(hostname) do
    not String.contains?(hostname, @invalid_hostname_chars ++ ["*"]) and
      H1Grammar.connect_host?(hostname)
  end

  defp get_or_generate_certificate(hostname, tenant_id, state) do
    # CA-removal invariant (H5): there is no installation-wide system CA. A leaf
    # can only be signed by a tenant's own active CA — so a tenant with no active
    # CA, AND the tenant-less (nil) path entirely, signals :no_active_ca and the
    # CONNECT ingress falls back to a blind passthrough tunnel instead of
    # MITM-ing with a cert the client won't trust. Checked up-front (before the
    # leaf cache) so a stale leaf left over from before can't sneak past the
    # invariant.
    #
    # The active-CA id is resolved ONCE here and threaded through the whole flow
    # (storage dir + signing CA). Re-reading it at each step would let a
    # concurrent activate/deactivate (another node, or a cache refresh) make the
    # reads disagree — a leaf signed by one CA but filed under another's dir.
    case active_cert_id(tenant_id) do
      nil ->
        Logger.debug(
          "[cert] no active CA (tenant=#{inspect(tenant_id)}) — signalling passthrough for #{hostname}"
        )

        {:error, :no_active_ca}

      cert_id ->
        cert_name = get_cert_name_for_host(hostname)
        cert_dir = build_tenant_cert_directory(tenant_id, cert_id)
        File.mkdir_p!(cert_dir)

        safe_cert_name = leaf_file_name(cert_name)
        cert_file = Path.join(cert_dir, "#{safe_cert_name}.pem")
        key_file = Path.join(cert_dir, "#{safe_cert_name}-key.pem")

        if usable_cert_cache?(cert_file, key_file) do
          {:ok, cert_file, key_file}
        else
          generate_certificate_files(hostname, safe_cert_name, tenant_id, cert_id, state)
        end
    end
  end

  # The tenant's active CA id, or nil for the nil-tenant/no-active-CA cases.
  defp active_cert_id(nil), do: nil

  defp active_cert_id(tenant_id) do
    case Settings.get_active_certificate_id(tenant_id) do
      cert_id when is_binary(cert_id) -> cert_id
      _ -> nil
    end
  end

  # A cached leaf cert is only usable if BOTH files exist AND the cert file
  # actually contains a certificate. A failed signing (e.g. the wedged serial
  # incident) could leave a 0-byte `.pem` behind; `File.exists?` alone would
  # then return that empty file as a cache hit and every TLS handshake would
  # fail with `{:certfile, _, :no_certs}`. Re-checking content forces a
  # regeneration of the corrupt file instead.
  defp usable_cert_cache?(cert_file, key_file) do
    File.exists?(key_file) and file_non_empty?(key_file) and
      cert_file_has_certificate?(cert_file)
  end

  defp file_non_empty?(path) do
    match?({:ok, %{size: size}} when size > 0, File.stat(path))
  end

  defp cert_file_has_certificate?(path) do
    case File.read(path) do
      {:ok, content} -> String.contains?(content, "BEGIN CERTIFICATE")
      _ -> false
    end
  end

  defp build_tenant_cert_directory(tenant_id, cert_id) do
    ssl_base_dir = Path.dirname(storage_paths()[:ca_cert_file] || "priv/ssl/ca-cert.pem")
    Path.join([ssl_base_dir, "tenants", tenant_id, "certificates", "cert-#{cert_id}", "domains"])
  end

  defp get_or_generate_certificate_for_cert(hostname, tenant_id, cert_id, _state) do
    cert_name = get_cert_name_for_host(hostname)
    cert_dir = build_tenant_cert_directory(tenant_id, cert_id)
    File.mkdir_p!(cert_dir)

    safe_cert_name = leaf_file_name(cert_name)
    cert_file = Path.join(cert_dir, "#{safe_cert_name}.pem")
    key_file = Path.join(cert_dir, "#{safe_cert_name}-key.pem")

    if usable_cert_cache?(cert_file, key_file) do
      {:ok, cert_file, key_file}
    else
      # Build CA paths directly from cert_id
      ssl_base_dir = Path.dirname(storage_paths()[:ca_cert_file] || "priv/ssl/ca-cert.pem")

      ca_dir =
        Path.join([ssl_base_dir, "tenants", tenant_id, "certificates", "cert-#{cert_id}"])

      ca_cert_path = Path.join(ca_dir, "ca.pem")
      ca_key_path = Path.join(ca_dir, "ca-key.pem")

      # Write CA files on demand if they don't exist (cert may not be activated yet)
      if not (File.exists?(ca_cert_path) and File.exists?(ca_key_path)) do
        ensure_ca_files_on_disk(ca_dir, ca_cert_path, ca_key_path, cert_id, tenant_id)
      end

      if File.exists?(ca_cert_path) and File.exists?(ca_key_path) do
        try do
          san_entries = build_san_entries(cert_name, hostname)
          cn = build_cn(cert_name, hostname)

          key_file_out = Path.join(cert_dir, "#{safe_cert_name}-key.pem")
          cert_file_out = Path.join(cert_dir, "#{safe_cert_name}.pem")
          csr_file = Path.join(cert_dir, "#{safe_cert_name}.csr")
          config_file = Path.join(cert_dir, "#{safe_cert_name}.conf")

          write_cert_config(config_file, san_entries)
          generate_private_key(key_file_out)
          generate_csr(key_file_out, csr_file, cn)

          sign_certificate(
            csr_file,
            ca_cert_path,
            ca_key_path,
            cert_file_out,
            config_file
          )

          File.rm(csr_file)
          File.rm(config_file)

          {:ok, cert_file_out, key_file_out}
        rescue
          e ->
            Logger.error("Failed to generate domain certificate for #{hostname}: #{inspect(e)}")

            {:error, {:generation_failed, e}}
        end
      else
        {:error, :ca_files_not_found}
      end
    end
  end

  @doc """
  The tenant's certificate authority, its key encrypted. Kept for a start
  without the database (`Alternera.KeptReads`): this node may have to write
  its files again then.
  """
  @spec tenant_certificate(String.t(), String.t()) :: {:ok, struct() | nil} | {:error, term()}
  def tenant_certificate(cert_id, tenant_id) do
    KeptReads.read({:tenant_certificate, tenant_id, cert_id}, fn ->
      TenantCertificate.get_by_id(%{id: cert_id},
        actor: Alternera.SystemActor.new(),
        tenant: tenant_id
      )
    end)
  end

  defp ensure_ca_files_on_disk(ca_dir, ca_cert_path, ca_key_path, cert_id, tenant_id) do
    case tenant_certificate(cert_id, tenant_id) do
      {:ok, tenant_cert} when not is_nil(tenant_cert) ->
        File.mkdir_p!(ca_dir)
        File.write!(ca_cert_path, tenant_cert.ca_cert_pem)

        case CertificateHelper.decrypt_private_key(
               tenant_cert.ca_key_pem_encrypted,
               tenant_id
             ) do
          {:ok, decrypted_key} ->
            CertificateHelper.write_private_key_file!(ca_key_path, decrypted_key)

            CaNotifications.clear_undecryptable_key(tenant_id)

            :ok

          {:error, reason} ->
            # Returning :error here means the CA never reaches disk, so signing
            # falls back to passthrough for this tenant. Nothing downstream
            # reports that, and reconcile/1 sees a healthy active row, so raise
            # the notification from here.
            Logger.error(
              "Failed to decrypt CA key for cert #{cert_id} (tenant #{tenant_id}): " <>
                "#{inspect(reason)} — HTTPS will pass through unintercepted for this tenant"
            )

            CaNotifications.flag_undecryptable_key(tenant_id)

            :error
        end

      _ ->
        Logger.error("CA certificate #{cert_id} not found in database")
        :error
    end
  rescue
    e ->
      Logger.error("Failed to write CA files for cert #{cert_id}: #{inspect(e)}")
      :error
  end

  defp generate_certificate_files(hostname, safe_cert_name, tenant_id, cert_id, state) do
    case generate_domain_certificate_for_name(hostname, safe_cert_name, tenant_id, cert_id, state) do
      {:ok, {_private_key, _cert_der, cert_path, key_path}} -> {:ok, cert_path, key_path}
      error -> error
    end
  end

  @impl true
  def handle_info({:subscribe_invalidations, attempt}, state) do
    if Process.whereis(Alternera.PubSub) do
      :ok = Phoenix.PubSub.subscribe(Alternera.PubSub, @pubsub_topic)
    else
      # Every 10th attempt, so a PubSub that never starts is visible in the
      # logs instead of retrying silently forever.
      if rem(attempt, 10) == 0 do
        Logger.error(
          "[cert] PubSub not available after #{attempt} attempts; this node will not see " <>
            "other nodes' certificate-cache invalidations yet"
        )
      end

      Process.send_after(self(), {:subscribe_invalidations, attempt + 1}, @subscribe_retry_ms)
    end

    {:noreply, state}
  end

  # Our own announcement, already applied locally by
  # `invalidate_tenant_everywhere/1`.
  def handle_info({:invalidate_tenant_certs, _tenant_id, origin}, state)
      when origin == node() do
    {:noreply, state}
  end

  def handle_info({:invalidate_tenant_certs, tenant_id, origin}, state) do
    Logger.info(
      "[cert] active CA changed for tenant #{tenant_id} on #{origin}; dropping cached leaves"
    )

    invalidate_tenant(tenant_id)
    {:noreply, state}
  end

  # A mint ended. Its exit reason carries the result (`start_mint/1`); any
  # other reason means it died before it had one.
  def handle_info({:DOWN, ref, :process, _pid, reason}, %{mints: mints} = state)
      when is_map_key(mints, ref) do
    {{tenant_id, from}, mints} = Map.pop(mints, ref)

    result =
      case reason do
        {:minted, result} ->
          result

        other ->
          Logger.error("[cert] a mint ended without a result: #{inspect(other)}")
          {:error, {:generation_failed, other}}
      end

    GenServer.reply(from, result)

    {:noreply, dispatch(%{state | mints: mints, queue: MintQueue.done(state.queue, tenant_id)})}
  end

  @impl true
  def handle_info({:cleanup_temp_files, files}, state) do
    Enum.each(files, fn file ->
      case File.rm(file) do
        :ok ->
          :ok

        {:error, :enoent} ->
          :ok

        {:error, reason} ->
          Logger.warning("Failed to cleanup temp file #{file}: #{inspect(reason)}")
      end
    end)

    {:noreply, state}
  end

  # This module defines handle_info/2, so an unexpected message would otherwise
  # crash the manager and take the leaf cache's owner process with it.
  def handle_info(message, state) do
    Logger.debug("[cert] ignoring unexpected message: #{inspect(message)}")
    {:noreply, state}
  end

  # Private functions

  # The longest name a leaf's files are named by as it is. With "-key.pem" a
  # file name has 255 bytes at most, and a hostname may take 253 of them.
  @max_leaf_file_name 200

  # What a leaf's files are called, without their endings: the certificate
  # name, or for a very long one its beginning and a hash of the whole. The
  # short form has no dots, so `get_cert_name_for_host/1` gives it back
  # unchanged and the certificate list can delete by it.
  defp leaf_file_name(cert_name) do
    name = sanitize_filename(cert_name)

    if byte_size(name) <= @max_leaf_file_name do
      name
    else
      hash = :crypto.hash(:sha256, cert_name) |> Base.encode16(case: :lower)
      beginning = name |> binary_part(0, 100) |> String.replace(".", "_")
      "#{beginning}-#{hash}"
    end
  end

  # Sanitize a string to be safe for use as a filename
  defp sanitize_filename(name) do
    # Replace problematic characters with underscores
    name
    |> String.replace("/", "_")
    |> String.replace("\\", "_")
    |> String.replace(":", "_")
    |> String.replace("*", "_")
    |> String.replace("?", "_")
    |> String.replace("\"", "_")
    |> String.replace("<", "_")
    |> String.replace(">", "_")
    |> String.replace("|", "_")
  end

  @doc """
  List generated domain certificates for a specific CA certificate.
  Returns a list of maps with domain name, file paths, and creation time.
  """
  def list_generated_domain_certificates(tenant_id, cert_id) do
    case validate_cert_ids(tenant_id, cert_id) do
      :ok -> list_domain_certificates_in(build_tenant_cert_directory(tenant_id, cert_id))
      {:error, _reason} -> []
    end
  end

  # The certificates tab passes `cert_id` straight from a browser event, and
  # every per-CA entry point joins it into a path under `tenants/<tenant_id>/`
  # — including the CA directory `get_certificate_for_domain_with_cert/3`
  # signs with. Anything but a UUID (`../<other tenant>/certificates/cert-…`)
  # would reach another tenant's CA; a UUID of another tenant's certificate
  # only names a directory under this tenant that does not exist.
  defp validate_cert_ids(tenant_id, cert_id) do
    with {:ok, _} <- Ecto.UUID.cast(tenant_id),
         {:ok, _} <- Ecto.UUID.cast(cert_id) do
      :ok
    else
      :error ->
        Logger.warning(
          "[cert] refused non-UUID certificate id #{inspect(cert_id)} for tenant #{inspect(tenant_id)}"
        )

        {:error, :invalid_certificate_id}
    end
  end

  defp list_domain_certificates_in(cert_dir) do
    if File.dir?(cert_dir) do
      cert_dir
      |> Path.join("*.pem")
      |> Path.wildcard()
      |> Enum.reject(&String.ends_with?(&1, "-key.pem"))
      |> Enum.map(fn cert_path ->
        basename = Path.basename(cert_path, ".pem")
        key_path = Path.join(cert_dir, "#{basename}-key.pem")

        # Convert filename back to display name (wildcard.example.com → *.example.com)
        display_name =
          if String.starts_with?(basename, "wildcard.") do
            "*." <> String.replace_prefix(basename, "wildcard.", "")
          else
            basename
          end

        created_at =
          case File.stat(cert_path) do
            {:ok, %{ctime: ctime}} -> ctime
            _ -> nil
          end

        %{
          domain: display_name,
          filename: basename,
          cert_path: cert_path,
          key_path: key_path,
          created_at: created_at
        }
      end)
      |> Enum.sort_by(& &1.domain)
    else
      []
    end
  end

  @doc """
  Delete a domain certificate for a specific CA certificate and clear ETS cache entries.
  Takes the display name (e.g., `*.example.com`) and converts to filename format.
  """
  def delete_domain_certificate(domain, tenant_id, cert_id) do
    with :ok <- validate_cert_ids(tenant_id, cert_id) do
      delete_domain_certificate_in(domain, tenant_id, cert_id)
    end
  end

  defp delete_domain_certificate_in(domain, tenant_id, cert_id) do
    cert_name = get_cert_name_for_host(domain)
    safe_name = leaf_file_name(cert_name)
    cert_dir = build_tenant_cert_directory(tenant_id, cert_id)

    cert_file = Path.join(cert_dir, "#{safe_name}.pem")
    key_file = Path.join(cert_dir, "#{safe_name}-key.pem")

    if File.exists?(cert_file) do
      File.rm(cert_file)
      File.rm(key_file)

      # Clear ETS cache entries that reference this cert file
      :ets.match_delete(cache_table(), {:_, cert_file, :_})

      :ok
    else
      {:error, :not_found}
    end
  end

  @doc """
  Generate or retrieve a domain certificate using a specific CA certificate (by cert_id).
  Unlike `get_certificate_for_domain/2`, this does not require the CA to be active.
  """
  def get_certificate_for_domain_with_cert(hostname, tenant_id, cert_id) do
    with :ok <- validate_cert_ids(tenant_id, cert_id) do
      call_get_certificate_for_cert(hostname, tenant_id, cert_id)
    end
  end

  defp call_get_certificate_for_cert(hostname, tenant_id, cert_id) do
    GenServer.call(
      server_name(),
      {:get_certificate_for_cert, hostname, tenant_id, cert_id},
      30_000
    )
  end

  @doc """
  Activates a tenant certificate by creating/updating the active symlink.
  This is called when a certificate is activated via the UI.
  """
  def activate_tenant_certificate(tenant_id, certificate_id) do
    ssl_base_dir = Path.dirname(storage_paths()[:ca_cert_file] || "priv/ssl/ca-cert.pem")
    tenant_base_dir = Path.join(ssl_base_dir, "tenants/#{tenant_id}")
    certificates_dir = Path.join(tenant_base_dir, "certificates")
    cert_dir = Path.join(certificates_dir, "cert-#{certificate_id}")

    Logger.info("Activating certificate #{certificate_id} for tenant #{tenant_id}")

    # First, get the certificate from the database to write its files
    case TenantCertificate.get_by_id(%{id: certificate_id},
           actor: Alternera.SystemActor.new(),
           tenant: tenant_id
         ) do
      {:ok, tenant_cert} when not is_nil(tenant_cert) ->
        # Ensure certificate directory exists and write files
        File.mkdir_p!(cert_dir)

        ca_cert_path = Path.join(cert_dir, "ca.pem")
        ca_key_path = Path.join(cert_dir, "ca-key.pem")

        # Write certificate files
        File.write!(ca_cert_path, tenant_cert.ca_cert_pem)

        # Decrypt and write key. This used to be a bare `{:ok, _} = ...` bind,
        # so an undecryptable key crashed activation with a MatchError instead
        # of reporting why.
        case CertificateHelper.decrypt_private_key(
               tenant_cert.ca_key_pem_encrypted,
               tenant_id
             ) do
          {:ok, decrypted_key} ->
            CertificateHelper.write_private_key_file!(ca_key_path, decrypted_key)

            CaNotifications.clear_undecryptable_key(tenant_id)

            # Refresh settings cache to include the newly activated certificate
            Settings.refresh()

            Logger.info(
              "Successfully activated certificate #{certificate_id} for tenant #{tenant_id}"
            )

            :ok

          {:error, reason} ->
            # The row stays active and HTTPS falls back to passthrough, so the
            # operator has to be told: nothing else on this path would surface
            # it (CaNotifications.reconcile/1 sees the active row and reports
            # the tenant healthy).
            Logger.error(
              "Failed to decrypt CA key while activating certificate #{certificate_id} " <>
                "for tenant #{tenant_id}: #{inspect(reason)} — HTTPS will pass through " <>
                "unintercepted for this tenant"
            )

            CaNotifications.flag_undecryptable_key(tenant_id)

            {:error, {:ca_key_undecryptable, reason}}
        end

      _ ->
        Logger.error("Certificate #{certificate_id} not found for tenant #{tenant_id}")
        {:error, "Certificate not found"}
    end
  end

  @doc """
  Deactivates a tenant certificate by clearing the caches.
  Certificate files are kept on disk for potential reactivation.

  The settings refresh is synchronous and comes FIRST: it is what makes the
  tenant read as having no active CA. Dropping the cached leaves before that
  landed would let a CONNECT arriving in between regenerate and re-cache a leaf
  under the CA being deactivated — and nothing re-checks the fast path, so that
  entry would survive indefinitely.
  """
  def deactivate_tenant_certificate(tenant_id) do
    Logger.info("Deactivating certificate for tenant #{tenant_id}")

    # Refresh settings cache to reflect the deactivated certificate
    Settings.refresh_sync()

    # Hosts already intercepted on this node still have their leaf paths
    # cached, and the fast path never re-checks the active CA.
    invalidate_tenant_everywhere(tenant_id)

    Logger.info(
      "Tenant certificate deactivated for tenant #{tenant_id}. Certificate files preserved on disk."
    )
  end

  @doc """
  Permanently deletes a tenant certificate from disk.

  Removes the certificate's directory — the CA pair and every leaf minted under
  it. A failed removal is logged and does not raise: the caller is
  `SSL.Notifiers.ReleaseTenantCertificate`, running after the row is already
  destroyed.
  """
  def delete_tenant_certificate(tenant_id, certificate_id) do
    ssl_base_dir = Path.dirname(storage_paths()[:ca_cert_file] || "priv/ssl/ca-cert.pem")
    tenant_base_dir = Path.join(ssl_base_dir, "tenants/#{tenant_id}")
    certificates_dir = Path.join(tenant_base_dir, "certificates")
    cert_dir = Path.join(certificates_dir, "cert-#{certificate_id}")

    Logger.info("Permanently deleting certificate #{certificate_id} for tenant #{tenant_id}")

    # Check if the certificate directory exists
    if File.exists?(cert_dir) do
      Logger.info("Found certificate directory, removing: #{cert_dir}")

      case File.rm_rf(cert_dir) do
        {:ok, _} ->
          Logger.info("Successfully removed certificate files for #{certificate_id}")

        {:error, reason, path} ->
          # Logged and survived, not raised: this runs from
          # `SSL.Notifiers.ReleaseTenantCertificate`, after the row is already
          # destroyed, so raising would only fail a caller whose delete had
          # succeeded. What is left behind is a directory of key material for a
          # certificate nobody can reach, which the log line names for removal
          # by hand.
          Logger.error(
            "Failed to remove certificate files for #{certificate_id} at #{inspect(path)}: " <>
              "#{inspect(reason)} — remove #{cert_dir} by hand"
          )
      end
    else
      Logger.warning("Certificate directory does not exist: #{cert_dir}")
    end

    # Refresh settings cache to reflect the deleted certificate, then drop the
    # tenant's cached leaf paths — they point into the directory just removed.
    # Order matters for the same reason as in deactivate_tenant_certificate/1.
    Settings.refresh_sync()
    invalidate_tenant_everywhere(tenant_id)

    Logger.info("Permanently deleted certificate #{certificate_id} for tenant #{tenant_id}")
  end

  @doc """
  Get the certificate name to use for a given hostname.
  Implements wildcard logic to reduce certificate count.
  """
  def get_cert_name_for_host(hostname) do
    # Extract the base domain for wildcard certificate
    # For complex multi-level subdomains, we need to be more careful
    # Examples:
    # - "www.google.com" -> "wildcard.google.com"
    # - "mail.google.com" -> "wildcard.google.com"
    # - "mq-eu-central-1.eu1.platform.example.com" -> use exact hostname (too complex for wildcard)
    # - "google.com" -> "google.com"
    # - "localhost" -> "localhost"
    # - IP addresses -> use as-is

    cond do
      # Check if it's an IP address
      ip_address?(hostname) ->
        hostname

      # Check if it's localhost or a local domain
      hostname in ["localhost", "127.0.0.1", "::1"] ->
        hostname

      # For regular domains, use wildcard for subdomains
      true ->
        parts = String.split(hostname, ".")

        case length(parts) do
          1 ->
            # Single word hostname (e.g., "localhost")
            hostname

          2 ->
            # Base domain (e.g., "google.com")
            hostname

          3 ->
            # Single-level subdomain (e.g., "www.google.com", "api-v2-staging.google.com")
            # ALWAYS use wildcard for single-level subdomains, regardless of complexity
            base_domain = parts |> Enum.take(-2) |> Enum.join(".")
            "wildcard.#{base_domain}"

          _ ->
            # Multi-level subdomain (e.g., "mq-eu-central-1.eu1.platform.example.com")
            # Wildcards don't work for multi-level (*.example.com won't match sub.sub.example.com)
            # So we must use exact hostname for these
            hostname
        end
    end
  end

  defp ip_address?(hostname) do
    # Check for IPv4
    case :inet.parse_ipv4_address(String.to_charlist(hostname)) do
      {:ok, _} ->
        true

      {:error, _} ->
        # Check for IPv6
        case :inet.parse_ipv6_address(String.to_charlist(hostname)) do
          {:ok, _} -> true
          {:error, _} -> false
        end
    end
  end

  # `cert_name` names the leaf's files (`leaf_file_name/1`).
  defp generate_domain_certificate_for_name(hostname, cert_name, tenant_id, cert_id, state) do
    # Get CA certificate and key paths for signing (using the snapshotted cert id).
    case get_ca_paths_for_tenant(tenant_id, cert_id, state) do
      {:ok, {ca_cert_file_path, ca_key_file_path}} ->
        try do
          generate_domain_certificate_with_ca(
            hostname,
            cert_name,
            ca_cert_file_path,
            ca_key_file_path,
            tenant_id,
            cert_id
          )
        rescue
          e in File.Error ->
            Logger.error("File system error during certificate generation: #{inspect(e)}")
            {:error, {:file_system_error, e.reason}}

          e ->
            Logger.error("Unexpected error during certificate generation: #{inspect(e)}")
            {:error, {:generation_failed, e}}
        end

      {:error, _reason} = err ->
        err
    end
  end

  defp generate_domain_certificate_with_ca(
         hostname,
         cert_name,
         ca_cert_file_val,
         ca_key_file_val,
         tenant_id,
         cert_id
       ) do
    # Same snapshotted cert id used for signing (get_ca_paths_for_tenant), so the
    # leaf is always filed under the CA that actually signed it.
    cert_dir = build_tenant_cert_directory(tenant_id, cert_id)
    File.mkdir_p!(cert_dir)
    # Who the leaf is made out to comes from the hostname, never from the file
    # name, which is not the name of a host when it was shortened.
    san_entries = hostname |> get_cert_name_for_host() |> build_san_entries(hostname)
    cn = hostname |> get_cert_name_for_host() |> build_cn(hostname)

    # cert_name is already sanitized by caller
    key_file = Path.join(cert_dir, "#{cert_name}-key.pem")
    cert_file = Path.join(cert_dir, "#{cert_name}.pem")
    csr_file = Path.join(cert_dir, "#{cert_name}.csr")
    config_file = Path.join(cert_dir, "#{cert_name}.conf")

    write_cert_config(config_file, san_entries)
    generate_private_key(key_file)
    generate_csr(key_file, csr_file, cn)

    sign_certificate(
      csr_file,
      ca_cert_file_val,
      ca_key_file_val,
      cert_file,
      config_file
    )

    # Clean up temporary files
    File.rm(csr_file)
    File.rm(config_file)

    prune_leaves(cert_dir, cert_name)

    load_domain_certificate(cert_name, cert_dir)
  end

  # Holds a CA's leaf directory to `max_leaves/0`. When a new leaf takes it
  # past that, the oldest leaves go, and a tenth of the ceiling more with
  # them so that the directory is not listed and sorted again on each of the
  # next mints. `keep` is the leaf just minted. A tenant's mints run one at a
  # time, so nothing else writes this directory meanwhile.
  defp prune_leaves(cert_dir, keep) do
    max_leaves = max_leaves()

    leaves =
      for file <- File.ls!(cert_dir),
          String.ends_with?(file, "-key.pem"),
          name = String.replace_suffix(file, "-key.pem", ""),
          name != keep,
          do: name

    excess = length(leaves) + 1 - max_leaves

    if excess > 0 do
      doomed =
        leaves
        |> Enum.sort_by(&leaf_mtime(cert_dir, &1))
        |> Enum.take(excess + div(max_leaves, 10))

      Enum.each(doomed, &remove_leaf(cert_dir, &1))

      Logger.info(
        "[cert] #{cert_dir} passed #{max_leaves} leaves; removed the #{length(doomed)} oldest"
      )
    end

    :ok
  end

  defp leaf_mtime(cert_dir, name) do
    case File.stat(Path.join(cert_dir, "#{name}-key.pem"), time: :posix) do
      {:ok, %{mtime: mtime}} -> mtime
      {:error, _reason} -> 0
    end
  end

  defp remove_leaf(cert_dir, name) do
    cert_file = Path.join(cert_dir, "#{name}.pem")

    for path <- [cert_file, Path.join(cert_dir, "#{name}-key.pem")] do
      case File.rm(path) do
        :ok -> :ok
        {:error, :enoent} -> :ok
        {:error, reason} -> Logger.warning("[cert] could not remove #{path}: #{inspect(reason)}")
      end
    end

    invalidate_cert_file(cert_file)
  end

  defp build_san_entries("wildcard." <> base_domain, _hostname) do
    san_text(["*.#{base_domain}", base_domain, "www.#{base_domain}"])
  end

  defp build_san_entries(_cert_name, "www." <> rest) do
    san_text(["www.#{rest}", rest])
  end

  defp build_san_entries(_cert_name, hostname) do
    san_text([hostname, "www.#{hostname}"])
  end

  # A name the proxy adds to the one asked for is left out when it is longer
  # than a DNS name can be: no client can ask for it, and one that checks a
  # certificate's names may refuse it for that.
  defp san_text(names) do
    names |> Enum.filter(&(byte_size(&1) <= 253)) |> Enum.map_join(", ", &"DNS:#{&1}")
  end

  defp build_cn("wildcard." <> base_domain, _hostname) do
    cn_candidate = "*.#{base_domain}"
    # Validate CN length (must be < 64 chars per X.509 spec)
    if String.length(cn_candidate) >= 64, do: short_cn(base_domain), else: cn_candidate
  end

  defp build_cn(_cert_name, hostname) do
    short_cn(hostname)
  end

  # A common name takes 64 characters. Clients read the SAN, which has the
  # whole name.
  defp short_cn(name), do: String.slice(name, 0, 63)

  defp write_cert_config(config_file, san_entries) do
    # basicConstraints/subjectKeyIdentifier/authorityKeyIdentifier are required for
    # robust chain building by Apple's Security framework (and therefore .NET on
    # macOS), which links leaf→CA by key ID. These extensions are only applied at
    # signing time (openssl x509 -req -extfile -extensions v3_req), where the -CA
    # cert is in context, so authorityKeyIdentifier=keyid resolves correctly.
    config_content = """
    [v3_req]
    basicConstraints = critical, CA:FALSE
    keyUsage = critical, digitalSignature
    extendedKeyUsage = serverAuth
    subjectKeyIdentifier = hash
    authorityKeyIdentifier = keyid, issuer
    subjectAltName = #{san_entries}
    """

    File.write!(config_file, config_content)
  end

  defp generate_private_key(key_file) do
    # ECDSA P-256 leaf keys: the per-handshake server signature is ~10-20x
    # cheaper than RSA-2048 and keygen is near-instant (the RSA keygen ran
    # inside this GenServer via System.cmd, serializing cold-miss cert
    # creation). The root CA stays RSA so already-imported CAs remain valid.
    # genpkey emits PKCS#8 ("BEGIN PRIVATE KEY"), which decode_private_key!
    # and :ssl both accept.
    OpenSSL.cmd(
      [
        "genpkey",
        "-algorithm",
        "EC",
        "-pkeyopt",
        "ec_paramgen_curve:prime256v1",
        "-out",
        key_file
      ],
      stderr_to_stdout: true
    )
  end

  defp generate_csr(key_file, csr_file, cn) do
    # Escape DN special characters to prevent injection
    escaped_cn = escape_dn_value(cn)

    OpenSSL.cmd([
      "req",
      "-new",
      "-key",
      key_file,
      "-out",
      csr_file,
      "-subj",
      "/C=US/ST=CA/L=San Francisco/O=Proxy/CN=#{escaped_cn}"
    ])
  end

  # Escape special characters in X.509 Distinguished Name values.
  # These characters have special meaning in DN syntax and must be escaped.
  defp escape_dn_value(value) when is_binary(value) do
    value
    |> String.replace("\\", "\\\\")
    |> String.replace("/", "\\/")
    |> String.replace("=", "\\=")
    |> String.replace(",", "\\,")
    |> String.replace("+", "\\+")
    |> String.replace("\"", "\\\"")
    |> String.replace("<", "\\<")
    |> String.replace(">", "\\>")
    |> String.replace(";", "\\;")
  end

  defp escape_dn_value(value), do: value

  # Signs a leaf with the given CA. The serial is random per signature (see
  # build_sign_args/random_serial), so there is no shared serial file to lock,
  # wedge, or recover — signing is a single openssl call. Signing runs in the
  # mint's own process (`start_mint/1`), each leaf to files of its own, so no
  # concurrency guard is needed. A failure means a genuine problem (e.g. an
  # unusable CA key), which is raised rather than papered over by re-signing
  # with a different CA.
  #
  # The manager keeps a tenant's mints in order, so this call must end: a
  # passphrase-protected CA key makes openssl prompt and wait, which would
  # stop minting for that tenant. `OpenSSL.no_passphrase/0` turns the prompt
  # into a failed read, and `OpenSSL.cmd/2` kills whatever else overruns.
  defp sign_certificate(csr_file, ca_cert, ca_key, cert_file, config_file) do
    sign_args = build_sign_args(csr_file, ca_cert, ca_key, cert_file, config_file)

    case OpenSSL.cmd(sign_args, stderr_to_stdout: true) do
      {_output, 0} ->
        :ok

      {output, _exit_code} ->
        Logger.error("Certificate signing failed: #{output}")
        raise "Certificate signing failed for #{cert_file}: #{output}"
    end
  end

  defp build_sign_args(csr_file, ca_cert, ca_key, cert_file, config_file) do
    # Cap leaf validity at @cert_validity_days. Apple's Security framework rejects
    # TLS server certs valid for more than 398 days (CSSMERR_TP_CERT_SUSPENDED),
    # and .NET on macOS — which delegates validation to that framework — surfaces
    # the rejection as RemoteCertificateNameMismatch. Without the cap, leaves
    # inherit the CA's multi-year remaining validity and break those clients.
    validity_days = min(ca_remaining_validity_days(ca_cert), @cert_validity_days)

    [
      "x509",
      "-req",
      "-in",
      csr_file,
      "-CA",
      ca_cert,
      "-CAkey",
      ca_key,
      "-set_serial",
      random_serial(),
      "-out",
      cert_file,
      "-days",
      to_string(validity_days),
      "-extensions",
      "v3_req",
      "-extfile",
      config_file
    ] ++ OpenSSL.no_passphrase()
  end

  # A random 128-bit certificate serial, replacing the shared `.srl` counter
  # file. With a fresh random serial per signature there is no file to wedge,
  # lock, recover, or repair — and, critically, two instances signing leaves
  # from the SAME tenant CA never collide on issuer+serial. RFC 5280 requires
  # serials to be unique per issuer; browsers hard-fail
  # SEC_ERROR_REUSED_ISSUER_AND_SERIAL on a collision. 16 random bytes with the
  # top bit cleared: positive, well under the RFC 5280 20-octet limit, far above
  # the CA/Browser-Forum 64-bit entropy floor.
  defp random_serial do
    <<first, rest::binary>> = :crypto.strong_rand_bytes(16)
    "0x" <> Base.encode16(<<Bitwise.band(first, 0x7F), rest::binary>>, case: :lower)
  end

  defp ca_remaining_validity_days(ca_cert_file) do
    case OpenSSL.cmd(["x509", "-in", ca_cert_file, "-noout", "-enddate"],
           stderr_to_stdout: true
         ) do
      {output, 0} ->
        parse_remaining_days(output)

      _ ->
        Logger.warning(
          "Could not read CA expiry date, falling back to #{@cert_validity_days} days"
        )

        @cert_validity_days
    end
  end

  defp parse_remaining_days(enddate_output) do
    # Output format: "notAfter=Sep 11 10:45:00 2035 GMT\n"
    case Regex.run(~r/notAfter=(.+)/, String.trim(enddate_output)) do
      [_, date_str] ->
        case parse_openssl_date(date_str) do
          {:ok, expiry} ->
            days = Date.diff(expiry, Date.utc_today())
            max(days, 1)

          :error ->
            @cert_validity_days
        end

      _ ->
        @cert_validity_days
    end
  end

  defp parse_openssl_date(date_str) do
    # Parse "Sep 11 10:45:00 2035 GMT" or "Sep  1 10:45:00 2035 GMT"
    months = %{
      "Jan" => 1,
      "Feb" => 2,
      "Mar" => 3,
      "Apr" => 4,
      "May" => 5,
      "Jun" => 6,
      "Jul" => 7,
      "Aug" => 8,
      "Sep" => 9,
      "Oct" => 10,
      "Nov" => 11,
      "Dec" => 12
    }

    case Regex.run(~r/(\w{3})\s+(\d{1,2})\s+\S+\s+(\d{4})/, date_str) do
      [_, month_str, day_str, year_str] ->
        with month when month != nil <- Map.get(months, month_str),
             {day, ""} <- Integer.parse(day_str),
             {year, ""} <- Integer.parse(year_str) do
          Date.new(year, month, day)
        else
          _ -> :error
        end

      _ ->
        :error
    end
  end

  # Resolve the CA (cert + key file paths) used to sign a leaf for this tenant,
  # for the already-snapshotted active cert id (threaded from
  # get_or_generate_certificate so signing + storage agree on one CA).
  # Returns {:ok, {ca_cert_path, ca_key_path}} or {:error, :no_active_ca}.
  #
  # CA-removal invariant (H5): there is no installation-wide system CA, so a
  # leaf can only be signed by a tenant's own active CA. A nil tenant or nil
  # cert id is refused — the caller turns :no_active_ca into a blind passthrough
  # tunnel.
  defp get_ca_paths_for_tenant(nil, _cert_id, _state), do: {:error, :no_active_ca}
  defp get_ca_paths_for_tenant(_tenant_id, nil, _state), do: {:error, :no_active_ca}

  defp get_ca_paths_for_tenant(tenant_id, active_cert_id, _state) do
    ssl_base_dir = Path.dirname(storage_paths()[:ca_cert_file] || "priv/ssl/ca-cert.pem")

    cert_dir =
      Path.join([ssl_base_dir, "tenants", tenant_id, "certificates", "cert-#{active_cert_id}"])

    ca_cert_path = Path.join(cert_dir, "ca.pem")
    ca_key_path = Path.join(cert_dir, "ca-key.pem")

    # Materialize the CA from the DB on demand. On a multi-instance deploy the
    # files may exist only on the node that handled activation; every other node
    # writes them here on first use (same pattern as
    # get_or_generate_certificate_for_cert/4).
    if not (File.exists?(ca_cert_path) and File.exists?(ca_key_path)) do
      ensure_ca_files_on_disk(cert_dir, ca_cert_path, ca_key_path, active_cert_id, tenant_id)
    end

    if File.exists?(ca_cert_path) and File.exists?(ca_key_path) do
      {:ok, {ca_cert_path, ca_key_path}}
    else
      Logger.error(
        "Active CA #{active_cert_id} for tenant #{tenant_id} could not be materialized; " <>
          "refusing system-CA fallback (passthrough)"
      )

      # Not `:no_active_ca`: the tenant has a CA, and this is a fault.
      {:error, :ca_files_not_found}
    end
  end

  # Removed update_active_symlink function - no longer using symlinks

  # Removed migrate_existing_active_directory_if_needed - no longer using symlinks

  # Removed unused generate_domain_certificate backward compatibility wrapper

  defp load_domain_certificate(cert_name, cert_dir) do
    cert_dir = cert_dir || certs_dir()
    cert_file = Path.join(cert_dir, "#{cert_name}.pem")
    key_file = Path.join(cert_dir, "#{cert_name}-key.pem")

    key_pem = read_pem_file!(key_file, "domain private key (#{cert_name})")
    private_key = decode_private_key!(key_pem, "domain private key (#{cert_name})")

    cert_pem = read_pem_file!(cert_file, "domain certificate (#{cert_name})")
    cert_der = decode_certificate!(cert_pem, "domain certificate (#{cert_name})")

    # Return both the private key and the DER-encoded certificate
    # The DER format is what SSL expects for the cert option if passing data directly
    # But since we're using file paths, we return this for compatibility
    # Also return the file paths for the proxy server to use
    {:ok, {private_key, cert_der, cert_file, key_file}}
  end

  # Helper functions for PEM file reading and decoding

  defp read_pem_file!(path, description) do
    case File.read(path) do
      {:ok, content} ->
        content

      {:error, reason} ->
        Logger.error("Failed to read #{description} from #{path}: #{inspect(reason)}")
        raise "#{description} not found: #{path}"
    end
  end

  defp decode_private_key!(pem_content, description) do
    case :public_key.pem_decode(pem_content) do
      [{:RSAPrivateKey, key_der, _}] ->
        :public_key.der_decode(:RSAPrivateKey, key_der)

      [{:ECPrivateKey, key_der, _}] ->
        :public_key.der_decode(:ECPrivateKey, key_der)

      [{:PrivateKeyInfo, key_der, _}] ->
        :public_key.der_decode(:PrivateKeyInfo, key_der)

      [] ->
        raise "Empty PEM decode result for #{description}"

      other ->
        raise "Unsupported key format for #{description}: #{inspect(other)}"
    end
  end

  defp decode_certificate!(pem_content, description) do
    case :public_key.pem_decode(pem_content) do
      [{:Certificate, cert_der, _}] ->
        cert_der

      [] ->
        raise "Empty PEM decode result for #{description}"

      other ->
        raise "Unsupported certificate format for #{description}: #{inspect(other)}"
    end
  end
end
