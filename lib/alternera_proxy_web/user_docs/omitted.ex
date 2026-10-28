defmodule AlterneraProxyWeb.UserDocs.Omitted do
  @moduledoc """
  What the generated reference pages of the user guide leave out. Kept
  apart from `AlterneraProxyWeb.UserDocs.Coverage` because the generators
  run at compile time inside `AlterneraProxyWeb.UserDocs`, which `Coverage`
  itself depends on through `Help`; this module depends on nothing.
  """

  # Left out for the same reason as the Scenarios and Probes tabs in
  # `Coverage.undocumented/0`: unfinished, off by default
  # (:scenarios_enabled, :probes_enabled), and not to be mentioned in the
  # guide. The generators skip these; user_docs_omitted_test.exs
  # fails when an entry no longer names anything.
  @omitted_from_reference [
    {{:mcp_tool, :list_scenarios}, "Scenarios: not documented for users"},
    {{:mcp_tool, :get_scenario}, "Scenarios: not documented for users"},
    {{:mcp_tool, :create_scenario}, "Scenarios: not documented for users"},
    {{:mcp_tool, :update_scenario}, "Scenarios: not documented for users"},
    {{:mcp_tool, :delete_scenario}, "Scenarios: not documented for users"},
    {{:mcp_tool, :run_scenario}, "Scenarios: not documented for users"},
    {{:mcp_tool, :list_scenario_executions}, "Scenarios: not documented for users"},
    {{:json_api_resource, AlterneraProxy.Testing.Scenario},
     "Scenarios: not documented for users"},
    {{:json_api_resource, AlterneraProxy.Testing.ScenarioExecution},
     "Scenarios: not documented for users"},
    {{:licensing_feature, :scheduled_probes}, "Probes: not documented for users"},
    {{:licensing_feature, :scheduled_scenarios}, "Scenarios: not documented for users"},

    # The Observatory runs the proxy's own system, load and conformance
    # tests; off by default (:observatory_enabled) and blacklisted from the
    # guide like its pages in `Coverage.undocumented/0`.
    {{:mcp_tools_module, AlterneraProxy.Mcp.ObservatoryTools},
     "Observatory: not documented for users"},
    {{:json_api_domain, AlterneraProxy.Observatory}, "Observatory: not documented for users"},

    # Called by the coding agent with the assistant's own key, never by a
    # person; McpNormalizeInput hides it from every other key.
    {{:mcp_tool, :assistant_permission},
     "assistant: internal protocol tool, called by the coding agent, not by people"},
    {{:mcp_tool, :propose_form_values},
     "assistant: prepares a form for the user, called by the coding agent, not by people"}
  ]

  @doc """
  Items the generated reference pages omit, as `{shape, reason}`:
  `{:mcp_tool, name}`, `{:mcp_tools_module, module}` (every tool it
  defines), `{:json_api_resource, module}`, `{:json_api_domain, domain}`
  (every resource in it) or `{:licensing_feature, feature}`.
  """
  @spec all() :: [{tuple(), String.t()}]
  def all, do: @omitted_from_reference

  @doc "Whether a generated reference page leaves this item out."
  @spec omitted?(tuple()) :: boolean()
  def omitted?(shape),
    do: Enum.any?(@omitted_from_reference, fn {omitted, _reason} -> omitted == shape end)
end
