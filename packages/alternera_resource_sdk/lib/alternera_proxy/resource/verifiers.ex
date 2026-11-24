defmodule AlterneraProxy.Resource.Verifiers do
  @moduledoc """
  The contract a resource of a resource package must keep, one module per
  rule (`data-model.md` § Validation rules):

  1. `Multitenancy`: attribute multitenancy on `tenant_id`, not global.
  2. `DataLayer`: AshPostgres on `AlterneraProxy.Resource.Repo`, in the
     package's schema `resources_<package id>`.
  3. `Policies`: the policy prefix comes first.
  4. `LookupKey`: a lookup key is unique per tenant through an identity on it alone.
  5. `Expose`: every exposed route and action exists, with the right type.
  6. `ListFields`: the list fields are public attributes.
  7. `PaperTrail`: the paper trail is on, in snapshot mode, with versions on destroy.
  8. `Cache`: `cache` is `false`, `true` or `[ttl_ms: n]` with n > 0.
  9. `TenantReferences`: every `belongs_to` is matched on `tenant_id`.
  10. `UI`: the `ui` section names public attributes, unique ids and Ash
      actions that fit what each action acts on.

  `AlterneraProxy.Resource.Transformers.Verify` runs them at compile time;
  `problems/1` runs them on a compiled resource, for the contract test kit.
  """

  alias AlterneraProxy.Resource.Verifiers
  alias Spark.Dsl.Transformer

  @rules [
    Verifiers.Multitenancy,
    Verifiers.DataLayer,
    Verifiers.Policies,
    Verifiers.LookupKey,
    Verifiers.Expose,
    Verifiers.ListFields,
    Verifiers.PaperTrail,
    Verifiers.Cache,
    Verifiers.TenantReferences,
    Verifiers.UI
  ]

  @doc "The rule modules, in order."
  @spec rules() :: [module()]
  def rules, do: @rules

  @doc """
  The rules a resource breaks, as `{rule, message}`, for a compiled module or
  a DSL state during compilation. Empty when it keeps the contract.
  """
  @spec problems(module() | map()) :: [{module(), String.t()}]
  def problems(dsl_or_module) do
    identity = identity(dsl_or_module)

    for rule <- @rules,
        {:error, message} <- [rule.check(dsl_or_module, identity)],
        do: {rule, message}
  end

  @doc """
  What `use AlterneraProxy.Resource` recorded about the resource
  (`%{package_id, resource_id, table, schema}`), or `nil` for a resource that
  adds the extension without it.
  """
  @spec identity(module() | map()) :: map() | nil
  def identity(module) when is_atom(module) do
    if function_exported?(module, :__alternera_resource__, 0),
      do: module.__alternera_resource__()
  end

  def identity(dsl) when is_map(dsl) do
    module = Transformer.get_persisted(dsl, :module)

    cond do
      module && Module.open?(module) -> Module.get_attribute(module, :alternera_resource_identity)
      module -> identity(module)
      true -> nil
    end
  end

  @doc false
  # The message a rule's failure carries: the resource, the rule, the fix.
  def message(rule, text), do: "resource contract rule #{rule}: #{text}"
end
