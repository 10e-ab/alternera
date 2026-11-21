defmodule AlterneraProxy.Proxy.Streaming.BodyRewriteWireSecretsTest do
  @moduledoc """
  A request body the steps put a secret reference in: the entity that goes
  to the upstream carries the value, the decoded body the result reports
  keeps the reference, stamped with the exchange's token (the recorder takes
  the token off). A reference the client wrote itself is sent as written. A
  reference that cannot be resolved fails the exchange closed, and the cap
  applies to the body as it would be sent. A response body goes to the
  client with the reference as the setting writes it, without the token. A body no step holds is resolved by
  `resolve_secrets/5` (a Request step's call).
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TenantVarFixtures
  import AlterneraProxy.TestHelpers, only: [create_tenant: 0]

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.WireSecrets
  alias AlterneraProxy.Proxy.BodySpool
  alias AlterneraProxy.Proxy.Streaming.BodyRewrite
  alias AlterneraProxy.Repo
  alias AlterneraProxy.Testing.VariableSubstitutor

  @cap 10_000

  setup do
    tenant = create_tenant()
    create_variable(tenant.id, "TOKEN", "s3cr3t-value", secret: true)
    %{tenant: tenant, token: WireSecrets.new_token()}
  end

  defp pipelines(direction, value \\ "{{secret.TOKEN}}") do
    settings = %{
      "direction" => direction,
      "actions" => [%{"action" => "json_set", "field" => "token", "value" => value}]
    }

    section = if direction == "response", do: :on_send, else: :on_receive

    [
      Map.merge(
        %{id: Ecto.UUID.generate()},
        Runner.prepare(%{section => [%{"plugin" => "transform", "settings" => settings}]})
      )
    ]
  end

  defp exchange(tenant, token),
    do:
      Runner.exchange(%{
        method: "POST",
        url: "http://api.example.com/x",
        path: "/x",
        headers: %{"accept" => "application/json"},
        tenant_id: tenant.id,
        secret_token: token
      })

  defp rewrite(body, tenant, token, opts \\ []) do
    BodyRewrite.rewrite(
      body,
      Keyword.get(opts, :encoding),
      Keyword.get(opts, :cap, @cap),
      Keyword.get(opts, :pipelines, pipelines("request")),
      Keyword.get(opts, :side, :request),
      "application/json",
      exchange(tenant, token)
    )
  end

  test "the entity sent carries the value; the decoded body keeps the stamped reference", %{
    tenant: tenant,
    token: token
  } do
    assert {:ok, sent, decoded, [[%{outcome: :applied}]], _type, _exchange} =
             rewrite(~s({"id":1}), tenant, token)

    assert Jason.decode!(sent) == %{"id" => 1, "token" => "s3cr3t-value"}
    assert Jason.decode!(decoded) == %{"id" => 1, "token" => "{{secret.TOKEN.#{token}}}"}
    assert WireSecrets.unstamp(decoded) == ~s({"id":1,"token":"{{secret.TOKEN}}"})
  end

  test "a coded body is resolved before it is encoded again", %{tenant: tenant, token: token} do
    assert {:ok, sent, decoded, _outcomes, _type, _exchange} =
             rewrite(:zlib.gzip(~s({"id":1})), tenant, token, encoding: "gzip")

    assert sent |> :zlib.gunzip() |> Jason.decode!() == %{"id" => 1, "token" => "s3cr3t-value"}
    assert Jason.decode!(decoded)["token"] == "{{secret.TOKEN.#{token}}}"
  end

  test "a reference the client wrote is sent as written, beside the step's own", %{
    tenant: tenant,
    token: token
  } do
    assert {:ok, sent, _decoded, _outcomes, _type, _exchange} =
             rewrite(~s({"id":"{{secret.TOKEN}}"}), tenant, token)

    assert Jason.decode!(sent) == %{"id" => "{{secret.TOKEN}}", "token" => "s3cr3t-value"}
  end

  test "a reference that cannot be resolved fails the exchange closed", %{
    tenant: tenant,
    token: token
  } do
    # A rotated CLOAK_KEY: the ciphertext stored for TOKEN no longer decrypts.
    {1, _} =
      Repo.update_all(
        from(v in "variables",
          where: v.key == "TOKEN" and v.tenant_id == type(^tenant.id, :binary_id)
        ),
        set: [encrypted_value: "not-a-ciphertext"]
      )

    VariableSubstitutor.invalidate_cache(tenant.id)

    assert {:unchanged, _outcomes, exchange} = rewrite(~s({"id":1}), tenant, token)

    assert %{status: :error, error: error, fail_closed_type: "application/json"} =
             Runner.stop(exchange)

    assert error.type == "connection"
    assert error.message == "secret variable {{secret.TOKEN}} cannot be decrypted"
  end

  test "the cap applies to the body as it would be sent", %{tenant: tenant, token: token} do
    VariableSubstitutor.invalidate_cache(tenant.id)
    create_variable(tenant.id, "LONG", String.duplicate("x", 200), secret: true)

    # The stamped reference fits the cap; the value in its place does not.
    # With Bypass the original goes on; with Refuse, the default, the step
    # that made the change fails and the exchange fails closed.
    bypassing =
      Enum.map(pipelines("request", "{{secret.LONG}}"), &Map.put(&1, :over_limit, "bypass"))

    assert {:unchanged, [[%{outcome: :skipped}]], _exchange} =
             rewrite(~s({"id":1}), tenant, token, cap: 100, pipelines: bypassing)

    assert {:unchanged, [[%{outcome: :failed, error_type: "body_too_large"}]], exchange} =
             rewrite(~s({"id":1}), tenant, token,
               cap: 100,
               pipelines: pipelines("request", "{{secret.LONG}}")
             )

    assert %{status: :error, error: %{type: "body_too_large", status: 413}} =
             Runner.stop(exchange)
  end

  test "a response body carries the reference toward the client, without the token", %{
    tenant: tenant,
    token: token
  } do
    assert {:ok, sent, decoded, _outcomes, _type, _exchange} =
             rewrite(~s({"id":1}), tenant, token,
               pipelines: pipelines("response"),
               side: :response
             )

    assert Jason.decode!(sent)["token"] == "{{secret.TOKEN}}"
    assert Jason.decode!(decoded)["token"] == "{{secret.TOKEN}}"
    refute sent =~ token
  end

  test "a coded response body is unstamped before it is encoded again", %{
    tenant: tenant,
    token: token
  } do
    assert {:ok, sent, _decoded, _outcomes, _type, _exchange} =
             rewrite(:zlib.gzip(~s({"id":1})), tenant, token,
               encoding: "gzip",
               pipelines: pipelines("response"),
               side: :response
             )

    assert sent |> :zlib.gunzip() |> Jason.decode!() == %{
             "id" => 1,
             "token" => "{{secret.TOKEN}}"
           }
  end

  describe "resolve_secrets/5" do
    test "a body without a reference is unchanged", %{tenant: tenant, token: token} do
      assert BodyRewrite.resolve_secrets("plain", nil, @cap, tenant.id, token) == :unchanged
    end

    test "a reference the tenant does not own, or without the token, is unchanged", %{
      tenant: tenant,
      token: token
    } do
      for body <- [WireSecrets.stamp("NOPE", token), "{{secret.TOKEN}}"] do
        assert BodyRewrite.resolve_secrets(body, nil, @cap, tenant.id, token) == :unchanged
      end
    end

    test "a reference is resolved, in the body's coding", %{tenant: tenant, token: token} do
      body = "t=" <> WireSecrets.stamp("TOKEN", token)

      assert BodyRewrite.resolve_secrets(body, nil, @cap, tenant.id, token) ==
               {:ok, "t=s3cr3t-value"}

      assert {:ok, gzipped} =
               BodyRewrite.resolve_secrets(:zlib.gzip(body), "gzip", @cap, tenant.id, token)

      assert :zlib.gunzip(gzipped) == "t=s3cr3t-value"
    end

    test "a coding it cannot decode is skipped", %{tenant: tenant, token: token} do
      assert {:skip, _reason} = BodyRewrite.resolve_secrets("x", "lzma", @cap, tenant.id, token)
    end
  end

  defp spool_hold(tenant),
    do: %{
      cap: @cap,
      over_limit: :bypass,
      source: :tenant,
      spool: [
        exchange_id: Uniq.UUID.uuid7(),
        side: :request,
        threshold: 1_024,
        tenant_id: tenant.id,
        url: "http://api.example.com/x",
        content_type: "application/json"
      ]
    }

  defp padded_body, do: Jason.encode!(%{"id" => 1, "pad" => String.duplicate("p", 4_000)})

  # The bodies go in as `{:inline, _}`, so the result shows where the
  # steps' body went: a binary given comes back a binary, any file read.
  #
  # A body over the spool threshold that a step put a secret reference in
  # stays in memory (`settle_body/4`'s stamp check): a file the runner
  # writes never holds a stamp. The entity sent carries the value.
  test "a body over the spool threshold with a stamped reference stays in memory", %{
    tenant: tenant,
    token: token
  } do
    assert {:ok, sent, decoded, [[%{outcome: :applied}]], _type, _exchange} =
             rewrite({:inline, padded_body()}, tenant, token, cap: spool_hold(tenant))

    assert {:inline, sent} = sent
    assert {:inline, decoded} = decoded
    assert Jason.decode!(sent)["token"] == "s3cr3t-value"
    assert Jason.decode!(decoded)["token"] == "{{secret.TOKEN.#{token}}}"
  end

  # The control: the same body with a plain value is written out, so the
  # test above stays in memory because of the stamp.
  test "the same body with a plain value goes on in a file", %{tenant: tenant, token: token} do
    assert {:ok, sent, {:file, path, _size} = decoded, [[%{outcome: :applied}]], _type, _exchange} =
             rewrite({:inline, padded_body()}, tenant, token,
               cap: spool_hold(tenant),
               pipelines: pipelines("request", "plain")
             )

    assert Path.basename(path) =~ "-held-request-edited-"
    assert Jason.decode!(File.read!(path))["token"] == "plain"
    BodySpool.release_body(decoded)
    if match?({:file, _, _}, sent) and sent != decoded, do: BodySpool.release_body(sent)
  end
end
