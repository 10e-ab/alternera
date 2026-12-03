defmodule AlterneraProxy.Pipelines.RunnerJsonDocTest do
  @moduledoc """
  One JSON document per body, shared between the steps of an exchange:
  the first step that reads a path out of a body builds it
  (`Plugin.Location`), the runner keeps it in the exchange (`json_docs`)
  and puts it in the views of the steps after, for that very body only.
  The pipeline's `request_body_index` / `response_body_index` turns it
  off or builds it before the first body step, and the exchange notes
  how each body went (`body_index`) for the executions.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Plugin.Inputs
  alias AlterneraProxy.Plugin.JsonDoc
  alias AlterneraProxy.Plugin.Location

  @order_id %{in: :request_body, path: ["order", "id"]}
  @own_body %{in: :request_body, path: nil}

  # Reads `order.id` out of the request body and tells the test what it
  # read and whether its view carried a document for the body.
  defmodule PathReader do
    use AlterneraProxy.Plugin,
      sdk: 1,
      id: "json_doc_path_reader",
      name: "Path reader",
      description: "Reads order.id from the request body and tells the test."

    @impl true
    def settings_schema, do: []
    @impl true
    def init(settings), do: {:ok, settings}
    @impl true
    def describe(_settings), do: "path reader"
    @impl true
    def editor, do: __MODULE__

    @order_id %{in: :request_body, path: ["order", "id"]}

    @impl AlterneraProxy.Plugin
    def signature(_settings, derived),
      do: %{derived | reads: derived.reads ++ [%{location: @order_id, at: []}]}

    @impl true
    def call(inputs, %{test: pid}, context) do
      view = Map.get(context, :view, %{})
      body = view.request_body

      shared? =
        case Location.docs(view) do
          %{request_body: doc} -> JsonDoc.reads?(doc, body)
          _none -> false
        end

      send(pid, {:read, Inputs.read(inputs, @order_id), shared?})
      {:ok, []}
    end
  end

  # Replaces the request body with `opts.body`.
  defmodule BodyWriter do
    use AlterneraProxy.Plugin,
      sdk: 1,
      id: "json_doc_body_writer",
      name: "Body writer",
      description: "Replaces the request body."

    @impl true
    def settings_schema, do: []
    @impl true
    def init(settings), do: {:ok, settings}
    @impl true
    def describe(_settings), do: "body writer"
    @impl true
    def editor, do: __MODULE__

    @own_body %{in: :request_body, path: nil}

    @impl AlterneraProxy.Plugin
    def signature(_settings, derived),
      do: %{derived | writes: derived.writes ++ [%{location: @own_body, at: []}]}

    @impl true
    def call(_inputs, %{body: body}, _context), do: {:ok, [{@own_body, body}]}
  end

  # Reads `order.id` out of the request body, then fails the step.
  defmodule FailingReader do
    use AlterneraProxy.Plugin,
      sdk: 1,
      id: "json_doc_failing_reader",
      name: "Failing reader",
      description: "Reads order.id from the request body, then fails."

    @impl true
    def settings_schema, do: []
    @impl true
    def init(settings), do: {:ok, settings}
    @impl true
    def describe(_settings), do: "failing reader"
    @impl true
    def editor, do: __MODULE__

    @order_id %{in: :request_body, path: ["order", "id"]}

    @impl AlterneraProxy.Plugin
    def signature(_settings, derived),
      do: %{derived | reads: derived.reads ++ [%{location: @order_id, at: []}]}

    @impl true
    def call(inputs, _opts, _context) do
      _ = Inputs.read(inputs, @order_id)
      {:error, "cannot read order.id"}
    end
  end

  setup do
    dir = Path.join(System.tmp_dir!(), "runner_json_doc_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, dir: dir}
  end

  # A body over the 64 KiB a path read needs to go through a document.
  defp order(id) do
    pad = for i <- 1..3_000, do: %{"sku" => "s-#{i}", "qty" => i}
    Jason.encode!(%{"order" => %{"id" => id, "lines" => pad}})
  end

  defp step(module, n, opts) do
    step = Runner.prepare_with(module, %{}, "on_receive/#{n}", %{pipeline_name: "Docs"})
    %{step | id: "step-#{n}", opts: Map.merge(step.opts, Map.put(opts, :test, self()))}
  end

  defp readers(n), do: for(i <- 0..(n - 1), do: step(PathReader, i, %{}))

  # The request body, and so its document, is kept past its phase only for
  # a pipeline with a step that reads it later (`keeps_request_body?`);
  # `keep: false` runs the steps without one.
  defp run(steps, body, opts \\ []) do
    keep? = Keyword.get(opts, :keep, true)
    steps = Enum.map(steps, &Map.put(&1, :keeps_request_body?, keep?))

    pipeline = %{
      id: "00000000-0000-0000-0000-0000000000dd",
      name: "Docs",
      tenant_id: nil,
      on_receive: steps
    }

    # The pipeline's `request_body_index` (`Runner.json_index/2`).
    pipeline = Map.merge(pipeline, Keyword.get(opts, :index, %{}))
    exchange = Runner.exchange(nil)

    Runner.run_body(
      [pipeline],
      :request_body,
      body,
      Keyword.get(opts, :content_type, "application/json"),
      exchange
    )
  end

  defp file_body(dir, bytes) do
    path = Path.join(dir, "held-#{System.unique_integer([:positive])}")
    File.write!(path, bytes)
    {:file, path, byte_size(bytes)}
  end

  test "the first step that reads a path builds the document; the next reads through it" do
    body = order(7)
    result = run(readers(2), body)

    assert_received {:read, {:ok, 7}, false}
    assert_received {:read, {:ok, 7}, true}
    assert result.status == :cont
    assert %{request_body: doc} = result.exchange.json_docs
    assert JsonDoc.reads?(doc, result.body)
    assert result.exchange.body_index == %{request: %{setting: "auto", built: "json"}}
  end

  test "a spooled body's document is kept on the file, read in memory by the next step",
       %{dir: dir} do
    body = file_body(dir, order(8))
    result = run(readers(3), body)

    assert_received {:read, {:ok, 8}, false}
    assert_received {:read, {:ok, 8}, true}
    assert_received {:read, {:ok, 8}, true}
    assert result.body == body
    assert JsonDoc.reads?(result.exchange.json_docs.request_body, body)
  end

  test "a body a step replaced is read anew, and the old document is dropped" do
    [first, last] = readers(2)
    writer = step(BodyWriter, 5, %{body: order(9)})
    result = run([first, writer, %{last | id: "step-6", path: "on_receive/6"}], order(7))

    assert_received {:read, {:ok, 7}, false}
    assert_received {:read, {:ok, 9}, false}
    assert JsonDoc.reads?(result.exchange.json_docs.request_body, order(9))
  end

  test "a request body not kept past its phase leaves its document behind" do
    result = run(readers(2), order(7), keep: false)

    assert_received {:read, {:ok, 7}, false}
    assert_received {:read, {:ok, 7}, true}
    assert result.exchange.json_docs == %{}
  end

  test "request_body_index off keeps no document" do
    result = run(readers(2), order(7), index: %{request_body_index: "off"})

    assert_received {:read, {:ok, 7}, false}
    assert_received {:read, {:ok, 7}, false}
    assert result.exchange.json_docs == %{}
    assert result.exchange.body_index == %{request: %{setting: "off", built: "none"}}
  end

  test "request_body_index always builds it before the first body step" do
    result = run(readers(1), order(7), index: %{request_body_index: "always"})
    assert_received {:read, {:ok, 7}, true}
    assert %{request_body: _doc} = result.exchange.json_docs
    assert result.exchange.body_index == %{request: %{setting: "always", built: "json"}}

    # Only for a body that says it is JSON.
    result =
      run(readers(1), order(7),
        index: %{request_body_index: "always"},
        content_type: "text/plain"
      )

    assert_received {:read, {:ok, 7}, false}
    assert %{request_body: _doc} = result.exchange.json_docs
  end

  test "request_body_index always runs the steps on an empty body that says it is JSON" do
    for body <- ["", "  \r\n"] do
      result = run(readers(2), body, index: %{request_body_index: "always"})

      assert result.error == nil
      assert_received {:read, {:error, "the body is not JSON"}, _}
      assert_received {:read, {:error, "the body is not JSON"}, _}
      assert result.exchange.body_index == %{request: %{setting: "always", built: "not_json"}}
    end
  end

  # The step that failed goes on from the frame before it, but the body
  # was scanned all the same: the record says what the scan found.
  test "request_body_index always records the verdict of a step that then failed" do
    result =
      run([step(FailingReader, 0, %{})], ~s({"order":{"id":7),
        index: %{request_body_index: "always"}
      )

    assert result.error != nil
    assert result.exchange.body_index == %{request: %{setting: "always", built: "not_json"}}
  end

  # The response phase starts afresh (`fresh_phase/1`) but keeps what the
  # request phase noted, and a response step's read of the request body
  # counts for the request side.
  test "the response phase keeps the request side's record and adds its own reads to it" do
    request = run(readers(1), order(7))
    assert_received {:read, {:ok, 7}, _shared?}
    assert request.exchange.body_index.request == %{setting: "auto", built: "json"}

    response = fn exchange, on_send ->
      pipeline =
        Runner.prepare_pipeline(
          %{id: "p", name: "Docs", on_receive: [], on_send: on_send, on_error: []},
          %{tenant_id: "t", pipeline_id: "p", pipeline_name: "Docs"}
        )

      Runner.run_body([pipeline], :response_body, ~s({"ok":true}), "application/json", exchange)
    end

    # Nothing on the response side reads the request: its record stands.
    append = %{
      "plugin" => "set",
      "settings" => %{
        "values" => [%{"to" => %{"in" => "response_body", "path" => "more"}, "value" => "1"}]
      }
    }

    result = response.(request.exchange, [append])
    assert result.exchange.body_index.request == %{setting: "auto", built: "json"}

    # A request phase that built nothing, then a response step that reads
    # a path of the request body: the request side records the index.
    request = run([step(BodyWriter, 0, %{})], order(8))
    assert request.exchange.body_index.request == %{setting: "auto", built: "none"}

    copy = %{
      "plugin" => "set",
      "settings" => %{
        "values" => [
          %{
            "to" => %{"in" => "response_body", "path" => "seen"},
            "from" => %{"in" => "request_body", "path" => "order.id"}
          }
        ]
      }
    }

    result = response.(request.exchange, [copy])
    assert Jason.decode!(result.body)["seen"] == 8
    assert result.exchange.body_index.request == %{setting: "auto", built: "json"}
    assert %{setting: "auto"} = result.exchange.body_index.response
  end

  test "the strongest setting of the matched pipelines applies: always, then off, then auto" do
    pipelines = fn values -> Enum.map(values, &%{request_body_index: &1}) end

    assert Runner.json_index(pipelines.(["auto", "off", "always"]), :request_body) == :always
    assert Runner.json_index(pipelines.(["auto", "off"]), :request_body) == :off
    assert Runner.json_index(pipelines.(["auto", nil]), :request_body) == :auto
    assert Runner.json_index([%{"response_body_index" => "off"}], :response_body) == :off
    # One side's setting is not the other's.
    assert Runner.json_index(pipelines.(["always"]), :response_body) == :auto
  end

  test "request_body_index always keeps a body that is not JSON as such, and scans it once" do
    body = String.duplicate("not json ", 10_000)

    result = run(readers(2), body, index: %{request_body_index: "always"})

    # Kept as a verdict on these very bytes, which the second step's check
    # finds before it would scan again.
    assert result.exchange.json_docs == %{request_body: {:not_json, {:inline, body}}}
    assert result.exchange.body_index == %{request: %{setting: "always", built: "not_json"}}

    # Both steps' views carry the verdict, so each read answers without a
    # scan of its own.
    assert_received {:read, {:error, "the body is not JSON"}, true}
    assert_received {:read, {:error, "the body is not JSON"}, true}
  end

  test "a small body is decoded whole and keeps no document" do
    result = run(readers(2), ~s({"order": {"id": 3}}))

    assert_received {:read, {:ok, 3}, false}
    assert_received {:read, {:ok, 3}, false}
    assert result.exchange.json_docs == %{}
  end

  test "Location reads through a view's document without building one" do
    body = order(4)
    {:ok, doc} = JsonDoc.open(body)

    view =
      %{Location.empty_view() | request_body: body} |> Map.put(:json_docs, %{request_body: doc})

    _left_over = JsonDoc.take_built()

    assert Location.read(@order_id, view) == {:ok, 4}
    assert JsonDoc.take_built() == %{}

    # One for other bytes is not used, and the read builds its own; it is
    # noted for the host only in a view the host built (`:json_index`).
    other = %{view | request_body: order(5)}
    assert Location.read(@order_id, other) == {:ok, 5}
    assert JsonDoc.take_built() == %{}

    hosted = Map.put(other, :json_index, %{request_body: :auto, response_body: :auto})
    assert Location.read(@order_id, hosted) == {:ok, 5}
    assert %{request_body: built} = JsonDoc.take_built()
    assert JsonDoc.reads?(built, order(5))
    assert {:ok, ^body} = Location.read(@own_body, view)
  end
end
