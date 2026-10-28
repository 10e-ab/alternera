defmodule AlterneraProxy.Proxy.HttpUtilsStepsTemplateTest do
  @moduledoc """
  `${steps.<id>.<output>}` and `${steps.<id>.<output>.<key-or-json-path>}`
  (spec 056 S2, `contracts/step-outputs.md`, research R3): resolved against
  the view's `steps` (`Plugins.Template.resolve/3`, through
  `HttpUtils.resolve_variables/2`). A value that is not a string is written
  as JSON, a missing one as `""`, and in a Request's URL each value is
  percent-encoded on its own.

  async: false — the Request step's forward side is stubbed through the
  application env.
  """
  use ExUnit.Case, async: false

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Plugins.Location
  alias AlterneraProxy.Plugins.Template

  defmodule StubCall do
    @moduledoc false
    @behaviour AlterneraProxy.Proxy.ForwardCall

    @impl true
    def request(call, _opts) do
      [test | _] = Process.get(:"$callers")
      send(test, {:called, call})
      {:ok, %{status: 200, headers: [], body: "{}", exchange_id: "call-1"}}
    end
  end

  setup do
    previous = Application.get_env(:alternera_proxy, :forward_call)
    Application.put_env(:alternera_proxy, :forward_call, StubCall)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:alternera_proxy, :forward_call, previous),
        else: Application.delete_env(:alternera_proxy, :forward_call)
    end)

    :ok
  end

  defp view(extra \\ %{}) do
    Location.empty_view()
    |> Map.put(:steps, %{
      "tech-class" => %{
        "body" => ~s({"value":[{"TechnicalSpecNo":"T-9"}],"count":1}),
        "status" => 200,
        "headers" => %{"etag" => "\"v1\"", "content-type" => "application/json"}
      },
      "inbound-check" => %{"outputs" => %{"ids" => [1, 2], "who" => "ann"}},
      "parsed" => %{"body" => %{"a" => %{"b" => "c"}}}
    })
    |> Map.merge(extra)
  end

  test "a whole output" do
    assert Template.resolve("${steps.tech-class.status}", view()) == "200"

    assert Template.resolve("${steps.tech-class.body}", view()) ==
             ~s({"value":[{"TechnicalSpecNo":"T-9"}],"count":1})
  end

  test "a JSON path into a body" do
    assert Template.resolve("${steps.tech-class.body.value.0.TechnicalSpecNo}", view()) == "T-9"
    assert Template.resolve("${steps.tech-class.body.count}", view()) == "1"
    assert Template.resolve("${steps.parsed.body.a.b}", view()) == "c"
  end

  test "a key: a header, a named output" do
    assert Template.resolve("${steps.tech-class.headers.etag}", view()) == "\"v1\""
    assert Template.resolve("${steps.inbound-check.outputs.who}", view()) == "ann"
  end

  test "a value that is not a string is written as JSON" do
    assert Template.resolve("${steps.inbound-check.outputs.ids}", view()) == "[1,2]"

    assert Template.resolve("${steps.tech-class.body.value}", view()) ==
             ~s([{"TechnicalSpecNo":"T-9"}])

    assert Template.resolve("${steps.parsed.body}", view()) == ~s({"a":{"b":"c"}})
  end

  test "missing reads as empty: a step that did not run, an output, a path" do
    assert Template.resolve("[${steps.ghost.body}]", view()) == "[]"
    assert Template.resolve("[${steps.inbound-check.status}]", view()) == "[]"
    assert Template.resolve("[${steps.tech-class.body.nope}]", view()) == "[]"
    assert Template.resolve("[${steps.tech-class.body}]", Location.empty_view()) == "[]"
  end

  test "inside a longer value, beside the other placeholders" do
    vars = %{vars: %{"lang" => "sv"}}

    assert Template.resolve(
             "${var.lang}:${steps.tech-class.status}:${steps.tech-class.headers.etag}",
             view(vars)
           ) == ~s(sv:200:"v1")
  end

  test "a step output's value is not read as a template again" do
    v = view() |> put_in([:steps, "inbound-check", "outputs", "who"], "${var.lang}")
    v = Map.put(v, :vars, %{"lang" => "sv"})
    assert Template.resolve("${steps.inbound-check.outputs.who}", v) == "${var.lang}"
  end

  test "in a Request's URL each value is percent-encoded" do
    make = %{
      "id" => "make",
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => ~s|return "a b/c&d"|,
        "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "made"}}]
      }
    }

    call = %{
      "id" => "call",
      "plugin" => "request",
      "settings" => %{
        "method" => "GET",
        "url" => "https://backend.example/items/${steps.make.body}?q=${steps.make.body}",
        "proxy_user_id" => "0192f0c4-0000-7000-8000-000000000001",
        "targets" => []
      }
    }

    pipeline =
      %{id: "p", name: "p", tenant_id: "t"}
      |> Map.merge(
        Runner.prepare(%{flow: [make, call, %{"id" => "next", "plugin" => "continue"}]}, %{
          tenant_id: "t",
          pipeline_id: "p"
        })
      )

    Runner.cascade_step(pipeline, %{
      id: "exch-1",
      method: "GET",
      host: "h",
      url: "http://h/",
      path: "/",
      headers: %{}
    })

    assert_received {:called, %{url: url}}
    assert url == "https://backend.example/items/a%20b/c%26d?q=a%20b/c%26d"
  end

  # Spec 056 S4: `${input.<name>}` beside `${steps.…}` is substituted in
  # the same pass, so neither's value is read as the other's placeholder.
  test "an input and a step output in one template; neither value is read as a placeholder" do
    view =
      Location.empty_view()
      |> Map.put(:steps, %{"s" => %{"body" => "${input.x}"}})
      |> Map.put(:input, %{"x" => "${steps.s.body}", "n" => 2})

    assert Template.resolve("a ${input.x} b ${steps.s.body} c ${input.n}", view) ==
             "a ${steps.s.body} b ${input.x} c 2"
  end
end
