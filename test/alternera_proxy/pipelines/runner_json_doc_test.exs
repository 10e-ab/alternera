defmodule AlterneraProxy.Pipelines.RunnerJsonDocTest do
  @moduledoc """
  One JSON document per body, shared between the steps of an exchange:
  the first step that reads a path out of a body builds it
  (`Plugin.Location`), the runner keeps it in the exchange (`json_docs`)
  and puts it in the views of the steps after, for that very body only.
  A Configuration step's `request_body_index` / `response_body_index`
  turns it off or builds it before the first body step.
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

    exchange =
      Map.put(Runner.exchange(nil), :directives, Keyword.get(opts, :directives, %{}))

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
    result = run(readers(2), order(7), directives: %{request_body_index: :off})

    assert_received {:read, {:ok, 7}, false}
    assert_received {:read, {:ok, 7}, false}
    assert result.exchange.json_docs == %{}
  end

  test "request_body_index always builds it before the first body step" do
    result = run(readers(1), order(7), directives: %{request_body_index: :always})
    assert_received {:read, {:ok, 7}, true}
    assert %{request_body: _doc} = result.exchange.json_docs

    # Only for a body that says it is JSON.
    result =
      run(readers(1), order(7),
        directives: %{request_body_index: :always},
        content_type: "text/plain"
      )

    assert_received {:read, {:ok, 7}, false}
    assert %{request_body: _doc} = result.exchange.json_docs
  end

  test "request_body_index always keeps a body that is not JSON as such, and scans it once" do
    body = String.duplicate("not json ", 10_000)

    result = run(readers(2), body, directives: %{request_body_index: :always})

    # Kept as a verdict on these very bytes, which the second step's check
    # finds before it would scan again.
    assert result.exchange.json_docs == %{request_body: {:not_json, {:inline, body}}}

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
