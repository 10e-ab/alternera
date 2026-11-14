defmodule AlterneraProxy.Pipelines.Construct do
  @moduledoc """
  A pipeline construct: a node of the pipeline language that runs as a
  step but is no plugin. The runner runs it itself (`Pipelines.Runner`), so
  it has no `call/3`, and `Plugin.CallAdapter` is never
  asked about it. The six are in `Pipelines.Constructs`:

    * Call and For each, which run another pipeline (`call_pipeline`,
      `for_each` in the runner);
    * Async, which starts another pipeline in an exchange of its own
      (`async_start` in the runner, `Pipelines.AsyncRun`);
    * Close, which gives back what a holding step in Before holds
      (`released/3` in the runner);
    * Continue and Upstream, the pivots, which `Runner.Prepare` takes out
      of the Implementation before anything is prepared (`Pipelines.Flow`).

  Call and Close are stored as `%{"plugin" => id, "settings" => …}`, as a
  plugin step is; For each, Async, Continue and Upstream as nodes of their own
  type, `%{"type" => id, …}` (`Pipelines.Node.typed_steps/0`; the pivots
  with no settings), which `Node.step_kind/1` reads alike. A construct's id
  is never a plugin's (`Pipelines.StepKinds`). What the
  editors, the checks and the user guide read of a step kind (its name, its
  settings, its outputs, its sides, what it raises, its page) it answers
  under the plugin contract's names, so a surface that describes any step
  reads both through `StepKinds.fetch/1`. What decides where it runs (its
  phases, whether it is neutral, follows, keeps the request body, stops)
  it answers through the callbacks below, which `Runner.Prepare` reads
  directly.

  `use AlterneraProxy.Pipelines.Construct, id: …, name: …, description: …`
  takes `docs:` (a user-guide page, embedded as `user_doc/0`) and
  `directional:` (the step takes the `direction` of its section, as a
  directional plugin's does), and defines `__construct__/0` and defaults for
  every optional callback.
  """

  alias AlterneraProxy.Plugin

  @typedoc "What `__construct__/0` answers: the same keys as a plugin's `__plugin__/0`."
  @type meta :: %{
          id: String.t(),
          name: String.t(),
          description: String.t(),
          feature: nil,
          directional: boolean(),
          construct: true
        }

  @callback __construct__() :: meta()

  @doc "Checks the stored settings, as a plugin's `init/1`."
  @callback init(settings :: term()) :: {:ok, term()} | {:error, [String.t()]}

  @doc "`init/1` in the form `Runner.Prepare` loads with (`c:AlterneraProxy.Plugin.load/1`)."
  @callback load(settings :: term()) :: {:ok, term(), [String.t()]} | {:error, [String.t()]}

  @callback describe(settings :: map()) :: String.t()
  @callback raises(settings :: map()) :: [String.t() | :others]
  @callback editor() :: {:builtin, atom()}
  @callback sides() :: [:request | :response | :on_error | :pivot]
  @callback outputs() :: [Plugin.output()]
  @callback settings_schema() :: [map()]
  @callback exchange_templates(settings :: map()) :: [{String.t(), String.t()}]
  @callback user_doc() :: String.t() | nil

  @doc "The phases a step of it may run in, whatever its settings."
  @callback phases() :: [atom()]

  @doc "The phases the step needs, from its loaded opts."
  @callback requirements(opts :: term()) :: [atom()]

  @doc "It reads no body and writes only variables: it may run in either phase of its side."
  @callback neutral?(opts :: term()) :: boolean()

  @doc "It is placed after the body step before it whose output it reads."
  @callback follows?(opts :: term()) :: boolean()

  @doc "On the response side, it reads the request body."
  @callback keeps_request_body?(opts :: term()) :: boolean()

  @doc "Its timeout stops it rather than discarding a late result."
  @callback stoppable?(opts :: term()) :: boolean()

  @doc "It reads the exchange as a whole."
  @callback exchange?(opts :: term()) :: boolean()

  @doc "The ids of the pipelines it runs, for the call graph."
  @callback calls(opts :: term()) :: [String.t()]

  defmacro __using__(opts) do
    id = Keyword.fetch!(opts, :id)
    name = Keyword.fetch!(opts, :name)
    description = Keyword.fetch!(opts, :description)
    directional = Keyword.get(opts, :directional, false)

    doc =
      case Keyword.get(opts, :docs) do
        nil ->
          quote do
            @impl AlterneraProxy.Pipelines.Construct
            def user_doc, do: nil
          end

        relative ->
          path = Path.expand(relative, Path.dirname(__CALLER__.file))
          text = Plugin.read_file!(path, :docs)

          quote do
            @external_resource unquote(path)
            @impl AlterneraProxy.Pipelines.Construct
            def user_doc, do: unquote(text)
          end
      end

    quote do
      @behaviour AlterneraProxy.Pipelines.Construct

      unquote(doc)

      @impl AlterneraProxy.Pipelines.Construct
      def __construct__ do
        %{
          id: unquote(id),
          name: unquote(name),
          description: unquote(description),
          feature: nil,
          directional: unquote(directional),
          construct: true
        }
      end

      @impl AlterneraProxy.Pipelines.Construct
      def load(settings),
        do: AlterneraProxy.Plugin.load_via_init(apply(__MODULE__, :init, [settings]))

      @impl AlterneraProxy.Pipelines.Construct
      def outputs, do: []

      @impl AlterneraProxy.Pipelines.Construct
      def settings_schema, do: []

      @impl AlterneraProxy.Pipelines.Construct
      def exchange_templates(_settings), do: []

      @impl AlterneraProxy.Pipelines.Construct
      def neutral?(_opts), do: false

      @impl AlterneraProxy.Pipelines.Construct
      def follows?(_opts), do: false

      @impl AlterneraProxy.Pipelines.Construct
      def keeps_request_body?(_opts), do: false

      @impl AlterneraProxy.Pipelines.Construct
      def stoppable?(_opts), do: false

      @impl AlterneraProxy.Pipelines.Construct
      def exchange?(_opts), do: false

      @impl AlterneraProxy.Pipelines.Construct
      def calls(_opts), do: []

      defoverridable load: 1,
                     outputs: 0,
                     settings_schema: 0,
                     exchange_templates: 1,
                     neutral?: 1,
                     follows?: 1,
                     keeps_request_body?: 1,
                     stoppable?: 1,
                     exchange?: 1,
                     calls: 1
    end
  end
end
