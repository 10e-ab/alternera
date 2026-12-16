defmodule Alternera.Assistant.RecordingTest do
  @moduledoc """
  **Record the assistant's model calls**: a turn's model call for a
  conversation in the chosen tenant is routed through the proxy
  (`Recording.route/2`), and `Agent.Sse` then sends it with
  `InternalHttpClient.stream/7`, attributed to that tenant and marked as the
  assistant's own. The transport itself is checked live against the dev
  proxy; here a stand-in takes the call.
  """

  # async: false — writes the installation's assistant settings (a global
  # cache) and the application env's internal HTTP client.
  use Alternera.DataCase, async: false

  import Alternera.TestHelpers

  alias Alternera.Assistant.Agent.Sse
  alias Alternera.Assistant.Recording
  alias Alternera.AssistantTraffic
  alias Alternera.SystemSettings

  defmodule StandIn do
    @moduledoc false
    # Answers `InternalHttpClient.stream/7` from the test process's script.
    @behaviour Alternera.Proxy.InternalHttpClient

    @impl true
    def request(_method, _url, _headers, _body, _opts), do: {:error, :not_scripted}

    @impl true
    def stream(method, url, headers, body, acc, handle, opts) do
      send(
        Application.get_env(:alternera, :recording_test_pid),
        {:streamed, method, url, headers, body, opts}
      )

      {status, chunks} = Application.get_env(:alternera, :recording_test_answer)
      acc = Enum.reduce(chunks, acc, &handle.(status, &1, &2))
      {:ok, status, [], acc}
    end
  end

  setup do
    tenant = create_tenant()
    other = create_tenant()

    on_exit(fn ->
      SystemSettings.clear_assistant_cache()
      Application.delete_env(:alternera, :internal_http_client)
      Application.delete_env(:alternera, :recording_test_pid)
      Application.delete_env(:alternera, :recording_test_answer)
    end)

    %{tenant: tenant, other: other}
  end

  defp record_into(tenant_id) do
    {:ok, _settings} = SystemSettings.put_assistant(%{record_tenant_id: tenant_id})
  end

  @config %{api_key: "k", model: "m", base_url: "https://model.example.test", effort: nil}

  describe "route/2" do
    test "leaves the config alone while nothing is recorded", ctx do
      assert Recording.route(@config, ctx.tenant.id) == @config
    end

    test "routes a conversation in the chosen tenant, into that tenant", ctx do
      record_into(ctx.tenant.id)

      routed = Recording.route(@config, ctx.tenant.id)
      assert Recording.routed?(routed)
      assert routed.req_options[:alternera_record] == ctx.tenant.id
      assert SystemSettings.assistant().record_tenant_id == ctx.tenant.id
    end

    # The call's body carries tool results the conversation read unmasked;
    # as an exchange of the tenant, its masking would not reach them.
    test "does not record a tenant whose assistant reads unmasked data", ctx do
      record_into(ctx.tenant.id)
      update_tenant_and_sync(ctx.tenant, %{assistant_data_access: :unmasked})

      refute Recording.routed?(Recording.route(@config, ctx.tenant.id))

      update_tenant_and_sync(ctx.tenant, %{assistant_data_access: :masked})
      assert Recording.routed?(Recording.route(@config, ctx.tenant.id))
    end

    test "leaves a conversation in any other tenant alone", ctx do
      record_into(ctx.tenant.id)

      assert Recording.route(@config, ctx.other.id) == @config
    end

    test "sends a pinned tenant model server's call to its name", ctx do
      record_into(ctx.tenant.id)

      pinned =
        %{
          @config
          | base_url: "http://192.0.2.10:11434/v1"
        }
        |> Map.put(:req_options, connect_options: [hostname: "models.example.test"])

      routed = Recording.route(pinned, ctx.tenant.id)

      assert routed.base_url == "http://models.example.test:11434/v1"
      refute Keyword.has_key?(routed.req_options, :connect_options)
    end

    test "goes direct when the tenant does not verify the model API's certificate", _ctx do
      unverified = create_tenant(%{ssl_verification_mode: :verify_none})
      record_into(unverified.id)

      assert Recording.route(@config, unverified.id) == @config
    end

    test "goes direct when the tenant skips verification for that host", _ctx do
      skipping = create_tenant(%{ssl_skip_verification_hostnames: ["model.example.test"]})
      record_into(skipping.id)

      assert Recording.route(@config, skipping.id) == @config
    end

    test "routes a plain http model server whatever the TLS settings", _ctx do
      unverified = create_tenant(%{ssl_verification_mode: :verify_none})
      record_into(unverified.id)

      plain = %{@config | base_url: "http://127.0.0.1:11434/v1"}
      assert Recording.routed?(Recording.route(plain, unverified.id))
    end

    test "turning it off routes nothing", ctx do
      record_into(ctx.tenant.id)
      record_into(nil)

      assert Recording.route(@config, ctx.tenant.id) == @config
    end
  end

  describe "Sse.post/6 through the proxy" do
    setup ctx do
      Application.put_env(:alternera, :internal_http_client, StandIn)
      Application.put_env(:alternera, :recording_test_pid, self())
      ctx
    end

    test "sends the marked call for the tenant and reads the streamed events", ctx do
      Application.put_env(
        :alternera,
        :recording_test_answer,
        {200, ["event: a\ndata: {\"n\":1}\n", "\nevent: b\ndata: {\"n\":2}\n\n"]}
      )

      handle = fn event, data, acc -> acc ++ [{event, data}] end

      assert {:ok, [{"a", %{"n" => 1}}, {"b", %{"n" => 2}}]} =
               Sse.post(
                 "https://model.example.test/v1/messages",
                 [{"x-api-key", "k"}],
                 %{"model" => "m"},
                 [],
                 handle,
                 alternera_record: ctx.tenant.id
               )

      assert_received {:streamed, "POST", "https://model.example.test/v1/messages", headers, body,
                       opts}

      # The token says it is the assistant's call; no header does.
      assert opts[:assistant_traffic] == true
      refute AssistantTraffic.marked?(headers)
      assert {"x-api-key", "k"} in headers
      assert Jason.decode!(body) == %{"model" => "m"}
      assert opts[:tenant_id] == ctx.tenant.id
    end

    test "an error answer comes back as the direct call's does", ctx do
      Application.put_env(
        :alternera,
        :recording_test_answer,
        {401, [~s({"error":"bad key"})]}
      )

      assert {:error, {:http, 401, ~s({"error":"bad key"})}} =
               Sse.post(
                 "https://model.example.test/v1/messages",
                 [],
                 %{},
                 [],
                 fn _, _, a -> a end,
                 alternera_record: ctx.tenant.id
               )
    end
  end
end
