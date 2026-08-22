defmodule ReactiveProxy.Accounts.Errors.TenantHasDependents do
  @moduledoc """
  Returned when a tenant cannot be deleted because something the operator
  must remove by hand is still attached to it (or the tenant is still
  enabled). See `ReactiveProxy.Accounts.TenantDeletion.blockers/2` for the
  rules and `docs/TENANT_DELETION.md` for the operator runbook.

  Rendered as JSON:API `409` with `code: "tenant_has_dependents"`; the
  structured list is in `meta.blockers` (`[%{kind, count}]`) and the
  human-readable sentence in `detail`.
  """
  use Splode.Error, fields: [:blockers], class: :invalid

  @type blocker :: %{kind: atom(), count: pos_integer()}

  def message(%{blockers: blockers}) do
    {enabled, rest} = Enum.split_with(blockers, &(&1.kind == :not_disabled))

    parts =
      if(enabled == [], do: [], else: ["it is still enabled (disable it first)"]) ++
        if(rest == [],
          do: [],
          else: [Enum.map_join(rest, ", ", &describe/1) <> " remain — remove them first"]
        )

    "Tenant cannot be deleted: " <> Enum.join(parts, "; ")
  end

  @doc "One blocker as `\"3 environments\"`."
  @spec describe(blocker()) :: String.t()
  def describe(%{kind: kind, count: count}) do
    "#{count} #{noun(kind, count)}"
  end

  defp noun(:members, 1), do: "other member"
  defp noun(:members, _), do: "other members"
  defp noun(:environments, 1), do: "environment"
  defp noun(:environments, _), do: "environments"
  defp noun(:variables, 1), do: "variable"
  defp noun(:variables, _), do: "variables"
  defp noun(:tests, 1), do: "test"
  defp noun(:tests, _), do: "tests"
  defp noun(:routing_rules, 1), do: "routing rule"
  defp noun(:routing_rules, _), do: "routing rules"
  defp noun(:scenarios, 1), do: "scenario"
  defp noun(:scenarios, _), do: "scenarios"
  defp noun(:saved_searches, 1), do: "saved search"
  defp noun(:saved_searches, _), do: "saved searches"
  defp noun(:auth_profiles, 1), do: "auth profile"
  defp noun(:auth_profiles, _), do: "auth profiles"
  defp noun(:api_keys, 1), do: "API key (including keys whose default tenant is this one)"
  defp noun(:api_keys, _), do: "API keys (including keys whose default tenant is this one)"
  defp noun(:tenant_certificates, 1), do: "CA certificate"
  defp noun(:tenant_certificates, _), do: "CA certificates"
  defp noun(:server_certificates, 1), do: "server certificate"
  defp noun(:server_certificates, _), do: "server certificates"
  defp noun(:upstream_ca_certificates, 1), do: "upstream CA certificate"
  defp noun(:upstream_ca_certificates, _), do: "upstream CA certificates"
  defp noun(:upstream_client_certificates, 1), do: "upstream client certificate"
  defp noun(:upstream_client_certificates, _), do: "upstream client certificates"
  defp noun(:proxy_client_certificates, 1), do: "proxy client certificate"
  defp noun(:proxy_client_certificates, _), do: "proxy client certificates"
  defp noun(:reverse_sites, 1), do: "reverse site"
  defp noun(:reverse_sites, _), do: "reverse sites"
  defp noun(other, _), do: other |> to_string() |> String.replace("_", " ")

  defimpl AshJsonApi.ToJsonApiError do
    def to_json_api_error(error) do
      %AshJsonApi.Error{
        id: Ash.UUID.generate(),
        status_code: 409,
        code: "tenant_has_dependents",
        title: "TenantHasDependents",
        detail: Exception.message(error),
        meta: %{
          blockers: Enum.map(error.blockers, &%{kind: to_string(&1.kind), count: &1.count})
        }
      }
    end
  end
end
