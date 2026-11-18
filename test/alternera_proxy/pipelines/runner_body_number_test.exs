defmodule AlterneraProxy.Pipelines.RunnerBodyNumberTest do
  @moduledoc """
  A body held past the exchange's number (`run_body/6`'s `number:`, a hold
  raised for a pipeline whose body steps all take handles) reaches every
  other pipeline as a body not held: under `"refuse"` the first step that
  holds it fails with the size refusal, under `"bypass"` its body steps are
  skipped, and under `"warn"` they run on it, each marked in its summary. An all-handle pipeline (`Runner.handles_only?/2`) takes it. A
  step that names neither a read nor a write of its phase's body gets it
  unread, and a body a step leaves as it was passes the cap.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Plugin.Inputs

  defmodule Loader do
    use AlterneraProxy.Plugin,
      sdk: 1,
      id: "number_loader",
      name: "Loader",
      description: "Reads its own body whole and tells the test."

    @own_body %{in: :request_body, path: nil}

    def settings_schema, do: []
    def init(settings), do: {:ok, settings}
    def describe(_settings), do: "loader"
    def editor, do: __MODULE__

    def signature(_settings, derived),
      do: %{derived | reads: derived.reads ++ [%{location: @own_body, at: []}]}

    def call(inputs, %{test: pid}, _context) do
      {:ok, body} = Inputs.read(inputs, @own_body)
      send(pid, {:loaded, self(), byte_size(body)})
      {:ok, []}
    end
  end

  defmodule Handles do
    use AlterneraProxy.Plugin,
      sdk: 1,
      id: "number_handles",
      name: "Handles",
      description: "Takes its own body as a handle and tells the test.",
      body_handles: true

    @own_body %{in: :request_body, path: nil}

    def settings_schema, do: []
    def init(settings), do: {:ok, settings}
    def describe(_settings), do: "handles"
    def editor, do: __MODULE__

    def signature(_settings, derived),
      do: %{derived | reads: derived.reads ++ [%{location: @own_body, at: []}]}

    def call(inputs, %{test: pid}, _context) do
      send(pid, {:handle, Inputs.read(inputs, @own_body)})
      {:ok, []}
    end
  end

  # Reads no body: placed in the body phase after the steps before it.
  defmodule Follower do
    use AlterneraProxy.Plugin,
      sdk: 1,
      id: "number_follower",
      name: "Follower",
      description: "Reads nothing and tells the test where it ran."

    def settings_schema, do: []
    def init(settings), do: {:ok, settings}
    def describe(_settings), do: "follower"
    def editor, do: __MODULE__

    def call(_inputs, %{test: pid}, _context) do
      send(pid, {:followed, self()})
      {:ok, []}
    end
  end

  defmodule Required do
    use AlterneraProxy.Plugin,
      sdk: 1,
      id: "number_required",
      name: "Required",
      description: "Requires its body and fails without it.",
      body_required: true

    @own_body %{in: :request_body, path: nil}

    def settings_schema, do: []
    def init(settings), do: {:ok, settings}
    def describe(_settings), do: "required"
    def editor, do: __MODULE__

    def signature(_settings, derived),
      do: %{derived | reads: derived.reads ++ [%{location: @own_body, at: []}]}

    def call(inputs, %{test: pid}, context) do
      {:ok, body} = Inputs.read(inputs, @own_body)
      send(pid, {:required, byte_size(body)})

      case Map.get(context, :unheld) do
        nil -> {:ok, []}
        reason -> {:error, "body_unavailable", "no body: #{reason}"}
      end
    end
  end

  @number %{
    bytes: 100,
    reason: "body over the limit",
    type: "body_too_large",
    message: "the request body is over the pipeline's body limit of 100 bytes",
    status: 413
  }

  setup do
    dir = Path.join(System.tmp_dir!(), "runner_body_number_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, dir: dir}
  end

  defp file_body(dir, bytes) do
    path = Path.join(dir, "held-#{System.unique_integer([:positive])}")
    File.write!(path, bytes)
    {:file, path, byte_size(bytes)}
  end

  defp step(module, id) do
    step = Runner.prepare_with(module, %{}, "on_receive/#{id}", %{pipeline_name: "Number"})
    %{step | id: "step-#{id}", opts: Map.put(step.opts, :test, self())}
  end

  # Placed in the body phase after the step before it, as Prepare places a
  # step that follows (`Plugin.Signature.follows?/1`).
  defp follower(id), do: %{step(Follower, id) | needs: [:request_body], follows?: true}

  defp pipeline(name, over_limit, steps) do
    %{
      id: "00000000-0000-0000-0000-#{String.pad_leading(name, 12, "0")}",
      name: name,
      tenant_id: nil,
      over_limit: over_limit,
      on_receive: steps
    }
  end

  defp run(pipelines, body, opts),
    do: Runner.run_body(pipelines, :request_body, body, nil, nil, opts)

  describe "a body over the number" do
    test "fails the first holding step of a pipeline that refuses, with the size refusal",
         %{dir: dir} do
      body = file_body(dir, :binary.copy("x", 1_000))
      loads = pipeline("1", "refuse", [step(Loader, 0)])

      result = run([loads], body, number: @number, cap: 100)

      assert result.status == :error
      assert result.error.type == "body_too_large"
      assert result.error.status == 413
      refute_received {:loaded, _pid, _size}
    end

    test "skips the body steps of a pipeline that bypasses, and the body goes on", %{dir: dir} do
      body = file_body(dir, :binary.copy("x", 1_000))
      loads = pipeline("2", "bypass", [step(Loader, 0)])

      result = run([loads], body, number: @number, cap: 100)

      assert result.status == :cont
      assert result.body == body
      assert [[%{outcome: :skipped} = skipped]] = result.outcomes
      assert skipped.summary.reason == "body over the limit"
      refute_received {:loaded, _pid, _size}
    end

    test "reaches an all-handle pipeline, whose steps pass it on unchanged", %{dir: dir} do
      body = file_body(dir, :binary.copy("x", 1_000))
      handles = pipeline("3", "refuse", [step(Handles, 0)])

      assert Runner.handles_only?(handles, :request_body)
      result = run([handles], body, number: @number, cap: 100)

      assert result.status == :cont
      assert result.body == body
      assert_received {:handle, {:ok, ^body}}
    end

    test "in a cascade, refuses for the loading pipeline only", %{dir: dir} do
      body = file_body(dir, :binary.copy("x", 1_000))
      handles = pipeline("4", "refuse", [step(Handles, 0)])
      loads = pipeline("5", "bypass", [step(Loader, 0)])

      refute Runner.handles_only?(loads, :request_body)
      result = run([handles, loads], body, number: @number, cap: 100)

      assert result.status == :cont
      assert_received {:handle, {:ok, ^body}}
      refute_received {:loaded, _pid, _size}
      assert [[%{outcome: :applied}], [%{outcome: :skipped}]] = result.outcomes
    end

    test "hands a step that requires the body an empty one, and keeps the body for later",
         %{dir: dir} do
      body = file_body(dir, :binary.copy("x", 1_000))
      required = pipeline("6", "bypass", [step(Required, 0)])

      result = run([required], body, number: @number, cap: 100)

      assert_received {:required, 0}
      assert result.status == :error
      assert result.error.type == "body_unavailable"
      assert result.body == body
    end
  end

  describe "a pipeline that warns" do
    test "runs its loading step on a body over the number and marks the step", %{dir: dir} do
      body = file_body(dir, :binary.copy("x", 1_000))
      warns = pipeline("13", "warn", [step(Loader, 0)])

      result = run([warns], body, number: @number, cap: 100)

      assert result.status == :cont
      assert result.body == body
      assert_received {:loaded, _pid, 1_000}
      assert [[%{outcome: :applied, summary: %{over_limit: note}}]] = result.outcomes
      assert note =~ "the request body is 1000 bytes, over the 100-byte limit"
      assert note =~ "over limit: warn"
    end

    test "marks only the steps that hold the body", %{dir: dir} do
      body = file_body(dir, :binary.copy("x", 1_000))
      warns = pipeline("14", "warn", [step(Loader, 0), follower(1)])

      result = run([warns], body, number: @number, cap: 100)

      assert [[%{summary: %{over_limit: _}}, followed]] = result.outcomes
      refute Map.has_key?(followed.summary || %{}, :over_limit)
    end

    test "in a cascade, runs for the warning pipeline and refuses for the refusing one",
         %{dir: dir} do
      body = file_body(dir, :binary.copy("x", 1_000))
      warns = pipeline("15", "warn", [step(Loader, 0)])
      refuses = pipeline("16", "refuse", [step(Loader, 1)])

      result = run([warns, refuses], body, number: @number, cap: 100)

      assert_received {:loaded, _pid, 1_000}
      refute_received {:loaded, _pid, _size}
      assert result.status == :error
      assert result.error.type == "body_too_large"
    end

    test "runs in a message run too, which never bypasses", %{dir: dir} do
      body = file_body(dir, :binary.copy("x", 1_000))
      warns = pipeline("17", "warn", [step(Loader, 0)])
      exchange = Runner.exchange(%{method: "POST", path: "/", pipeline_no_bypass: true})

      result =
        Runner.run_body([warns], :request_body, body, nil, exchange,
          number: @number,
          cap: 100
        )

      assert result.status == :cont
      assert_received {:loaded, _pid, 1_000}
    end
  end

  test "a body within the number is read as before", %{dir: dir} do
    body = file_body(dir, :binary.copy("x", 1_000))
    loads = pipeline("7", "refuse", [step(Loader, 0)])

    result = run([loads], body, number: %{@number | bytes: 5_000}, cap: 5_000)

    assert result.status == :cont
    assert_received {:loaded, pid, 1_000}
    refute pid == self()
  end

  test "a pipeline with a loading step besides its handle steps is not all-handle" do
    refute Runner.handles_only?(
             pipeline("8", "refuse", [step(Handles, 0), step(Loader, 1)]),
             :request_body
           )

    refute Runner.handles_only?(pipeline("9", "refuse", [follower(0)]), :request_body)
  end

  test "a step that names no read or write of its body gets it unread, inline", %{dir: dir} do
    body = file_body(dir, :binary.copy("x", 100_000))
    handles = pipeline("10", "refuse", [step(Handles, 0), follower(1)])

    result = run([handles], body, number: @number, cap: 100)

    assert result.status == :cont
    assert result.body == body
    # A file-backed body read for a step is read in a task of its own.
    assert_received {:followed, pid}
    assert pid == self()
    assert [[%{outcome: :applied}, %{outcome: :applied}]] = result.outcomes
  end

  test "a body a step leaves as it came passes the cap", %{dir: dir} do
    body = file_body(dir, :binary.copy("x", 1_000))
    handles = pipeline("11", "refuse", [step(Handles, 0)])

    assert run([handles], body, cap: 100).status == :cont
  end

  test "a request body over the number is not kept for the response", %{dir: dir} do
    body = file_body(dir, :binary.copy("x", 1_000))

    keeps =
      Map.merge(
        %{id: "00000000-0000-0000-0000-000000000012", name: "keeps", tenant_id: nil},
        Runner.prepare(%{
          on_receive: [step(Handles, 0)],
          on_send: [
            %{
              "plugin" => "set",
              "settings" => %{
                "values" => [
                  %{
                    "to" => %{"in" => "vars", "name" => "id"},
                    "from" => %{"in" => "request_body", "path" => "id"}
                  }
                ]
              }
            }
          ]
        })
      )

    assert Runner.keep_request_body?([keeps])
    over = run([keeps], body, number: @number, cap: 100)
    assert over.exchange.request_body == nil

    within = run([keeps], body, number: %{@number | bytes: 5_000}, cap: 5_000)
    assert within.exchange.request_body == body
  end
end
