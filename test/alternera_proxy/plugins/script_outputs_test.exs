defmodule AlterneraProxy.Plugins.ScriptOutputsTest do
  @moduledoc """
  A Script step's named outputs: the values a script sets in its global
  `outputs` table, written where its To list's `outputs` rows say, beside
  what it returns.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Plugins.Script

  @request %{headers: %{"X-Order" => "o-1"}, query_string: "", url: "http://h/p"}

  defp to_var(key, name),
    do: %{"output" => "outputs", "key" => key, "to" => %{"in" => "vars", "name" => name}}

  defp pipeline(source, rows) do
    step = %{
      "plugin" => "script",
      "settings" => %{"language" => "lua", "source" => source, "targets" => rows}
    }

    Map.merge(%{id: "p", name: "s", tenant_id: nil}, Runner.prepare(%{on_receive: [step]}))
  end

  defp plain(value), do: value |> Jason.encode!() |> Jason.decode!()

  test "the values a script sets go where the rows say; what it returns as before" do
    source = """
    outputs.order_id = req.headers["x-order"]
    outputs.detail = {total = 12, tags = {"a", "b"}}
    outputs.unmapped = true
    """

    result =
      Runner.run_request(
        pipeline(source, [
          to_var("order_id", "order_id"),
          to_var("detail", "detail"),
          to_var("missing", "m")
        ]),
        @request
      )

    assert result.status == :cont
    vars = result.message.pipeline_vars
    assert vars["order_id"] == "o-1"
    assert plain(vars["detail"]) == %{"total" => 12, "tags" => ["a", "b"]}
    # A name the script never set writes nothing; one no row maps neither.
    refute Map.has_key?(vars, "m")
    refute Map.has_key?(vars, "unmapped")
  end

  test "a Result row and outputs rows together" do
    source = """
    outputs.n = 2
    return "x"
    """

    result =
      Runner.run_request(
        pipeline(source, [
          %{"output" => "body", "to" => %{"in" => "vars", "name" => "returned"}},
          to_var("n", "n")
        ]),
        @request
      )

    assert result.message.pipeline_vars == %{"returned" => "x", "n" => 2}
  end

  test "a failing script writes nothing" do
    result =
      Runner.run_request(pipeline("outputs.n = 1\nerror('boom')", [to_var("n", "n")]), @request)

    assert result.status == :error
    assert result.error.type == "script_error"
    refute Map.has_key?(result.message, :pipeline_vars)
  end

  test "init: one Result row at most; a record script takes no outputs rows" do
    body = %{"output" => "body", "to" => %{"in" => "vars", "name" => "a"}}
    base = %{"direction" => "request", "source" => "return 'x'"}

    assert {:ok, %{outputs: [%{key: "n"}], target: nil}} =
             Script.init(Map.put(base, "targets", [to_var("n", "n")]))

    assert {:error, ["Script: the returned value goes to one place: one Result row"]} =
             Script.init(
               Map.put(base, "targets", [body, %{body | "to" => %{"in" => "vars", "name" => "b"}}])
             )

    record = Map.put(base, "source", "function each(r) return r end")

    assert {:error, ["Script: a record script (each) cannot write outputs rows"]} =
             Script.init(Map.put(record, "targets", [to_var("n", "n")]))
  end

  # A row for the whole table pointed at a body replaced it with `{}` when
  # the script set nothing in `outputs`.
  test "a script that sets nothing in outputs writes none of its rows, a whole-table one included" do
    step = %{
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "direction" => "response",
        "source" => "local i = json.decode(res.body)\nreturn json.encode({b = i.a})",
        "targets" => [%{"output" => "outputs", "to" => %{"in" => "response_body"}}]
      }
    }

    pipeline = Map.merge(%{id: "p", name: "s", tenant_id: nil}, Runner.prepare(%{after: [step]}))

    exchange =
      Map.put(Runner.exchange(nil), :response, %{
        status: 200,
        headers: %{"content-type" => "application/json"}
      })

    result =
      Runner.run_body([pipeline], :response_body, ~s({"a":1}), "application/json", exchange)

    assert result.status == :cont
    assert result.body == ~s({"a":1})
  end

  test "output_keys: the names the script sets in outputs, none without any" do
    assert Script.output_keys(%{"source" => "outputs.a = 1\noutputs.b = 2\noutputs.a = 3"}) ==
             %{"outputs" => ["a", "b"]}

    assert Script.output_keys(%{"source" => "return req.body"}) == %{}
    assert Script.output_keys(%{}) == %{}
  end
end
