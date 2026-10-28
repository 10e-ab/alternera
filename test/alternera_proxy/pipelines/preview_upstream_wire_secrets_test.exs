defmodule AlterneraProxy.Pipelines.PreviewUpstreamWireSecretsTest do
  @moduledoc """
  The preview's "call upstream now" resolves the secret references the
  steps stamped with the run's token where it sends it
  (`Pipelines.WireSecrets`); what it keeps and shows carries the references
  as the settings write them, without the token.

  async: false — the sender is stubbed through the application env.
  """
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TenantVarFixtures
  import AlterneraProxy.TestHelpers, only: [create_tenant: 0]

  alias AlterneraProxy.Pipelines.PreviewUpstream
  alias AlterneraProxy.Pipelines.WireSecrets

  defmodule StubSender do
    @moduledoc false
    def replay(attrs, opts) do
      [test | _] = Process.get(:"$callers") || [self()]
      send(test, {:sent, attrs, opts})
      {:ok, %{status: 200, headers: [{"content-type", "text/plain"}], body: "ok"}}
    end
  end

  setup do
    previous = Application.get_env(:alternera_proxy, :upstream_play)
    Application.put_env(:alternera_proxy, :upstream_play, StubSender)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:alternera_proxy, :upstream_play, previous),
        else: Application.delete_env(:alternera_proxy, :upstream_play)
    end)

    tenant = create_tenant()
    create_variable(tenant.id, "TOKEN", "s3cr3t-value", secret: true)
    %{tenant: tenant, token: WireSecrets.new_token()}
  end

  test "the call carries the values; the result and the kept copy carry the references", %{
    tenant: tenant,
    token: token
  } do
    ref = WireSecrets.stamp("TOKEN", token)

    forwarded =
      "POST"
      |> PreviewUpstream.forwarded(
        "https://api.example.com/v1?key=%7B%7Bsecret.TOKEN.#{token}%7D%7D",
        [{"authorization", "Bearer #{ref}"}, {"content-type", "application/json"}],
        ~s({"t":"#{ref}"})
      )
      |> PreviewUpstream.with_wire(token)

    assert forwarded.url == "https://api.example.com/v1?key=%7B%7Bsecret.TOKEN%7D%7D"

    assert {:ok, played, %{status: 200}} =
             PreviewUpstream.play(forwarded, %{client_protocol: "HTTP/1.1"}, tenant.id, %{})

    assert_receive {:sent, attrs, _opts}
    assert attrs.url == "https://api.example.com/v1?key=s3cr3t-value"
    assert {"authorization", "Bearer s3cr3t-value"} in attrs.headers
    assert attrs.body == ~s({"t":"s3cr3t-value"})

    serialized = Jason.encode!(played)
    refute serialized =~ "s3cr3t"
    refute serialized =~ token
    assert serialized =~ "{{secret.TOKEN}}"
  end

  test "a reference without the run's token is sent as written", %{tenant: tenant, token: token} do
    forwarded =
      "GET"
      |> PreviewUpstream.forwarded("https://h/x", [{"x", "{{secret.TOKEN}}"}], "")
      |> PreviewUpstream.with_wire(token)

    assert {:ok, _played, _response} =
             PreviewUpstream.play(forwarded, %{client_protocol: "HTTP/1.1"}, tenant.id, %{})

    assert_receive {:sent, attrs, _opts}
    assert {"x", "{{secret.TOKEN}}"} in attrs.headers
  end

  test "a value a header cannot carry fails the call before it is sent", %{
    tenant: tenant,
    token: token
  } do
    create_variable(tenant.id, "BROKEN", "a\r\nb", secret: true)

    forwarded =
      "GET"
      |> PreviewUpstream.forwarded("https://h/x", [{"x", WireSecrets.stamp("BROKEN", token)}], "")
      |> PreviewUpstream.with_wire(token)

    assert {:error, message} =
             PreviewUpstream.play(forwarded, %{client_protocol: "HTTP/1.1"}, tenant.id, %{})

    assert message =~ "cannot be sent in a header"
    refute_receive {:sent, _attrs, _opts}
  end
end
