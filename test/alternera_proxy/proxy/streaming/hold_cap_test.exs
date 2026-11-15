defmodule AlterneraProxy.Proxy.Streaming.HoldCapTest do
  @moduledoc """
  `BodyRewrite.hold_cap/3`: how much of one side's body a codec holds for
  the matched pipelines, and what it does with a larger one. The tenant's
  cap applies unless a pipeline that takes that side's body phase sets a
  larger `body_max_bytes`; the largest such limit wins, and a body over a
  pipeline's limit is refused unless every limit-setting pipeline says
  bypass. Over the tenant's own cap a body always goes through. No hold is
  larger than the instance's ceiling (`HeldDiskBudget.body_max_bytes/0`),
  which always refuses.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Proxy.HeldBytesBudget
  alias AlterneraProxy.Proxy.HeldDiskBudget
  alias AlterneraProxy.Proxy.Streaming.BodyRewrite

  @tenant_cap 1_048_576

  @append [%{"action" => "append", "value" => "!"}]

  # A pipeline with a request-body Transform step, prepared as the engine
  # hands it over, carrying the stored limit fields.
  defp body_pipeline(name, fields \\ %{}) do
    %{id: Ecto.UUID.generate(), name: name}
    |> Map.merge(
      Runner.prepare(%{
        on_receive: [%{"plugin" => "transform", "settings" => %{"actions" => @append}}]
      })
    )
    |> Map.merge(fields)
  end

  # A pipeline whose only step rewrites the request head: it takes no body
  # phase, so its limit cannot raise the hold.
  defp head_pipeline(name, fields) do
    %{id: Ecto.UUID.generate(), name: name}
    |> Map.merge(
      Runner.prepare(%{
        on_receive: [
          %{
            "plugin" => "rewrite",
            "settings" => %{"rewrites" => [%{"type" => "headers", "add" => %{"x-a" => "1"}}]}
          }
        ]
      })
    )
    |> Map.merge(fields)
  end

  test "no pipelines: the tenant's cap, bypass" do
    assert BodyRewrite.hold_cap([], :request, @tenant_cap) ==
             %{cap: @tenant_cap, over_limit: :bypass, source: :tenant}
  end

  test "a pipeline without a limit keeps the tenant's cap" do
    assert %{cap: @tenant_cap, over_limit: :bypass, source: :tenant} =
             BodyRewrite.hold_cap([body_pipeline("plain")], :request, @tenant_cap)
  end

  test "a pipeline's limit raises the hold and refuses by default" do
    pipeline = body_pipeline("large", %{body_max_bytes: 8_388_608, over_limit: "refuse"})

    assert BodyRewrite.hold_cap([pipeline], :request, @tenant_cap) ==
             %{cap: 8_388_608, over_limit: :refuse, source: {:pipeline, "large"}}
  end

  test "a missing over_limit is refuse" do
    pipeline = body_pipeline("large", %{body_max_bytes: 8_388_608})
    assert %{over_limit: :refuse} = BodyRewrite.hold_cap([pipeline], :request, @tenant_cap)
  end

  test "bypass is kept" do
    pipeline = body_pipeline("large", %{body_max_bytes: 8_388_608, over_limit: "bypass"})
    assert %{over_limit: :bypass} = BodyRewrite.hold_cap([pipeline], :request, @tenant_cap)
  end

  test "the largest limit among the matched pipelines wins" do
    small = body_pipeline("small", %{body_max_bytes: 4_194_304, over_limit: "bypass"})
    big = body_pipeline("big", %{body_max_bytes: 8_388_608, over_limit: "bypass"})

    assert %{cap: 8_388_608, source: {:pipeline, "big"}} =
             BodyRewrite.hold_cap([small, big], :request, @tenant_cap)
  end

  test "any limit-setting pipeline that refuses makes the hold refuse" do
    small = body_pipeline("small", %{body_max_bytes: 4_194_304, over_limit: "refuse"})
    big = body_pipeline("big", %{body_max_bytes: 8_388_608, over_limit: "bypass"})

    assert %{cap: 8_388_608, over_limit: :refuse} =
             BodyRewrite.hold_cap([small, big], :request, @tenant_cap)
  end

  test "a limit below the tenant's cap gives the tenant's cap, which never refuses" do
    pipeline = body_pipeline("tight", %{body_max_bytes: 1_024, over_limit: "refuse"})

    assert BodyRewrite.hold_cap([pipeline], :request, @tenant_cap) ==
             %{cap: @tenant_cap, over_limit: :bypass, source: :tenant}
  end

  test "a pipeline that takes no body phase on the side is ignored" do
    head = head_pipeline("head", %{body_max_bytes: 8_388_608, over_limit: "refuse"})

    assert %{cap: @tenant_cap, source: :tenant} =
             BodyRewrite.hold_cap([head], :request, @tenant_cap)
  end

  test "the other side's body phase does not count" do
    pipeline = body_pipeline("request only", %{body_max_bytes: 8_388_608})

    assert %{cap: @tenant_cap, source: :tenant} =
             BodyRewrite.hold_cap([pipeline], :response, @tenant_cap)
  end

  test "string keys from a compiled payload are read too" do
    pipeline =
      "compiled"
      |> body_pipeline()
      |> Map.merge(%{"body_max_bytes" => 8_388_608, "over_limit" => "bypass"})

    assert %{cap: 8_388_608, over_limit: :bypass} =
             BodyRewrite.hold_cap([pipeline], :request, @tenant_cap)
  end

  test "a limit of 0 holds up to the ceiling, refuses past it, and wins over every other" do
    ceiling = HeldDiskBudget.body_max_bytes()

    hold =
      BodyRewrite.hold_cap(
        [
          body_pipeline("unlimited", %{body_max_bytes: 0}),
          body_pipeline("large", %{body_max_bytes: 4 * @tenant_cap, over_limit: "bypass"})
        ],
        :request,
        @tenant_cap
      )

    assert hold == %{
             cap: ceiling,
             over_limit: :refuse,
             source: {:pipeline, "unlimited"},
             ceiling?: true
           }

    # A hold at the ceiling spools: it claims its threshold from the budget.
    assert {:ok, claim} = BodyRewrite.claim_hold(Map.put(hold, :spool, threshold: 65_536), nil)
    HeldBytesBudget.release(claim)
  end

  test "a limit past the ceiling holds up to it and refuses, even when it bypasses" do
    ceiling = HeldDiskBudget.body_max_bytes()

    hold =
      BodyRewrite.hold_cap(
        [body_pipeline("huge", %{body_max_bytes: 2 * ceiling, over_limit: "bypass"})],
        :request,
        @tenant_cap
      )

    assert %{cap: ^ceiling, over_limit: :refuse, ceiling?: true} = hold
  end

  test "a limit just under the ceiling is the pipeline's own" do
    ceiling = HeldDiskBudget.body_max_bytes()

    hold =
      BodyRewrite.hold_cap(
        [body_pipeline("near", %{body_max_bytes: ceiling - 1})],
        :request,
        @tenant_cap
      )

    assert hold == %{cap: ceiling - 1, over_limit: :refuse, source: {:pipeline, "near"}}
  end

  test "non-list input is the tenant's cap" do
    assert %{cap: @tenant_cap, source: :tenant} = BodyRewrite.hold_cap(nil, :request, @tenant_cap)
  end
end
