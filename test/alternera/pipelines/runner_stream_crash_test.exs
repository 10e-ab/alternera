defmodule Alternera.Pipelines.RunnerStreamCrashTest do
  @moduledoc """
  A streaming step whose filter raises, throws, exits or answers off its
  contract (`Plugin.BodyFilter`'s `chunk/2` and `finish/1`, the start's
  `call/3`) fails its step as a held step's crash does: a
  `{:error, stream_failure}` with a `crashed` (or `invalid_result`) error,
  logged, never an exception into the connection process that feeds it.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Alternera.Pipelines.Runner
  alias Alternera.Plugin.Location

  # Misbehaves where `mode` says: in its start, its chunk or its finish.
  defmodule Misbehaving do
    use Alternera.Plugin,
      sdk: 1,
      id: "stream_misbehaving",
      name: "Misbehaving",
      description: "Raises, throws or answers off contract where told.",
      directional: true,
      streams: true

    @behaviour Alternera.Plugin.BodyFilter

    @impl true
    def settings_schema,
      do: [
        %{key: "direction", type: :enum, required: true, values: ["request", "response"]},
        %{key: "mode", type: :string, required: true}
      ]

    @impl true
    def init(%{"direction" => direction, "mode" => mode}),
      do: {:ok, %{direction: String.to_existing_atom(direction), mode: mode}}

    @impl true
    def describe(_settings), do: "misbehaving"
    @impl true
    def editor, do: __MODULE__

    @impl Alternera.Plugin
    def signature(_settings, derived) do
      side = Location.phase_side(derived.direction || :request)
      own = %{location: %{in: Location.own_body(side), path: nil}, at: []}
      %{derived | reads: derived.reads ++ [own], writes: derived.writes ++ [own]}
    end

    @impl true
    def call(_inputs, %{mode: "raise_start"}, _context), do: raise("start went wrong")
    def call(_inputs, %{mode: "throw_start"}, _context), do: throw(:start_thrown)
    def call(_inputs, opts, _context), do: {:stream, [], {__MODULE__, opts.mode}, []}

    @impl Alternera.Plugin.BodyFilter
    def chunk(_bytes, "raise_chunk"), do: raise("chunk went wrong")
    def chunk(_bytes, "throw_chunk"), do: throw(:chunk_thrown)
    def chunk(_bytes, "exit_chunk"), do: exit(:chunk_exited)
    def chunk(_bytes, "bad_chunk"), do: :what
    def chunk(bytes, "leaky_chunk"), do: {:oops, "secret " <> bytes}
    def chunk(_bytes, "bad_type_chunk"), do: {:error, %{not: "a type"}, "message"}
    def chunk(bytes, mode), do: {:ok, bytes, mode}

    @impl Alternera.Plugin.BodyFilter
    def finish("raise_finish"), do: raise("finish went wrong")
    def finish("bad_finish"), do: {:done}
    def finish("tail_finish"), do: {:ok, "tail", %{}}
    def finish(_mode), do: {:ok, [], %{}}
  end

  defp pipeline(mode) do
    step =
      Misbehaving
      |> Runner.prepare_with(%{"direction" => "response", "mode" => mode}, "on_send/0", %{
        pipeline_name: "x"
      })
      |> Map.put(:id, "bad")

    %{id: "p", name: "x", tenant_id: nil, on_receive: [], on_send: [step]}
  end

  defp exchange, do: Map.put(Runner.exchange(nil), :response, %{status: 200, headers: %{}})

  defp plan(mode) do
    {:stream, plan} =
      Runner.plan_body([pipeline(mode)], :response_body, exchange(), "text/plain")

    plan
  end

  for mode <- ~w(raise_chunk throw_chunk exit_chunk) do
    test "a chunk that #{mode} fails its step as crashed" do
      plan = plan(unquote(mode))
      {<<>>, filters} = Runner.stream_start(plan.filters)

      capture_log(fn ->
        assert {:error, %{error: error} = failure} = Runner.stream_chunk(filters, "abc")
        assert error.type == "crashed"
        assert error.step_id
        assert {[[outcome]], %{status: :error}} = Runner.stream_failed(plan.outcomes, failure)
        assert outcome.outcome == :failed
      end)
    end
  end

  for mode <- ~w(bad_chunk bad_type_chunk) do
    test "a chunk answering off contract (#{mode}) fails its step as an invalid result" do
      {<<>>, filters} = Runner.stream_start(plan(unquote(mode)).filters)

      capture_log(fn ->
        assert {:error, %{error: error}} = Runner.stream_chunk(filters, "abc")
        assert error.type == "invalid_result"
      end)
    end
  end

  test "an off-contract answer is named by its shape, never with the bytes it holds" do
    {<<>>, filters} = Runner.stream_start(plan("leaky_chunk").filters)

    capture_log(fn ->
      assert {:error, %{error: error}} = Runner.stream_chunk(filters, "card 4111")
      assert error.type == "invalid_result"
      assert error.message =~ "not a 2-tuple tagged :oops"
      refute error.message =~ "4111"
      refute error.message =~ "secret"
    end)
  end

  test "a first piece through a filter that raises fails at the start" do
    plan = plan("raise_chunk")
    # The start feeds nothing through an empty first piece: put one there.
    [filter] = plan.filters

    capture_log(fn ->
      assert {:error, %{error: %{type: "crashed"}}} =
               Runner.stream_start([%{filter | first: "x"}, %{filter | key: make_ref()}])
    end)
  end

  test "a finish that raises fails its step as crashed" do
    {<<>>, filters} = Runner.stream_start(plan("raise_finish").filters)
    {"abc", filters} = Runner.stream_chunk(filters, "abc")

    capture_log(fn ->
      assert {:error, %{error: %{type: "crashed"}}} = Runner.stream_finish(filters)
    end)
  end

  test "a last piece through a filter that raises fails at the finish" do
    [tail] = plan("tail_finish").filters
    [raising] = plan("raise_chunk").filters

    capture_log(fn ->
      assert {:error, %{error: %{type: "crashed"}, key: key}} =
               Runner.stream_finish([tail, raising])

      assert key == raising.key
    end)
  end

  test "a finish answering off contract fails its step as an invalid result" do
    {<<>>, filters} = Runner.stream_start(plan("bad_finish").filters)

    capture_log(fn ->
      assert {:error, %{error: %{type: "invalid_result"}}} = Runner.stream_finish(filters)
    end)
  end

  for mode <- ~w(raise_start throw_start) do
    test "a start that #{mode} does not raise out of planning: the body is held" do
      capture_log(fn ->
        assert {:hold, _reason} =
                 Runner.plan_body([pipeline(unquote(mode))], :response_body, exchange())
      end)
    end
  end
end
