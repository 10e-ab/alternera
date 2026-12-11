defmodule Alternera.Pipelines.Catalogue do
  @moduledoc """
  What a program needs to know to build a pipeline, read from the code
  that enforces it: the installed plugins (`plugins/0`) and the pipeline
  vocabulary (`vocabulary/0`), as JSON-ready data (atom keys, string and
  integer values, lists; no tuples or structs).

  The MCP tool `describe_pipelines` and the JSON:API route
  `GET /tenants/:tenant_id/pipelines/describe` return `describe/0`; the
  pipeline tools' descriptions and the generated plugin reference are
  built from it. Nothing here is a second copy of a rule: each value comes
  from the module that applies it (`PluginRegistry`, the plugin's own callbacks,
  `Plugin.Location`, `Pipelines.FlowCheck`, `Pipelines.Matcher`,
  `Runner.Error`, `Runner`, `Step`), so the description cannot say what a
  save would refuse.

  ## Sides and directions

  A location's `read` and `write` lists are the sides on which a step may
  read or write it, as a save checks it: `request` (above the flow's pivot,
  with the request direction), `answer` (anywhere in a flow without a
  pivot, which makes the response), `response` (below the pivot, with the
  response direction) and `on_error`, checked as a request step
  (`FlowCheck` checks it so; at run time an On error step sees the phase
  of the error it handles).
  """

  alias Alternera.Pipelines.FlowCheck
  alias Alternera.Pipelines.Matcher
  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.Runner.Error
  alias Alternera.Pipelines.Step
  alias Alternera.Pipelines.StepKinds
  alias Alternera.Plugin.Location

  # The order a step's phases run in for one exchange.
  @phases [
    {:request, 3, "request head"},
    {:request_body, 3, "request body"},
    {:response, 3, "response head"},
    {:response_body, 3, "response body"}
  ]

  # One location of each kind, as a step would name it, and what it means.
  @locations [
    {"query", %{in: :query, name: "q"},
     %{"name" => "the parameter; without one all of them as one JSON object (read only)"},
     "A query parameter of the request URL."},
    {"request_headers", %{in: :request_headers, name: "x"},
     %{"name" => "the header, any case; without one all of them as one JSON object (read only)"},
     "A request header."},
    {"request_body", %{in: :request_body, path: nil},
     %{"path" => "optional: a JSON dot path in the body (`user.id`); the whole body without one"},
     "The request body."},
    {"response_headers", %{in: :response_headers, name: "x"},
     %{"name" => "the header, any case; without one all of them as one JSON object (read only)"},
     "A response header."},
    {"response_body", %{in: :response_body, path: nil},
     %{"path" => "optional: a JSON dot path in the body; the whole body without one"},
     "The response body."},
    {"vars", %{in: :vars, name: "v"},
     %{"name" => "the variable: letters, digits and _, at most 64, not starting with a digit"},
     "A variable of the pipeline: set in one phase, read in a later one by the steps of the same pipeline; each pipeline, and each call, has its own."},
    {"response_status", %{in: :response_status}, %{}, "The response status code."},
    {"error", %{in: :error, name: "type"},
     %{
       "name" =>
         "one of type, message, step_id, status, attempt, step (the failed step: id, plugin, description, pipeline_id, pipeline_name), request (a Request step's call: method, url, query) or response (the response that failed it: status, headers, content_type, body, body_truncated, body_binary, exchange_id)"
     }, "The error a catch or On error handles (read only)."},
    {"steps", %{in: :steps, id: "s", output: "body", key: nil, path: nil},
     %{
       "id" => "an earlier step of the same pipeline",
       "output" => "one of its outputs: body, status, headers, outputs, valid, errors",
       "key" => "optional: a header (any case) or a named output",
       "path" => "optional: a JSON dot path inside the output (`value.0.No`)"
     },
     "What an earlier step of the same pipeline left (read only); a step that did not run reads as missing. Context or a parameter shares a value between pipelines."},
    {"path", %{in: :path, name: "id"},
     %{"name" => "a parameter the pipeline's path template names: {id} in /orders/{id}"},
     "A parameter of the pipeline's path template, percent-decoded (read only)."},
    {"input", %{in: :input, name: "i"},
     %{
       "name" => "the input: letters, digits and _, at most 64, not starting with a digit",
       "path" => "optional: a JSON dot path inside it"
     },
     "A parameter of the pipeline (read only): one the Call step that runs it passed, missing when not passed and outside a call; or, in a wrapper after its Continue, an inner parameter as the pipelines inside it wrote it, or its default."},
    {"outer", %{in: :outer, name: "w"},
     %{
       "name" => "the parameter: letters, digits and _, at most 64, not starting with a digit"
     },
     "An Outer pipeline parameter: an inner parameter of the pipelines around this one (write only, by a To row or a step's target); each wrapper that declares it reads it as input after its Continue."},
    {"context", %{in: :context, name: "c"},
     %{
       "name" => "a context name: letters, digits and _, at most 64, not starting with a digit",
       "path" => "optional: a JSON dot path inside it (read only; a write is whole)"
     },
     "A context value: written once by the pipeline that declares it, from a Before step on the request head; read by it, the pipelines inside it and the pipelines they call; missing when not written."},
    {"url", %{in: :url, name: nil},
     %{"name" => "optional: one of scheme, host, port, path or query; the whole URL without one"},
     "The request's URL as it stands at the step, an earlier rewrite included (read only); query is the query string without its ?, missing when empty."},
    {"method", %{in: :method}, %{}, "The request's method (read only)."},
    {"upstream", %{in: :upstream, name: "url"}, %{"name" => "url"},
     "Where the request will be sent (read only): a reverse site's upstream (scheme, host and port), the URL itself on the forward proxy."}
  ]

  @doc "The plugins and the vocabulary: what `describe_pipelines` returns."
  @spec describe() :: %{plugins: [map()], vocabulary: map()}
  def describe(tenant_id \\ :all),
    do: %{plugins: plugins(tenant_id), vocabulary: vocabulary()}

  @doc """
  Every installed plugin and pipeline construct (`StepKinds.all/0`), in
  display order: its id,
  name, description, the `sides` it may stand on
  (`request`, `response`, `on_error`; `pivot` for Continue and Upstream),
  whether a timeout stops it (`stoppable`; otherwise a late result is
  discarded), whether some of its steps can stream a body unheld
  (`streams`), whether its steps reach outside the proxy (`side_effect`: a
  call; the preview can play such a step) and whether it can take its
  output from a call live traffic recorded (`replays_recorded`), the
  `phases` it implements, the `outputs` it registers (`outputs/0`: what
  a step's To list may write, with each one's kind, whether it takes a
  key and which one a single `target` writes) and its `settings`
  (`settings_schema/0` without `direction`, which a step takes from its
  side) with the `settings_rules` over them.

  Given a tenant id, the plugins turned off for that tenant are left out
  (`StepKinds.offered/1`): the assistant is not offered what it cannot
  write.
  """
  @spec plugins(:all | String.t() | nil) :: [map()]
  def plugins(tenant_id \\ :all), do: Enum.map(kinds(tenant_id), &plugin/1)

  defp kinds(:all), do: StepKinds.all()
  defp kinds(tenant_id), do: StepKinds.offered(tenant_id)

  defp plugin(plugin) do
    meta = StepKinds.meta(plugin)

    %{
      id: meta.id,
      name: meta.name,
      description: meta.description,
      sides: Enum.map(plugin.sides(), &Atom.to_string/1),
      stoppable: stoppable?(plugin),
      side_effect: side_effect?(plugin),
      # Some steps of it can work on a body as it passes, unheld
      # (`Alternera.Plugin`'s "Streaming steps"); which ones, its
      # `Plugin.streams/2` says per step (`Pipelines.Validation`'s `streaming`).
      streams: StepKinds.streaming?(plugin),
      replays_recorded: function_exported?(plugin, :replay_recorded, 2),
      phases: phases(plugin),
      outputs: Enum.map(plugin.outputs(), &output/1),
      settings: plugin |> settings_fields(meta) |> Enum.map(&field/1),
      # The rules over the settings' top level (`settings_rules/0` of a
      # `settings: :cast` plugin), as `rule/1` gives them.
      settings_rules: plugin |> settings_rules() |> Enum.map(&rule/1)
    }
  end

  @doc """
  The rules over `plugin`'s settings' top level: its `settings_rules/0`,
  `[]` for a plugin that has none (`Alternera.Plugin.Settings`, "Rules").
  """
  @spec settings_rules(module()) :: [Alternera.Plugin.Settings.rule()]
  def settings_rules(plugin) do
    if Code.ensure_loaded?(plugin) and function_exported?(plugin, :settings_rules, 0),
      do: plugin.settings_rules(),
      else: []
  end

  # A rule as plain data: `%{rule: "one_of", keys: [...]}`, `keys` a list
  # of groups for `at_least_one`, `key` and `needs` for `requires`, `key`
  # and `directions` for `only_when`.
  defp rule({kind, keys}) when kind in [:one_of, :at_most_one, :together],
    do: %{rule: Atom.to_string(kind), keys: keys}

  defp rule({:at_least_one, groups}),
    do: %{rule: "at_least_one", keys: Enum.map(groups, &List.wrap/1)}

  defp rule({:requires, key, other}),
    do: %{rule: "requires", key: key, needs: List.wrap(other)}

  defp rule({:only_when, key, direction: directions}),
    do: %{rule: "only_when", key: key, directions: Enum.map(directions, &Atom.to_string/1)}

  @doc """
  Every installed plugin and pipeline construct (`StepKinds.all/0`), in
  display order, as a short row: its id, name, description, `source`
  (`built_in` for the ones the proxy ships, a construct included, `configured` for one installed from the `:plugins`
  application key, `experimental` for one installed only while
  `:experimental_plugins` is set), the OTP application and version it
  comes from. `plugins/0` has the settings,
  phases and outputs.
  """
  @spec installed(:all | String.t() | nil) :: [map()]
  def installed(tenant_id \\ :all), do: Enum.map(kinds(tenant_id), &installed_plugin/1)

  defp installed_plugin(plugin) do
    meta = StepKinds.meta(plugin)
    app = plugin_app(plugin)

    %{
      id: meta.id,
      name: meta.name,
      description: meta.description,
      source: Atom.to_string(StepKinds.source(plugin)),
      app: if(app, do: Atom.to_string(app)),
      version: app_version(app)
    }
  end

  defp plugin_app(plugin) do
    Code.ensure_loaded!(plugin)

    case :application.get_application(plugin) do
      {:ok, app} -> app
      :undefined -> nil
    end
  end

  defp app_version(nil), do: nil

  defp app_version(app) do
    case Application.spec(app, :vsn) do
      nil -> nil
      vsn -> to_string(vsn)
    end
  end

  @doc """
  Whether a step of `plugin` stops itself at its time left and keeps its
  policy (Script, Call, For each, Request); any other step is stopped at
  its timeout with the process running it (`Pipelines.StepWatchdog`),
  which ends the decision. Every implementation answers for the plugin as
  a whole (none reads its options), so it is asked with none.
  """
  @spec stoppable?(module()) :: boolean()
  def stoppable?(plugin) do
    Code.ensure_loaded!(plugin)
    StepKinds.flag(plugin, :stoppable?, %{}, nil)
  end

  @doc """
  Whether `plugin`'s steps reach outside the proxy (`side_effect?/0`): the
  editor marks them, and the preview can play them.
  """
  @spec side_effect?(module()) :: boolean()
  def side_effect?(plugin) do
    Code.ensure_loaded!(plugin)
    function_exported?(plugin, :side_effect?, 0) and plugin.side_effect?() == true
  end

  @doc "The phases `plugin` implements, in the order they run (e.g. `[\"request head\"]`)."
  @spec phases(module()) :: [String.t()]
  def phases(plugin) do
    Code.ensure_compiled!(plugin)

    for {fun, _arity, label} <- @phases,
        StepKinds.phase?(plugin, fun),
        do: label
  end

  @doc """
  The settings fields of `plugin` as a step stores them: its
  `settings_schema/0`, without `direction` for a directional plugin.
  """
  @spec settings_fields(module(), map()) :: [Alternera.Plugin.schema_field()]
  def settings_fields(plugin, meta \\ nil) do
    meta = meta || StepKinds.meta(plugin)
    fields = plugin.settings_schema()

    if Map.get(meta, :directional),
      do: Enum.reject(fields, &(&1.key == "direction")),
      else: fields
  end

  defp output(output) do
    %{
      name: output.name,
      label: output.label,
      description: output.description,
      kind: Atom.to_string(output.kind),
      keyed: output.keyed?,
      default: output.default?
    }
  end

  defp field(field) do
    field
    # Whether the cast trims a value is how it reads one, nothing a writer
    # of settings does differently; left out to keep each entry small.
    |> Map.delete(:trim)
    |> Map.update!(:type, &Atom.to_string/1)
    # The field's role (`Plugin.Signature`): what the field is to
    # the step, a location it reads, a target it writes, a template.
    |> maybe_update(:role, &Atom.to_string/1)
    # Whether a template may name a secret: `plain` ones go to a client.
    |> maybe_update(:secrecy, &Atom.to_string/1)
    |> maybe_update(:range, fn {min, max} -> %{min: min, max: max} end)
    |> maybe_update(:item, &item/1)
    # A field that holds a JSON Schema (`one`) or names to them (`by_key`).
    |> maybe_update(:json_schema, &Atom.to_string/1)
    # A field that names an API definition: `true` (checked against it)
    # or `document` (served whole), or `documents` (a list of names, served
    # whole, none for all).
    |> maybe_update(:api_definition, fn
      :document -> "document"
      :documents -> "documents"
      other -> other
    end)
    |> maybe_update(:configurable, fn
      :only -> "only"
      other -> other
    end)
    # A field a Configuration step fills on one side's steps only.
    |> maybe_update(:configurable_on, &Atom.to_string/1)
    # A direction field's directions, a location field's kinds.
    |> maybe_update(:allows, fn directions -> Enum.map(directions, &Atom.to_string/1) end)
    |> maybe_update(:kinds, fn kinds -> Enum.map(kinds, &to_string/1) end)
    # An object's known keys and the rules over them.
    |> maybe_update(:fields, fn fields -> Enum.map(fields, &field/1) end)
    |> maybe_update(:rules, fn rules -> Enum.map(rules, &rule/1) end)
  end

  defp item(:string), do: "string"

  defp item(%{fields: fields} = item) do
    %{fields: Enum.map(fields, &field/1)}
    |> put_rules(item)
  end

  defp item(%{tag: tag, variants: variants}) do
    %{
      tag: tag,
      variants:
        Enum.map(variants, fn variant ->
          variant
          |> Map.update!(:fields, fn fields -> Enum.map(fields, &field/1) end)
          |> maybe_update(:rules, fn rules -> Enum.map(rules, &rule/1) end)
        end)
    }
  end

  defp put_rules(map, %{rules: rules}), do: Map.put(map, :rules, Enum.map(rules, &rule/1))
  defp put_rules(map, _item), do: map

  defp maybe_update(map, key, fun) do
    case Map.fetch(map, key) do
      {:ok, value} -> Map.put(map, key, fun.(value))
      :error -> map
    end
  end

  @doc """
  The pipeline vocabulary:

    * `locations` — every location kind with its keys, a description and
      the sides a step may `read` and `write` it on;
    * `conditions` — the head condition types a pipeline match, a branch
      and a catch use (`match`), the types only a branch or a catch use
      (`node`), and `body_conditions_allowed: false` (a branch or catch reads
      heads and variables, never a body);
    * `error_types` — `Runner.Error.types/0`;
    * `limits` — variables, timeouts, the deadline, the call depth, step
      ids and descriptions.
  """
  @spec vocabulary() :: map()
  def vocabulary do
    %{
      locations: Enum.map(@locations, &location/1),
      conditions: conditions(),
      error_types: Error.types(),
      limits: limits()
    }
  end

  defp location({kind, location, keys, description}) do
    %{
      kind: kind,
      keys: keys,
      description: description,
      read: sides_where(location, :read),
      write: sides_where(location, :write)
    }
  end

  @sides [request: :request, answer: :answer, response: :response, on_error: :request]

  defp sides_where(location, access) do
    for {side, direction} <- @sides,
        Location.allowed(location, direction, access) == :ok,
        do: Atom.to_string(side)
  end

  defp conditions do
    vocabulary = Matcher.match_vocabulary()

    %{
      match:
        Enum.map(FlowCheck.match_types(), fn type ->
          entry = Map.fetch!(vocabulary, type)
          %{type: type, operators: entry.operators, keys: entry.keys}
        end),
      node: Enum.map(Matcher.node_condition_types(), &node_condition/1),
      negate: "every condition takes `negate: true`, which inverts it",
      body_conditions_allowed: false
    }
  end

  defp node_condition("var") do
    %{
      type: "var",
      operators: FlowCheck.var_operators(),
      keys: %{
        "name" => "the variable",
        "path" =>
          "optional: a JSON path inside the variable, like items.0.sku (text is read as JSON first)",
        "value" => "compared as text; a JSON value as its JSON; none for exists and not_empty"
      },
      sides: ["request", "response", "on_error"]
    }
  end

  defp node_condition("step") do
    %{
      type: "step",
      operators: FlowCheck.var_operators(),
      keys: %{
        "id" => "an earlier step of the same pipeline",
        "output" => "one of its outputs: body, status, headers, outputs, …",
        "key" => "optional: a header (any case) or a named output",
        "path" =>
          "optional: a JSON path inside the output, like value.0.No (text is read as JSON first)",
        "value" => "compared as text; a JSON value as its JSON"
      },
      sides: ["request", "response", "on_error"]
    }
  end

  defp node_condition("input") do
    %{
      type: "input",
      operators: FlowCheck.var_operators(),
      keys: %{
        "name" => "an input of the call the pipeline runs in, or an inner parameter",
        "path" => "optional: a JSON path inside the input",
        "value" => "compared as text; a JSON value as its JSON; absent when not passed"
      },
      sides: ["request", "response", "on_error"]
    }
  end

  defp node_condition("context") do
    %{
      type: "context",
      operators: FlowCheck.var_operators(),
      keys: %{
        "name" => "a context name this pipeline or one around it declares",
        "path" => "optional: a JSON path inside the value",
        "value" => "compared as text; a JSON value as its JSON; absent when not written"
      },
      sides: ["request", "response", "on_error"]
    }
  end

  defp node_condition("response_status") do
    %{
      type: "response_status",
      operators: FlowCheck.status_operators(),
      keys: %{"value" => "a status, a list (in_list), a class like 5xx, a range like 500-599"},
      sides: ["response", "on_error"]
    }
  end

  defp node_condition("response_header") do
    %{
      type: "response_header",
      operators: FlowCheck.var_operators(),
      keys: %{
        "name" => "the response header, any case",
        "value" =>
          "compared as text; a header sent more than once as its values joined with \", \""
      },
      sides: ["response", "on_error"]
    }
  end

  defp node_condition("error") do
    %{
      type: "error",
      operators: FlowCheck.var_operators(),
      names: FlowCheck.error_fields(),
      keys: %{
        "name" => "the error field",
        "key" =>
          "with name outputs: a value the failed step's To rows selected, by the variable a row writes, else its output (headers.etag)",
        "path" =>
          "with name step, request or response: optional, a dot path inside it (status, body.error.code, url); with name cause (the error an On error was handling when it failed itself): a dot path inside it (type, response.status), needed unless the operator is exists or not_empty",
        "value" => "compared as text"
      },
      sides: ["request", "response", "on_error"]
    }
  end

  defp limits do
    %{
      max_vars: Location.max_vars(),
      max_var_bytes: Location.max_var_bytes(),
      timeout_ms: %{min: 1, max: Runner.max_timeout_ms(), default: Runner.default_timeout_ms()},
      deadline_ms: %{min: 1, max: Runner.max_timeout_ms(), default: Runner.default_deadline_ms()},
      # 0 is the instance's ceiling (`HeldDiskBudget.body_max_bytes/0`).
      body_max_bytes: %{min: 0, max: nil, default: nil},
      over_limit: %{values: ["refuse", "bypass", "warn"], default: "refuse"},
      # The level a step failure goes to the log at (`Runner`'s `failure_level/2`).
      failure_log_level: %{values: ["off", "debug", "info", "warning", "error"], default: "debug"},
      # When a body's JSON index is built (`Runner.json_index/2`).
      request_body_index: %{values: ["auto", "always", "off"], default: "auto"},
      response_body_index: %{values: ["auto", "always", "off"], default: "auto"},
      max_call_depth: Runner.max_call_depth(),
      max_id_length: Step.max_id_length(),
      max_description_length: Step.max_description_length()
    }
  end
end
