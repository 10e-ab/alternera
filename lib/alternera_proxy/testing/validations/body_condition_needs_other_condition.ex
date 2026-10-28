defmodule AlterneraProxy.Testing.Validations.BodyConditionNeedsOtherCondition do
  @moduledoc """
  A mock or spy `Test` (not a probe) whose ENABLED conditions include a body
  condition (`request_body`, `request_body_json`, `request_body_xml`) must
  also carry at least one ENABLED condition of a non-body type (method,
  host, path, header, or query) — or an exact `host_pattern`
  (`api.example.com`, not `*.example.com` or a pattern), which narrows the
  buffering to one host just as a host condition does.

  The proxy buffers a request body only for a request that could match a
  test with a body condition (`AlterneraProxy.Testing.BodyMatch`). A test
  with nothing but a body condition could match any request, so every
  request with a body in the tenant would be buffered. Paired with a method
  or path condition, only the requests that satisfy that part are.

  Runs on every create, and on update ONLY when `:conditions` or
  `:host_pattern` is being changed, or `:enabled` is being changed to `true` — so renaming or
  disabling a stored body-only test (one planted before this validation
  existed, or grandfathered by the accompanying data migration) still
  works. Mirrors the "validate only what this changeset touches" pattern in
  `AlterneraProxy.Pipelines.Changes.ValidateConditions` (see
  `test/alternera_proxy/pipelines/legacy_conditions_update_test.exs`).
  """

  use Ash.Resource.Validation

  alias AlterneraProxy.HostPattern
  alias AlterneraProxy.Testing.ConditionEvaluator

  @impl true
  def validate(changeset, _opts, _context) do
    if applies?(changeset) do
      conditions = Ash.Changeset.get_attribute(changeset, :conditions)
      enabled = ConditionEvaluator.enabled_conditions(conditions)

      has_body? = Enum.any?(enabled, &body_condition?/1)

      has_other? =
        Enum.any?(enabled, &(not body_condition?(&1))) or
          exact_host_pattern?(Ash.Changeset.get_attribute(changeset, :host_pattern))

      if has_body? and not has_other? do
        {:error,
         field: :conditions,
         message:
           "a body condition needs at least one other condition (method, host, path, header or query) or an exact host, so the proxy only buffers request bodies for requests that can match"}
      else
        :ok
      end
    else
      :ok
    end
  end

  defp applies?(changeset) do
    changeset.action_type in [:create, :update] and
      Ash.Changeset.get_attribute(changeset, :type) in [:mock, :spy] and
      relevant_change?(changeset)
  end

  defp relevant_change?(%{action_type: :create}), do: true

  defp relevant_change?(changeset) do
    Ash.Changeset.changing_attribute?(changeset, :conditions) or
      Ash.Changeset.changing_attribute?(changeset, :host_pattern) or
      (Ash.Changeset.changing_attribute?(changeset, :enabled) and
         Ash.Changeset.get_attribute(changeset, :enabled) == true)
  end

  defp exact_host_pattern?(pattern) when is_binary(pattern) do
    case HostPattern.parse(pattern) do
      {:ok, parsed} -> HostPattern.tier(parsed) == :exact
      {:error, _reason} -> false
    end
  end

  defp exact_host_pattern?(_pattern), do: false

  defp body_condition?(%{} = condition) do
    condition
    |> then(&(Map.get(&1, "type") || Map.get(&1, :type)))
    |> to_body_type_string()
    |> then(&(&1 in ConditionEvaluator.body_condition_types()))
  end

  defp body_condition?(_), do: false

  defp to_body_type_string(v) when is_binary(v), do: v
  defp to_body_type_string(v) when is_atom(v) and not is_nil(v), do: Atom.to_string(v)
  defp to_body_type_string(_), do: ""
end
