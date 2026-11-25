defmodule AlterneraProxy.Proxy.Streaming.BodyRewrite.UnheldTest do
  @moduledoc """
  Every reason the proxy gives for not holding a body
  (`BodyRewrite.Unheld`'s constructors) keeps its classification when it
  travels as its recorded string (`Unheld.from_reason/1`): a reworded
  reason would otherwise fall through to `:other` and be refused as
  `body_unavailable`, even one for a message without a body.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.HeldBytesBudget
  alias AlterneraProxy.Proxy.Streaming.BodyRewrite
  alias AlterneraProxy.Proxy.Streaming.BodyRewrite.Unheld

  @produced [
    Unheld.no_body(:request),
    Unheld.no_body(:response),
    Unheld.transformations_off(),
    Unheld.over_hold(%{cap: 8, source: :tenant}, :request),
    Unheld.over_hold(%{cap: 8, source: {:pipeline, "p"}}, :response),
    Unheld.over_hold(8, :response),
    Unheld.matching_cap(:request),
    Unheld.coding("compress"),
    Unheld.undecodable(:incomplete_stream),
    Unheld.event_stream("text/event-stream; charset=utf-8"),
    Unheld.partial(),
    Unheld.budget(),
    Unheld.disk_budget(),
    Unheld.spool_failed(),
    Unheld.over_hold(%{cap: 8, source: {:pipeline, "p"}, ceiling?: true}, :request)
  ]

  test "each produced reason classifies back to its kind and cause" do
    for unheld <- @produced do
      back = Unheld.from_reason(unheld.reason)
      assert {back.kind, back.cause} == {unheld.kind, unheld.cause}, unheld.reason
    end
  end

  test "the decode reasons BodyRewrite produces itself classify as theirs" do
    assert %Unheld{kind: :unavailable, cause: :coding} =
             Unheld.from_reason(~s(content-encoding "compress" cannot be decoded))

    assert BodyRewrite.undecodable_coding("compress").cause == :coding
    assert BodyRewrite.undecodable_coding("gzip") == nil
    assert BodyRewrite.budget_reason() == Unheld.budget().reason
    assert BodyRewrite.over_body_reason(%{source: :tenant}) == "body over the cap"
    assert Unheld.from_reason(BodyRewrite.over_body_reason(%{source: :tenant})).kind == :size
  end

  test "only an absent body is never refused; sizes ask for 413 on the request side" do
    assert Unheld.error_type(Unheld.no_body(:request)) == nil
    assert Unheld.error_type(Unheld.partial()) == "body_unavailable"
    assert Unheld.error_type(Unheld.over_hold(8, :request)) == "body_too_large"
    assert Unheld.status(Unheld.over_hold(8, :request), :request) == 413
    assert Unheld.status(Unheld.over_hold(8, :response), :response) == 502
    assert Unheld.status(Unheld.transformations_off(), :request) == 502
  end

  test "a request refused because a budget is full asks for 503 with Retry-After" do
    for unheld <- [Unheld.budget(), Unheld.disk_budget()] do
      assert Unheld.status(unheld, :request) == 503
      assert Unheld.status(unheld, :response) == 502
      assert Unheld.retry_after_ms(unheld, :response) == nil
    end

    # The held-bytes budget's line waits 10 seconds by default: a client
    # told to come back sooner queues again behind the same load.
    assert Unheld.retry_after_ms(Unheld.budget(), :request) ==
             max(HeldBytesBudget.claim_wait_ms(), 2_000)

    assert Unheld.retry_after_ms(Unheld.disk_budget(), :request) == 2_000

    assert Unheld.retry_after_ms(Unheld.spool_failed(), :request) == nil
    assert Unheld.spool(:disk_budget) == Unheld.disk_budget()
    assert Unheld.spool(:spool_failed) == Unheld.spool_failed()
  end

  test "a body over the ceiling is a size, whoever's hold it is" do
    unheld = Unheld.over_hold(%{cap: 8, source: {:pipeline, "p"}, ceiling?: true}, :request)
    assert %Unheld{kind: :size, cause: :ceiling} = unheld
    assert Unheld.status(unheld, :request) == 413
  end

  test "both wordings of a message without a body are absent, on either side" do
    for reason <- ~w(request response),
        wording <- ["#{reason} has no body", "the #{reason} has no body"] do
      assert %Unheld{kind: :absent} = Unheld.from_reason(wording), wording
    end
  end

  test "an unknown wording is a body not held, never an absent one" do
    assert %Unheld{kind: :unavailable, cause: :other} = Unheld.from_reason("something else")
  end
end
