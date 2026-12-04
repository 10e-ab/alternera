defmodule Alternera.Resource.Verifiers.Policies do
  @moduledoc """
  Rule 3: the policy prefix `use Alternera.Resource` writes comes first,
  so no policy of the developer's can let an actor past tenant scoping, the
  availability or the tenant role.
  """

  alias Alternera.Resource.Checks
  alias Alternera.Resource.Verifiers

  @doc false
  def check(dsl, _identity) do
    authorizers = Ash.Resource.Info.authorizers(dsl)

    policies =
      if Ash.Policy.Authorizer in authorizers, do: Ash.Policy.Info.policies(dsl), else: []

    if Ash.Policy.Authorizer in authorizers and prefix?(policies) do
      :ok
    else
      {:error,
       Verifiers.message(
         "3 (policies)",
         "the resource's policies must start with the bypass on " <>
           "#{inspect(Checks.System)}, then the availability and tenant-role policies " <>
           "#{inspect(Checks.Available)} and #{inspect(Checks.TenantRole)}; " <>
           "use Alternera.Resource writes them, and policies of your own go after them"
       )}
    end
  end

  defp prefix?([bypass, gated, destroy | _]) do
    bypass.bypass? == true and checks(bypass) == [{:authorize_if, Ash.Policy.Check.Static}] and
      condition_checks(bypass) == [Checks.System] and
      checks(gated) == [{:forbid_unless, Checks.Available}, {:authorize_if, Checks.TenantRole}] and
      checks(destroy) == [{:authorize_if, Checks.TenantRole}] and
      gated.bypass? != true and destroy.bypass? != true
  end

  defp prefix?(_policies), do: false

  defp checks(policy), do: Enum.map(policy.policies, &{&1.type, &1.check_module})

  defp condition_checks(policy), do: Enum.map(List.wrap(policy.condition), &elem(&1, 0))
end
