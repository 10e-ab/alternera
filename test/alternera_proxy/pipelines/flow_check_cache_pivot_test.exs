defmodule AlterneraProxy.Pipelines.FlowCheckCachePivotTest do
  @moduledoc """
  Where the response cache may stand (spec 062 S3, R7, A2): a cache whose
  only step is Upstream, alone in Implementation or alone in a Try there.
  Continue inside a cache is refused, and so is a cache around a Try.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.FlowCheck
  alias AlterneraProxy.Pipelines.Runner

  defp upstream, do: %{"id" => "up", "type" => "upstream"}
  defp continue, do: %{"id" => "next", "type" => "continue"}

  defp cache(steps, settings \\ %{}),
    do: %{
      "type" => "around",
      "plugin" => "response_cache",
      "settings" => settings,
      "id" => "rc",
      "steps" => steps
    }

  defp try_node(steps),
    do: %{
      "type" => "try",
      "id" => "t",
      "steps" => steps,
      "catches" => [%{"steps" => [], "then" => "continue"}]
    }

  defp check(implementation, opts \\ []),
    do: FlowCheck.check(%{"implementation" => implementation}, %{}, opts)

  defp messages({:error, errors}), do: Enum.map(errors, &elem(&1, 1))
  defp messages(_ok), do: []

  test "cache { upstream } alone in Implementation is the pivot" do
    assert {:ok, %{"implementation" => [%{"type" => "around", "plugin" => "response_cache"}]}} =
             check([cache([upstream()])])

    assert Flow.pivot_kind([cache([upstream()])]) == :upstream

    prepared = Runner.prepare(%{"implementation" => [cache([upstream()], %{"ttl" => 60})]})
    assert %{kind: :upstream, id: "up", cache: %{id: "rc", ttl: 60}} = prepared.flow.pivot
    assert prepared.flow.request == []
  end

  test "try { cache { upstream } } is allowed" do
    assert {:ok, _} = check([try_node([cache([upstream()])])])

    prepared = Runner.prepare(%{"implementation" => [try_node([cache([upstream()])])]})
    assert %{kind: :upstream, try_id: "t", cache: %{id: "rc"}} = prepared.flow.pivot
  end

  test "cache { try { upstream } } is refused" do
    assert [_ | _] = messages(check([cache([try_node([upstream()])])]))
  end

  test "cache { continue } is refused with the A2 message" do
    assert [message] = messages(check([cache([continue()])]))
    assert message =~ "caching around Continue is not supported yet"
  end

  test "a cache beside the pivot's place, or with more steps, is refused" do
    rewrite = %{"id" => "rw", "plugin" => "rewrite", "settings" => %{"rewrites" => []}}
    assert [_ | _] = messages(check([cache([upstream(), rewrite])]))
  end

  test "the response rules are checked" do
    good = %{
      "statuses" => [200, 404],
      "cache_authorized" => true,
      "allow_set_cookie" => false,
      "status_header" => true
    }

    assert {:ok, %{"implementation" => [%{"settings" => %{"response" => ^good}}]}} =
             check([cache([upstream()], %{"response" => good})])

    for bad <- [
          %{"statuses" => []},
          %{"statuses" => [99]},
          %{"status_header" => "yes"},
          %{"color" => 1},
          "x"
        ] do
      assert [message] = messages(check([cache([upstream()], %{"response" => bad})])),
             "#{inspect(bad)} was accepted"

      assert message =~ "response"
    end
  end

  test "skip_lookup_when reads the request; store_when may read the response" do
    on_status = [%{"type" => "response_status", "operator" => "equals", "value" => "200"}]

    assert {:ok, _} = check([cache([upstream()], %{"store_when" => on_status})])
    assert [_ | _] = messages(check([cache([upstream()], %{"skip_lookup_when" => on_status})]))
  end

  test "an Upstream on a site without one is still refused inside the cache" do
    assert [message] = messages(check([cache([upstream()])], upstream?: false))
    assert message =~ "no upstream"
  end
end
