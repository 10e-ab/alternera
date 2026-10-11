defmodule ReactiveProxy.Pipelines.PreviewUpstreamWireSecretsTest do
  @moduledoc """
  The preview's "call upstream now" resolves the secret references the
  steps left in the request where it sends it (`Pipelines.WireSecrets`);
  what it keeps and shows carries the references.

  async: false — the sender is stubbed through the application env.
  """
  use ReactiveProxy.DataCase, async: false

  import ReactiveProxy.TenantVarFixtures
  import ReactiveProxy.TestHelpers, only: [create_tenant: 0]

  alias ReactiveProxy.Pipelines.PreviewUpstream

  defmodule StubSender do
    @moduledoc false
    def replay(attrs, opts) do
      [test | _] = Process.get(:"$callers") || [self()]
      send(test, {:sent, attrs, opts})
      {:ok, %{status: 200, headers: [{"content-type", "text/plain"}], body: "ok"}}
    end
  end

  setup do
    previous = Application.get_env(:reactive_proxy, :upstream_play)
    Application.put_env(:reactive_proxy, :upstream_play, StubSender)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:reactive_proxy, :upstream_play, previous),
        else: Application.delete_env(:reactive_proxy, :upstream_play)
    end)

    tenant = create_tenant()
    create_variable(tenant.id, "TOKEN", "s3cr3t-value", secret: true)
    %{tenant: tenant}
  end

  test "the call carries the values; the result and the kept copy carry the references", %{
    tenant: tenant
  } do
    forwarded =
      PreviewUpstream.forwarded(
        "POST",
        "https://api.example.com/v1?key=%7B%7Bsecret.TOKEN%7D%7D",
        [{"authorization", "Bearer {{secret.TOKEN}}"}, {"content-type", "application/json"}],
        ~s({"t":"{{secret.TOKEN}}"})
      )

    assert {:ok, played, %{status: 200}} =
             PreviewUpstream.play(forwarded, %{client_protocol: "HTTP/1.1"}, tenant.id, %{})

    assert_receive {:sent, attrs, _opts}
    assert attrs.url == "https://api.example.com/v1?key=s3cr3t-value"
    assert {"authorization", "Bearer s3cr3t-value"} in attrs.headers
    assert attrs.body == ~s({"t":"s3cr3t-value"})

    serialized = Jason.encode!(played)
    refute serialized =~ "s3cr3t"
    assert serialized =~ "{{secret.TOKEN}}"
  end

  test "a value a header cannot carry fails the call before it is sent", %{tenant: tenant} do
    create_variable(tenant.id, "BROKEN", "a\r\nb", secret: true)
    forwarded = PreviewUpstream.forwarded("GET", "https://h/x", [{"x", "{{secret.BROKEN}}"}], "")

    assert {:error, message} =
             PreviewUpstream.play(forwarded, %{client_protocol: "HTTP/1.1"}, tenant.id, %{})

    assert message =~ "cannot be sent in a header"
    refute_receive {:sent, _attrs, _opts}
  end
end
