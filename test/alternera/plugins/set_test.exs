defmodule Alternera.Plugins.SetTest do
  @moduledoc """
  A Set step: rows that each write one place, from another place or from a
  value of their own, in order, in the phase its rows need.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.Runner.Result
  alias Alternera.Pipelines.SecretParts
  alias Alternera.Pipelines.Step
  alias Alternera.Pipelines.VarRefs
  alias Alternera.Plugin.CallAdapter
  alias Alternera.Plugin.Location
  alias Alternera.Plugins.Set

  defp header(name), do: %{"in" => "request_headers", "name" => name}
  defp var(name), do: %{"in" => "vars", "name" => name}
  defp body_field(path), do: %{"in" => "request_body", "path" => path}

  defp pipeline(section, rows, step \\ %{}) do
    Map.merge(
      %{id: "p", name: "t", tenant_id: nil},
      Runner.prepare(%{
        section => [Map.merge(%{"plugin" => "set", "settings" => %{"values" => rows}}, step)]
      })
    )
  end

  defp init(direction, rows), do: Set.init(%{"direction" => direction, "values" => rows})

  defp opts(direction, rows) do
    {:ok, opts} = init(direction, rows)
    opts
  end

  # What the step's shape answers (`Plugin.CallAdapter`): a `call/3` plugin's
  # phases and flags come from its signature, not from callbacks of its own.
  defp shape(direction, rows),
    do: CallAdapter.extras(Set, %{"direction" => direction, "values" => rows})

  defp needs(direction, rows),
    do: CallAdapter.requirements(Set, opts(direction, rows), shape(direction, rows))

  defp flag(name, direction, rows),
    do: CallAdapter.flag(Set, name, opts(direction, rows), shape(direction, rows))

  @request %{headers: %{"X-User-Id" => "42"}, query_string: "page=2", url: "http://h/p?page=2"}

  test "a new Set step starts with go on; a stored one without a policy fails" do
    assert Step.initial_policy("set") == "continue"
    assert Step.initial_policy("transform") == "fail"

    # Set steps saved before they started with go on keep failing.
    assert Step.policy(%{"plugin" => "set"}) == "fail"

    assert {:ok, %{"on_error" => "continue"}} =
             Step.normalize(%{"plugin" => "set", "settings" => %{}, "on_error" => "continue"})

    assert {:ok, normalized} =
             Step.normalize(%{"plugin" => "set", "settings" => %{}, "on_error" => "fail"})

    refute Map.has_key?(normalized, "on_error")
  end

  test "raises/1 names missing_value while a From row has no If missing" do
    assert Set.raises(%{"values" => [%{"to" => header("X-A"), "from" => header("X-B")}]}) ==
             ["missing_value"]

    assert Set.raises(%{
             "values" => [%{"to" => header("X-A"), "from" => header("X-B"), "default" => ""}]
           }) == []

    assert Set.raises(%{"values" => [%{"to" => header("X-A"), "value" => "a"}]}) == []

    assert Set.raises(%{"values" => [%{"to" => var("a"), "from" => body_field("a")}]}) ==
             ["missing_value", "unreadable_value"]
  end

  describe "init/1" do
    test "takes a from row and a value row" do
      assert {:ok, %{rows: [_, _]}} =
               init("request", [
                 %{"to" => var("id"), "from" => header("X-User-Id"), "default" => "none"},
                 %{"to" => header("X-Env"), "value" => "staging"}
               ])
    end

    test "a row has from or value, and only a from has a default" do
      assert {:error, ["Set value 1: from and value cannot be set together"]} =
               init("request", [
                 %{"to" => var("a"), "from" => header("A"), "value" => "x"}
               ])

      assert {:error, ["Set value 1: from or value is required"]} =
               init("request", [%{"to" => var("a")}])

      assert {:error, ["Set value 2: default needs from"]} =
               init("request", [
                 %{"to" => var("a"), "value" => "x"},
                 %{"to" => var("b"), "value" => "x", "default" => "y"}
               ])
    end

    test "null is no value" do
      assert {:error, ["Set value 1: value must not be null"]} =
               init("request", [%{"to" => var("a"), "value" => nil}])
    end

    test "a row needs a place, and the direction bounds it" do
      assert {:error, ["Set value 1: to is required"]} =
               init("request", [%{"value" => "x"}])

      assert {:error,
              ["Set value 1: to: a response step cannot write the request header X-A" <> _]} =
               init("response", [%{"to" => header("X-A"), "value" => "x"}])

      assert {:error, ["Set value 1: from: a request step cannot read the response body" <> _]} =
               init("request", [%{"to" => var("a"), "from" => %{"in" => "response_body"}}])
    end

    test "a header goes to a whole variable" do
      assert {:error, ["Set value 1: a header goes to a whole variable" <> _]} =
               init("request", [
                 %{
                   "to" => %{"in" => "vars", "name" => "a", "path" => "b"},
                   "from" => header("Authorization")
                 }
               ])
    end

    test "refuses what a body phase cannot write, naming the row" do
      assert {:error, ["Set value 2: the query parameter page cannot be written" <> _]} =
               init("request", [
                 %{"to" => body_field("a"), "value" => "x"},
                 %{"to" => %{"in" => "query", "name" => "page"}, "value" => "1"}
               ])

      assert {:error, ["Set value 1: the response status cannot be written" <> _]} =
               init("response", [
                 %{"to" => %{"in" => "response_status"}, "value" => 201},
                 %{"to" => %{"in" => "response_body", "path" => "a"}, "value" => "x"}
               ])
    end

    test "the query and the status go on without a body row" do
      assert {:ok, _} =
               init("request", [%{"to" => %{"in" => "query", "name" => "p"}, "value" => "1"}])

      assert {:ok, _} =
               init("response", [%{"to" => %{"in" => "response_status"}, "value" => 201}])
    end

    test "unknown keys and a shape that is not a list are refused" do
      assert {:error, ["nope is not a setting"]} =
               Set.init(%{"direction" => "request", "nope" => 1})

      assert {:error, ["values must be a list"]} = init("request", %{})

      assert {:error, ["Set value 1: nope is not a setting"]} =
               init("request", [%{"to" => var("a"), "value" => "x", "nope" => 1}])
    end

    test "a limit on the rows and on a value" do
      rows = List.duplicate(%{"to" => var("a"), "value" => "x"}, 65)
      assert {:error, ["values must hold at most 64 items"]} = init("request", rows)

      big = String.duplicate("x", 65_537)

      assert {:error, ["Set value 1: value must be at most 65536 bytes as JSON"]} =
               init("request", [%{"to" => var("a"), "value" => big}])
    end
  end

  describe "load/1" do
    test "a kept row's template is named by its stored index, after a skipped row" do
      settings = %{
        "direction" => "request",
        "values" => [
          %{"value" => "lost"},
          %{"to" => var("b"), "value" => "${path}"}
        ]
      }

      assert {:ok, %{rows: [row]}, [skipped]} = Set.load(settings)
      assert skipped =~ "Set value 1"
      assert row.value == {:template, ["values", 1, "value"]}
    end
  end

  describe "phases" do
    test "no rows runs in its side's head phase, as a step that touches nothing does" do
      assert needs("request", []) == [:request]
      assert needs("response", []) == [:response]
    end

    test "a step off the body runs in the head phase" do
      assert needs("request", [%{"to" => header("A"), "value" => "x"}]) == [:request]
    end

    test "one row on the body moves the step to the body phase" do
      rows = [
        %{"to" => header("A"), "value" => "x"},
        %{"to" => var("b"), "from" => body_field("b")}
      ]

      assert needs("request", rows) == [:request_body]
    end

    test "writing only variables off the body is neutral" do
      assert flag(:neutral?, "request", [%{"to" => var("a"), "value" => "x"}])
      refute flag(:neutral?, "request", [%{"to" => header("A"), "value" => "x"}])
      refute flag(:neutral?, "request", [%{"to" => var("a"), "from" => body_field("a")}])
    end

    test "a neutral step that reads a step output follows, by a location or a template" do
      steps = %{"in" => "steps", "id" => "a", "output" => "body"}

      assert flag(:follows?, "request", [%{"to" => var("a"), "from" => steps}])
      assert flag(:follows?, "request", [%{"to" => var("a"), "value" => "${steps.a.body}"}])

      assert flag(:follows?, "request", [
               %{"to" => var("a"), "from" => header("A"), "default" => "${steps.a.body}"}
             ])

      refute flag(:follows?, "request", [%{"to" => var("a"), "value" => "x"}])
    end

    test "writing an outer pipeline parameter from a step output follows, as a Script does" do
      steps = %{"in" => "steps", "id" => "a", "output" => "outputs", "key" => "hello"}
      rows = [%{"to" => %{"in" => "outer", "name" => "hello"}, "from" => steps}]

      assert flag(:neutral?, "response", rows)
      assert flag(:follows?, "response", rows)
    end

    test "an answer step that makes the response from a step output follows" do
      steps = %{"in" => "steps", "id" => "a", "output" => "body"}

      assert flag(:follows?, "answer", [%{"to" => %{"in" => "response_body"}, "from" => steps}])
    end

    test "a response step reading the request body keeps it" do
      rows = [%{"to" => %{"in" => "response_headers", "name" => "X"}, "from" => body_field("a")}]
      assert flag(:keeps_request_body?, "response", rows)
      assert needs("response", rows) == [:response]
    end
  end

  describe "running" do
    test "a header, a variable and a query parameter in the head phase" do
      p =
        pipeline(:on_receive, [
          %{"to" => header("X-Env"), "value" => "staging"},
          %{"to" => var("user"), "from" => header("X-User-Id")},
          %{"to" => %{"in" => "query", "name" => "page"}, "value" => "3"}
        ])

      %Result{status: :cont, message: request, outcomes: [outcome]} =
        Runner.run_request(p, @request)

      assert request.headers["X-Env"] == "staging"
      assert request.query_string == "page=3"
      assert request.pipeline_vars["user"] == "42"
      assert outcome.outcome == :applied
    end

    test "a head write and a body write from one step, in the body phase" do
      p =
        pipeline(:on_receive, [
          %{"to" => header("X-Env"), "value" => "staging"},
          %{"to" => body_field("user.id"), "from" => header("X-User-Id")}
        ])

      ex = Runner.exchange(@request)

      %Result{body: body, exchange: exchange} =
        Runner.run_body([p], :request_body, ~s({"a":1}), "application/json", ex)

      assert Jason.decode!(body) == %{"a" => 1, "user" => %{"id" => "42"}}
      assert exchange.request.headers["X-Env"] == "staging"
    end

    # The step's view holds no request head, so it refuses the header row
    # that the runner writes as the body's Content-Type: the rows after it
    # still run and the runner writes them all.
    test "a row the step's view refuses but the runner takes keeps the rows after it" do
      p =
        pipeline(:on_receive, [
          %{"to" => header("Content-Type"), "value" => "application/x-test"},
          %{"to" => body_field("a"), "value" => "changed"},
          %{"to" => var("after"), "value" => "yes"}
        ])

      %Result{
        status: :cont,
        body: body,
        content_type: type,
        exchange: exchange,
        outcomes: [[out]]
      } =
        Runner.run_body(
          [p],
          :request_body,
          ~s({"a":"orig"}),
          "application/json",
          Runner.exchange(nil)
        )

      assert Jason.decode!(body) == %{"a" => "changed"}
      assert type == "application/x-test"
      assert exchange.vars["after"] == "yes"

      assert out.summary.set == [
               "request header Content-Type",
               "request body at a",
               "variable after"
             ]
    end

    test "a JSON value keeps its type in a body field and a variable" do
      p = pipeline(:on_receive, [%{"to" => body_field("n"), "value" => %{"a" => [1, true]}}])

      %Result{body: body} =
        Runner.run_body([p], :request_body, "{}", nil, Runner.exchange(@request))

      assert Jason.decode!(body) == %{"n" => %{"a" => [1, true]}}
    end

    test "rows run in order, each seeing what the ones before wrote" do
      p =
        pipeline(:on_receive, [
          %{"to" => var("id"), "from" => header("X-User-Id")},
          %{"to" => var("label"), "value" => "user-${var.id}"},
          %{"to" => header("X-Label"), "from" => var("label")}
        ])

      %Result{message: request} = Runner.run_request(p, @request)

      assert request.headers["X-Label"] == "user-42"
    end

    test "a later row wins over an earlier one" do
      p =
        pipeline(:on_receive, [
          %{"to" => header("X-A"), "value" => "one"},
          %{"to" => header("X-A"), "value" => "two"}
        ])

      %Result{message: request} = Runner.run_request(p, @request)

      assert request.headers["X-A"] == "two"
    end

    test "a default stands in for what is not there" do
      p =
        pipeline(:on_receive, [
          %{"to" => header("X-A"), "from" => header("X-Nope"), "default" => "fallback"}
        ])

      %Result{message: request} = Runner.run_request(p, @request)

      assert request.headers["X-A"] == "fallback"
    end

    test "a row with nothing to read fails the step with missing_value, nothing written" do
      p =
        pipeline(
          :on_receive,
          [
            %{"to" => header("X-B"), "value" => "b"},
            %{"to" => header("X-A"), "from" => header("X-Nope")}
          ],
          %{"on_error" => "fail"}
        )

      capture_log(fn ->
        assert %Result{status: :error, outcomes: [outcome]} = Runner.run_request(p, @request)
        assert %{outcome: :failed, error_type: "missing_value"} = outcome
        assert outcome.error =~ "the request header X-Nope is not there"
      end)
    end

    test "a step that goes on (as a new one does) writes nothing" do
      p =
        pipeline(
          :on_receive,
          [
            %{"to" => header("X-B"), "value" => "b"},
            %{"to" => header("X-A"), "from" => header("X-Nope")}
          ],
          %{"on_error" => "continue"}
        )

      capture_log(fn ->
        assert %Result{status: :cont, message: request, outcomes: [%{outcome: :failed}]} =
                 Runner.run_request(p, @request)

        refute Map.has_key?(request.headers, "X-B")
      end)
    end

    test "a step stored without a policy fails, as Set steps saved before did" do
      p = pipeline(:on_receive, [%{"to" => header("X-A"), "from" => header("X-Nope")}])

      capture_log(fn ->
        assert %Result{status: status} = Runner.run_request(p, @request)
        refute status == :cont
      end)
    end

    test "a row with If missing writes it and does not fail" do
      p =
        pipeline(:on_receive, [
          %{"to" => header("X-A"), "from" => header("X-Nope"), "default" => "fallback"}
        ])

      %Result{message: request, outcomes: [outcome]} = Runner.run_request(p, @request)

      assert request.headers["X-A"] == "fallback"
      assert outcome.outcome == :applied
    end

    test "a variable written from a header is marked as that header" do
      p = pipeline(:on_receive, [%{"to" => var("user"), "from" => header("X-User-Id")}])

      %Result{outcomes: [outcome]} = Runner.run_request(p, @request)

      assert outcome.summary.header_vars == %{"user" => "x-user-id"}
    end

    test "a body path into a body that is not JSON fails the step" do
      p =
        pipeline(:on_receive, [
          %{"to" => var("a"), "from" => body_field("a")},
          %{"to" => header("X-B"), "value" => "b"}
        ])

      capture_log(fn ->
        %Result{outcomes: [[outcome]]} =
          Runner.run_body([p], :request_body, "not json", nil, Runner.exchange(@request))

        assert %{outcome: :failed, error_type: "unreadable_value"} = outcome
        assert outcome.error =~ "the body is not JSON"
      end)
    end

    test "a write that fails fails the step and leaves nothing written" do
      p =
        pipeline(
          :on_receive,
          [
            %{"to" => var("a"), "value" => "x"},
            %{"to" => header("X-Bad"), "value" => "line\nbreak"},
            %{"to" => var("b"), "value" => "y"}
          ],
          %{"on_error" => "fail"}
        )

      capture_log(fn ->
        assert %Result{status: :error, outcomes: [%{outcome: :failed}]} =
                 Runner.run_request(p, @request)
      end)
    end

    test "a variable over the floor but within the tenant's cap passes the step's own copy" do
      big = String.duplicate("x", 70_000)

      rows = [
        %{"to" => var("big"), "from" => header("X-Big")},
        %{"to" => header("X-Next"), "value" => "after"}
      ]

      {:ok, opts} = Set.init(%{"direction" => "request", "values" => rows})

      view = %{
        Location.empty_view()
        | request: %{headers: %{"X-Big" => big}}
      }

      shape = CallAdapter.extras(Set, %{"direction" => "request", "values" => rows})

      assert {:cont, _message, %{writes: [_, _]}} =
               CallAdapter.run(Set, :request, %{}, opts, shape, %{view: view})
    end
  end

  describe "analysis" do
    test "a to is a write and a from is a read" do
      sections = %{
        "before" => [
          %{
            "plugin" => "set",
            "settings" => %{"values" => [%{"to" => var("out"), "from" => var("in")}]}
          }
        ]
      }

      assert VarRefs.writes(sections) == ["out"]
      assert VarRefs.reads(sections) == ["in"]
    end

    test "a template in a value is a read, and a step's output too" do
      sections = %{
        "before" => [
          %{
            "plugin" => "set",
            "settings" => %{
              "values" => [%{"to" => var("out"), "value" => "${var.in} ${steps.a.body}"}]
            }
          }
        ]
      }

      assert VarRefs.reads(sections) == ["in"]
      assert %{reads: ["a.body"]} = VarRefs.step_reads(sections)
    end

    test "secret parts are the places the rows write" do
      settings = %{
        "values" => [
          %{"to" => header("A"), "value" => "{{secret.KEY}}"},
          %{"to" => var("b"), "value" => "x"},
          %{"to" => %{"in" => "response_status"}, "value" => 200}
        ]
      }

      secret = %{plain: [], secret: ["KEY"]}

      assert %{writes: [:request_headers, :variables]} =
               SecretParts.of("set", settings, "request", secret)
    end

    test "templates are the text values and defaults, secrets allowed" do
      assert Set.templates(%{
               "values" => [
                 %{"to" => var("a"), "value" => "{{secret.KEY}}"},
                 %{"to" => var("b"), "from" => header("B"), "default" => "${var.c}"},
                 %{"to" => var("c"), "value" => %{"json" => "{{NOT}}"}}
               ]
             }) == [{"{{secret.KEY}}", :secret}, {"${var.c}", :secret}]
    end
  end

  test "describes a step" do
    assert Set.describe(%{"values" => [%{"to" => header("X-A"), "value" => "x"}]}) ==
             "Set the request header X-A to x"

    assert Set.describe(%{"values" => [%{"to" => var("a"), "from" => header("X-A")}]}) ==
             "Set the variable a from the request header X-A"

    assert Set.describe(%{"values" => [%{}, %{}]}) == "Set 2 values"
    assert Set.describe(%{}) == "Sets nothing"
  end
end
