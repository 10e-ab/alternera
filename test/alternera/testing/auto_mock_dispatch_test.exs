defmodule Alternera.Testing.AutoMockDispatchTest do
  @moduledoc """
  Who may write tests with the `ALTERNERA-TEST-CREATE`, `-UPDATE` and
  `-DELETE` headers: a forward-door client whose client has
  `test_control_headers` set, and nobody else. For every other client the
  headers are ordinary request headers: the request is not treated as a
  mutation, and nothing is created, updated or deleted.
  """
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Testing.AutoMockCreator
  alias Alternera.Testing.AutoMockDispatch
  alias Alternera.Testing.Test

  @delete_headers [
    {"host", "api.example.com"},
    {"ALTERNERA-TEST-ID", "session-1"},
    {"ALTERNERA-TEST-DELETE", "mock"}
  ]

  @reverse %{site_id: "00000000-0000-0000-0000-000000000000"}

  setup do
    tenant = create_tenant()
    opted_in = create_client(tenant, %{test_control_headers: true})
    plain = create_client(tenant)

    %{
      tenant: tenant,
      opted_in: %{client_id: opted_in.id, method: "basic"},
      plain: %{client_id: plain.id, method: "basic"}
    }
  end

  describe "mutation?/4" do
    test "holds for a client that is opted in", ctx do
      assert AutoMockDispatch.mutation?(@delete_headers, nil, ctx.opted_in, ctx.tenant.id)
    end

    test "does not hold for a client that is not opted in", ctx do
      refute AutoMockDispatch.mutation?(@delete_headers, nil, ctx.plain, ctx.tenant.id)
    end

    test "does not hold for a client with no client", ctx do
      refute AutoMockDispatch.mutation?(@delete_headers, nil, nil, ctx.tenant.id)
      refute AutoMockDispatch.mutation?(@delete_headers, nil, %{method: "token"}, ctx.tenant.id)
    end

    test "does not hold for a client of another tenant", ctx do
      other = create_tenant()
      refute AutoMockDispatch.mutation?(@delete_headers, nil, ctx.opted_in, other.id)
    end

    test "does not hold on a reverse site, whoever the connection is attributed to", ctx do
      refute AutoMockDispatch.mutation?(@delete_headers, @reverse, ctx.opted_in, ctx.tenant.id)
    end

    test "does not hold for a request without a control header", ctx do
      headers = [{"host", "api.example.com"}, {"ALTERNERA-TEST-ID", "session-1"}]
      refute AutoMockDispatch.mutation?(headers, nil, ctx.opted_in, ctx.tenant.id)
    end
  end

  describe "dispatch/6" do
    setup ctx do
      exchange =
        Alternera.Proxy.HttpExchange
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: ctx.tenant.id,
          method: "GET",
          url: "https://api.example.com/users/123",
          status_code: 200,
          request_headers: %{
            "host" => "api.example.com",
            "ALTERNERA-TEST-ID" => "session-1"
          },
          response_headers: %{"content-type" => "application/json"},
          response_text_body: ~s({"name":"Alice"}),
          response_content_type: "application/json",
          response_time_us: 50_000,
          client_ip: "127.0.0.1",
          requested_at: DateTime.utc_now()
        })
        |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

      {:ok, mock} = AutoMockCreator.create_test(exchange.id, "session-1", ctx.tenant.id)
      %{mock: mock}
    end

    test "acts on the header of a client that is opted in", ctx do
      assert :ok =
               AutoMockDispatch.dispatch(
                 %{},
                 @delete_headers,
                 ctx.tenant.id,
                 nil,
                 nil,
                 ctx.opted_in
               )

      assert_eventually(fn -> refute test_exists?(ctx) end)
    end

    test "ignores the header of a client that is not opted in", ctx do
      assert :ok =
               AutoMockDispatch.dispatch(%{}, @delete_headers, ctx.tenant.id, nil, nil, ctx.plain)

      assert :ok = AutoMockDispatch.dispatch(%{}, @delete_headers, ctx.tenant.id, nil, nil, nil)

      # The delete, when it runs, is a task; give one the time to have run.
      Process.sleep(200)
      assert test_exists?(ctx)
    end

    test "builds a lazy view for a client that is opted in, and for no other", ctx do
      test = self()

      view = fn ->
        send(test, :built)
        %{}
      end

      AutoMockDispatch.dispatch(view, @delete_headers, ctx.tenant.id, nil, nil, ctx.plain)
      AutoMockDispatch.dispatch(view, [], ctx.tenant.id, nil, nil, ctx.opted_in)
      refute_received :built

      AutoMockDispatch.dispatch(view, @delete_headers, ctx.tenant.id, nil, nil, ctx.opted_in)
      assert_received :built
    end

    test "ignores the header on a reverse site", ctx do
      assert :ok =
               AutoMockDispatch.dispatch(
                 %{},
                 @delete_headers,
                 ctx.tenant.id,
                 nil,
                 @reverse,
                 ctx.opted_in
               )

      Process.sleep(200)
      assert test_exists?(ctx)
    end

    test "`only: [:pipeline]` (a pipeline's own answer) leaves a mock named beside it alone",
         ctx do
      headers =
        List.keyreplace(@delete_headers, "ALTERNERA-TEST-DELETE", 0, {
          "ALTERNERA-TEST-DELETE",
          "mock,pipeline"
        })

      assert :ok =
               AutoMockDispatch.dispatch(%{}, headers, ctx.tenant.id, nil, nil, ctx.opted_in,
                 only: [:pipeline]
               )

      Process.sleep(200)
      assert test_exists?(ctx)

      assert :ok =
               AutoMockDispatch.dispatch(%{}, headers, ctx.tenant.id, nil, nil, ctx.opted_in)

      assert_eventually(fn -> refute test_exists?(ctx) end)
    end
  end

  defp test_exists?(ctx) do
    match?(
      {:ok, %Test{}},
      Ash.get(Test, ctx.mock.id, actor: Alternera.SystemActor.new(), tenant: ctx.tenant.id)
    )
  end
end
