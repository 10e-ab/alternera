defmodule Alternera.Pipelines.PluginSwitches do
  @moduledoc """
  Which plugins are turned off, for the installation and for each tenant.

  A plugin that is built in is on. A super admin can turn it off for every
  tenant, a tenant admin for their tenant; a tenant cannot turn on what the
  installation turned off, so a plugin is on for a tenant when it is on for
  the installation and on for the tenant. Every plugin can be turned off,
  the core ones included.

  The rows (`Pipelines.PluginSwitch`, one per plugin turned off at a scope)
  are read into a `:persistent_term` snapshot, because the runner asks for
  every step it prepares; most installations have none, and a change is
  rare. `PluginSwitches.Loader` fills it at boot, re-reads it every
  `reload_interval_ms/0` (for instances that share the database without
  being a cluster) and at once when another node announces a change.

  The installation settings file can pin a plugin, `enabled: true` or
  `enabled: false` in its package's section
  (`Plugins.InstallationSettings`, read into `:plugin_pins`). A pin wins
  over every row, at both scopes, and `turn_off/3` and `turn_on/2` refuse
  a pinned plugin.

  Licensing is a gate of its own and is not answered here.

  Under test the snapshot is the boot's; a write puts the rows the test's
  own sandbox holds into a `ScopedEnv` override of the calling process
  tree (`:plugin_switches`), so async tests do not see each other's
  switches.
  """

  require Logger

  alias Alternera.KeptReads
  alias Alternera.Pipelines.{Cache, PluginRegistry, PluginSwitch}
  alias Alternera.ScopedEnv

  @snapshot_key {__MODULE__, :snapshot}
  @topic "plugin_switches"
  @empty %{installation: MapSet.new(), tenants: %{}}
  @test_overrides Application.compile_env(:alternera, :scoped_env_test_overrides, false)

  @typedoc """
  Why a plugin is off: pinned by the installation settings file, turned off
  for the installation, or for the tenant.
  """
  @type reason :: :configuration | :installation | :tenant

  @typedoc "The switches as read: the plugin ids off for the installation, and per tenant."
  @type snapshot :: %{installation: MapSet.t(String.t()), tenants: %{String.t() => MapSet.t()}}

  @doc "The PubSub topic a change is announced on."
  @spec pubsub_topic() :: String.t()
  def pubsub_topic, do: @topic

  @doc """
  Why `plugin_id` is off for `tenant_id` (nil: the installation alone), or
  nil when it is on.
  """
  @spec off_reason(String.t(), String.t() | nil) :: reason() | nil
  def off_reason(plugin_id, tenant_id) when is_binary(plugin_id) do
    case pin(plugin_id) do
      false ->
        :configuration

      true ->
        nil

      nil ->
        %{installation: installation, tenants: tenants} = snapshot()

        cond do
          MapSet.member?(installation, plugin_id) ->
            :installation

          tenant_id != nil and
              tenants |> Map.get(tenant_id, MapSet.new()) |> MapSet.member?(plugin_id) ->
            :tenant

          true ->
            nil
        end
    end
  end

  @doc """
  What `tenant_id`'s pipelines are prepared under: the plugins off for the
  installation and for the tenant (pins are fixed for the node's life). A
  compile takes it before it starts and activates only when it is still
  the same (`CompilationSupervisor`), so a switch during a compile is not
  undone by it.
  """
  @spec fingerprint(String.t()) :: term()
  def fingerprint(tenant_id) do
    %{installation: installation, tenants: tenants} = snapshot()
    {installation, Map.get(tenants, tenant_id, MapSet.new())}
  end

  @doc "Whether `plugin_id` is on for `tenant_id`."
  @spec enabled?(String.t(), String.t() | nil) :: boolean()
  def enabled?(plugin_id, tenant_id), do: off_reason(plugin_id, tenant_id) == nil

  @doc "What a user is told when a step's plugin is off."
  @spec reason_text(reason()) :: String.t()
  def reason_text(:configuration), do: "turned off by the installation's configuration"
  def reason_text(:installation), do: "turned off by the installation"
  def reason_text(:tenant), do: "turned off for this tenant"

  @doc """
  The pin the installation settings file sets on `plugin_id`: `true`,
  `false`, or nil when it sets none.
  """
  @spec pin(String.t()) :: boolean() | nil
  def pin(plugin_id), do: Map.get(ScopedEnv.get(:plugin_pins, %{}) || %{}, plugin_id)

  @doc """
  The pins as a compiled version records them: `"id=true"` / `"id=false"`,
  sorted, so two nodes with the same settings agree.
  """
  @spec pins_signature() :: [String.t()]
  def pins_signature do
    (ScopedEnv.get(:plugin_pins, %{}) || %{})
    |> Enum.map(fn {id, on} -> "#{id}=#{on}" end)
    |> Enum.sort()
  end

  @doc "The rows at one scope (`:installation` or a tenant id), newest first, for the admin pages."
  @spec rows(:installation | String.t()) :: {:ok, [PluginSwitch.t()]} | {:error, term()}
  def rows(scope) do
    require Ash.Query

    query =
      case scope do
        :installation ->
          Ash.Query.filter(PluginSwitch, is_nil(tenant_id))

        tenant_id when is_binary(tenant_id) ->
          Ash.Query.filter(PluginSwitch, tenant_id == ^tenant_id)
      end

    case Ash.read(Ash.Query.sort(query, updated_at: :desc), actor: %{system: true}) do
      {:ok, rows} ->
        {:ok, rows}

      {:error, error} ->
        Logger.error("Plugin switches could not be read: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc """
  Turns `plugin_id` off for `tenant_id` (nil: the whole installation),
  recording who did. The caller has checked the user's role. Refuses a
  plugin the installation settings file pins, and an id no plugin of the
  build has.
  """
  @spec turn_off(String.t(), String.t() | nil, String.t() | nil) ::
          :ok | {:error, :pinned | :unknown_plugin | term()}
  def turn_off(plugin_id, tenant_id, by) do
    with :ok <- writable(plugin_id) do
      PluginSwitch
      |> Ash.Changeset.for_create(
        :turn_off,
        %{plugin_id: plugin_id, tenant_id: tenant_id, turned_off_by: by},
        actor: %{system: true}
      )
      |> Ash.create()
      |> case do
        {:ok, _row} ->
          changed(tenant_id, &add_switch(&1, tenant_id, plugin_id))

        {:error, error} ->
          Logger.error(
            "Plugin #{plugin_id} could not be turned off#{scope_text(tenant_id)}: #{inspect(error)}"
          )

          {:error, error}
      end
    end
  end

  @doc "Turns `plugin_id` back on for `tenant_id` (nil: the installation): deletes its row."
  @spec turn_on(String.t(), String.t() | nil) ::
          :ok | {:error, :pinned | :unknown_plugin | term()}
  def turn_on(plugin_id, tenant_id) do
    require Ash.Query

    with :ok <- writable(plugin_id) do
      query =
        if tenant_id,
          do: Ash.Query.filter(PluginSwitch, plugin_id == ^plugin_id and tenant_id == ^tenant_id),
          else: Ash.Query.filter(PluginSwitch, plugin_id == ^plugin_id and is_nil(tenant_id))

      case Ash.bulk_destroy(query, :destroy, %{},
             actor: %{system: true},
             return_errors?: true,
             strategy: [:atomic, :stream]
           ) do
        %Ash.BulkResult{status: :success} ->
          changed(tenant_id, &remove_switch(&1, tenant_id, plugin_id))

        %Ash.BulkResult{errors: errors} ->
          Logger.error(
            "Plugin #{plugin_id} could not be turned on#{scope_text(tenant_id)}: #{inspect(errors)}"
          )

          {:error, errors}
      end
    end
  end

  # The write just made, applied to a snapshot: what this node enforces when
  # the rows cannot be read back after it.
  defp add_switch(snapshot, nil, id),
    do: Map.update!(snapshot, :installation, &MapSet.put(&1, id))

  defp add_switch(snapshot, tenant_id, id),
    do: update_in(snapshot, [:tenants, Access.key(tenant_id, MapSet.new())], &MapSet.put(&1, id))

  defp remove_switch(snapshot, nil, id),
    do: Map.update!(snapshot, :installation, &MapSet.delete(&1, id))

  defp remove_switch(snapshot, tenant_id, id),
    do:
      update_in(snapshot, [:tenants, Access.key(tenant_id, MapSet.new())], &MapSet.delete(&1, id))

  # The rows as read back, or, when they cannot be read (logged by read/0),
  # the current snapshot with this write applied: the page that wrote is
  # told it worked, so this node enforces it at once either way.
  defp after_write(edit) do
    case read() do
      {:ok, snapshot} -> snapshot
      :error -> edit.(snapshot())
    end
  end

  defp scope_text(nil), do: " for the installation"
  defp scope_text(tenant_id), do: " for tenant #{tenant_id}"

  defp writable(plugin_id) do
    cond do
      pin(plugin_id) != nil -> {:error, :pinned}
      plugin_id not in PluginRegistry.known_ids() -> {:error, :unknown_plugin}
      true -> :ok
    end
  end

  @doc """
  Reads every row into a snapshot. `{:ok, snapshot}`, or `:error` (logged)
  when the database cannot be read.
  """
  @spec read() :: {:ok, snapshot()} | :error
  def read do
    case KeptReads.read({:plugin_switches}, fn ->
           Ash.read(PluginSwitch, actor: %{system: true})
         end) do
      {:ok, rows} ->
        {:ok,
         Enum.reduce(rows, @empty, fn
           %{tenant_id: nil, plugin_id: id}, acc ->
             Map.update!(acc, :installation, &MapSet.put(&1, id))

           %{tenant_id: tenant_id, plugin_id: id}, acc ->
             update_in(acc, [:tenants, Access.key(tenant_id, MapSet.new())], &MapSet.put(&1, id))
         end)}

      {:error, error} ->
        Logger.error(
          "Plugin switches could not be read; keeping the last ones read: #{inspect(error)}"
        )

        :error
    end
  end

  @doc """
  Drops the pipelines prepared with the old switches: one tenant's, or every
  tenant's for an installation switch (nil).
  """
  @spec clear_prepared(String.t() | nil) :: :ok
  def clear_prepared(nil), do: Cache.clear(:all, :plugin_switched)
  def clear_prepared(tenant_id), do: Cache.clear(tenant_id, :plugin_switched)

  @doc """
  Replaces the snapshot: `:changed`, or `:unchanged` when it holds the same
  switches (a persistent term write scans every process, so it is not
  written again).
  """
  @spec put_snapshot(snapshot()) :: :changed | :unchanged
  def put_snapshot(snapshot) do
    if :persistent_term.get(@snapshot_key, @empty) != snapshot do
      :persistent_term.put(@snapshot_key, snapshot)
      :changed
    else
      :unchanged
    end
  end

  if @test_overrides do
    defp snapshot do
      case ScopedEnv.get(:plugin_switches, nil) do
        nil -> :persistent_term.get(@snapshot_key, @empty)
        snapshot -> snapshot
      end
    end

    # The test's own rows, for its process tree only; no other node or test
    # is told, and no compile follows.
    @doc "Under test a pin reaches no compiled version: tests compile on their own."
    @spec follow_pins() :: :ok | :not_ready
    def follow_pins,
      do:
        if(Process.whereis(Alternera.Pipelines.CompilationSupervisor), do: :ok, else: :not_ready)

    # An installation switch reaches this process tree alone, so it drops
    # only the tenants this test's sandbox can read: clearing every tenant
    # took the pipelines an async test beside it had just prepared.
    defp changed(nil, edit) do
      ScopedEnv.put_test_override(:plugin_switches, after_write(edit))

      case Ash.read(Alternera.Accounts.Tenant, actor: %{system: true}) do
        {:ok, tenants} ->
          Enum.each(tenants, &clear_prepared(&1.id))

        {:error, error} ->
          Logger.error(
            "Tenants could not be read to follow a plugin switch; clearing all: #{inspect(error)}"
          )

          clear_prepared(nil)
      end
    end

    defp changed(tenant_id, edit) do
      ScopedEnv.put_test_override(:plugin_switches, after_write(edit))
      clear_prepared(tenant_id)
    end
  else
    alias Alternera.Pipelines.{Releases, Storage}

    defp snapshot, do: :persistent_term.get(@snapshot_key, @empty)

    # This node reads at once, so the page that wrote sees its change; the
    # others hear it. A step is prepared once per pipeline list, so the
    # prepared lists go, and a tenant on a compiled version goes interpreted
    # until a compile with the switch in it is active.
    defp changed(tenant_id, edit) do
      put_snapshot(after_write(edit))
      clear_prepared(tenant_id)

      Phoenix.PubSub.broadcast_from(
        Alternera.PubSub,
        self(),
        @topic,
        {:plugin_switches_changed, node(), tenant_id}
      )

      follow_compiled(tenant_id)
      :ok
    end

    @doc """
    Takes to interpreted, and compiles again, every tenant whose active
    compiled version was built under other pins than this node's
    (`pins_signature/0`, recorded with each version): a compiled version
    holds the plugins as they were when it was built, and the installation
    settings may have changed since. The Loader runs it once after boot;
    `:not_ready` until `CompilationSupervisor` runs, so a compile it asks
    for is not lost. A version built before pins were recorded counts as
    built under none.
    """
    @spec follow_pins() :: :ok | :not_ready
    def follow_pins do
      if Process.whereis(Alternera.Pipelines.CompilationSupervisor) do
        pins = pins_signature()

        for id <- affected_tenants(nil), stale_pins?(id, pins) do
          Logger.info(
            "[PluginSwitches] tenant #{id} was compiled under other plugin pins; following"
          )

          Releases.follow_compiled(id)
        end

        :ok
      else
        :not_ready
      end
    end

    defp stale_pins?(tenant_id, pins) do
      case Storage.active_version_plugin_pins(tenant_id) do
        {:ok, nil} -> false
        {:ok, built} -> built != pins
        {:error, _reason} -> false
      end
    end

    @doc """
    Takes every tenant on a compiled version (one tenant's, or all of them
    for nil) to interpreted and compiles it again, in a task, so a page
    that switched an installation's plugin does not wait on every tenant.
    """
    @spec follow_compiled(String.t() | nil) :: :ok
    def follow_compiled(tenant_id) do
      # The switch is written by now: a task that cannot start must not crash
      # the page that wrote it. The tenants stay on their compiled version,
      # which still holds the plugin, until their next compile.
      case Task.Supervisor.start_child(Alternera.TaskSupervisor, fn ->
             for id <- affected_tenants(tenant_id), do: Releases.follow_compiled(id)
           end) do
        {:ok, _pid} ->
          :ok

        {:error, reason} ->
          Logger.error(
            "[PluginSwitches] compiled tenants#{scope_text(tenant_id)} could not be taken to interpreted after a plugin switch: #{inspect(reason)}"
          )

          :ok
      end
    end

    defp affected_tenants(nil) do
      case Ash.read(Alternera.Accounts.Tenant, actor: %{system: true}) do
        {:ok, tenants} ->
          Enum.map(tenants, & &1.id)

        {:error, error} ->
          Logger.error("Tenants could not be read to follow a plugin switch: #{inspect(error)}")
          []
      end
    end

    defp affected_tenants(tenant_id), do: [tenant_id]
  end
end
