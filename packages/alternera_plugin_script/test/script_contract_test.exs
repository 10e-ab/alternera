defmodule Alternera.Plugins.ScriptContractTest do
  @moduledoc """
  The Script step keeps the plugin contract, checked with the SDK's own kit
  and no proxy around (`cd packages/alternera_plugin_script && mix test`).
  The proxy's suite runs the same checks over its registry, and holds the
  step's behavioural tests through the runner, the sandbox's limits and the
  codecs.
  """
  use ExUnit.Case, async: false
  use Alternera.Plugin.Test.Contract

  alias Alternera.Plugin.CallAdapter
  alias Alternera.Plugin.Location
  alias Alternera.Plugin.Test, as: PluginTest
  alias Alternera.Plugins.Script

  @each """
  function each(record)
    if record.drop then return nil end
    return obj("id", record.id)
  end
  """

  @request %{
    method: "GET",
    host: "example.com",
    url: "http://example.com/?name=ada",
    query_string: "name=ada",
    headers: %{"X-User-Id" => "42"}
  }

  # The sandbox's state cache and the reaper of its workers, which the
  # proxy's supervision tree starts.
  setup_all do
    for child <- [Script.Cache, Script.ReaperTable, Script.Reaper] do
      start_supervised!(child)
    end

    :ok
  end

  plugin_contract(Script,
    settings: [
      %{"direction" => "response", "language" => "lua", "source" => "return res.body"},
      %{"direction" => "response", "language" => "lua", "source" => @each},
      %{
        "direction" => "response",
        "language" => "lua",
        "source" => "return res.body",
        "memory_limit" => %{"mode" => "body", "factor" => 32},
        "starting_heap_kib" => 2048
      },
      %{
        "direction" => "request",
        "language" => "lua",
        "source" => ~s|return req.headers["x-user-id"]|,
        "target" => %{"in" => "vars", "name" => "user"}
      }
    ],
    stream_bodies: [~s([{"id": 1}, {"id": 2, "drop": true}])]
  )

  defp phase(settings) do
    {:ok, opts} = Script.init(settings)
    CallAdapter.requirements(Script, opts, CallAdapter.extras(Script, settings))
  end

  test "the phase follows from what the script reads and where it writes" do
    base = %{"direction" => "response", "language" => "lua"}

    assert phase(Map.put(base, "source", "return res.body .. '!'")) == [:response_body]

    assert phase(
             Map.merge(base, %{
               "source" => ~s|return res.headers["x-a"]|,
               "target" => %{"in" => "vars", "name" => "a"}
             })
           ) == [:response]
  end

  test "a Full body script holds its body and writes the new one, typed" do
    step =
      PluginTest.step!(Script, %{
        "direction" => "response",
        "language" => "lua",
        "source" => ~s|local v = json.decode(res.body) v.secret = nil return json.encode(v)|
      })

    body = %{in: :response_body, path: nil}

    assert {:ok, _body, %{content_type_from: "json.encode"},
            %{writes: [{^body, ~s({"a":1})}], content_type: "application/json"}} =
             PluginTest.run_step(step, :response_body, ~s({"a": 1, "secret": "x"}))
  end

  test "a Stream script maps the records as the body passes" do
    {:ok, opts} =
      Script.init(%{"direction" => "response", "language" => "lua", "source" => @each})

    assert {:ok, ~s([{"id":1},{"id":3}])} =
             PluginTest.stream(Script, opts, ~s([{"id": 1}, {"id": 2, "drop": true}, {"id": 3}]))
  end

  test "what the script returns is the step's body output, which its To row writes" do
    step =
      PluginTest.step!(Script, %{
        "direction" => "request",
        "language" => "lua",
        "source" => ~s|return "u-" .. req.headers["x-user-id"]|,
        "target" => %{"in" => "vars", "name" => "user"}
      })

    {:ok, user} = Location.parse(%{"in" => "vars", "name" => "user"})

    assert {:cont, _request, %{writes: [{^user, "u-42"}], values: %{"body" => "u-42"}}} =
             PluginTest.run_step(step, :request, @request)
  end

  # `resources.get` runs in the test process (`Script.Lua.run/3`), where the
  # test host's records are: the step's sandbox worker is a process of its
  # own.
  describe "resources.get" do
    defp lookup(source, resources \\ %{tenant_id: "t1"}) do
      {:ok, prepared} = Script.Lua.prepare(source)

      Script.Lua.run(
        prepared,
        %{req: %{headers: %{}}, res: nil, vars: %{}, mode: :value, resources: resources},
        1_000_000
      )
    end

    setup do
      PluginTest.stub_resources(%{
        "finance.vat_code" => %{"SE25" => %{"code" => "SE25", "rate" => "25"}}
      })
    end

    test "a hit is a table of the record" do
      assert {:ok, "25", _type} =
               lookup(~s|return resources.get("finance.vat_code", "SE25").rate|)
    end

    test "a miss, or a nil key, is nil" do
      assert {:ok, "nil nil", _type} =
               lookup(
                 ~s|return tostring(resources.get("finance.vat_code", "NOPE")) .. " " .. | <>
                   ~s|tostring(resources.get("finance.vat_code", nil))|
               )
    end

    test "another failure raises resource_error, which pcall catches" do
      assert {:error, {:store_error, "resource_error", message}} =
               lookup(~s|return resources.get("finance.nope", "SE25")|)

      assert message =~ "no resource finance.nope"

      assert {:ok, "false", _type} =
               lookup(
                 ~s|local ok = pcall(resources.get, "finance.nope", "x") return tostring(ok)|
               )
    end

    test "resources.run answers the action's result, and raises its refusal" do
      PluginTest.stub_resource_actions(%{
        "finance.exchange_rate" => %{
          "convert" => fn
            %{"to" => "GBP"} -> {:error, {:invalid, "there is no currency GBP"}}
            %{"amount" => amount} -> {:ok, %{"result" => amount <> "0", "via" => "EUR"}}
          end
        }
      })

      assert {:ok, "1000 EUR", _type} =
               lookup(
                 ~s|local c = resources.run("finance.exchange_rate", "convert", {amount = "100", to = "SEK"}) | <>
                   ~s|return c.result .. " " .. c.via|
               )

      assert {:error, {:store_error, "resource_error", message}} =
               lookup(~s|return resources.run("finance.exchange_rate", "convert", {to = "GBP"})|)

      assert message == "resources.run: convert: there is no currency GBP"

      assert {:error, {:store_error, "resource_error", message}} =
               lookup(~s|return resources.run("finance.exchange_rate", "create", {})|)

      assert message =~ "has no action create open to pipelines (open: convert)"
    end

    test "a script that runs for no tenant has no resources" do
      assert {:error, {:store_error, "resource_error", message}} =
               lookup(~s|return resources.get("finance.vat_code", "SE25")|, nil)

      assert message =~ "no tenant"
    end
  end
end
