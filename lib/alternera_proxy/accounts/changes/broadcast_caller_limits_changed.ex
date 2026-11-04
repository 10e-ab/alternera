defmodule AlterneraProxy.Accounts.Changes.BroadcastCallerLimitsChanged do
  @moduledoc """
  Tells every node that a tenant's usage plans or their assignments changed,
  once the write has committed: `{:caller_limits_changed, tenant_id}` on
  `"caller_limits:changes"`, which `Proxy.CallerLimits.Plans` answers by
  dropping the tenant's cached plans. `after_transaction`, so no node reloads
  the rows from before the commit.

  With `attributes:`, only a write that changes one of them (or a destroy)
  broadcasts; without, every write does.

  A broadcast failure is logged and never fails the write: the plan cache
  reloads a tenant on its own within its time to live.
  """
  use Ash.Resource.Change

  require Logger

  @topic "caller_limits:changes"

  @doc "The topic the broadcast goes on."
  @spec topic() :: String.t()
  def topic, do: @topic

  @impl true
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}

  @impl true
  def change(changeset, opts, _context) do
    if relevant?(changeset, Keyword.get(opts, :attributes)) do
      Ash.Changeset.after_transaction(changeset, fn
        _changeset, {:ok, record} = result ->
          broadcast(record.tenant_id)
          result

        _changeset, :ok = result ->
          broadcast(changeset.data.tenant_id)
          result

        _changeset, result ->
          result
      end)
    else
      changeset
    end
  end

  defp relevant?(_changeset, nil), do: true
  defp relevant?(%{action_type: :destroy}, _attributes), do: true

  defp relevant?(changeset, attributes),
    do: Enum.any?(attributes, &Ash.Changeset.changing_attribute?(changeset, &1))

  @doc "Broadcasts the change for `tenant_id`."
  @spec broadcast(String.t() | nil) :: :ok
  def broadcast(nil), do: :ok

  def broadcast(tenant_id) do
    case Phoenix.PubSub.broadcast(
           AlterneraProxy.PubSub,
           @topic,
           {:caller_limits_changed, tenant_id}
         ) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error(
          "[CallerLimits] could not broadcast a plan change for tenant #{tenant_id}: " <>
            inspect(reason)
        )

        :ok
    end
  end
end
