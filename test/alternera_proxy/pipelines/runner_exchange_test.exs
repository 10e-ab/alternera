defmodule AlterneraProxy.Pipelines.RunnerExchangeTest do
  @moduledoc """
  The exchange a step reads and writes (`AlterneraProxy.Plugin`, "The
  exchange"): only a step whose signature touches it gets the view; its
  `writes` go through
  `Plugin.Location`, checked against the phase's direction; variables
  carry from step to step, pipeline to pipeline and phase to phase; a
  refused write fails the step and undoes its result.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias AlterneraProxy.Pipelines.OutboundCall
  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.Runner.Result
  alias AlterneraProxy.Plugin.Location

  # Copies its source to its target, in the phase its settings name: its
  # schema's roles give its signature the source to read and the target to
  # write, on the side of its section (`directional: true`); a body phase
  # adds a read of its own body.
  defmodule Copy do
    use AlterneraProxy.Plugin,
      id: "test-copy",
      name: "Copy",
      description: "Copies a location to another.",
      directional: true

    alias AlterneraProxy.Plugin.Inputs
    alias AlterneraProxy.Plugin.Location

    @impl true
    def settings_schema,
      do: [
        %{key: "source", type: :map, required: true, description: "Read.", role: :location},
        %{key: "target", type: :map, required: true, description: "Written.", role: :target}
      ]

    @impl true
    def init(%{"phase" => phase, "source" => source, "target" => target}) do
      # `direction` is the section's (`directional: true`), as the runner sets it.
      {:ok, source} = Location.parse(source)
      {:ok, target} = Location.parse(target)
      {:ok, %{phase: String.to_existing_atom(phase), source: source, target: target}}
    end

    @impl true
    def signature(%{"phase" => phase}, derived) when phase in ["request_body", "response_body"] do
      own = %{in: Location.own_body(derived.direction), path: nil}
      %{derived | reads: derived.reads ++ [%{location: own, at: []}]}
    end

    def signature(_settings, derived), do: derived

    @impl true
    def call(inputs, opts, _context) do
      value =
        case Inputs.read(inputs, opts.source) do
          {:ok, value} -> value
          _missing -> nil
        end

      {:ok, [{opts.target, value}]}
    end

    @impl true
    def editor, do: nil

    @impl true
    def describe(_settings), do: "copy"
  end

  # Reads nothing of the exchange: it must not get a view.
  defmodule Blind do
    use AlterneraProxy.Plugin,
      id: "test-blind",
      name: "Blind",
      description: "Records whether it got a view."

    @impl true
    def init(_settings), do: {:ok, %{}}

    @impl true
    def call(_inputs, _opts, context),
      do:
        {:ok, [],
         %{
           view?: Map.has_key?(context, :view),
           parent: OutboundCall.context_fields(context).parent_exchange_id
         }}

    @impl true
    def editor, do: nil

    @impl true
    def describe(_settings), do: "blind"
  end

  defp copy(phase, source, target) do
    direction = if phase in ["request", "request_body"], do: "request", else: "response"

    {Copy, %{"phase" => phase, "source" => source, "target" => target, "direction" => direction}}
  end

  # Each step goes to the section of its phase; every step continues on a
  # failure, so a refused write shows as a failed outcome and nothing else.
  defp pipeline(steps) do
    {request, response} =
      Enum.split_with(steps, fn {_module, settings} ->
        Map.get(settings, "phase") in [nil, "request", "request_body"]
      end)

    %{
      id: "p",
      name: "x",
      tenant_id: nil,
      on_receive: prepare_all(request, "on_receive"),
      on_send: prepare_all(response, "on_send")
    }
  end

  defp prepare_all(steps, section) do
    steps
    |> Enum.with_index()
    |> Enum.map(fn {{module, settings}, index} ->
      Runner.prepare_with(module, settings, "#{section}/#{index}", %{pipeline_name: "x"}, nil,
        policy: :continue
      )
    end)
  end

  defp header(name), do: %{"in" => "request_headers", "name" => name}
  defp var(name), do: %{"in" => "vars", "name" => name}

  @request %{
    headers: %{"X-User" => "ann"},
    query_string: "page=2",
    url: "http://h/p?page=2"
  }

  test "a request step sets a variable the next step and the next pipeline read" do
    first = pipeline([copy("request", header("X-User"), var("user"))])
    second = pipeline([copy("request", var("user"), %{"in" => "query", "name" => "u"})])

    %Result{message: request, outcomes: [outcome]} = Runner.run_request(first, @request)
    assert request.pipeline_vars == %{"user" => "ann"}
    assert outcome.vars == %{"user" => "ann"}

    %Result{message: request} = Runner.run_request(second, request)
    assert request.query_string == "page=2&u=ann"
    assert request.url == "http://h/p?page=2&u=ann"

    exchange = Runner.exchange(request)
    assert exchange.vars == %{"user" => "ann"}
    refute Map.has_key?(exchange.request, :pipeline_vars)
  end

  test "only a step that asks for the exchange gets the view" do
    %Result{outcomes: [blind]} = Runner.run_request(pipeline([{Blind, %{}}]), @request)
    assert blind.summary == %{view?: false, parent: nil}
  end

  # `Plugin.Provisional.Outbound` records a plugin's call as a child of the
  # exchange whether or not the plugin asks for the view.
  test "a step without the view still gives its outbound call the exchange as parent" do
    request = Map.put(@request, :id, "exchange-1")
    %Result{outcomes: [blind]} = Runner.run_request(pipeline([{Blind, %{}}]), request)
    assert blind.summary == %{view?: false, parent: "exchange-1"}
  end

  test "the response phase reads the request and the variables, and sets variables" do
    request_phase = pipeline([copy("request", header("X-User"), var("user"))])
    %Result{message: request} = Runner.run_request(request_phase, @request)

    response_phase =
      pipeline([
        copy("response", var("user"), %{"in" => "response_headers", "name" => "X-Who"}),
        copy("response", %{"in" => "query", "name" => "page"}, var("page"))
      ])

    response = %{status: 200, headers: %{"Content-Type" => "text/plain"}}

    %Result{message: response, outcomes: [outcomes], exchange: exchange} =
      Runner.run_response([response_phase], response, Runner.exchange(request))

    assert response.headers["X-Who"] == "ann"
    assert Enum.map(outcomes, & &1.outcome) == [:applied, :applied]
    assert exchange.vars == %{"user" => "ann", "page" => "2"}
    assert exchange.response == response
  end

  # A name a step spelled is lower-cased once, when the step is prepared:
  # the runner's index of it goes from pipeline to pipeline in the
  # request's state, from phase to phase on the exchange, and to the door
  # in the Result. A stand-in entry shows a later run took the index it was
  # handed instead of lower-casing the name again.
  test "the index of spelled header names goes on to the next pipeline and phase" do
    first = pipeline([copy("request", header("X-User"), header("X-Copied"))])
    second = pipeline([copy("request", header("X-User"), header("X-Again"))])

    %Result{message: request, header_names: names} = Runner.run_request(first, @request)
    assert names == %{"x-user" => "X-User", "x-copied" => "X-Copied"}
    assert request.pipeline_state.header_names == names

    # The stand-in is trusted: a step of the second pipeline that read
    # `X-Copied` would not find it.
    handed =
      put_in(request.pipeline_state.header_names, %{
        "stand-in" => "X-Copied",
        "x-user" => "X-User"
      })

    %Result{message: request, header_names: names} = Runner.run_request(second, handed)
    assert request.headers["X-Again"] == "ann"
    assert names["stand-in"] == "X-Copied"
    refute Map.has_key?(names, "x-copied")

    exchange = Runner.exchange(request)
    assert exchange.request_header_names == names

    response_phase =
      pipeline([
        copy("response", header("X-Again"), %{"in" => "response_headers", "name" => "X-Who"})
      ])

    %Result{header_names: response_names, exchange: exchange} =
      Runner.run_response([response_phase], %{status: 200, headers: %{}}, exchange)

    assert response_names == %{"x-who" => "X-Who"}
    assert exchange.response_header_names == response_names
    assert exchange.request_header_names["stand-in"] == "X-Copied"
  end

  test "a response step may not write the request; the step fails and changes nothing" do
    steps = pipeline([copy("response", var("user"), header("X-User"))])
    exchange = %{Runner.exchange(@request) | vars: %{"user" => "bob"}}
    response = %{status: 200, headers: %{}}

    capture_log(fn ->
      assert %Result{
               message: ^response,
               outcomes: [[%{outcome: :failed, error: error}]],
               exchange: after_phase
             } =
               Runner.run_response([steps], response, exchange)

      assert Map.take(after_phase, [:vars, :request, :response]) ==
               Map.take(%{exchange | response: response}, [:vars, :request, :response])

      assert error =~ "a response step cannot write the request header X-User"
    end)
  end

  test "a body step writes a variable and its own head; the exchange carries both" do
    steps =
      pipeline([
        copy("request_body", %{"in" => "request_body", "path" => "id"}, var("id")),
        copy("request_body", var("id"), header("X-Id"))
      ])

    %Result{body: body, outcomes: [outcomes], exchange: exchange} =
      Runner.run_body(
        [steps],
        :request_body,
        ~s({"id":7}),
        "application/json",
        Runner.exchange(@request)
      )

    assert body == ~s({"id":7})
    assert Enum.map(outcomes, & &1.outcome) == [:applied, :applied]
    assert exchange.vars == %{"id" => 7}
    assert exchange.request.headers["X-Id"] == "7"
    assert exchange.request_body == nil
  end

  test "a body step writing its body by path changes the body" do
    steps =
      pipeline([
        copy("request_body", header("X-User"), %{"in" => "request_body", "path" => "user"})
      ])

    %Result{body: body} =
      Runner.run_body([steps], :request_body, ~s({"id":1}), nil, Runner.exchange(@request))

    assert body == ~s({"id":1,"user":"ann"})
  end

  test "a failed write undoes the step's body too" do
    steps =
      pipeline([copy("request_body", header("X-User"), %{"in" => "request_body", "path" => "a"})])

    capture_log(fn ->
      assert %Result{
               body: "not json",
               outcomes: [[%{outcome: :failed, error: error}]],
               content_type: nil
             } =
               Runner.run_body([steps], :request_body, "not json", nil, Runner.exchange(@request))

      assert error =~ "the body is not JSON"
    end)
  end

  test "the request body is kept for the response only when a step asks for it" do
    keeps =
      pipeline([
        copy("response_body", %{"in" => "request_body", "path" => "id"}, var("from_request"))
      ])

    plain = pipeline([copy("response_body", %{"in" => "response_body"}, var("r"))])

    refute Runner.keep_request_body?([plain])
    assert Runner.keep_request_body?([keeps])

    %Result{exchange: exchange} =
      Runner.run_body([keeps], :request_body, ~s({"id":3}), nil, Runner.exchange(@request))

    assert exchange.request_body == ~s({"id":3})

    %Result{exchange: exchange} =
      Runner.run_body([keeps], :response_body, "ok", nil, exchange)

    assert exchange.vars == %{"from_request" => 3}
  end

  test "variables stay within their limits" do
    steps = pipeline([copy("request", header("X-User"), var("new"))])
    full = Map.new(1..Location.max_vars(), &{"v#{&1}", &1})

    capture_log(fn ->
      %Result{message: request, outcomes: [outcome]} =
        Runner.run_request(steps, Map.put(@request, :pipeline_vars, full))

      assert outcome.outcome == :failed
      assert outcome.error =~ "at most #{Location.max_vars()} variables"
      assert request.pipeline_vars == full
    end)
  end
end
