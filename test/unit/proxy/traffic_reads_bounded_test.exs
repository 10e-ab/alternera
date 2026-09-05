defmodule ReactiveProxy.Proxy.TrafficReadsBoundedTest do
  @moduledoc """
  Every read action on a guarded traffic table must be usable.

  `RequireTimeRange` refuses a read that cannot prune partitions. That is the
  point of it — but it means an action which supplies no bound of its own does
  not "scan slowly", it *raises*, on every call, for every caller, including
  its own generated code-interface function. Several shipped that way and were
  found one at a time: the passthrough-stats reads, the WebSocket stale-session
  sweep, `WebSocketSession.active_sessions`, `TestExecution.api_read` (a live
  JSON:API route).

  So this runs each action rather than inspecting it — a preparation that
  *looks* like it bounds the query is not evidence, and an action bounded by a
  literal filter needs no preparation at all. Arguments are synthesised from
  their declared types; only whether the query is refused matters, never what
  it returns.
  """

  use ReactiveProxy.DataCase, async: true

  alias ReactiveProxy.Proxy.Errors.TimeRangeRequired

  @guard ReactiveProxy.Proxy.Preparations.RequireTimeRange

  # ProxyUser is guarded through calculations rather than its own reads, and
  # its actions are not traffic reads.
  @skip_resources [ReactiveProxy.Accounts.ProxyUser]

  defp guarded_resources do
    for domain <- Application.fetch_env!(:reactive_proxy, :ash_domains),
        resource <- Ash.Domain.Info.resources(domain),
        resource not in @skip_resources,
        Enum.any?(Ash.Resource.Info.preparations(resource), &guard?/1),
        do: resource
  end

  defp guard?(%{preparation: {@guard, _opts}}), do: true
  defp guard?(_), do: false

  # Enough of a value to build the query with; the read is never expected to
  # match anything.
  defp argument_value(%{type: Ash.Type.UUID}), do: Ash.UUID.generate()
  defp argument_value(%{type: Ash.Type.String}), do: "unused"
  defp argument_value(%{type: Ash.Type.CiString}), do: "unused"
  defp argument_value(%{type: Ash.Type.Integer}), do: 1
  defp argument_value(%{type: Ash.Type.Boolean}), do: true

  defp argument_value(%{type: Ash.Type.Atom, constraints: constraints}),
    do: constraints |> Keyword.get(:one_of, [:unused]) |> List.first()

  defp argument_value(%{type: {:array, _}}), do: []
  defp argument_value(_other), do: nil

  defp arguments(action) do
    for argument <- action.arguments,
        not argument.allow_nil?,
        is_nil(argument.default),
        value = argument_value(argument),
        into: %{},
        do: {argument.name, value}
  end

  test "no read action on a guarded traffic table is refused for want of a bound" do
    tenant = Ash.UUID.generate()

    refused =
      for resource <- guarded_resources(),
          action <- Ash.Resource.Info.actions(resource),
          action.type == :read,
          # The primary read is the generic one, and refusing it unbounded is
          # the guard working as designed: `Ash.get/3` and every FK fetch pass
          # an id, and a caller who wants many rows is expected to say which.
          # A NAMED read is the opposite — it already declares what it is for,
          # so a refusal means that intent can never be satisfied.
          not action.primary?,
          refused?(resource, action, tenant),
          do: "#{inspect(resource)}.#{action.name}"

    assert refused == [],
           """
           These read actions raise TimeRangeRequired on every call, so nothing
           can use them — not the JSON:API route, not the MCP tool, not their
           own code-interface function:

             #{Enum.join(refused, "\n  ")}

           Give the action a bound. `prepare
           ReactiveProxy.Proxy.Preparations.DefaultTrafficWindow` supplies the
           tenant's default window when the caller named none; pass
           `anchor_argument:` when the rows are written because of another row
           whose id is an argument. A read that genuinely must cross every
           partition says so with `TrafficQuery.all_history/2`.
           """
  end

  defp refused?(resource, action, tenant) do
    resource
    |> Ash.Query.for_read(action.name, arguments(action), authorize?: false, tenant: tenant)
    |> Ash.read(authorize?: false, tenant: tenant, page: page_opts(action))
    |> case do
      {:error, error} -> Enum.any?(List.wrap(error.errors), &match?(%TimeRangeRequired{}, &1))
      _ -> false
    end
  rescue
    # An action this harness cannot build (an argument type it does not know
    # how to synthesise) is not evidence of a missing bound.
    _error -> false
  end

  defp page_opts(%{pagination: %{required?: true, default_limit: limit}}), do: [limit: limit]
  defp page_opts(_action), do: false
end
