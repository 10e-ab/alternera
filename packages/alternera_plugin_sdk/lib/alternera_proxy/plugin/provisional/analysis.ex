defmodule AlterneraProxy.Plugin.Provisional.Analysis do
  @moduledoc """
  Provisional: added for Script, and a change to it needs a changelog line but
  no new major (`docs/USER_PLUGINS_DESIGN.md`). The namespace has nothing to do
  with the context's `:provisional?` key.

  What a plugin whose settings hold a program tells the proxy about it, from the
  stored settings and without running it. Every callback is optional. A plugin
  that exports none is read by its settings alone.
  """

  @typedoc """
  What a step reads: `:fields` lists `"req.body"`, `"res.headers"`, `"vars"`,
  `"steps.<id>.<output>"`, `"input.<name>"`, `"context.<name>"` and `"context"`
  for the whole table. `:unknown` says it may read anything of the exchange, and
  `:steps_unknown` any step's output.
  """
  @type reads :: %{
          required(:fields) => [String.t()],
          required(:unknown) => boolean(),
          optional(:steps_unknown) => true
        }

  @typedoc """
  A part of the exchange a step can write: the URL (path and query), either
  side's headers or body, or the pipeline's variables.
  """
  @type part ::
          :url
          | :request_headers
          | :request_body
          | :response_headers
          | :response_body
          | :variables

  @typedoc """
  What a plugin whose step opens the rest of the exchange in Before says
  about it (`c:exchange_opener/0`); such a step needs an id and a Close in
  After that names it (`Pipelines.Constructs.Close`), and the proxy keeps the two paired
  while a pipeline is edited.

    * `:close_does`: what the Close does at its place, completing "Close
      <id>: ..." (`"gives the turn back"`);
    * `:refusal_status`: the status a refusal answers with when the step
      skips to After instead of failing (`"429"`), nil for a step that
      refuses nothing;
    * `:holds`: one sentence on what the step holds until its Close
      (`"Holds until its Close in After."`);
    * `:lands`: optional, one sentence on what always skips to the Close
      whatever the step's `on_refusal` (`"Hits skip to here: ..."`);
    * `:rank`: optional, where the step belongs among the openers in
      Before: one that stands after an opener of a higher rank is warned
      about, since what it ends early still goes through the other first.
      An opener without a rank is not ordered.
  """
  @type opener :: %{
          required(:close_does) => String.t(),
          required(:refusal_status) => String.t() | nil,
          required(:holds) => String.t(),
          optional(:lands) => String.t(),
          optional(:rank) => non_neg_integer()
        }

  @doc "What a step with these settings reads, or nil when it holds nothing to analyse."
  @callback step_reads(settings :: map()) :: reads() | nil

  @doc """
  The pipelines the step calls by a name its settings show, for cycle checks and
  callers. A list, even empty, says the step can call pipelines with inputs the
  proxy cannot read.
  """
  @callback pipelines_called(settings :: map()) :: [String.t()]

  @doc "The named stores the step reads and writes: `{reads, writes}`."
  @callback stores(settings :: map()) :: {[String.t()], [String.t()]}

  @doc "Whether the step may write a tenant secret into what it writes."
  @callback secret_references?(settings :: map()) :: boolean()

  @doc """
  Whether the step may read tenant variables by a name its settings do not
  show as a template (a script's `tenant.var(name)` with a name built while
  it runs): a release's manifest of the variables it needs cannot list
  those, and says the step may read others.
  """
  @callback tenant_vars_unseen?(settings :: map()) :: boolean()

  @doc "Whether the plugin limits its own heap, so the runner does not limit the step's."
  @callback own_heap?() :: boolean()

  @doc """
  `settings` with the plugin's own text pointing at `new` wherever it names
  `old`, a name of `kind` (`:step`, `:var`, `:context`, `:input`, `:inner`
  or `:store`; for a key of a keyed step output, `{:step_output, step_id,
  output}` where another step reads it and `{:own_output, output}` in the
  step that gives it, its own text and its declaration): the references
  `step_reads/1` and `stores/1` report, which the proxy cannot rewrite
  itself because it does not know the plugin's language. `:unknown` when the plugin cannot say that
  the rewrite moves exactly those references and nothing else; the proxy then
  leaves the settings as they are. The proxy rewrites the settings' locations,
  conditions and templates itself: a plugin rewrites only what it alone reads.
  """
  @callback rename(
              settings :: map(),
              kind :: atom() | tuple(),
              old :: String.t(),
              new :: String.t()
            ) ::
              {:ok, map()} | :unknown

  @doc """
  The keys of keyed outputs a change of a step's settings from `before` to
  `later` renames, as `{output, old_key, new_key}`: what the plugin's own
  declaration of its keys says was renamed, never a guess from its text.
  The proxy then takes what reads the old key along. `[]` for none.
  """
  @callback output_renames(before :: map(), later :: map()) ::
              [{String.t(), String.t(), String.t()}]

  @doc """
  What the plugin finds questionable in a step with `settings`, each a
  sentence without the step's name (the proxy prefixes it): a save with
  warnings goes through, and the warnings are reported with it. `[]` for
  none.
  """
  @callback warnings(settings :: map()) :: [String.t()]

  @doc """
  Whether a step with these settings makes the response in an Implementation
  of own steps: one that answers (Respond, Fail), or one whose To rows write
  the response (`rows_write_response?/1`). An Implementation with no such
  step fails `no_response`, and the editor warns at save. A plugin without
  this callback makes no response.
  """
  @callback produces_response?(settings :: map()) :: boolean()

  @doc """
  Every part of the exchange a step with these settings can write, in
  `direction` (`"request"`, `"response"`, `"answer"`, or nil for a step that
  may run on either side). A superset is safe: the proxy scans the parts named
  for stamped secret references once one is in the exchange, so a part
  missed would let a reference reach the recording unresolved. A plugin
  without this callback is taken to write every part of its direction and the
  variables. `target_parts/1` gives the parts the step's To rows write.
  """
  @callback writes(settings :: map(), direction :: String.t() | nil) :: [part()]

  @doc """
  Whether the plugin's step opens the rest of the exchange in Before and is
  closed by a Close in After (`t:opener/0`), or nil. Read without settings:
  it is the plugin's, not a step's.
  """
  @callback exchange_opener() :: opener() | nil

  @doc """
  The names under which a step with these settings shares its state with
  other steps across the tenant's pipelines, `[]` for none: two steps of
  the plugin that give the same name share one state (a Throttle's turns,
  a Circuit breaker's circuit), so a misspelt name silently splits it. The
  pipeline editor gathers the names in use and hands a step editor those
  of its own plugin (`shared_names` in `AlterneraProxy.Plugin.Editor`'s
  props) to suggest. A plugin without this callback shares nothing by name.
  """
  @callback shared_names(settings :: map()) :: [String.t()]

  @optional_callbacks produces_response?: 1,
                      shared_names: 1,
                      exchange_opener: 0,
                      writes: 2,
                      step_reads: 1,
                      pipelines_called: 1,
                      stores: 1,
                      secret_references?: 1,
                      tenant_vars_unseen?: 1,
                      own_heap?: 0,
                      rename: 4,
                      output_renames: 2,
                      warnings: 1

  # `outer` and `context` are held with the variables: an outer pipeline
  # parameter inside `vars` (`Location.outer_key/0`), a context name in
  # the step outcome's `context` beside its `vars`, which the recording
  # keeps and masks as values like the variables
  # (`Pipelines.StepOutcomes`). The URL kinds (`url`, `method`, `upstream`)
  # are read only today; they are the request line, the `:url` part.
  @location_parts %{
    "query" => :url,
    "url" => :url,
    "method" => :url,
    "upstream" => :url,
    "request_headers" => :request_headers,
    "request_body" => :request_body,
    "response_headers" => :response_headers,
    "response_body" => :response_body,
    "vars" => :variables,
    "outer" => :variables,
    "context" => :variables
  }

  @response_kinds ~w(response_body response_status response_headers)

  @doc "Every part (`t:part/0`)."
  @spec parts() :: [part()]
  def parts,
    do: [:url, :request_headers, :request_body, :response_headers, :response_body, :variables]

  @doc """
  The part a location of kind `in` (`Plugin.Location`, as stored: `"vars"`,
  `"response_body"`) writes, or nil for one that writes no part (a status,
  the error, a step output, an input, a path parameter).
  """
  @spec location_part(String.t()) :: part() | nil
  def location_part(kind), do: Map.get(@location_parts, kind)

  @doc """
  The parts a step's To rows (`"targets"`, `Plugin.Targets`) write, each once,
  for a `writes/2` answer.
  """
  @spec target_parts(map()) :: [part()]
  def target_parts(settings) do
    for %{"to" => %{"in" => kind}} <- List.wrap(Map.get(settings, "targets")),
        part = location_part(kind),
        part != nil,
        uniq: true,
        do: part
  end

  @doc """
  Whether a step's To rows (`"targets"`, and a single `"target"` beside them)
  write the response's body, status or headers, for a `produces_response?/1`
  answer.
  """
  @spec rows_write_response?(map()) :: boolean()
  def rows_write_response?(settings) do
    rows =
      case Map.get(settings, "target") do
        %{} = to -> [%{"to" => to} | List.wrap(Map.get(settings, "targets"))]
        _none -> List.wrap(Map.get(settings, "targets"))
      end

    Enum.any?(rows, &match?(%{"to" => %{"in" => kind}} when kind in @response_kinds, &1))
  end
end
