defmodule AlterneraProxy.Pipelines.Constructs.Async do
  @moduledoc """
  Starts another pipeline of the tenant in an exchange of its own, and
  goes on without waiting for it. A node of its own type, its settings
  under `"settings"`:

      %{"id" => "audit", "type" => "async", "settings" => settings}

  with settings

      %{"pipeline_id" => "0192…",
        "inputs" => [%{"name" => "order", "value" => "${path.id}"}],
        "run_timeout_ms" => 10000,
        "when_full" => "fail",
        "max_parallel" => 10,
        "record_runs" => true}

  The runner runs it (`Pipelines.Runner`'s `async_start`; this module is
  a construct, `Pipelines.Construct`). It resolves `inputs` once, as a For
  each does, finds the pipeline (a disabled or deleted one fails the step
  with `not_found`), claims a slot (`Pipelines.AsyncRuns`) and starts the
  run in a task. The step's outcome is `:started`, with the run's exchange
  id as its `exchange_id` output, and the exchange goes on at once.

  The run is a call of the pipeline inside an exchange of its own on the
  forward side, as a trigger's run is (`Pipelines.AsyncRun`): its Before,
  own Implementation steps and After run on the run's own request, with
  the resolved inputs as their call inputs and nothing else of the
  exchange. The run is recorded as a child of the exchange, in its trace,
  unless `record_runs` is false (default true). It ends at
  `run_timeout_ms` (default 10 000, at most 600 000), which is also how long
  a hanging run keeps its slot. What it returns is read by nobody; its
  failure is its own exchange's, logged, never the step's.

  The run is made as `proxy_user_id` when the step names one (a user
  granted to pipelines, as a Request step names), else as the proxy user
  the exchange signed in as, which needs no grant. An exchange with
  neither fails the step with `no_proxy_user`.

  A run takes a slot of the tenant's on this node (`AsyncRuns`) and, with
  `max_parallel`, one of the step's. With none free the step fails with
  `async_full` (`when_full: "fail"`, the default) or is skipped with that
  reason (`"skip"`).

  In a dry run (a pipeline test, the preview) nothing starts: the callee
  runs in place, at the step (`Runner`'s `async_in_place`), and its
  failure is recorded under the step without failing it.

  The step runs in one phase: the head phase of its side, or that side's
  body phase when an input reads its body. Its own time is the inputs and
  the start; the run is charged to no budget of the exchange.

  A step with `"steps"` beside its settings, and no `pipeline_id`, runs
  those steps instead of a pipeline, as an inline For each does: they are
  its callee, prepared as a pipeline of their own (`Runner.Prepare`'s
  `with_inline_callee`), under the path segment `async`. Wherever the step
  stands, they run on the run's own request, so they are prepared as
  request-side steps; they see only the inputs and what they write. The
  run is recorded under the holding pipeline. Both, or an empty list, are
  refused on save (`FlowCheck`).
  """

  use AlterneraProxy.Pipelines.Construct,
    id: "async",
    docs: "async/docs/user.md",
    directional: true,
    name: "Async",
    description:
      "Starts another pipeline in an exchange of its own and goes on without waiting for it; nothing it does comes back."

  alias AlterneraProxy.Pipelines.CallInputs
  alias AlterneraProxy.Plugin.Location

  @keys ~w(pipeline_id pipeline_name proxy_user_id proxy_user_name inputs run_timeout_ms when_full max_parallel record_runs direction)
  @default_run_timeout_ms 10_000
  @max_run_timeout_ms 600_000
  @max_parallel 1000
  @when_full ~w(fail skip)

  @doc """
  Whether a step outcome is an Async step's: its `calls` are its run's,
  in place in a test or preview, not calls the exchange's answer waits on.
  """
  @spec outcome?(map()) :: boolean()
  def outcome?(%{plugin: "async"}), do: true
  def outcome?(_outcome), do: false

  @doc "A run's limit when the step does not set one."
  @spec default_run_timeout_ms() :: pos_integer()
  def default_run_timeout_ms, do: @default_run_timeout_ms

  @doc "The longest a run may be given."
  @spec max_run_timeout_ms() :: pos_integer()
  def max_run_timeout_ms, do: @max_run_timeout_ms

  @impl true
  def exchange_templates(settings) when is_map(settings),
    do: CallInputs.exchange_templates(Map.get(settings, "inputs"))

  def exchange_templates(_settings), do: []

  @doc """
  Its input values take the tenant's plain variables only: they are
  resolved here and passed to a run in an exchange of its own, which
  could not resolve a secret stamped with this one's token, so the save
  refuses a secret rather than the run failing on it.
  """
  @spec templates(map()) :: [{String.t(), :plain | :secret}]
  def templates(settings) when is_map(settings),
    do: CallInputs.var_templates(Map.get(settings, "inputs"), :plain)

  def templates(_settings), do: []

  @impl true
  def outputs do
    [
      %{
        name: "exchange_id",
        label: "Run",
        description:
          "The id of the exchange the run is recorded under; empty when the step was skipped",
        kind: :value,
        keyed?: false,
        default?: true
      }
    ]
  end

  @impl true
  def init(%{"pipeline_id" => id} = settings) when is_binary(id) do
    case String.trim(id) do
      "" -> {:error, ["an async step names the pipeline it starts (pipeline_id)"]}
      id -> load(id, settings)
    end
  end

  def init(%{"pipeline_id" => _other}),
    do: {:error, ["an async step names the pipeline it starts (pipeline_id)"]}

  # Settings without a pipeline are an inline scope's: its steps are the
  # node's (`Pipelines.Node`), and the save check says when it holds none.
  def init(%{} = settings), do: load(nil, settings)

  def init(_settings), do: {:error, ["Async settings must be an object"]}

  defp load(id, settings) do
    {direction, access} = direction(Map.get(settings, "direction"))

    with [] <- Map.keys(settings) -- @keys,
         {:ok, user} <- proxy_user(Map.get(settings, "proxy_user_id")),
         {:ok, inputs} <- inputs(Map.get(settings, "inputs"), access),
         {:ok, timeout} <-
           run_timeout(Map.get(settings, "run_timeout_ms", @default_run_timeout_ms)),
         {:ok, when_full} <- when_full(Map.get(settings, "when_full", "fail")),
         {:ok, max_parallel} <- max_parallel(Map.get(settings, "max_parallel")),
         {:ok, record?} <- record_runs(Map.get(settings, "record_runs", true)) do
      {:ok,
       %{
         pipeline_id: id,
         proxy_user_id: user,
         inputs: inputs,
         run_timeout_ms: timeout,
         when_full: when_full,
         max_parallel: max_parallel,
         record_runs?: record?,
         direction: direction
       }}
    else
      [_ | _] = unknown ->
        {:error, ["unknown Async setting(s): #{Enum.join(Enum.sort(unknown), ", ")}"]}

      {:error, message} ->
        {:error, [message]}
    end
  end

  # `answer` (among an Implementation's own steps) runs as a request step.
  defp direction("response"), do: {:response, :response}
  defp direction("answer"), do: {:request, :answer}
  defp direction(_request), do: {:request, :request}

  defp proxy_user(nil), do: {:ok, nil}

  defp proxy_user(id) when is_binary(id) do
    case String.trim(id) do
      "" -> {:ok, nil}
      id -> {:ok, id}
    end
  end

  defp proxy_user(_other), do: {:error, "Async: proxy_user_id is a proxy user's id"}

  # A refusal of an input carries the step's name and its row, so the
  # editor shows it there (`Plugin.RowError`).
  defp inputs(inputs, access) do
    case CallInputs.parse(inputs, access) do
      {:ok, parsed} -> {:ok, parsed}
      {:error, message} -> {:error, "Async: " <> message}
    end
  end

  defp run_timeout(value) when is_integer(value) and value in 1..@max_run_timeout_ms,
    do: {:ok, value}

  defp run_timeout(_value),
    do: {:error, "Async: run_timeout_ms is a whole number from 1 to #{@max_run_timeout_ms}"}

  defp when_full(value) when value in @when_full, do: {:ok, String.to_existing_atom(value)}

  defp when_full(value),
    do: {:error, "Async: when_full is fail or skip, not #{inspect(value)}"}

  defp max_parallel(nil), do: {:ok, nil}
  defp max_parallel(value) when is_integer(value) and value in 1..@max_parallel, do: {:ok, value}

  defp max_parallel(_value),
    do: {:error, "Async: max_parallel is a whole number from 1 to #{@max_parallel}"}

  defp record_runs(value) when is_boolean(value), do: {:ok, value}
  defp record_runs(_value), do: {:error, "Async: record_runs is true or false"}

  # The phase of its side, or that side's body phase when an input reads
  # that body: the step runs in one phase.
  @impl true
  def requirements(%{direction: direction} = opts) do
    own = own_body(direction)
    if own in bodies(opts), do: [own], else: [direction]
  end

  defp own_body(:request), do: :request_body
  defp own_body(:response), do: :response_body

  defp bodies(opts) do
    opts.inputs
    |> Enum.flat_map(fn
      %{from: from} -> [Location.body(from)]
      _template -> []
    end)
    |> Enum.reject(&is_nil/1)
  end

  # It writes nothing to the message, only its own output: one that reads
  # no body may run in either phase of its side.
  @impl true
  def neutral?(%{direction: direction} = opts), do: requirements(opts) == [direction]

  # One that reads a step output or a variable runs after the body step
  # before it (`Plugin.Signature.follows?/1`).
  @impl true
  def follows?(opts), do: neutral?(opts) and reads_steps?(opts)

  defp reads_steps?(opts) do
    Enum.any?(opts.inputs, fn
      %{from: %{in: kind}} when kind in [:steps, :vars] -> true
      %{value: value} -> String.contains?(value, "${steps.") or String.contains?(value, "${var.")
      _other -> false
    end)
  end

  @impl true
  def exchange?(_opts), do: true

  @impl true
  def keeps_request_body?(%{direction: :response} = opts), do: :request_body in bodies(opts)
  def keeps_request_body?(_opts), do: false

  @impl true
  def calls(%{pipeline_id: nil}), do: []
  def calls(%{pipeline_id: id}), do: [id]

  @impl true
  def phases, do: [:request, :request_body, :response, :response_body]

  @impl true
  def sides, do: [:request, :response, :on_error]

  @impl true
  def editor, do: {:builtin, :call}

  @impl true
  def settings_schema do
    [
      %{
        key: "pipeline_id",
        type: :string,
        required: false,
        description:
          "The id of the pipeline to start (a pipeline of the same tenant). Without it, the steps beside the settings (`steps`) are what the run runs."
      },
      %{
        key: "inputs",
        type: :list,
        required: false,
        description:
          "The inputs the started pipeline reads (`input`, `${input.<name>}`), resolved when the step runs: each an object with a `name` and either a `value` (a template) or `from` (a location of this exchange). They are all the run sees of this exchange.",
        item: %{
          fields: [
            %{
              key: "name",
              type: :string,
              required: true,
              description: "The input's name: a letter or _ first, then letters, digits and _."
            },
            %{
              key: "value",
              type: :string,
              required: false,
              description: "A template resolved in this pipeline, instead of `from`."
            },
            Location.schema_field(
              "from",
              "A place of this exchange read, instead of `value`.",
              false
            ),
            %{
              key: "omit_empty",
              type: :boolean,
              required: false,
              description:
                "Don't pass when empty: true passes nothing when the value is empty text (default false)."
            }
          ]
        }
      },
      %{
        key: "proxy_user_id",
        type: :string,
        required: false,
        description:
          "The proxy user the run is made as: one granted to pipelines. Without it, the user this exchange signed in as; an exchange with none fails the step with `no_proxy_user`."
      },
      %{
        key: "run_timeout_ms",
        type: :integer,
        range: {1, @max_run_timeout_ms},
        required: false,
        description:
          "The run's limit in milliseconds (default #{@default_run_timeout_ms}); also how long a run that hangs keeps its slot."
      },
      %{
        key: "when_full",
        type: :enum,
        required: false,
        values: @when_full,
        description:
          "What the step does when no slot is free: `fail` fails it with `async_full` (the default); `skip` skips it and the exchange goes on."
      },
      %{
        key: "max_parallel",
        type: :integer,
        range: {1, @max_parallel},
        required: false,
        description:
          "The most runs of this step in flight on one node, within the tenant's own limit."
      },
      %{
        key: "record_runs",
        type: :boolean,
        required: false,
        description:
          "Whether the run's exchange and the calls its steps make are recorded (default true)."
      }
    ]
  end

  @impl true
  def describe(%{"pipeline_name" => name}) when is_binary(name), do: "Starts #{name}"
  def describe(%{"pipeline_id" => id}) when is_binary(id), do: "Starts pipeline #{id}"
  def describe(_settings), do: "Starts its own steps"

  # What the step itself can fail with; the run's failures are its own.
  @impl true
  def raises(%{"pipeline_id" => _id}),
    do: ["not_found", "input_error", "async_full", "no_proxy_user"]

  def raises(_settings), do: ["input_error", "async_full", "no_proxy_user"]
end
