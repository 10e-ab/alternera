defmodule AlterneraProxy.Plugins.RequestContractTest do
  @moduledoc """
  The Request step keeps the plugin contract, checked with the SDK's own kit
  and no proxy around (`cd packages/alternera_plugin_request && mix test`):
  its call goes to the stub `Plugin.Test.stub_outbound/1` sets. The proxy's
  suite runs the same checks over its registry, and holds the step's
  behavioural tests through the runner, the forward side and the codecs.
  """
  use ExUnit.Case, async: true
  use AlterneraProxy.Plugin.Test.Contract

  alias AlterneraProxy.Plugin.CallAdapter
  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugin.Test, as: PluginTest
  alias AlterneraProxy.Plugins.Request

  @user "0192f0c4-0000-7000-8000-000000000001"

  @request %{
    id: "exch-1",
    method: "GET",
    host: "example.com",
    url: "http://example.com/orders",
    headers: %{}
  }

  plugin_contract(Request,
    settings: [
      %{
        "url" => "https://api.example.com/v2/translate?lang=${var.lang}",
        "proxy_user_id" => @user,
        "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "out"}}]
      },
      %{
        "direction" => "response",
        "method" => "POST",
        "url" => "https://api.example.com/audit",
        "proxy_user_id" => @user,
        "source" => %{"in" => "response_body"},
        "headers" => [%{"name" => "Accept", "value" => "application/json"}],
        "targets" => [%{"output" => "status", "to" => %{"in" => "vars", "name" => "st"}}]
      }
    ]
  )

  defp phase(settings) do
    {:ok, opts} = Request.init(settings)
    CallAdapter.requirements(Request, opts, CallAdapter.extras(Request, settings))
  end

  defp flag(settings, name) do
    {:ok, opts} = Request.init(settings)
    CallAdapter.flag(Request, name, opts, CallAdapter.extras(Request, settings))
  end

  defp settings(more),
    do: Map.merge(%{"url" => "https://api.example.com/x", "proxy_user_id" => @user}, more)

  test "the phase follows from the signature: a body source or body row puts it in the body phase" do
    assert phase(settings(%{})) == [:request]
    assert phase(settings(%{"source" => %{"in" => "request_body"}})) == [:request_body]

    assert phase(
             settings(%{
               "direction" => "response",
               "targets" => [%{"output" => "body", "to" => %{"in" => "response_body"}}]
             })
           ) == [:response_body]
  end

  test "it stops itself, runs in a task of its own and takes bodies as handles" do
    for name <- [:stoppable?, :run_in_task?, :body_handles?, :exchange?],
        do: assert(flag(settings(%{}), name), "#{name}")
  end

  test "a call that reads a variable and writes nothing follows its predecessor" do
    reads = settings(%{"source" => %{"in" => "vars", "name" => "payload"}})
    assert flag(reads, :neutral?)
    assert flag(reads, :follows?)
  end

  test "a call's response goes where the rows say: the body by the step, the status by the SDK" do
    test = self()

    PluginTest.stub_outbound(fn call, _context, _opts ->
      send(test, {:called, call})

      {:ok,
       %{
         status: 200,
         headers: [{"content-type", "application/json"}],
         body: ~s({"text":"hej"}),
         exchange_id: "call-1"
       }}
    end)

    step =
      PluginTest.step!(
        Request,
        settings(%{
          "url" => "https://api.example.com/translate?lang=${var.lang}",
          "targets" => [
            %{"output" => "body", "to" => %{"in" => "vars", "name" => "out"}},
            %{"output" => "status", "to" => %{"in" => "vars", "name" => "st"}}
          ]
        })
      )

    {:ok, out} = Location.parse(%{"in" => "vars", "name" => "out"})
    {:ok, st} = Location.parse(%{"in" => "vars", "name" => "st"})

    context = PluginTest.context(%{view: %{Location.empty_view() | vars: %{"lang" => "sv"}}})

    assert {:cont, _request, %{writes: writes, summary: summary}} =
             PluginTest.run_step(step, :request, @request, context)

    assert [{^out, %Jason.OrderedObject{values: [{"text", "hej"}]}}, {^st, 200}] = writes
    assert [%{exchange_id: "call-1", status: 200}] = summary.calls
    assert_received {:called, %{method: "GET", url: "https://api.example.com/translate?lang=sv"}}
  end

  test "a status outside the successful ones fails the step http_status, with the request and response" do
    PluginTest.stub_outbound(fn _call, _context, _opts ->
      {:ok, %{status: 503, headers: [], body: "down", exchange_id: "call-2"}}
    end)

    step = PluginTest.step!(Request, settings(%{}))

    assert {:error, "http_status", _message, %{status: 503, request: %{}, response: response}} =
             PluginTest.run_step(step, :request, @request)

    assert response["exchange_id"] == "call-2"
  end

  test "a preview says what it would call and sends nothing" do
    PluginTest.stub_outbound(fn _call, _context, _opts -> flunk("a preview sent the call") end)
    step = PluginTest.step!(Request, settings(%{}))

    assert {:cont, _request, %{summary: %{would_call: "GET https://api.example.com/x"}}} =
             PluginTest.run_step(step, :request, @request, PluginTest.context(%{dry_run?: true}))
  end
end
