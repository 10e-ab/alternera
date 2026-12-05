defmodule Alternera.Pipelines.TenantVars do
  @moduledoc """
  Tenant variables (`Alternera.Testing.Variable`) as pipeline steps
  and conditions read them.

  Two kinds of reference, each checked against the variable it names:

    * `{{NAME}}` — a plain variable. Allowed in every step setting that
      takes references and in pipeline conditions.
    * `{{secret.NAME}}` — a secret variable (`is_secret`). Allowed only
      where the value leaves the proxy toward the upstream (a plugin's
      `templates/1` says which settings those are). A step never sees the
      value: it writes the reference stamped with its exchange's token
      (`with_token/2`, `Pipelines.WireSecrets.stamp/2`), which is
      replaced only where the request is written to a socket
      (`Pipelines.WireSecrets`); the recording keeps the reference as
      the setting holds it.

  A plain reference to a secret variable, or a secret reference to a plain
  one, does not resolve: the kind is a declaration the store checks, so
  making a variable secret later stops every plain use of it.

  Plain references resolve when the step's phase runs, never earlier: the
  prepared settings are embedded in the compiled pipelines module and the
  export, so they must hold the reference text only. A secret reference
  is checked then (the name must be a secret the tenant defines) and
  written stamped.

  ## The scope

  `scope/2` reads the variables a pipeline resolves in from
  `Testing.VariableSubstitutor`'s cache: the tenant's global variables,
  with an environment's own values over them. `environment/1` answers
  which environment that is, from the request the pipeline runs for (the
  proxy user's, else the reverse site's, `Proxy.RequestEnvironment`); it
  is the one place that decides it. Every load on the pipeline path goes
  through those two functions.
  """

  require Logger

  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Hooks
  alias Alternera.Pipelines.Node
  alias Alternera.Pipelines.StepKinds
  alias Alternera.Pipelines.WireSecrets
  alias Alternera.Plugin.UnresolvedVariableError

  @ref ~r/\{\{(secret\.)?([A-Z0-9_]+)\}\}/

  @type scope :: %{
          required(:tenant_id) => String.t(),
          required(:environment) => String.t() | nil,
          required(:values) => %{String.t() => String.t()},
          required(:secret_keys) => MapSet.t(String.t()),
          optional(:token) => String.t() | nil
        }

  @type refs :: %{plain: [String.t()], secret: [String.t()]}

  @type part :: {:text, String.t()} | {:ref, :plain | :secret, String.t(), String.t()}

  @doc "The pattern of a reference: `{{NAME}}` or `{{secret.NAME}}`."
  @spec pattern() :: Regex.t()
  def pattern, do: @ref

  @doc """
  The environment a pipeline running for `request` resolves its references
  in: the one the door put on the request's `auth_info`
  (`Proxy.RequestEnvironment.put/2`), else `nil`, the tenant's global
  variables alone. A run with no request (a schedule, a consumed message)
  or a request in no environment gets `nil`. The only function that
  decides it.
  """
  @spec environment(map() | nil) :: String.t() | nil
  def environment(%{auth_info: %{environment_id: environment_id}})
      when is_binary(environment_id),
      do: environment_id

  def environment(_request), do: nil

  @doc """
  `environment/1` for a step's plugin context: the request of its view,
  else the runner's `exchange_request`, else the context's own
  `environment_id` (a trigger's message source, `Triggers.Source`, runs
  outside any exchange).
  """
  @spec context_environment(map()) :: String.t() | nil
  def context_environment(%{view: %{request: %{} = request}}), do: environment(request)
  def context_environment(%{exchange_request: %{} = request}), do: environment(request)
  def context_environment(%{environment_id: id}) when is_binary(id), do: id
  def context_environment(_context), do: nil

  @doc """
  The variables a step resolves against: the values (secrets decrypted;
  one that cannot be decrypted is absent) and the names that are secret.
  `nil` without a tenant.
  """
  @spec scope(String.t() | nil, String.t() | nil) :: scope() | nil
  def scope(nil, _environment), do: nil

  def scope(tenant_id, environment) do
    {values, secret_keys} = Hooks.load_variables_with_secrets(tenant_id, environment)

    %{
      tenant_id: tenant_id,
      environment: environment,
      values: values,
      secret_keys: MapSet.new(secret_keys)
    }
  end

  @doc """
  `scope/2` that says when the variables could not be read: `{:ok,
  scope}`, or `:error` rather than a scope with none. For a caller that
  acts on a variable being gone (a plugin host stopped when one it reads
  is deleted), which a failed read must not look like.
  """
  @spec fetch_scope(String.t(), String.t() | nil) :: {:ok, scope()} | :error
  def fetch_scope(tenant_id, environment) do
    with {:ok, {values, secret_keys}} <-
           Hooks.fetch_variables_with_secrets(tenant_id, environment) do
      {:ok,
       %{
         tenant_id: tenant_id,
         environment: environment,
         values: values,
         secret_keys: MapSet.new(secret_keys)
       }}
    end
  end

  @doc """
  `scope` for the exchange whose token is `token`
  (`Pipelines.WireSecrets.new_token/0`): a secret reference then resolves
  to the reference stamped with it (`value/4`). Without a token it
  resolves to `{{secret.NAME}}`, which no socket write resolves.
  """
  @spec with_token(scope() | nil, String.t() | nil) :: scope() | nil
  def with_token(nil, _token), do: nil
  def with_token(scope, token), do: Map.put(scope, :token, token)

  @doc """
  The names of the variables a step of the tenant can resolve against, in
  any environment it runs in (`Hooks.variable_names_everywhere/1`): no
  value is read or decrypted. A name that is plain in one environment and
  secret in another is in neither list, as no reference to it passes the
  save check (`kind_errors_everywhere/2`).
  """
  @spec names(String.t() | nil) :: %{plain: [String.t()], secret: [String.t()]}
  def names(nil), do: %{plain: [], secret: []}

  def names(tenant_id) do
    %{plain: plain, secret: secret} = union(Hooks.variable_names_everywhere(tenant_id))
    mixed = MapSet.intersection(MapSet.new(plain), MapSet.new(secret))

    %{
      plain: Enum.reject(plain, &MapSet.member?(mixed, &1)),
      secret: Enum.reject(secret, &MapSet.member?(mixed, &1))
    }
  end

  defp union(everywhere) do
    %{
      plain: everywhere |> Enum.flat_map(& &1.plain) |> Enum.uniq() |> Enum.sort(),
      secret: everywhere |> Enum.flat_map(& &1.secret) |> Enum.uniq() |> Enum.sort()
    }
  end

  @doc "Whether `text` holds a reference."
  @spec references?(term()) :: boolean()
  def references?(text) when is_binary(text),
    do: String.contains?(text, "{{") and Regex.match?(@ref, text)

  def references?(_text), do: false

  @doc """
  The references `text` holds, each name once, by kind.

      iex> Alternera.Pipelines.TenantVars.refs("{{A}}/{{secret.B}}/{{A}}")
      %{plain: ["A"], secret: ["B"]}
  """
  @spec refs(term()) :: refs()
  def refs(text) when is_binary(text) do
    if String.contains?(text, "{{") do
      Regex.scan(@ref, text)
      |> Enum.reduce(%{plain: [], secret: []}, fn
        [_whole, "", name], acc -> add(acc, :plain, name)
        [_whole, _secret, name], acc -> add(acc, :secret, name)
      end)
    else
      %{plain: [], secret: []}
    end
  end

  def refs(_text), do: %{plain: [], secret: []}

  @doc "The references of every text in `texts`, merged."
  @spec refs_in([String.t()]) :: refs()
  def refs_in(texts) when is_list(texts) do
    Enum.reduce(texts, %{plain: [], secret: []}, fn text, acc ->
      %{plain: plain, secret: secret} = refs(text)
      %{plain: Enum.uniq(acc.plain ++ plain), secret: Enum.uniq(acc.secret ++ secret)}
    end)
  end

  @doc "Whether `refs` names nothing; refs that could not be read (`:unknown`) are not nothing."
  @spec none?(refs() | :unknown) :: boolean()
  def none?(%{plain: [], secret: []}), do: true
  def none?(_refs), do: false

  defp add(acc, kind, name) do
    if name in acc[kind], do: acc, else: Map.update!(acc, kind, &(&1 ++ [name]))
  end

  @doc """
  `text` cut into literal text and references, in order. The literal parts
  are what a template's other syntax (`${…}`) applies to, so a value a
  reference resolves to is never read as a template again.
  """
  @spec split(String.t()) :: [part()]
  def split(text) when is_binary(text) do
    Regex.split(@ref, text, include_captures: true)
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(fn part ->
      case Regex.run(@ref, part) do
        [^part, "", name] -> {:ref, :plain, name, part}
        [^part, _secret, name] -> {:ref, :secret, name, part}
        _ -> {:text, part}
      end
    end)
  end

  @doc """
  `scope` as a step sees it: the same scope without the secrets' values.
  A step resolves a secret reference to the reference stamped with the
  scope's token (`value/4`), which needs the secret's name and the token
  only; the value goes in where the request leaves the proxy
  (`Pipelines.WireSecrets`, which builds its own scope). So no plugin's
  context holds a decrypted secret.
  """
  @spec for_step(scope() | nil) :: scope() | nil
  def for_step(nil), do: nil

  def for_step(%{values: values, secret_keys: secret_keys} = scope),
    do: %{scope | values: Map.drop(values, MapSet.to_list(secret_keys))}

  @doc """
  The text one reference resolves to in `scope` at step time, or why it
  does not: a plain variable's value; for a secret, the reference stamped
  with the scope's token (`with_token/2`), once the name is checked to be
  a secret the tenant defines (`Pipelines.WireSecrets` puts the value in
  where the request leaves the proxy).

  Options:
    * `:allow_secret?` (default true) — false refuses a secret reference
      (a condition, a Fail message, a Respond answer).
  """
  @spec value(:plain | :secret, String.t(), scope() | nil, keyword()) ::
          {:ok, String.t()} | {:error, String.t()}
  def value(kind, name, scope, opts \\ [])

  def value(:secret, name, scope, opts) do
    cond do
      Keyword.get(opts, :allow_secret?, true) == false ->
        {:error, "a secret reference ({{secret.#{name}}}) cannot be used here"}

      not secret?(scope, name) ->
        not_secret(name, scope)

      true ->
        {:ok, WireSecrets.stamp(name, Map.get(scope, :token))}
    end
  end

  def value(:plain, name, scope, _opts) do
    cond do
      scope != nil and MapSet.member?(scope.secret_keys, name) ->
        {:error, "{{#{name}}} is a secret variable; reference it as {{secret.#{name}}}"}

      scope != nil and Map.has_key?(scope.values, name) ->
        {:ok, Map.fetch!(scope.values, name)}

      true ->
        {:error, "variable {{#{name}}} is not defined"}
    end
  end

  @doc """
  The value of the secret `name` in `scope`, for the code that writes a
  request to a socket (`Pipelines.WireSecrets`): `:unknown` when `name`
  is not a secret the tenant defines (the reference is then text, not
  the proxy's), `{:error, message}` when it is one that cannot be
  decrypted.
  """
  @spec secret_value(String.t(), scope() | nil) ::
          {:ok, String.t()} | :unknown | {:error, String.t()}
  def secret_value(name, scope) do
    if secret?(scope, name), do: decrypted(name, scope), else: :unknown
  end

  defp secret?(nil, _name), do: false
  defp secret?(scope, name), do: MapSet.member?(scope.secret_keys, name)

  defp not_secret(name, %{values: values}) when is_map_key(values, name),
    do:
      {:error,
       "{{secret.#{name}}} names a variable that is not secret; reference it as {{#{name}}}"}

  defp not_secret(name, _scope), do: {:error, "variable {{secret.#{name}}} is not defined"}

  defp decrypted(name, scope) do
    case Map.fetch(scope.values, name) do
      {:ok, value} -> {:ok, value}
      :error -> {:error, "secret variable {{secret.#{name}}} cannot be decrypted"}
    end
  end

  @doc """
  `text` with every reference resolved in `scope` (`value/4`), the literal
  parts passed through `literal` (`${…}` substitution, or the identity).
  `{:error, message}` at the first reference that does not resolve.
  """
  @spec resolve(String.t(), scope() | nil, keyword(), (String.t() -> String.t())) ::
          {:ok, String.t()} | {:error, String.t()}
  def resolve(text, scope, opts \\ [], literal \\ & &1)

  def resolve(text, scope, opts, literal) when is_binary(text) do
    if references?(text) do
      text
      |> split()
      |> Enum.reduce_while({:ok, []}, fn
        {:text, part}, {:ok, acc} ->
          {:cont, {:ok, [literal.(part) | acc]}}

        {:ref, kind, name, _raw}, {:ok, acc} ->
          case value(kind, name, scope, opts) do
            {:ok, value} -> {:cont, {:ok, [value | acc]}}
            {:error, message} -> {:halt, {:error, message}}
          end
      end)
      |> case do
        {:ok, parts} -> {:ok, parts |> Enum.reverse() |> IO.iodata_to_binary()}
        error -> error
      end
    else
      {:ok, literal.(text)}
    end
  end

  @doc "`resolve/4`, raising `Plugin.UnresolvedVariableError` when a reference does not resolve."
  @spec resolve!(String.t(), scope() | nil, keyword(), (String.t() -> String.t())) :: String.t()
  def resolve!(text, scope, opts \\ [], literal \\ & &1) do
    case resolve(text, scope, opts, literal) do
      {:ok, resolved} -> resolved
      {:error, message} -> raise UnresolvedVariableError, message: message
    end
  end

  @doc """
  The problems a step's references have against the tenant's variables, at
  save: `{errors, warnings}`. `templates` pairs each text with the kind the
  setting allows (`:secret` allows both kinds, `:plain` plain only). A
  secret reference where only plain is allowed, and a reference whose kind
  disagrees with the variable it names, are errors; a name the tenant does
  not define is a warning (the variable may be created after an import).
  """
  @spec check([{String.t(), :plain | :secret}], scope() | nil) :: {[String.t()], [String.t()]}
  def check(templates, scope) do
    templates
    |> Enum.flat_map(fn {text, allowed} ->
      %{plain: plain, secret: secret} = refs(text)

      Enum.map(plain, &{:plain, &1, allowed}) ++ Enum.map(secret, &{:secret, &1, allowed})
    end)
    |> Enum.uniq()
    |> Enum.reduce({[], []}, fn {kind, name, allowed}, {errors, warnings} ->
      case problem(kind, name, allowed, scope) do
        nil -> {errors, warnings}
        {:error, message} -> {[message | errors], warnings}
        {:warning, message} -> {errors, [message | warnings]}
      end
    end)
    |> then(fn {errors, warnings} ->
      {errors |> Enum.reverse() |> Enum.uniq(), warnings |> Enum.reverse() |> Enum.uniq()}
    end)
  end

  @doc """
  The secret references in `templates` that sit where only plain ones are
  allowed: needs no variables, so it is checked on every write.
  """
  @spec placement_errors([{String.t(), :plain | :secret}]) :: [String.t()]
  def placement_errors(templates) do
    for {text, :plain} <- templates,
        name <- refs(text).secret,
        uniq: true,
        do: "a secret reference ({{secret.#{name}}}) cannot be used in this setting"
  end

  @doc """
  The references in `templates` whose kind disagrees with the variable
  they name in `scope`. A name `scope` does not define is not one of them
  (`check/2` warns about it).
  """
  @spec kind_errors([{String.t(), :plain | :secret}], scope() | nil) :: [String.t()]
  def kind_errors(templates, scope) do
    {errors, _warnings} =
      check(Enum.map(templates, fn {text, _kind} -> {text, :secret} end), scope)

    errors
  end

  @doc """
  `kind_errors/2` wherever a pipeline of `tenant_id` can run: against the
  global variables and against each environment's
  (`Hooks.variable_names_everywhere/1`, names only), so a reference is
  refused when its kind is wrong in any of them and accepted when the
  variable is defined in only some.
  """
  @spec kind_errors_everywhere([{String.t(), atom()}], String.t() | nil) :: [String.t()]
  def kind_errors_everywhere(_templates, nil), do: []

  def kind_errors_everywhere(templates, tenant_id) do
    tenant_id
    |> Hooks.variable_names_everywhere()
    |> Enum.flat_map(fn %{plain: plain, secret: secret} ->
      kind_errors(templates, %{
        tenant_id: tenant_id,
        environment: nil,
        values: Map.new(plain, &{&1, ""}),
        secret_keys: MapSet.new(secret)
      })
    end)
    |> Enum.uniq()
  end

  defp problem(:secret, name, :plain, _scope),
    do: {:error, "a secret reference ({{secret.#{name}}}) cannot be used in this setting"}

  defp problem(kind, name, _allowed, scope) do
    defined? =
      scope != nil and
        (Map.has_key?(scope.values, name) or MapSet.member?(scope.secret_keys, name))

    secret? = scope != nil and MapSet.member?(scope.secret_keys, name)

    cond do
      not defined? ->
        {:warning, "references #{text(kind, name)}, which this tenant does not define"}

      kind == :plain and secret? ->
        {:error, "{{#{name}}} is a secret variable; reference it as {{secret.#{name}}}"}

      kind == :secret and not secret? ->
        {:error,
         "{{secret.#{name}}} names a variable that is not secret; reference it as {{#{name}}}"}

      true ->
        nil
    end
  end

  defp text(:plain, name), do: "{{#{name}}}"
  defp text(:secret, name), do: "{{secret.#{name}}}"

  # ── a pipeline's references ────────────────────────────────────────────

  @condition_fields ["value", "pattern", "expected_value"]

  @doc """
  The texts of a pipeline that take references, each with the kind it
  allows (`check/2`): the settings every step's plugin names
  (`templates/1`, with the direction its side of the flow gives it) and
  the values of the match conditions and of every branch and catch
  condition (plain only: a condition must not be a way to test a secret's
  value). `lists` maps `flow` and `on_error` to their nodes; `conditions`
  are the match conditions (nil when not part of the write).
  """
  @spec templates_of(map(), list() | nil) :: [{String.t(), :plain | :secret}]
  def templates_of(lists, conditions \\ nil) do
    lists
    |> placed_templates(conditions)
    |> Enum.flat_map(fn {_place, templates} -> templates end)
  end

  @doc """
  `templates_of/2` by where each text is: `{node, templates}` for every node
  of the lists, depth first, then `{:conditions, templates}` for the match
  conditions. A release's manifest (`Pipelines.VariableManifest`) names
  where each variable is used from it.
  """
  @spec placed_templates(map(), list() | nil) :: [{map() | :conditions, list()}]
  def placed_templates(lists, conditions \\ nil) do
    in_lists =
      Enum.flat_map(lists, fn {key, nodes} ->
        key
        |> sided(List.wrap(nodes))
        |> Enum.flat_map(fn {node, direction} ->
          Node.walk([node], key, fn node, _path -> {node, node_templates(node, direction)} end)
        end)
      end)

    in_lists ++ [{:conditions, condition_templates(conditions)}]
  end

  # Each top-level node with the direction its section gives it, as the
  # runner prepares it (`Flow.direction/1`): Before `request`, own
  # Implementation steps `answer`, After `response` (and the catches of a
  # Try around the pivot, which run on the response). On error is checked
  # for the request.
  defp sided(key, nodes) when key in [:implementation, "implementation"] do
    direction = if Flow.pivot_kind(nodes) == nil, do: "answer", else: "response"
    Enum.map(nodes, &{&1, direction})
  end

  defp sided(key, nodes) when key in [:after, "after"], do: Enum.map(nodes, &{&1, "response"})
  defp sided(_key, nodes), do: Enum.map(nodes, &{&1, "request"})

  @doc "The values of `conditions` that take references, each plain only."
  @spec condition_templates(list() | nil) :: [{String.t(), :plain}]
  def condition_templates(conditions) when is_list(conditions) do
    for %{} = condition <- conditions,
        field <- @condition_fields,
        value = Map.get(condition, field),
        is_binary(value),
        do: {value, :plain}
  end

  def condition_templates(_conditions), do: []

  defp node_templates(%{} = node, direction) do
    case Node.type(node) do
      :step -> step_templates(node, direction)
      :choice -> node |> get(:branches) |> List.wrap() |> when_templates()
      :try -> node |> get(:catches) |> List.wrap() |> when_templates()
      :cache -> node |> Node.with_settings_inline() |> cache_templates()
      guard when guard in [:throttle, :circuit_breaker, :around] -> []
    end
  end

  defp node_templates(_node, _direction), do: []

  # A cache's key, and its conditions as a branch's are.
  defp cache_templates(node) do
    key = if is_binary(get(node, :key)), do: [{get(node, :key), :plain}], else: []

    key ++
      when_templates([%{when: get(node, :skip_lookup_when)}, %{when: get(node, :store_when)}])
  end

  defp when_templates(entries) do
    Enum.flat_map(entries, fn
      %{} = entry -> entry |> get(:when) |> condition_templates()
      _other -> []
    end)
  end

  @doc """
  The texts of one step that take references (its plugin's
  `templates/1`), with `direction` (`"request"`, `"response"` or
  `"answer"`) given to a directional plugin, as the runner prepares it.
  """
  @spec step_templates(map(), String.t()) ::
          [{String.t(), :plain | :secret} | {:unreadable, String.t()}]
  def step_templates(step, direction) do
    with id when is_binary(id) <- get(step, :plugin),
         {:ok, plugin} <- StepKinds.fetch(id),
         true <- function_exported?(plugin, :templates, 1),
         %{} = settings <- get(step, :settings) do
      settings =
        if Map.get(StepKinds.meta(plugin), :directional, false) == true,
          do: Map.put(settings, "direction", direction || "request"),
          else: settings

      plugin.templates(settings)
    else
      _ -> []
    end
  rescue
    # Settings the plugin cannot read for references are not taken as
    # having none: that would let a secret through the save-time checks.
    # The step is marked unreadable and `ValidateTenantVars` refuses it.
    error ->
      id = get(step, :plugin)

      Logger.error(
        "Could not read the variable references of a #{inspect(id)} step: " <>
          "#{inspect(error.__struct__)}: #{Exception.message(error)}"
      )

      [{:unreadable, to_string(id)}]
  end

  @doc """
  The plugins of the steps in `templates` (`templates_of/2`) whose settings
  could not be read for references; a save refuses them.
  """
  @spec unreadable([tuple()]) :: [String.t()]
  def unreadable(templates), do: for({:unreadable, id} <- templates, uniq: true, do: id)

  defp get(map, :plugin), do: Node.step_kind(map)
  defp get(map, :settings), do: Node.settings(map)
  defp get(map, key), do: Map.get(map, Atom.to_string(key), Map.get(map, key))

  @doc """
  The warnings for a pipeline's references against its tenant's
  variables: each name it references that the tenant does not define.
  For the editor and the validate action; a save does not refuse them.
  """
  @spec warnings(map(), list() | nil, String.t() | nil) :: [String.t()]
  def warnings(sections, conditions, tenant_id) do
    case templates_of(sections, conditions) do
      [] ->
        []

      templates ->
        # A name no environment defines is warned about as undefined; one
        # only some environments define, with the places it does not
        # resolve: Global, for a request in no environment, and every
        # other environment.
        everywhere = Hooks.variable_names_everywhere(tenant_id)
        %{plain: plain, secret: secret} = union(everywhere)

        scope = %{
          tenant_id: tenant_id,
          environment: nil,
          values: Map.new(plain, &{&1, ""}),
          secret_keys: MapSet.new(secret)
        }

        {_errors, warnings} = check(templates, scope)
        warnings ++ partly_defined(templates, everywhere)
    end
  end

  # The references of `templates` to a name Global does not define but some
  # environment does: it resolves only in those.
  defp partly_defined(templates, [%{environment: nil} = global | environments]) do
    defined = fn entry, name -> name in entry.plain or name in entry.secret end

    templates
    |> Enum.flat_map(fn {text, _allowed} ->
      %{plain: plain, secret: secret} = refs(text)
      Enum.map(plain, &{:plain, &1}) ++ Enum.map(secret, &{:secret, &1})
    end)
    |> Enum.uniq()
    |> Enum.flat_map(fn {kind, name} ->
      case for(entry <- environments, defined.(entry, name), do: entry.environment) do
        [] ->
          []

        in_environments ->
          if defined.(global, name),
            do: [],
            else: [
              "references #{text(kind, name)}, which only #{Enum.join(in_environments, ", ")} " <>
                "define; a request in no environment or in another one does not resolve it"
            ]
      end
    end)
  end

  defp partly_defined(_templates, _everywhere), do: []
end
