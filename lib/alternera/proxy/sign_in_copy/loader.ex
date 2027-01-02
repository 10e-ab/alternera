defmodule Alternera.Proxy.SignInCopy.Loader do
  @moduledoc """
  Keeps `Alternera.Proxy.SignInCopy` as the database is, while the
  installation's Database offline mode is on.

  Everything is read when the mode is turned on, and every minute after
  (`reload_interval_ms/0`): that catches a change no hook told of, and one
  made on a node that is not clustered with this one. A read that fails leaves
  the copy as it is and is tried again after five seconds; while the health
  check says that the database is away nothing is tried.

  A change (`changed/1`) is read on the node that made it a fifth of a second
  later, and once more after five seconds: a change is told of when its own
  write is done, which is before the commit when that write is part of a larger
  transaction (`Repo.in_transaction?/0`; when the second read of such a change
  fails, it counts as one that could not be read). The node sends the rows to the others. They travel encrypted with the installation's key, since
  they hold hashes of credentials and the connection between nodes may not be
  encrypted. Each node then drops what its sign-in caches hold of it, so that
  the change counts there on the next request.

  A change that cannot be read, because the database went away just after it
  was saved, may have taken access away. What it touched is then removed from
  the copy on every node (a client, a user, an issuer or a tenant signs nobody
  in until the database is back), and the error is logged. The first full read
  after it puts that back, and drops what the sign-in caches answered meanwhile.

  After each full read every enabled tenant's pipelines and tests are read into
  the caches requests use (`warm_tenants/0`), unless they are there: those caches
  keep their last copy through an outage, but hold nothing of a tenant that has
  had no traffic on this node, and its requests would be refused.
  """

  use GenServer

  require Logger

  alias Alternera.Accounts.ApiKeyCache
  alias Alternera.DatabaseOfflineMode
  alias Alternera.Proxy.Authenticator
  alias Alternera.Proxy.ClientIdentityToken
  alias Alternera.Proxy.DatabaseHealth
  alias Alternera.Proxy.Interceptors.PipelineHook
  alias Alternera.Proxy.Interceptors.TestHook
  alias Alternera.Proxy.JwtSignIn
  alias Alternera.Proxy.NodeSnapshot
  alias Alternera.Proxy.NodeSnapshot.Certificates
  alias Alternera.Proxy.NodeSnapshot.Expiring
  alias Alternera.Proxy.RequestEnvironment
  alias Alternera.Proxy.SealedTerm
  alias Alternera.Proxy.SignInCopy
  alias Alternera.Proxy.SignInCopy.Rows
  alias Alternera.Repo
  alias Alternera.SettingsCache
  alias Alternera.SSL.CertificateVerifier

  @topic "proxy:sign_in_copy"
  @retry_ms 5_000
  @settle_ms 200
  @again_ms 5_000

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "How often everything is read again, in milliseconds (`:sign_in_copy_reload_interval_ms`, one minute)."
  @spec reload_interval_ms() :: pos_integer()
  def reload_interval_ms,
    do: Application.get_env(:alternera, :sign_in_copy_reload_interval_ms, 60_000)

  @doc "See `SignInCopy.changed/1`."
  @spec changed(Rows.scope()) :: :ok
  def changed(scope) do
    # Also while the health check still says offline: the change was saved, so
    # the database is on its way back.
    if DatabaseOfflineMode.enabled?(),
      do: GenServer.cast(__MODULE__, {:changed, scope, Repo.in_transaction?()})

    :ok
  end

  @doc "Waits until the changes told of so far are in the copy (tests)."
  @spec settle() :: :ok
  def settle, do: GenServer.call(__MODULE__, :settle, 30_000)

  @impl true
  def init(_opts) do
    SignInCopy.init_cache()
    :ok = DatabaseOfflineMode.subscribe_local()
    :ok = Phoenix.PubSub.subscribe(Alternera.PubSub, @topic)
    state = %{timer: nil, changes: %{}, removed: MapSet.new(), warming: nil}
    {:ok, state, {:continue, :follow_mode}}
  end

  @impl true
  def handle_continue(:follow_mode, state), do: {:noreply, follow_mode(state)}

  @impl true
  def handle_call(:settle, _from, state), do: {:reply, :ok, take_changes(state)}

  @impl true
  def handle_cast({:changed, scope, uncommitted?}, state) do
    if state.changes == %{}, do: Process.send_after(self(), :take_changes, @settle_ms)

    {:noreply,
     %{state | changes: Map.update(state.changes, scope, uncommitted?, &(&1 or uncommitted?))}}
  end

  @impl true
  def handle_info({:database_offline_mode, _settings}, state), do: {:noreply, follow_mode(state)}
  def handle_info(:reload, state), do: {:noreply, reload(%{state | timer: nil})}
  def handle_info(:take_changes, state), do: {:noreply, take_changes(state)}

  def handle_info({:take_again, changes}, state) do
    if DatabaseOfflineMode.enabled?(),
      do: {:noreply, Enum.reduce(changes, state, &take_again/2)},
      else: {:noreply, state}
  end

  def handle_info({:sign_in_copy, origin, _scope, _objects}, state) when origin == node(),
    do: {:noreply, state}

  def handle_info({:sign_in_copy, origin, scope, sealed}, state) do
    if DatabaseOfflineMode.enabled?() and SignInCopy.loaded?() do
      case SealedTerm.unseal(sealed) do
        {:ok, objects} ->
          SignInCopy.put(scope, objects)
          forget(scope)
          {:noreply, if(objects == [], do: removed(state, scope), else: state)}

        {:error, reason} ->
          Logger.error(
            "[SignInCopy] could not read a change to #{inspect(scope)} from #{origin}: " <>
              "#{inspect(reason)}. Do both nodes have the same CLOAK_KEY?"
          )

          {:noreply, state}
      end
    else
      {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{warming: ref} = state) do
    if reason != :normal,
      do: Logger.error("[SignInCopy] reading the tenants' pipelines ended: #{inspect(reason)}")

    {:noreply, %{state | warming: nil}}
  end

  def handle_info(message, state) do
    Logger.warning("[SignInCopy] unexpected message ignored: #{inspect(message, limit: 5)}")
    {:noreply, state}
  end

  # -- everything --------------------------------------------------------------

  defp follow_mode(state) do
    cond do
      DatabaseOfflineMode.enabled?() and not SignInCopy.loaded?() -> reload(state)
      DatabaseOfflineMode.enabled?() -> if state.timer, do: state, else: reload(state)
      true -> stop(state)
    end
  end

  defp stop(state) do
    if state.timer, do: Process.cancel_timer(state.timer)
    if SignInCopy.loaded?(), do: SignInCopy.clear()
    %{state | timer: nil}
  end

  defp reload(state) do
    cond do
      not DatabaseOfflineMode.enabled?() -> stop(state)
      not DatabaseHealth.readable?() -> again(state, @retry_ms)
      true -> load(state)
    end
  end

  defp load(state) do
    first? = not SignInCopy.loaded?()
    SignInCopy.put(:all, Rows.read(:all))

    if first?,
      do: Logger.info("[SignInCopy] holds the sign-in of #{SignInCopy.clients()} clients")

    # What was taken out is back, and the sign-in caches may still say no.
    Enum.each(state.removed, &forget/1)
    %{state | removed: MapSet.new()} |> warm() |> again(reload_interval_ms())
  rescue
    error ->
      Logger.error("[SignInCopy] could not be read, kept as it is: #{Exception.message(error)}")
      again(state, @retry_ms)
  end

  defp removed(state, scope), do: %{state | removed: MapSet.put(state.removed, scope)}

  # A process of its own: it may have many tenants to read, once.
  defp warm(%{warming: nil} = state) do
    if Application.get_env(:alternera, :sign_in_copy_warms_tenants, true) do
      {_pid, ref} = spawn_monitor(&warm_tenants/0)
      %{state | warming: ref}
    else
      state
    end
  end

  defp warm(state), do: state

  @doc """
  Has every enabled tenant's pipelines and tests read into this node's caches,
  as a request's first lookups would. What is there already costs a lookup.
  """
  @spec warm_tenants() :: :ok
  def warm_tenants do
    tenants = SignInCopy.tenants()
    # What was read while the offline mode was off is in the caches, and its rows
    # were not kept for the file.
    first? = not NodeSnapshot.warmed?()

    for {tenant_id, environments} <- tenants, DatabaseHealth.readable?() do
      if first?, do: forget_caches(tenant_id)
      PipelineHook.warm(tenant_id, environments)
      TestHook.warm(tenant_id, environments)
      Certificates.warm(tenant_id)
    end

    if DatabaseHealth.readable?() do
      SettingsCache.keep_rows()
      Expiring.keep()
      NodeSnapshot.warmed(Enum.map(tenants, &elem(&1, 0)))
    end

    :ok
  end

  @doc "Has the caches of every tenant read from the database again at their next use."
  @spec forget_tenants() :: :ok
  def forget_tenants, do: Enum.each(SignInCopy.tenants(), &forget_caches(elem(&1, 0)))

  defp forget_caches(tenant_id) do
    PipelineHook.forget(tenant_id)
    TestHook.forget(tenant_id)
    CertificateVerifier.invalidate_ca_cache(tenant_id)
  end

  defp again(state, delay) do
    if state.timer, do: Process.cancel_timer(state.timer)
    %{state | timer: Process.send_after(self(), :reload, delay)}
  end

  # -- one change --------------------------------------------------------------

  defp take_changes(state) do
    changes = state.changes
    state = %{state | changes: %{}}

    if changes != %{} and DatabaseOfflineMode.enabled?() do
      Process.send_after(self(), {:take_again, changes}, @again_ms)
      changes |> Map.keys() |> Enum.reduce(state, &take_change/2)
    else
      state
    end
  end

  # A change told of from within a transaction may not have been there at the
  # first read: when the second fails it counts as not read. The first read has
  # settled any other, so a failure then removes nothing.
  defp take_again({scope, true}, state), do: take_change(scope, state)

  defp take_again({scope, false}, state) do
    if DatabaseHealth.readable?(), do: take(scope, Rows.read(scope))
    state
  rescue
    error ->
      Logger.error(
        "[SignInCopy] a change to #{inspect(scope)} could not be read a second time: " <>
          Exception.message(error)
      )

      state
  end

  defp take_change(scope, state) do
    take(scope, Rows.read(scope))
    state
  rescue
    error ->
      Logger.error(
        "[SignInCopy] a change to #{inspect(scope)} could not be read: " <>
          Exception.message(error) <> removal_note(scope)
      )

      if takes_access?(scope), do: take(scope, [])
      state |> removed(scope) |> again(@retry_ms)
  end

  defp take(scope, objects) do
    if SignInCopy.loaded?(), do: SignInCopy.put(scope, objects)
    send_to_others(scope, objects)
    forget(scope)
  end

  defp takes_access?({kind, _id}),
    do: kind in [:client, :tenant, :deleted_tenant, :issuer, :user, :sessions]

  defp removal_note(scope) do
    if takes_access?(scope),
      do: ". It may have taken access away: it signs nobody in until the database is back",
      else: ""
  end

  defp send_to_others(scope, objects) do
    if Node.list() != [] do
      message = {:sign_in_copy, node(), scope, SealedTerm.seal(objects)}

      case Phoenix.PubSub.broadcast(Alternera.PubSub, @topic, message) do
        :ok ->
          :ok

        {:error, reason} ->
          Logger.error(
            "[SignInCopy] could not send a change to #{inspect(scope)} to the other nodes: " <>
              inspect(reason)
          )
      end
    end
  end

  # What this node's caches hold of it. The node that made the change has
  # done so already; once more covers one that was read again in between.
  defp forget({:client, id}), do: Authenticator.forget_client(id)
  defp forget({:tenant, id}), do: Authenticator.forget_tenant(id)

  # Its users' keys are cached by user, and its environments by client.
  defp forget({:deleted_tenant, id}) do
    Authenticator.forget_tenant(id)
    ClientIdentityToken.forget_here(id)
    RequestEnvironment.clear()
  end

  defp forget({:issuer, id}), do: JwtSignIn.forget_issuer_here(id)
  defp forget({:user, id}), do: ApiKeyCache.invalidate_local(id)
  defp forget({:sessions, _user_id}), do: :ok
  defp forget({:signing_keys, tenant_id}), do: ClientIdentityToken.forget_here(tenant_id)
  defp forget({:site, id}), do: RequestEnvironment.forget_site_here(id)
  defp forget({:environment, _id}), do: RequestEnvironment.clear()
  defp forget({:auth_profile, _id}), do: :ok
end
