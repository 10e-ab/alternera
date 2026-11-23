defmodule AlterneraProxy.Plugins.ResourceLookup do
  @moduledoc """
  Reads one record of a resource (spec 069) by its lookup key and writes it
  to a location: a VAT code by its code, a currency by its ISO code.

      %{"resource" => "finance.vat_code", "key" => "${var.vat_code}",
        "target" => %{"in" => "vars", "name" => "vat"}}
      %{"resource" => "finance.vat_code", "key" => %{"in" => "vars", "name" => "code"},
        "target" => %{"in" => "vars", "name" => "vat"}, "default" => nil}

  `resource` names the resource as `<package>.<resource>`. `key` is a
  template (`Plugin.Template`), or a location (`Plugin.Location`) whose
  value is the key; a number is read as its text. The record, its public
  attributes as a map with string keys (decimals and dates as text), is
  the step's `value` output, written where `target` (or the To list,
  `targets`) says; `found` says whether there was one.

  A key with no record, or one that resolves to nothing, is a miss: with a
  `default` (a template or JSON; `null` counts, and writes nothing) the
  step writes it and goes on, without one it fails with
  `resource_not_found`, which a try catches by name. Any other failure
  (the read failed, the resource left the build, the licence no longer
  includes resources) fails with `resource_error`.

  On a save `flow_errors/2` refuses a resource this build does not have,
  and one without a lookup key: registration is fixed per build, so the
  check needs no tenant data. The step is gated by the `:resources` feature
  (`feature:`), which the flow check refuses at save and the runner records
  as `:unlicensed` at run time. It reads through
  `AlterneraProxy.Plugin.Host.resource_get/3`, which the proxy answers
  from `Resources.Cache`, as the system, after its own licence check.
  """

  use AlterneraProxy.Plugin,
    id: "resource_lookup",
    docs: "resource_lookup/docs/user.md",
    directional: true,
    name: "Resource lookup",
    description:
      "Reads one record of a resource (a VAT code, a currency) by its lookup key and writes it as a map; a key with no record fails with resource_not_found unless a default is given.",
    feature: :resources

  @behaviour AlterneraProxy.Plugin.Provisional.Checks

  require Logger

  alias AlterneraProxy.Plugin.Host
  alias AlterneraProxy.Plugin.Inputs
  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugin.Targets
  alias AlterneraProxy.Resources.Registry

  @keys ~w(resource key default direction target targets)
  @max_template_bytes 8_000
  @name ~r/^[A-Za-z0-9_]+\.[A-Za-z0-9_]+$/

  @impl true
  def outputs do
    [
      %{
        name: "value",
        label: "Record",
        description: "The record, its attributes as a map, or the default on a miss",
        kind: :value,
        keyed?: false,
        default?: true
      },
      %{
        name: "found",
        label: "Found",
        description: "Whether the key has a record: true or false",
        kind: :value,
        keyed?: false,
        default?: false
      }
    ]
  end

  # -- settings ---------------------------------------------------------------

  @impl true
  def init(settings) when is_map(settings) do
    settings = Map.new(settings, fn {k, v} -> {to_string(k), v} end)

    direction =
      case Location.direction(Map.get(settings, "direction", "request")) do
        {:ok, direction} -> direction
        {:error, _message} -> :request
      end

    with :ok <- known_keys(settings),
         {:ok, resource} <- resource(Map.get(settings, "resource")),
         {:ok, key} <- key(Map.get(settings, "key"), direction),
         {:ok, default} <- default(settings),
         {:ok, rows} <- rows(settings, direction) do
      {:ok, %{resource: resource, key: key, default: default, targets: rows}}
    else
      {:error, message} -> {:error, [message]}
    end
  end

  def init(_settings), do: {:error, ["Resource lookup settings must be an object"]}

  defp known_keys(settings) do
    case Map.keys(settings) -- @keys do
      [] ->
        :ok

      unknown ->
        {:error, "unknown Resource lookup setting(s): #{Enum.join(Enum.sort(unknown), ", ")}"}
    end
  end

  defp resource(name) when is_binary(name) and name != "" do
    if Regex.match?(@name, name),
      do: {:ok, name},
      else: {:error, "the resource must be named <package>.<resource>, got #{inspect(name)}"}
  end

  defp resource(_name), do: {:error, "a Resource lookup step needs a resource"}

  defp key(nil, _direction), do: {:error, "a Resource lookup step needs a key"}
  defp key("", _direction), do: {:error, "a Resource lookup step needs a key"}

  defp key(text, _direction) when is_binary(text) and byte_size(text) > @max_template_bytes,
    do: {:error, "the key is over #{@max_template_bytes} bytes"}

  defp key(text, _direction) when is_binary(text), do: {:ok, {:template, ["key"]}}

  defp key(%{} = location, direction) do
    with {:ok, location} <- Location.parse(location),
         :ok <- Location.allowed(location, direction, :read) do
      {:ok, {:from, location}}
    else
      {:error, message} -> {:error, "key: #{message}"}
    end
  end

  defp key(_other, _direction), do: {:error, "the key must be a template or a location"}

  # Present with null counts as present: a miss then writes nothing and
  # does not fail.
  defp default(%{"default" => text})
       when is_binary(text) and byte_size(text) > @max_template_bytes,
       do: {:error, "the default is over #{@max_template_bytes} bytes"}

  defp default(%{"default" => text}) when is_binary(text), do: {:ok, {:template, ["default"]}}
  defp default(%{"default" => value}), do: {:ok, {:json, value}}
  defp default(_settings), do: {:ok, :none}

  defp rows(settings, direction) do
    if Map.has_key?(settings, "target") or Map.has_key?(settings, "targets") do
      case Targets.parse(settings, outputs(), direction) do
        {:ok, rows} -> {:ok, rows}
        {:error, message} -> {:error, "Resource lookup: " <> message}
      end
    else
      {:error, "a Resource lookup step needs a target"}
    end
  end

  # -- the flow check -----------------------------------------------------------

  # Registration is fixed per build: a resource the build does not have, or
  # one without a lookup key, is refused on a save.
  @impl AlterneraProxy.Plugin.Provisional.Checks
  def flow_errors(step, _place) do
    case Map.get(Map.get(step, "settings") || %{}, "resource") do
      name when is_binary(name) and name != "" -> entry_errors(name, Registry.get(name))
      _none -> []
    end
  end

  @doc false
  # What `flow_errors/2` says of resource `name` given its registry entry
  # (nil: not in this build).
  @spec entry_errors(String.t(), map() | nil) :: [String.t()]
  def entry_errors(name, nil), do: ["resource_lookup: no resource `#{name}` in this build"]

  def entry_errors(name, %{lookup_key: nil}),
    do: [
      "resource_lookup: resource `#{name}` has no lookup key, so its records cannot be looked up"
    ]

  def entry_errors(_name, _entry), do: []

  # -- running ----------------------------------------------------------------

  # A key read from a location is a read the schema cannot say: `key` is a
  # template field, and a value that is not text adds nothing there.
  @impl true
  def signature(settings, derived) do
    with %{} = settings <- settings,
         %{} = location <- Map.get(settings, "key"),
         {:ok, parsed} <- Location.parse(location) do
      %{derived | reads: derived.reads ++ [%{location: parsed, at: ["key"]}]}
    else
      _none -> derived
    end
  end

  @impl true
  def call(inputs, opts, context) do
    with {:ok, tenant} <- tenant(context),
         {:ok, key} <- read_key(inputs, opts.key) do
      lookup(tenant, key, inputs, opts)
    end
  end

  defp tenant(context) do
    case Map.get(context, :tenant_id) do
      tenant when is_binary(tenant) ->
        {:ok, tenant}

      _none ->
        Logger.warning("Resource lookup step ran for no tenant")
        {:error, "resource_error", "the request belongs to no tenant, so it has no resources"}
    end
  end

  defp read_key(inputs, {:template, at}), do: {:ok, Inputs.resolve(inputs, at)}

  defp read_key(inputs, {:from, location}) do
    case Inputs.read(inputs, location) do
      {:ok, value} when is_binary(value) or is_number(value) or is_nil(value) ->
        {:ok, value}

      {:ok, _other} ->
        {:error, "resource_error",
         "the key read from the #{Location.describe(location)} is not text or a number"}

      :missing ->
        {:ok, nil}

      {:error, reason} ->
        Logger.warning(
          "Resource lookup step could not read the #{Location.describe(location)}: #{reason}"
        )

        {:error, "resource_error",
         "the Resource lookup step could not read the #{Location.describe(location)}: #{reason}"}
    end
  end

  # A key that resolves to nothing has no record.
  defp lookup(_tenant, key, inputs, opts) when key in [nil, ""],
    do: miss(opts, inputs, "the key of the #{opts.resource} lookup is empty")

  defp lookup(tenant, key, inputs, opts) do
    case Host.resource_get(tenant, opts.resource, key) do
      {:ok, record} ->
        {:ok, [], %{resource: opts.resource, found: true},
         %{outputs: %{"value" => record, "found" => true}}}

      :not_found ->
        miss(opts, inputs, "no #{opts.resource} record has the key #{inspect(to_string(key))}")

      {:error, reason} ->
        Logger.warning(
          "Resource lookup of #{opts.resource} in tenant #{tenant} failed: #{inspect(reason)}"
        )

        {:error, "resource_error", describe_error(reason, opts.resource)}
    end
  end

  defp miss(%{default: :none}, _inputs, message), do: {:error, "resource_not_found", message}

  defp miss(%{default: default} = opts, inputs, _message) do
    value =
      case default do
        {:template, at} -> Inputs.resolve(inputs, at)
        {:json, value} -> value
      end

    {:ok, [], %{resource: opts.resource, found: false, defaulted: true},
     %{outputs: %{"value" => value, "found" => false}}}
  end

  defp describe_error(:unknown_resource, name), do: "no resource #{name} in this build"

  defp describe_error(:no_lookup_key, name),
    do: "resource #{name} has no lookup key, so its records cannot be looked up"

  defp describe_error(:unlicensed, _name), do: "the licence does not include resources"
  defp describe_error(:unsupported, _name), do: "this host does not serve resources"
  defp describe_error(_reason, name), do: "the #{name} lookup failed"

  # -- metadata -----------------------------------------------------------------

  @impl true
  def settings_schema do
    [
      %{
        key: "resource",
        configurable: false,
        type: :string,
        required: true,
        description:
          "The resource, as `<package>.<resource>` (`finance.vat_code`). A save refuses one this build does not have, or one without a lookup key."
      },
      %{
        key: "key",
        # It may be a location, which is what the step reads: the signature
        # holds it, so a Configuration step may not change it.
        configurable: false,
        type: :string,
        role: :template,
        secrecy: :plain,
        template_label: "key",
        required: true,
        description:
          "The lookup key: a template (`${var.<name>}`, `${req.json.<path>}`, …) or a location (`{\"in\": \"vars\", \"name\": \"code\"}`) whose value is the key; a number is read as its text. A key that resolves to nothing is a miss."
      },
      %{
        key: "default",
        # It changes what the step writes, which the signature holds.
        configurable: false,
        type: :string,
        role: :template,
        secrecy: :plain,
        template_label: "default",
        required: false,
        description:
          "What a miss writes (a template or JSON; `null` writes nothing). Without it a key with no record fails with resource_not_found."
      },
      Targets.schema_field(
        outputs(),
        "`value` (the record, a map) is the default output; a single `target` writes it."
      )
    ]
  end

  @impl true
  def editor, do: {:builtin, :resource_lookup}

  @impl true
  def describe(%{"resource" => resource}) when is_binary(resource),
    do: "Look up a #{resource} record"

  def describe(_settings), do: "Looks up a resource record"

  @impl true
  def raises(settings) when is_map(settings) do
    missing = if Map.has_key?(settings, "default"), do: [], else: ["resource_not_found"]
    missing ++ ["resource_error"]
  end

  def raises(_settings), do: ["resource_not_found", "resource_error"]
end
