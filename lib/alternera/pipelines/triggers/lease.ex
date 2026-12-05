defmodule Alternera.Pipelines.Triggers.Lease do
  @moduledoc """
  The lease that keeps a trigger on one node: `lease_node` and
  `lease_expires_at` on its `Pipelines.TriggerState` row.

  A node takes or renews the lease with `acquire/3` every
  `renew_every_ms/0`, valid `ttl_ms/0`, and starts runs only while it holds
  it. Every time in the lease is the database's (`now()`), so the nodes'
  clocks never have to agree.

  `acquire/3` answers how the node came to hold it:

  - `:renewed`: it held it already;
  - `:free`: nobody held it (a new trigger, or the last holder released
    it at shutdown), so runs may start at once;
  - `:expired`: another node held it and let it expire (it crashed or was
    cut off: a node that stops normally keeps renewing until its runs
    end, then releases it). That node may still have runs in flight, so
    the caller waits the trigger's `timeout_ms` before its first run.

  `release/2` gives the lease up at shutdown, once the node's runs ended,
  so the next node takes it as `:free`.

  The holder is the node's name with a token made once per boot
  (`holder/0`, `"name#token"`): instances that share a database without
  being clustered all run as `nonode@nohost`, and a name alone would let
  each of them take the lease as its own. `node_name/1` is the name a
  page shows.
  """

  require Logger

  alias Alternera.Pipelines.Triggers.Unit
  alias Alternera.Repo

  @ttl_ms 15_000
  @renew_every_ms 5_000

  @doc "This instance as a lease names its holder: its node name and its boot token."
  @spec holder() :: String.t()
  def holder do
    token =
      case :persistent_term.get({__MODULE__, :boot_token}, nil) do
        nil ->
          token = 6 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
          :persistent_term.put({__MODULE__, :boot_token}, token)
          token

        token ->
          token
      end

    "#{node()}##{token}"
  end

  @doc "The node name in a stored holder (`holder/0`), for display."
  @spec node_name(String.t() | nil) :: String.t() | nil
  def node_name(nil), do: nil
  def node_name(holder), do: holder |> String.split("#", parts: 2) |> hd()

  @doc "How long a lease is valid after it is taken or renewed."
  @spec ttl_ms() :: pos_integer()
  def ttl_ms, do: @ttl_ms

  @doc "How often the holder renews it."
  @spec renew_every_ms() :: pos_integer()
  def renew_every_ms, do: @renew_every_ms

  @doc """
  Takes or renews the lease of `unit` (`Triggers.Unit`, of `tenant_id`) for this
  instance (`holder/0`; a test names another). `{:ok, :renewed | :free |
  :expired}`, or `:held` when another holds a valid one, or `:error` when
  the database could not be asked.
  """
  @spec acquire(Unit.t(), String.t(), String.t() | atom()) ::
          {:ok, :renewed | :free | :expired} | :held | :error
  def acquire(unit, tenant_id, holder \\ holder()) do
    me = to_string(holder)
    [id, environment] = Unit.params(unit)
    tenant = Ecto.UUID.dump!(tenant_id)

    Repo.transaction(fn ->
      # An environment deleted meanwhile gets no state row back
      # (`Unit.place_held?/1`): held, so the runner there runs nothing
      # until the coordinator stops it.
      if Unit.place_held?(unit), do: take(id, environment, tenant, me), else: :held
    end)
    |> case do
      {:ok, :held} ->
        :held

      {:ok, how} ->
        {:ok, how}

      {:error, error} ->
        Logger.error(
          "[Triggers.Lease] Could not take trigger #{Unit.label(unit)}'s lease: #{inspect(error)}"
        )

        :error
    end
  rescue
    error ->
      Logger.error(
        "[Triggers.Lease] Could not take trigger #{Unit.label(unit)}'s lease: #{inspect(error)}"
      )

      :error
  end

  defp take(id, environment, tenant, me) do
    Repo.query!(
      """
      INSERT INTO pipeline_trigger_states
        (trigger_id, environment_id, tenant_id, last_runs, updated_at)
      VALUES ($1, $2, $3, '{}', now())
      ON CONFLICT (trigger_id, environment_id) DO NOTHING
      """,
      [id, environment, tenant]
    )

    %{rows: [[holder, valid?]]} =
      Repo.query!(
        """
        SELECT lease_node, lease_expires_at IS NOT NULL AND lease_expires_at > now()
        FROM pipeline_trigger_states WHERE trigger_id = $1 AND environment_id = $2
        FOR UPDATE
        """,
        [id, environment]
      )

    how =
      cond do
        holder == me -> :renewed
        holder == nil -> :free
        valid? -> :held
        true -> :expired
      end

    if how != :held do
      Repo.query!(
        """
        UPDATE pipeline_trigger_states
        SET lease_node = $3, lease_expires_at = now() + ($4 * interval '1 millisecond'),
            updated_at = now()
        WHERE trigger_id = $1 AND environment_id = $2
        """,
        [id, environment, me, @ttl_ms]
      )
    end

    how
  end

  @doc "Gives up this instance's lease of `unit`, if it holds it."
  @spec release(Unit.t(), String.t() | atom()) :: :ok
  def release(unit, holder \\ holder()) do
    Repo.query!(
      """
      UPDATE pipeline_trigger_states
      SET lease_node = NULL, lease_expires_at = NULL, updated_at = now()
      WHERE trigger_id = $1 AND environment_id = $2 AND lease_node = $3
      """,
      Unit.params(unit) ++ [to_string(holder)]
    )

    :ok
  rescue
    error ->
      Logger.error(
        "[Triggers.Lease] Could not release trigger #{Unit.label(unit)}'s lease: #{inspect(error)}"
      )

      :ok
  end
end
