defmodule AlterneraProxy.PluginWasmFramework.Uses do
  @moduledoc """
  The named parameters an uploaded module declares, and how a step's
  bindings turn them into the tenant's own stores, pipelines, variables
  and secrets.

  A module declares what it reaches in one custom section,
  `alternera.uses`, holding UTF-8 JSON:

      {"stores": {"sessions": ["get", "put"]},
       "pipelines": ["enrich"],
       "variables": ["region"],
       "secrets": ["api_key"]}

  Every key is optional. A store parameter names the operations the
  module uses on it (`get`, `put`, `update`, `delete`, `list`); a
  pipeline, variable or secret parameter is a name alone. A parameter
  name is 1 to 64 characters of letters, digits, `_`, `.` and `-`.

  The guest calls a host operation with its own parameter name
  (`store.get` with `["sessions", key]`); the step's settings bind each
  parameter to a real name (`"bindings"`, `bindings/1`), and the host
  translates the call (`translate/3`) and refuses one the declaration
  does not cover. The binding is the grant: a module reaches exactly the
  stores, pipelines, variables and secrets its step names. `log` is
  always allowed and is no parameter.

  The declaration is read from the module's bytes when the module is
  prepared and kept with the compiled module, so what is enforced is
  bound to the digest that runs. A module with no section declares
  nothing and may only `log`. Shipped languages have no declaration
  (`nil`): their scripts call by real name.
  """

  @kinds %{
    "stores" => :stores,
    "pipelines" => :pipelines,
    "variables" => :variables,
    "secrets" => :secrets
  }
  @store_ops ~w(get put update delete list)
  @name ~r/\A[A-Za-z0-9_.\-]{1,64}\z/
  @max_bytes 16 * 1024

  defstruct stores: %{}, pipelines: [], variables: [], secrets: []

  @typedoc """
  A declaration: each store parameter with the operations used on it,
  and the pipeline, variable and secret parameters.
  """
  @type t :: %__MODULE__{
          stores: %{String.t() => [String.t()]},
          pipelines: [String.t()],
          variables: [String.t()],
          secrets: [String.t()]
        }

  @typedoc "A step's bindings: for each kind, parameter name to real name."
  @type bindings :: %{atom() => %{String.t() => String.t()}}

  @doc "The section's name."
  @spec section() :: String.t()
  def section, do: "alternera.uses"

  @doc "The kinds, as the settings and the section name them."
  @spec kinds() :: [String.t()]
  def kinds, do: ~w(stores pipelines variables secrets)

  @doc """
  Reads a module's declaration from its custom sections' contents (none,
  or exactly one): an empty declaration when there is none.
  """
  @spec parse([binary()]) :: {:ok, t()} | {:error, String.t()}
  def parse([]), do: {:ok, %__MODULE__{}}

  def parse([content]) when byte_size(content) > @max_bytes,
    do: {:error, "its #{section()} section is larger than #{div(@max_bytes, 1024)} KiB"}

  def parse([content]) do
    case Jason.decode(content) do
      {:ok, map} when is_map(map) -> declaration(map)
      {:ok, _other} -> {:error, "its #{section()} section is not a JSON object"}
      {:error, _error} -> {:error, "its #{section()} section is not valid JSON"}
    end
  end

  def parse([_first | _more]), do: {:error, "it has more than one #{section()} section"}

  defp declaration(map) do
    case Map.keys(map) -- Map.keys(@kinds) do
      [] ->
        Enum.reduce_while(map, {:ok, %__MODULE__{}}, fn {key, value}, {:ok, acc} ->
          case kind(Map.fetch!(@kinds, key), value) do
            {:ok, parsed} -> {:cont, {:ok, Map.put(acc, Map.fetch!(@kinds, key), parsed)}}
            {:error, message} -> {:halt, {:error, message}}
          end
        end)

      unknown ->
        {:error,
         "its #{section()} section names unknown kind(s): #{Enum.join(Enum.sort(unknown), ", ")}"}
    end
  end

  defp kind(:stores, stores) when is_map(stores) do
    Enum.reduce_while(stores, {:ok, %{}}, fn {name, ops}, {:ok, acc} ->
      with :ok <- param_name(name),
           :ok <- store_ops(name, ops) do
        {:cont, {:ok, Map.put(acc, name, Enum.uniq(ops))}}
      else
        {:error, message} -> {:halt, {:error, message}}
      end
    end)
  end

  defp kind(:stores, _other),
    do: {:error, "its #{section()} section's stores must map names to operations"}

  defp kind(_kind, names) when is_list(names) do
    case Enum.find(names, &(param_name(&1) != :ok)) do
      nil -> {:ok, Enum.uniq(names)}
      bad -> param_name(bad)
    end
  end

  defp kind(kind, _other),
    do: {:error, "its #{section()} section's #{kind} must be a list of names"}

  defp param_name(name) when is_binary(name) do
    if Regex.match?(@name, name),
      do: :ok,
      else: {:error, "its #{section()} section has an invalid parameter name #{inspect(name)}"}
  end

  defp param_name(other),
    do:
      {:error,
       "its #{section()} section has an invalid parameter name #{inspect(other, limit: 3)}"}

  defp store_ops(name, ops) when is_list(ops) and ops != [] do
    case Enum.reject(ops, &(&1 in @store_ops)) do
      [] ->
        :ok

      bad ->
        {:error,
         "its #{section()} section gives store #{name} unknown operation(s) " <>
           "#{inspect(bad, limit: 3)}; known: #{Enum.join(@store_ops, ", ")}"}
    end
  end

  defp store_ops(name, _ops),
    do: {:error, "its #{section()} section must list the operations used on store #{name}"}

  @doc "Whether the declaration names nothing."
  @spec empty?(t()) :: boolean()
  def empty?(%__MODULE__{} = uses),
    do:
      uses.stores == %{} and uses.pipelines == [] and uses.variables == [] and uses.secrets == []

  @doc """
  The declaration's parameters, kind by kind, each as `{name, ops}` (ops
  nil for a kind with none): what the step editor lists.
  """
  @spec params(t()) :: [{atom(), String.t(), [String.t()] | nil}]
  def params(%__MODULE__{} = uses) do
    Enum.map(Enum.sort(uses.stores), fn {name, ops} -> {:stores, name, ops} end) ++
      for kind <- [:pipelines, :variables, :secrets],
          name <- Enum.sort(Map.fetch!(uses, kind)),
          do: {kind, name, nil}
  end

  @doc "The declaration as the JSON-ready map a step's display keeps."
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = uses) do
    %{
      "stores" => uses.stores,
      "pipelines" => uses.pipelines,
      "variables" => uses.variables,
      "secrets" => uses.secrets
    }
  end

  @doc """
  Reads a step's `bindings` setting: for each kind, a map of parameter
  name to a real name. Nil is no bindings.
  """
  @spec bindings(term()) :: {:ok, bindings()} | {:error, String.t()}
  def bindings(nil), do: {:ok, %{}}

  def bindings(map) when is_map(map) do
    Enum.reduce_while(map, {:ok, %{}}, fn {key, value}, {:ok, acc} ->
      key = to_string(key)

      case {Map.fetch(@kinds, key), value} do
        {{:ok, kind}, names} when is_map(names) ->
          case binding_names(key, names) do
            {:ok, names} -> {:cont, {:ok, Map.put(acc, kind, names)}}
            error -> {:halt, error}
          end

        {{:ok, _kind}, _other} ->
          {:halt, {:error, "bindings: #{key} must map parameter names to names"}}

        {:error, _value} ->
          {:halt,
           {:error, "bindings: unknown kind #{inspect(key)}; known: #{Enum.join(kinds(), ", ")}"}}
      end
    end)
  end

  def bindings(_other), do: {:error, "bindings must be an object"}

  defp binding_names(key, names) do
    Enum.reduce_while(names, {:ok, %{}}, fn {param, real}, {:ok, acc} ->
      param = to_string(param)

      cond do
        not is_binary(real) ->
          {:halt, {:error, "bindings: #{key} #{param} must name a #{noun(key)}"}}

        String.trim(real) == "" ->
          {:cont, {:ok, acc}}

        true ->
          real = String.trim(real)

          case real_name(key, real) do
            :ok -> {:cont, {:ok, Map.put(acc, param, real)}}
            {:error, why} -> {:halt, {:error, "bindings: #{key} #{param}: #{why}"}}
          end
      end
    end)
  end

  # A tenant variable or secret is named as the tenant names one (upper
  # case letters, digits, `_`), since its binding becomes a `{{NAME}}` or
  # `{{secret.NAME}}` template; a store or pipeline name may hold spaces
  # but no braces or control characters, which a template or a log line
  # would misread.
  defp real_name(kind, real) when kind in ["variables", "secrets"] do
    if Regex.match?(~r/\A[A-Z0-9_]{1,255}\z/, real),
      do: :ok,
      else:
        {:error, "#{inspect(real)} is no #{noun(kind)} name (upper case letters, digits and _)"}
  end

  defp real_name(kind, real) do
    cond do
      String.length(real) > 255 ->
        {:error, "a #{noun(kind)} name is at most 255 characters"}

      String.match?(real, ~r/[{}[:cntrl:]]/u) ->
        {:error, "#{inspect(real)} is no #{noun(kind)} name"}

      true ->
        :ok
    end
  end

  @doc """
  Checks bindings against a declaration: every declared parameter
  bound, none bound that is not declared. Answers the problems, each
  naming the parameter.
  """
  @spec check_bindings(t(), bindings()) :: [String.t()]
  def check_bindings(%__MODULE__{} = uses, bindings) do
    unbound =
      for {kind, name, _ops} <- params(uses),
          not Map.has_key?(Map.get(bindings, kind, %{}), name),
          do: "#{label(kind)} parameter #{name} is not bound to a #{noun(kind)}"

    undeclared =
      for {kind, names} <- bindings,
          name <- Map.keys(names),
          not declared?(uses, kind, name),
          do: "#{label(kind)} parameter #{name} is bound but the module does not declare it"

    unbound ++ Enum.sort(undeclared)
  end

  defp declared?(uses, :stores, name), do: Map.has_key?(uses.stores, name)
  defp declared?(uses, kind, name), do: name in Map.fetch!(uses, kind)

  @doc "A kind's label in a message (`Store`)."
  @spec label(atom()) :: String.t()
  def label(:stores), do: "Store"
  def label(:pipelines), do: "Pipeline"
  def label(:variables), do: "Variable"
  def label(:secrets), do: "Secret"

  defp noun(kind) when is_binary(kind), do: noun(Map.fetch!(@kinds, kind))
  defp noun(:stores), do: "store"
  defp noun(:pipelines), do: "pipeline"
  defp noun(:variables), do: "tenant variable"
  defp noun(:secrets), do: "tenant secret"

  @doc """
  Translates a host call's arguments through the declaration and the
  bindings: the parameter name in the first argument becomes the bound
  name. `log` passes untouched; an operation outside the declaration is
  refused with a message for the guest.
  """
  @spec translate(String.t(), list(), {t(), bindings()}) ::
          {:ok, list()} | {:error, String.t(), String.t()}
  def translate("log", args, _uses), do: {:ok, args}

  def translate(op, _args, {%__MODULE__{} = uses, _bindings})
      when uses.stores == %{} and uses.pipelines == [] and uses.variables == [] and
             uses.secrets == [] do
    {:error, "not_declared",
     "#{op}: the module declares no parameters, so it may only log; " <>
       "a strip step may have removed its #{section()} section"}
  end

  def translate("store." <> op, [param | rest], {uses, bindings}) when is_binary(param) do
    cond do
      not Map.has_key?(uses.stores, param) ->
        undeclared("store", param)

      op not in Map.fetch!(uses.stores, param) ->
        {:error, "not_declared",
         "the module does not declare the #{op} operation on store parameter #{param}"}

      true ->
        bound(:stores, param, rest, bindings)
    end
  end

  def translate("pipeline.call", [param | rest], {uses, bindings}) when is_binary(param),
    do: declared(uses, :pipelines, "pipeline", param, rest, bindings)

  def translate("tenant.var", [param | rest], {uses, bindings}) when is_binary(param),
    do: declared(uses, :variables, "variable", param, rest, bindings)

  def translate("tenant.secret", [param | rest], {uses, bindings}) when is_binary(param),
    do: declared(uses, :secrets, "secret", param, rest, bindings)

  def translate(op, _args, _uses),
    do: {:error, "not_declared", "#{op} is not an operation the module may use"}

  defp declared(uses, kind, noun, param, rest, bindings) do
    if param in Map.fetch!(uses, kind),
      do: bound(kind, param, rest, bindings),
      else: undeclared(noun, param)
  end

  defp undeclared(noun, param),
    do: {:error, "not_declared", "the module does not declare a #{noun} parameter #{param}"}

  defp bound(kind, param, rest, bindings) do
    case bindings |> Map.get(kind, %{}) |> Map.fetch(param) do
      {:ok, real} -> {:ok, [real | rest]}
      :error -> {:error, "not_bound", "#{label(kind)} parameter #{param} is not bound"}
    end
  end
end
