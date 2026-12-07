defmodule Alternera.Plugins.TransformSourceTargetTest do
  @moduledoc """
  A Transform step's source and target (`Plugin.Location`): both default
  to its direction's whole body, so a step without them is the step it
  always was; with them it reads one value, runs its actions on it and
  writes the result, in the head phase when it names no body of its
  direction and in the body phase when it does.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.Runner.Result
  alias Alternera.Plugin.CallAdapter
  alias Alternera.Plugins.Transform

  defp step(settings), do: %{"plugin" => "transform", "settings" => settings}

  # A pipeline with these steps' settings in `section`; the section gives
  # them their direction.
  defp pipeline(section, settings_list) do
    Map.merge(
      %{id: "p", name: "t", tenant_id: nil},
      Runner.prepare(%{section => Enum.map(settings_list, &step/1)})
    )
  end

  @request %{headers: %{"X-User-Id" => "42"}, query_string: "page=2", url: "http://h/p?page=2"}

  describe "init/1" do
    test "a one-row To list is the target it names" do
      to = %{"in" => "vars", "name" => "out"}
      base = %{"direction" => "response", "actions" => []}

      assert {:ok, %{target: %{in: :vars, name: "out"}}} =
               Transform.init(Map.put(base, "targets", [%{"output" => "body", "to" => to}]))

      assert Transform.init(Map.put(base, "targets", [%{"output" => "body", "to" => to}])) ==
               Transform.init(Map.put(base, "target", to))

      assert {:ok, %{target: %{in: :response_body, path: nil}}} =
               Transform.init(Map.put(base, "targets", []))
    end

    test "a To list of more than one row, another output, or beside target is refused" do
      to = %{"in" => "vars", "name" => "out"}
      base = %{"direction" => "response", "actions" => []}
      row = %{"output" => "body", "to" => to}

      assert {:error, ["To row 2: writes where row 1 writes" <> _]} =
               Transform.init(Map.put(base, "targets", [row, row]))

      other = %{"output" => "body", "to" => %{"in" => "vars", "name" => "other"}}

      assert {:error, ["this step takes one To row"]} =
               Transform.init(Map.put(base, "targets", [row, other]))

      assert {:error, ["To row 1: " <> _]} =
               Transform.init(Map.put(base, "targets", [%{"output" => "status", "to" => to}]))

      assert {:error, [both]} =
               Transform.init(base |> Map.put("targets", [row]) |> Map.put("target", to))

      assert both =~ ~s{"targets" or "target"}

      # A stored step keeps its `target` and skips the To list beside it.
      assert {:ok, %{target: %{in: :vars, name: "out"}}, [skipped]} =
               Transform.load(base |> Map.put("targets", [row]) |> Map.put("target", to))

      assert skipped =~ ~s{"targets" or "target"}
    end

    test "registers one output, the body" do
      assert [%{name: "body", kind: :body, keyed?: false, default?: true}] = Transform.outputs()
    end

    test "source and target default to the direction's whole body" do
      settings = %{"direction" => "response", "actions" => []}
      {:ok, opts} = Transform.init(settings)
      assert opts.source == %{in: :response_body, path: nil}
      assert opts.target == opts.source

      refute CallAdapter.flag(
               Transform,
               :exchange?,
               opts,
               CallAdapter.extras(Transform, settings)
             )
    end

    test "the direction bounds them" do
      assert {:error, ["source: a request step cannot read the response body" <> _]} =
               Transform.init(%{
                 "direction" => "request",
                 "source" => %{"in" => "response_body"}
               })

      assert {:error, ["To row 1: a response step cannot write the request header X-A" <> _]} =
               Transform.init(%{
                 "direction" => "response",
                 "target" => %{"in" => "request_headers", "name" => "X-A"}
               })

      assert {:error, ["To row 1: the query parameters cannot be written at once: name one"]} =
               Transform.init(%{"direction" => "request", "target" => %{"in" => "query"}})
    end

    test "a response step reading the request body keeps it" do
      settings = %{
        "direction" => "response",
        "source" => %{"in" => "request_body", "path" => "id"},
        "target" => %{"in" => "response_headers", "name" => "X-Id"}
      }

      {:ok, opts} = Transform.init(settings)
      extras = CallAdapter.extras(Transform, settings)
      assert CallAdapter.flag(Transform, :keeps_request_body?, opts, extras)
      assert CallAdapter.requirements(Transform, opts, extras) == [:response]
    end
  end

  test "all the query parameters into a body field, as an object" do
    p =
      pipeline(:on_receive, [
        %{
          "source" => %{"in" => "query"},
          "target" => %{"in" => "request_body", "path" => "params"}
        }
      ])

    %Result{status: :cont, body: body} =
      Runner.run_body([p], :request_body, "{}", nil, Runner.exchange(@request))

    assert body == ~s({"params":{"page":"2"}})
  end

  test "a header into a body field: the body phase, no actions copies" do
    p =
      pipeline(:on_receive, [
        %{
          "source" => %{"in" => "request_headers", "name" => "X-User-Id"},
          "target" => %{"in" => "request_body", "path" => "user.id"}
        }
      ])

    %Result{body: body, outcomes: [[outcome]]} =
      Runner.run_body(
        [p],
        :request_body,
        ~s({"a":1}),
        "application/json",
        Runner.exchange(@request)
      )

    assert body == ~s({"a":1,"user":{"id":"42"}})
    assert outcome.outcome == :applied
    assert outcome.path == "on_receive/0"
    assert outcome.summary.source == "request header X-User-Id"
    assert outcome.summary.target == "request body at user.id"
  end

  test "a header into a variable, in the head phase, through actions" do
    p =
      pipeline(:on_receive, [
        %{
          "source" => %{"in" => "request_headers", "name" => "X-User-Id"},
          "target" => %{"in" => "vars", "name" => "user"},
          "actions" => [%{"action" => "prepend", "value" => "u-"}]
        }
      ])

    assert %Result{
             status: :cont,
             message: %{pipeline_vars: %{"user" => "u-42"}},
             outcomes: [%{outcome: :applied}]
           } = Runner.run_request(p, @request)
  end

  test "a path inside a variable as the source" do
    p =
      pipeline(:on_receive, [
        %{
          "source" => %{"in" => "request_headers", "name" => "X-Order"},
          "target" => %{"in" => "vars", "name" => "order"}
        },
        %{
          "source" => %{"in" => "vars", "name" => "order", "path" => "items.0.sku"},
          "target" => %{"in" => "vars", "name" => "sku"}
        }
      ])

    request = %{@request | headers: %{"X-Order" => ~s({"items":[{"sku":"a"}]})}}

    assert %Result{status: :cont, message: %{pipeline_vars: %{"sku" => "a"}}} =
             Runner.run_request(p, request)
  end

  test "paths inside a variable as the targets build it field by field" do
    p =
      pipeline(:on_receive, [
        %{
          "source" => %{"in" => "request_headers", "name" => "X-User-Id"},
          "target" => %{"in" => "vars", "name" => "ctx", "path" => "user.id"}
        },
        %{
          "source" => %{"in" => "query", "name" => "page"},
          "target" => %{"in" => "vars", "name" => "ctx", "path" => "page"}
        }
      ])

    assert %Result{status: :cont, message: %{pipeline_vars: %{"ctx" => ctx}}} =
             Runner.run_request(p, @request)

    assert Jason.encode!(ctx) == ~s({"user":{"id":"42"},"page":"2"})
  end

  test "a content type goes with a write of the step's own body, not of a variable" do
    to_var =
      pipeline(:on_receive, [
        %{
          "source" => %{"in" => "request_body"},
          "target" => %{"in" => "vars", "name" => "copy"},
          "content_type" => "text/csv"
        }
      ])

    assert %Result{content_type: "application/json", exchange: %{vars: %{"copy" => "{}"}}} =
             Runner.run_body(
               [to_var],
               :request_body,
               "{}",
               "application/json",
               Runner.exchange(@request)
             )

    at_path =
      pipeline(:on_receive, [
        %{
          "source" => %{"in" => "request_headers", "name" => "X-User-Id"},
          "target" => %{"in" => "request_body", "path" => "user"},
          "content_type" => "application/json"
        }
      ])

    assert %Result{body: ~s({"user":"42"}), content_type: "application/json"} =
             Runner.run_body(
               [at_path],
               :request_body,
               "{}",
               "text/plain",
               Runner.exchange(@request)
             )
  end

  test "a JSON value goes through the actions as JSON and comes back as JSON" do
    p =
      pipeline(:on_send, [
        %{
          "source" => %{"in" => "response_body", "path" => "user"},
          "target" => %{"in" => "vars", "name" => "user"},
          "actions" => [%{"action" => "json_remove", "field" => "password"}]
        }
      ])

    %Result{exchange: exchange} =
      Runner.run_body(
        [p],
        :response_body,
        ~s({"user":{"name":"ann","password":"x"}}),
        nil,
        Runner.exchange(@request)
      )

    assert %Jason.OrderedObject{values: [{"name", "ann"}]} = exchange.vars["user"]
  end

  test "a source that is not there skips the step and says so" do
    p =
      pipeline(:on_receive, [
        %{
          "source" => %{"in" => "request_headers", "name" => "X-Missing"},
          "target" => %{"in" => "vars", "name" => "m"}
        }
      ])

    assert %Result{
             status: :cont,
             message: request,
             outcomes: [%{outcome: :skipped, summary: %{reason: reason}}]
           } = Runner.run_request(p, @request)

    assert reason == "the request header X-Missing is not there"
    refute Map.has_key?(request, :pipeline_vars)
  end

  test "a step without source or target changes its body as it always has" do
    p =
      pipeline(:on_receive, [
        %{"actions" => [%{"action" => "append", "value" => "!"}]}
      ])

    assert %Result{body: "x!", outcomes: [[%{outcome: :applied}]], content_type: nil} =
             Runner.run_body([p], :request_body, "x")
  end

  test "writing a body by path into a body that is not JSON fails the step, and the pipeline" do
    p =
      pipeline(:on_receive, [
        %{
          "source" => %{"in" => "query", "name" => "page"},
          "target" => %{"in" => "request_body", "path" => "page"}
        }
      ])

    capture_log(fn ->
      assert %Result{status: :error, body: "plain", outcomes: [[%{outcome: :failed}]]} =
               Runner.run_body([p], :request_body, "plain", nil, Runner.exchange(@request))
    end)
  end

  # `writes_url: true`: a request step may write the URL, the Host header
  # following a new host (`Pipelines.Runner`).
  test "a request step writes a part of the URL" do
    p =
      pipeline(:on_receive, [
        %{
          "source" => %{"in" => "request_headers", "name" => "X-User-Id"},
          "target" => %{"in" => "url", "name" => "path"},
          "actions" => [%{"action" => "prepend", "value" => "/users/"}]
        }
      ])

    request = Map.merge(@request, %{scheme: "http", host: "h", port: 80, path: "/p"})

    assert %Result{status: :cont, message: message} = Runner.run_request(p, request)
    assert message.path == "/users/42"
    assert message.url == "http://h/users/42?page=2"
  end

  test "a step that reads the request body cannot write the URL" do
    assert {:error, ["a step that reads the request body cannot write the URL path" <> _]} =
             Transform.init(%{
               "direction" => "request",
               "source" => %{"in" => "request_body", "path" => "id"},
               "target" => %{"in" => "url", "name" => "path"}
             })
  end

  test "an action's value takes ${…} references, resolved as the step runs" do
    p =
      pipeline(:on_receive, [
        %{
          "source" => %{"in" => "request_headers", "name" => "X-User-Id"},
          "target" => %{"in" => "vars", "name" => "user"},
          "actions" => [%{"action" => "append", "value" => "@${path}"}]
        }
      ])

    request = Map.put(@request, :path, "/p")
    assert %Result{exchange: %{vars: %{"user" => "42@/p"}}} = Runner.run_request(p, request)
  end
end
