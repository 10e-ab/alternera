defmodule AlterneraProxy.Policies.LoosensUsagePlan do
  @moduledoc """
  True when an update to a `UsagePlan` lets callers send more than before:
  a rate removed, a faster rate (more requests per second), a bigger burst,
  a quota removed, a bigger quota for the same period, or a quota moved from
  a month to a day. Adding a limit, tightening one and renaming never are.

  `UsagePlan` asks the `client_auth` licence only for an update this check
  matches, so a lapsed installation can still tighten its plans.
  """
  use Ash.Policy.SimpleCheck

  @impl Ash.Policy.Check
  def describe(_opts), do: "loosens the usage plan"

  @impl Ash.Policy.SimpleCheck
  def match?(_actor, %{changeset: %Ash.Changeset{action_type: :update} = changeset}, _opts) do
    old = changeset.data
    new = &Ash.Changeset.get_attribute(changeset, &1)

    loosens_rate?(
      {old.rate_requests, old.rate_per_seconds, old.rate_burst},
      {new.(:rate_requests), new.(:rate_per_seconds), new.(:rate_burst)}
    ) or
      loosens_quota?(
        {old.quota_requests, old.quota_period},
        {new.(:quota_requests), new.(:quota_period)}
      )
  end

  def match?(_actor, _context, _opts), do: false

  @doc false
  def loosens_rate?({nil, _, _}, _new), do: false
  def loosens_rate?(_old, {nil, _, _}), do: true

  def loosens_rate?({old_n, old_s, old_b}, {new_n, new_s, new_b}) do
    new_n * old_s > old_n * new_s or (new_b || new_n) > (old_b || old_n)
  end

  @doc false
  def loosens_quota?({nil, _}, _new), do: false
  def loosens_quota?(_old, {nil, _}), do: true
  def loosens_quota?({old_n, period}, {new_n, period}), do: new_n > old_n
  def loosens_quota?({_old_n, :month}, {_new_n, :day}), do: true
  def loosens_quota?({old_n, :day}, {new_n, :month}), do: new_n > old_n
end
