defmodule ReactiveProxy.Plugin do
  @moduledoc """
  The contract every plugin implements. A plugin is a capability a pipeline
  step can use; the step carries the plugin's id and its settings.

  Two ideas shape it. From Plug: settings are prepared once by `init/1` and
  the prepared form is what every request sees. From Livebook Smart Cells: a
  plugin owns its settings, brings the editor for them and registers itself
  under a display name (`ReactiveProxy.Plugins`).

  ## Declaring a plugin

      defmodule ReactiveProxy.Plugins.Rewrite do
        use ReactiveProxy.Plugin,
          id: "rewrite",
          name: "Rewrite",
          description: "Changes the head of the request or of the response.",
          feature: nil
        ...
      end

  `id` is stored in every step that uses the plugin and never changes once
  shipped. `feature` names the licence feature that gates the plugin, or is
  `nil`.

  ## Callbacks

  `init/1` runs on every write (to validate), when the interpreted pipeline
  cache fills, and in the compiler. It is pure: no database, no licence
  check, no logging of values. Its result must be plain data — the compiler
  embeds it in the generated module as a literal, so no pids, functions,
  references or compiled regexes.

  The four phases are optional. `request/3` and `response/3` see the message
  head and return it, changed or not, with optional `directives` (handling
  instructions for the forwarder) and a `summary` for the execution record.
  A phase runs for a step only when the plugin exports it and
  `requirements/1` names it for the step's settings: a forwarder rebuilds a
  response head or holds a body only when some step asks it to, and a
  plugin that works on either side runs on the one its settings pick. The
  default `requirements/1` names `:request` when the plugin exports
  `request/3`, and nothing otherwise. Body phases get the decoded body, and
  only when the forwarder could hold it within the tenant's caps.

  `ReactiveProxy.Pipelines.Runner` is the only caller of the phases. It
  catches around each call, so a plugin may raise, throw or exit; the
  failure is logged with the pipeline, the step and the exchange, the step
  is recorded as failed and the exchange continues. An `init/1` that
  raises, throws or exits makes its step unavailable: logged, never run,
  and the pipeline's other steps still run and compile.

  ## Reserved

  `{:halt, response, extras}` (a plugin that answers the request itself), a
  WebSocket-message phase and plugins not compiled into the release are not
  part of the contract yet. The runner treats a halt as an invalid result.
  """

  @typedoc "A step's settings as stored: string keys, JSON-safe."
  @type settings :: map()

  @typedoc "Settings prepared by `init/1`. Plain data only."
  @type opts :: term()

  @type phase :: :request | :response | :request_body | :response_body

  @type context :: %{
          tenant_id: String.t() | nil,
          pipeline_id: String.t() | nil,
          pipeline_name: String.t() | nil,
          step: non_neg_integer(),
          phase: phase()
        }

  @typedoc "Handling instructions for the forwarder. Earliest step wins per key."
  @type directives :: %{
          optional(:retry_policy) => :disabled | :safe | :idempotent | :all_methods,
          optional(:timeout_ms) => pos_integer(),
          optional(:protocol_preference) => :http1 | :http2
        }

  @type extras :: %{optional(:directives) => directives(), optional(:summary) => map()}

  @type head_result :: {:cont, map()} | {:cont, map(), extras()}
  @type body_result :: {:ok, binary(), map()} | {:skip, atom() | String.t()}

  @type metadata :: %{
          id: String.t(),
          name: String.t(),
          description: String.t(),
          feature: atom() | nil
        }

  @callback __plugin__() :: metadata()
  @callback init(settings()) :: {:ok, opts()} | {:error, [String.t()]}
  @callback requirements(opts()) :: [phase()]
  @callback request(map(), opts(), context()) :: head_result()
  @callback response(map(), opts(), context()) :: head_result()
  @callback request_body(binary(), opts(), context()) :: body_result()
  @callback response_body(binary(), opts(), context()) :: body_result()
  @callback editor() :: module()
  @callback describe(settings()) :: String.t()

  @optional_callbacks request: 3, response: 3, request_body: 3, response_body: 3

  defmacro __using__(opts) do
    id = Keyword.fetch!(opts, :id)
    name = Keyword.fetch!(opts, :name)
    description = Keyword.fetch!(opts, :description)
    feature = Keyword.get(opts, :feature)

    quote do
      @behaviour ReactiveProxy.Plugin
      @before_compile ReactiveProxy.Plugin

      @impl ReactiveProxy.Plugin
      def __plugin__ do
        %{
          id: unquote(id),
          name: unquote(name),
          description: unquote(description),
          feature: unquote(feature)
        }
      end
    end
  end

  # The default `requirements/1`, for a plugin that does not define one: the
  # request phase when the plugin has it.
  defmacro __before_compile__(env) do
    unless Module.defines?(env.module, {:requirements, 1}) do
      phases = if Module.defines?(env.module, {:request, 3}), do: [:request], else: []

      quote do
        @impl ReactiveProxy.Plugin
        def requirements(_opts), do: unquote(phases)
      end
    end
  end
end
