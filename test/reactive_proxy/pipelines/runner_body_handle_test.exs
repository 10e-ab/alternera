defmodule ReactiveProxy.Pipelines.RunnerBodyHandleTest do
  @moduledoc """
  A body phase takes a `Pipelines.Body` handle as well as a binary. A
  file-backed body reaches a step as a binary, read inside the step's own
  process (never the exchange's), under a heap limit sized from the
  handle; a body no step changed comes back as the same handle, unread; a
  body a step changed comes back inline. The request body a response step
  reads through its view is read the same way.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias ReactiveProxy.Pipelines.Runner

  defmodule Probe do
    use ReactiveProxy.Plugin,
      id: "body_probe",
      name: "Body probe",
      description: "Tells the test where it ran and what it got.",
      feature: nil

    def init(settings), do: {:ok, settings}
    def requirements(_opts), do: [:request_body, :response_body]
    def exchange?(_opts), do: true

    def request_body(body, opts, context), do: probe(body, opts, context)
    def response_body(body, opts, context), do: probe(body, opts, context)

    defp probe(body, %{test: pid} = opts, context) do
      view = Map.get(context, :view, %{})

      send(
        pid,
        {:ran, self(), body,
         %{
           request_body: Map.get(view, :request_body),
           response_body: Map.get(view, :response_body)
         }}
      )

      case Map.get(opts, :append) do
        nil -> {:ok, body, %{}}
        suffix -> {:ok, body <> suffix, %{}}
      end
    end

    def editor, do: __MODULE__
    def describe(_settings), do: "body probe"
  end

  defmodule Hog do
    use ReactiveProxy.Plugin,
      id: "body_handle_hog",
      name: "Hog",
      description: "Allocates far past any step's memory limit.",
      feature: nil

    def init(_settings), do: {:ok, %{}}
    def requirements(_opts), do: [:request_body]

    def request_body(body, _opts, _context) do
      list = Enum.to_list(1..40_000_000)
      {:ok, body <> Integer.to_string(length(list)), %{}}
    end

    def editor, do: __MODULE__
    def describe(_settings), do: "hog"
  end

  setup do
    dir = Path.join(System.tmp_dir!(), "runner_body_handle_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, dir: dir}
  end

  defp file_body(dir, bytes) do
    path = Path.join(dir, "held-#{System.unique_integer([:positive])}")
    File.write!(path, bytes)
    {:file, path, byte_size(bytes)}
  end

  defp pipeline(sections) do
    Map.merge(
      %{id: "00000000-0000-0000-0000-0000000000bb", name: "Handles", tenant_id: nil},
      sections
    )
  end

  defp probe(opts, extra \\ %{}) do
    Map.merge(
      %{
        plugin: "body_probe",
        id: "probe-1",
        path: "on_receive/0",
        module: Probe,
        feature: nil,
        opts: Map.put(opts, :test, self()),
        error: nil,
        needs: [:request_body, :response_body],
        exchange?: true
      },
      extra
    )
  end

  @large :binary.copy("x", 70_000)

  describe "a file-backed body" do
    test "reaches the step as a binary, in a process of its own", %{dir: dir} do
      body = file_body(dir, @large)
      Runner.run_body([pipeline(%{on_receive: [probe(%{})]})], :request_body, body)

      assert_received {:ran, pid, seen, _view}
      refute pid == self()
      assert seen == @large
    end

    test "comes back as the same handle when no step changed it", %{dir: dir} do
      body = file_body(dir, @large)
      result = Runner.run_body([pipeline(%{on_receive: [probe(%{})]})], :request_body, body)
      assert result.status == :cont
      assert result.body == body
    end

    test "comes back inline when a step changed it", %{dir: dir} do
      body = file_body(dir, @large)

      result =
        Runner.run_body(
          [pipeline(%{on_receive: [probe(%{append: "!"})]})],
          :request_body,
          body
        )

      assert result.body == {:inline, @large <> "!"}
    end

    test "is read under a heap limit sized from the handle", %{dir: dir} do
      body = file_body(dir, @large)
      step = %{probe(%{}) | module: Hog, plugin: "body_handle_hog", needs: [:request_body]}

      capture_log(fn ->
        result = Runner.run_body([pipeline(%{on_receive: [step]})], :request_body, body)
        assert result.status == :error
        assert result.error.type == "memory_limit"
        assert result.body == body
      end)
    end

    test "is kept as a handle for the response when a step keeps the request body", %{dir: dir} do
      body = file_body(dir, @large)
      step = probe(%{}, %{keeps_request_body?: true})

      result = Runner.run_body([pipeline(%{on_receive: [step]})], :request_body, body)
      assert result.exchange.request_body == body
    end

    test "a response step reads a file-backed request body through its view as a binary",
         %{dir: dir} do
      request_body = file_body(dir, @large)
      exchange = %{Runner.exchange(nil) | request_body: request_body}
      step = probe(%{}, %{path: "on_send/0"})

      Runner.run_body(
        [pipeline(%{on_send: [step]})],
        :response_body,
        {:inline, "small"},
        nil,
        exchange
      )

      assert_received {:ran, pid, "small", %{request_body: seen}}
      assert seen == @large
      refute pid == self()
    end
  end

  describe "an inline body" do
    test "under 64 KiB runs the step in the exchange's process" do
      Runner.run_body([pipeline(%{on_receive: [probe(%{})]})], :request_body, {:inline, "small"})
      assert_received {:ran, pid, "small", _view}
      assert pid == self()
    end

    test "comes back as a handle when given as one" do
      result =
        Runner.run_body(
          [pipeline(%{on_receive: [probe(%{append: "!"})]})],
          :request_body,
          {:inline, "small"}
        )

      assert result.body == {:inline, "small!"}
    end

    test "given as a binary comes back as a binary" do
      result =
        Runner.run_body(
          [pipeline(%{on_receive: [probe(%{append: "!"})]})],
          :request_body,
          "small"
        )

      assert result.body == "small!"
    end
  end
end
