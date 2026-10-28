defmodule AlterneraProxy.Pipelines.RunnerCallParametersTest do
  @moduledoc """
  A Call to a pipeline that declares its parameters (spec 059 FR-007,
  FR-010, scenarios 5 to 8): before any callee step runs, an omitted
  optional parameter gets its default, each value is converted to its
  type, and a missing required one, a value that does not convert or a
  name not declared fails the Call with `input_error`. A callee with no
  declaration behaves as in 056 S4. The same holds for Lua's
  `pipeline.call`.

  The callee comes from the engine's cache (`Pipelines.CallTargets`): each
  test has a tenant of its own.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Plugins.Location
  alias AlterneraProxy.Settings

  @request %{method: "GET", host: "h", url: "http://h/", path: "/", headers: %{}}

  @greeting [
    %{"name" => "name", "required" => true, "description" => "the name to greet"},
    %{"name" => "lang", "default" => "en", "description" => "sv, de or en"}
  ]

  setup do
    tenant = "tenant-#{System.unique_integer([:positive])}"
    on_exit(fn -> :ets.delete(:pipelines_cache, {tenant, :pipelines}) end)
    %{tenant: tenant}
  end

  defp cache(tenant, pipelines),
    do: :ets.insert(:pipelines_cache, {{tenant, :pipelines}, pipelines})

  defp stored(tenant, id, sections, parameters) do
    Map.merge(
      %{
        id: id,
        name: id,
        tenant_id: tenant,
        parameters: parameters,
        before: [],
        implementation: [],
        after: [],
        on_error: []
      },
      sections
    )
  end

  defp caller(tenant, sections) do
    %{id: "caller", name: "caller", tenant_id: tenant}
    |> Map.merge(Runner.prepare(sections, %{tenant_id: tenant, pipeline_id: "caller"}))
  end

  defp call(step_id, callee, inputs),
    do: %{
      "id" => step_id,
      "plugin" => "call",
      "settings" => %{"pipeline_id" => callee, "inputs" => inputs, "targets" => []}
    }

  defp value(name, template), do: %{"name" => name, "value" => template}

  defp copy(id, source, name),
    do: %{
      "id" => id,
      "plugin" => "transform",
      "settings" => %{
        "source" => source,
        "target" => %{"in" => "request_headers", "name" => name}
      }
    }

  defp input(name), do: %{"in" => "input", "name" => name}

  # The greeting callee: copies both inputs into request headers.
  defp greeting(t, parameters \\ @greeting),
    do:
      stored(
        t,
        "greeting",
        %{
          implementation: [
            copy("name", input("name"), "X-Name"),
            copy("lang", input("lang"), "X-Lang")
          ]
        },
        parameters
      )

  defp header(result, name), do: result.message.headers[name]

  defp quiet(fun) do
    capture_log(fn -> send(self(), {:quiet, fun.()}) end)
    assert_received {:quiet, value}
    value
  end

  describe "defaults (scenario 5)" do
    test "an omitted optional parameter reads as its default", %{tenant: t} do
      cache(t, [greeting(t)])

      p = caller(t, %{before: [call("greet", "greeting", [value("name", "ada")])]})
      result = Runner.run_request(p, @request)

      assert result.status == :cont
      assert header(result, "X-Name") == "ada"
      assert header(result, "X-Lang") == "en"
    end

    test "an empty text is a value: it replaces the default (FR-010)", %{tenant: t} do
      cache(t, [greeting(t)])

      p =
        caller(t, %{
          before: [call("greet", "greeting", [value("name", "ada"), value("lang", "")])]
        })

      result = Runner.run_request(p, @request)
      assert header(result, "X-Lang") in ["", nil]
      refute header(result, "X-Lang") == "en"
    end

    test "leave out when empty: an empty value passes nothing, so the default applies", %{
      tenant: t
    } do
      cache(t, [greeting(t)])

      run = fn lang ->
        p = caller(t, %{before: [call("greet", "greeting", [value("name", "ada"), lang])]})
        header(Runner.run_request(p, %{@request | url: "http://h/?lang=", path: "/"}), "X-Lang")
      end

      query = %{"in" => "query", "name" => "lang"}

      # `?lang=` reads "": a value, unless the row leaves it out.
      assert run.(%{"name" => "lang", "from" => query}) in ["", nil]
      assert run.(%{"name" => "lang", "from" => query, "omit_empty" => true}) == "en"
      assert run.(%{"name" => "lang", "value" => "", "omit_empty" => true}) == "en"
      assert run.(%{"name" => "lang", "value" => "sv", "omit_empty" => true}) == "sv"
    end

    test "a from location that reads nothing is left out, so the default applies", %{
      tenant: t
    } do
      cache(t, [greeting(t)])

      lang = %{"name" => "lang", "from" => %{"in" => "request_headers", "name" => "X-Lang-In"}}
      p = caller(t, %{before: [call("greet", "greeting", [value("name", "ada"), lang])]})

      assert header(Runner.run_request(p, @request), "X-Lang") == "en"
    end
  end

  describe "a missing required parameter (scenario 6)" do
    test "fails the Call with input_error before any callee step runs", %{tenant: t} do
      cache(t, [greeting(t)])

      p = caller(t, %{before: [call("greet", "greeting", [value("lang", "sv")])]})
      result = quiet(fn -> Runner.run_request(p, @request) end)

      assert result.status == :error
      assert result.error.type == "input_error"
      assert result.error.message =~ "name is required by greeting"
      assert result.error.step_id == "greet"
    end

    test "a from location that reads nothing leaves a required one missing", %{tenant: t} do
      cache(t, [greeting(t)])

      name = %{"name" => "name", "from" => %{"in" => "request_headers", "name" => "X-Who"}}
      p = caller(t, %{before: [call("greet", "greeting", [name])]})
      result = quiet(fn -> Runner.run_request(p, @request) end)

      assert result.error.type == "input_error"
    end

    test "a Try around the Call catches it", %{tenant: t} do
      cache(t, [greeting(t)])

      try = %{
        "type" => "try",
        "id" => "guard",
        "steps" => [call("greet", "greeting", [])],
        "catches" => [
          %{
            "errors" => ["input_error"],
            "steps" => [
              %{
                "id" => "mark",
                "plugin" => "rewrite",
                "settings" => %{
                  "rewrites" => [%{"type" => "headers", "set" => %{"X-Caught" => "yes"}}]
                }
              }
            ],
            "then" => "continue"
          }
        ]
      }

      result = quiet(fn -> Runner.run_request(caller(t, %{before: [try]}), @request) end)

      assert result.status == :cont
      assert header(result, "X-Caught") == "yes"
    end
  end

  describe "types (scenario 7)" do
    test "a number parameter reads a text that reads as one as a number", %{tenant: t} do
      respond = %{
        "id" => "answer",
        "plugin" => "script",
        "settings" => %{
          "language" => "lua",
          "source" => ~s|return tostring(input.n + 1)|,
          "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "sum"}}]
        }
      }

      read = copy("read", %{"in" => "vars", "name" => "sum"}, "X-Sum")

      cache(t, [
        stored(t, "count", %{implementation: [respond, read]}, [
          %{"name" => "n", "type" => "number", "required" => true}
        ])
      ])

      p = caller(t, %{before: [call("count", "count", [value("n", "12")])]})
      assert header(Runner.run_request(p, @request), "X-Sum") == "13"

      p = caller(t, %{before: [call("count", "count", [value("n", "twelve")])]})
      result = quiet(fn -> Runner.run_request(p, @request) end)
      assert result.error.type == "input_error"
      assert result.error.message =~ "n must be a number for count"
    end
  end

  describe "the variable cap" do
    test "holds for a value binding made: a default over it fails with input_error", %{
      tenant: t
    } do
      cap =
        max(
          Settings.get_body_inspect_max_bytes(t),
          Location.max_var_bytes()
        )

      # Stored past the save's check, as an older or imported row could be.
      big = [%{"name" => "blob", "default" => String.duplicate("x", cap + 1)}]
      cache(t, [greeting(t, big)])

      result =
        quiet(fn ->
          Runner.run_request(caller(t, %{before: [call("greet", "greeting", [])]}), @request)
        end)

      assert result.error.type == "input_error"
      assert result.error.message =~ "input blob"
    end
  end

  describe "a name the callee does not declare" do
    test "fails the Call with input_error", %{tenant: t} do
      cache(t, [greeting(t)])

      p =
        caller(t, %{
          before: [call("greet", "greeting", [value("name", "a"), value("nmae", "b")])]
        })

      result = quiet(fn -> Runner.run_request(p, @request) end)

      assert result.error.type == "input_error"
      assert result.error.message =~ "greeting takes no parameter nmae"
    end
  end

  describe "a callee with no declaration (scenario 8)" do
    test "behaves as in 056 S4: a missing input reads as missing", %{tenant: t} do
      cache(t, [greeting(t, [])])

      p = caller(t, %{before: [call("greet", "greeting", [value("other", "x")])]})
      result = Runner.run_request(p, @request)

      assert result.status == :cont
      assert header(result, "X-Name") in [nil, ""]
    end
  end

  describe "Lua pipeline.call" do
    defp lua_call(table),
      do: %{
        "id" => "lua",
        "plugin" => "script",
        "settings" => %{
          "language" => "lua",
          "source" => ~s|pipeline.call("greeting", #{table}) return "done"|,
          "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "done"}}]
        }
      }

    test "gets the defaults", %{tenant: t} do
      cache(t, [greeting(t)])

      result = Runner.run_request(caller(t, %{before: [lua_call(~s|{name = "ada"}|)]}), @request)

      assert result.status == :cont
      assert header(result, "X-Lang") == "en"
    end

    test "a missing required one and a name not declared fail with input_error", %{tenant: t} do
      cache(t, [greeting(t)])

      for table <- [~s|{lang = "sv"}|, ~s|{name = "a", nmae = "b"}|] do
        result =
          quiet(fn -> Runner.run_request(caller(t, %{before: [lua_call(table)]}), @request) end)

        assert result.status == :error, table
        assert result.error.message =~ "greeting", table
      end
    end
  end
end
