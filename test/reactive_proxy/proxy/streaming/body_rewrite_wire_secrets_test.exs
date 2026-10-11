defmodule ReactiveProxy.Proxy.Streaming.BodyRewriteWireSecretsTest do
  @moduledoc """
  A request body the steps put a secret reference in: the entity that goes
  to the upstream carries the value, the decoded body the result reports
  (what the recording and the step outcomes show) keeps the reference. A
  response body goes to the client as the steps left it. A body no step
  holds is resolved by `resolve_secrets/4` (a Request step's call).
  """
  use ReactiveProxy.DataCase, async: true

  import ReactiveProxy.TenantVarFixtures
  import ReactiveProxy.TestHelpers, only: [create_tenant: 0]

  alias ReactiveProxy.Pipelines.Runner
  alias ReactiveProxy.Proxy.Streaming.BodyRewrite

  @cap 10_000

  setup do
    tenant = create_tenant()
    create_variable(tenant.id, "TOKEN", "s3cr3t-value", secret: true)
    %{tenant: tenant}
  end

  defp pipelines(direction) do
    settings = %{
      "direction" => direction,
      "actions" => [%{"action" => "json_set", "field" => "token", "value" => "{{secret.TOKEN}}"}]
    }

    section = if direction == "response", do: :on_send, else: :on_receive

    [
      Map.merge(
        %{id: Ecto.UUID.generate()},
        Runner.prepare(%{section => [%{"plugin" => "transform", "settings" => settings}]})
      )
    ]
  end

  defp exchange(tenant),
    do:
      Runner.exchange(%{
        method: "POST",
        url: "http://api.example.com/x",
        path: "/x",
        headers: %{},
        tenant_id: tenant.id
      })

  test "the entity sent carries the value; the decoded body keeps the reference", %{
    tenant: tenant
  } do
    assert {:ok, sent, decoded, [[%{outcome: :applied}]], _type, _exchange} =
             BodyRewrite.rewrite(
               ~s({"id":1}),
               nil,
               @cap,
               pipelines("request"),
               :request,
               "application/json",
               exchange(tenant)
             )

    assert Jason.decode!(sent) == %{"id" => 1, "token" => "s3cr3t-value"}
    assert Jason.decode!(decoded) == %{"id" => 1, "token" => "{{secret.TOKEN}}"}
  end

  test "a coded body is resolved before it is encoded again", %{tenant: tenant} do
    assert {:ok, sent, decoded, _outcomes, _type, _exchange} =
             BodyRewrite.rewrite(
               :zlib.gzip(~s({"id":1})),
               "gzip",
               @cap,
               pipelines("request"),
               :request,
               "application/json",
               exchange(tenant)
             )

    assert sent |> :zlib.gunzip() |> Jason.decode!() == %{"id" => 1, "token" => "s3cr3t-value"}
    assert Jason.decode!(decoded)["token"] == "{{secret.TOKEN}}"
  end

  test "a response body keeps the reference toward the client", %{tenant: tenant} do
    assert {:ok, sent, _decoded, _outcomes, _type, _exchange} =
             BodyRewrite.rewrite(
               ~s({"id":1}),
               nil,
               @cap,
               pipelines("response"),
               :response,
               "application/json",
               exchange(tenant)
             )

    assert Jason.decode!(sent)["token"] == "{{secret.TOKEN}}"
  end

  describe "resolve_secrets/4" do
    test "a body without a reference is unchanged", %{tenant: tenant} do
      assert BodyRewrite.resolve_secrets("plain", nil, @cap, tenant.id) == :unchanged
    end

    test "a reference the tenant does not own is unchanged", %{tenant: tenant} do
      assert BodyRewrite.resolve_secrets("{{secret.NOPE}}", nil, @cap, tenant.id) == :unchanged
    end

    test "a reference is resolved, in the body's coding", %{tenant: tenant} do
      assert BodyRewrite.resolve_secrets("t={{secret.TOKEN}}", nil, @cap, tenant.id) ==
               {:ok, "t=s3cr3t-value"}

      assert {:ok, gzipped} =
               BodyRewrite.resolve_secrets(
                 :zlib.gzip("t={{secret.TOKEN}}"),
                 "gzip",
                 @cap,
                 tenant.id
               )

      assert :zlib.gunzip(gzipped) == "t=s3cr3t-value"
    end

    test "a coding it cannot decode is skipped", %{tenant: tenant} do
      assert {:skip, _reason} = BodyRewrite.resolve_secrets("x", "lzma", @cap, tenant.id)
    end
  end
end
