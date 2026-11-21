defmodule AlterneraProxy.Plugin.Signature do
  @moduledoc """
  What a step reads, writes and resolves, derived from its stored settings
  by walking the plugin's `settings_schema/0`.

  A schema field takes an optional `role`, which says what its value means to
  the exchange:

    * `:location`: a `Plugin.Location` the step reads;
    * `:target`: a `Plugin.Location` the step writes;
    * `:template`: text with `${…}` the step resolves against the exchange
      (a value that is not text is not a template), or a map of name to
      such text, each value a template at `[..., name]` labelled
      `"<template_label> <name>"`. `secrecy` (`:secret`, the
      default, `:plain`, or `:upstream`: secret in a request step, plain in
      a response or answer step, for a value that goes to the client
      there) is what `templates/1` answers for it and what
      `Plugin.Inputs.resolve/2` allows: a `:plain` template refuses a
      secret. In a list item it is labelled by the item (`item_label`)
      with `label_suffix` added in `exchange_templates/1`; elsewhere by
      `template_label`, and without one it is left out there (a body
      that may carry JavaScript's own `${…}`);
    * `:targets`: a To list (`Plugin.Targets.schema_field/2`), walked as a
      list whose rows' `to` are `:target`s, or, without the list, the
      settings' single `"target"` (the form `Plugin.Targets.parse/3`
      takes); a `call/3` plugin's outputs go through its rows
      (`Plugin.CallAdapter`).

  A `:list` field whose `item` holds `fields` is walked item by item, and its
  `item_label` names each item (`"Set value"` gives `"Set value 2"`). One
  whose `item` is `%{tag: key, variants: [%{value: v, fields: [...]}]}` is
  walked the same way, each item with the fields of the variant its `key`
  names. A field
  without a role, and a value that does not parse, adds nothing: `init/1`
  refuses settings, the signature only describes them.

  A directional plugin (`use AlterneraProxy.Plugin, directional: true`) has its
  `"direction"` read too (`Location.direction/1`).

  Every entry carries `at`, the settings path it came from (`["values", 0,
  "from"]`), which is what a rename would rewrite.

  ## What a plugin adds

  A plugin may define `signature(settings, derived)` (`c:AlterneraProxy.Plugin.signature/2`)
  to add what its schema cannot say: reads, writes and templates. It gets
  the derived signature and returns it with more added; `extend/2` checks
  that nothing derived went and that the direction stayed. Only there may a
  write entry name a whole part, `part_entry/1` (`%{in: :request_headers,
  name: :any}`, `%{in: :vars, name: :any}`), for a write whose place is
  known only at run time (a header named by tenant data, a variable a
  script names). A part entry is a declaration: strict inputs accept any
  write of its kind, masking covers the part, and it is never a place a
  step writes to. The schema derivation stays exact.

  Three flags say what no entry can. `reads_any: true` is a step that may
  read anything of the exchange, beyond the places its reads name: a
  script whose text reaches the exchange as a whole (Script's `req`,
  `vars` and `steps` tables). It reads the view itself
  (`Plugin.Inputs.view/1`, refused to any other step), strict inputs
  accept every read, and the step uses the exchange (`exchange?/1`). Such
  a signature may still name the places it is known to read, a whole part
  among them (`part_entry/1`), for what follows from its reads (the body
  phase, `follows?/1`, `keeps_request_body?/1`); a body it reads it must
  name, since the host hands a step only the bodies its signature reads or
  writes, besides its phase's own (`bodies/1`). `secret_references:
  true` is a step that may reach a secret without a template the runner
  resolves for it (a script naming `tenant.secret`): what it writes may
  then hold a stamped reference, so the recording's masking scans the
  parts it writes (`secret_references?/1` of a `call/3` plugin answers
  it). `tenant_vars: true` is a step that reads the tenant's variables by
  a name no template shows (a script's `tenant.var(name)`), so the runner
  loads the tenant's variable scope for it, as it does for a step whose
  templates name a variable; a plugin whose every step does says
  `tenant_vars: true` to `use AlterneraProxy.Plugin` instead. Each is false
  unless `signature/2` sets it, and it may not clear one the derivation
  set.
  """

  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugin.Provisional.Analysis

  @type entry :: %{location: Location.t(), at: [String.t() | non_neg_integer()]}
  @type template :: %{
          text: String.t(),
          at: [String.t() | non_neg_integer()],
          secrecy: :secret | :plain,
          label: String.t() | nil
        }

  @type t :: %__MODULE__{
          direction: :request | :response | :answer | nil,
          reads: [entry()],
          writes: [entry()],
          templates: [template()],
          reads_any: boolean(),
          secret_references: boolean(),
          tenant_vars: boolean()
        }

  defstruct direction: nil,
            reads: [],
            writes: [],
            templates: [],
            reads_any: false,
            secret_references: false,
            tenant_vars: false

  # The kinds a part entry may name: those whose places have names. A
  # `reads_any` step may read a whole part of the step outputs too.
  @part_kinds [:query, :request_headers, :response_headers, :vars]
  @read_part_kinds @part_kinds ++ [:steps]

  @doc """
  An entry for every place of `kind` (`:query`, `:request_headers`,
  `:response_headers` or `:vars`; `:steps` as a read only), for a plugin's
  own `signature/2`.
  """
  @spec part_entry(atom()) :: entry()
  def part_entry(kind) when kind in @read_part_kinds,
    do: %{location: %{in: kind, name: :any}, at: []}

  @doc "Whether `entry` names a whole part (`part_entry/1`)."
  @spec part_entry?(map()) :: boolean()
  def part_entry?(%{location: %{name: :any}}), do: true
  def part_entry?(_entry), do: false

  @doc """
  Checks what a plugin's `signature/2` returned against the `derived`
  signature it was given: `{:ok, signature}`, or `{:error, message}` when it
  is no signature, changes the direction, drops a derived entry, reads a
  whole part without `reads_any`, clears a flag the derivation set, or
  writes a part entry of a kind that has no named places.
  """
  @spec extend(t(), term()) :: {:ok, t()} | {:error, String.t()}
  def extend(%__MODULE__{} = derived, %__MODULE__{} = extended) do
    cond do
      extended.direction != derived.direction ->
        {:error, "signature/2 may not change the direction"}

      dropped?(derived, extended) ->
        {:error, "signature/2 may only add to the derived signature, never remove from it"}

      cleared?(derived, extended) ->
        {:error, "signature/2 may not clear reads_any, secret_references or tenant_vars"}

      not extended.reads_any and Enum.any?(extended.reads, &part_entry?/1) ->
        {:error,
         "signature/2 may not read a whole part: name the places it reads, or set reads_any"}

      Enum.any?(extended.reads, &bad_part?(&1, @read_part_kinds)) ->
        {:error,
         "a read part entry names one of #{Enum.map_join(@read_part_kinds, ", ", &inspect/1)} with name :any"}

      Enum.any?(extended.writes, &bad_part?(&1, @part_kinds)) ->
        {:error,
         "a part entry names one of #{Enum.map_join(@part_kinds, ", ", &inspect/1)} with name :any"}

      true ->
        {:ok, extended}
    end
  end

  def extend(%__MODULE__{}, other),
    do: {:error, "signature/2 returns a Plugin.Signature, not #{inspect(other, limit: 3)}"}

  defp dropped?(derived, extended),
    do:
      derived.reads -- extended.reads != [] or derived.writes -- extended.writes != [] or
        derived.templates -- extended.templates != []

  defp cleared?(derived, extended),
    do:
      (derived.reads_any and not extended.reads_any) or
        (derived.secret_references and not extended.secret_references) or
        (derived.tenant_vars and not extended.tenant_vars)

  defp bad_part?(%{location: %{in: kind, name: :any}}, kinds), do: kind not in kinds
  defp bad_part?(_entry, _kinds), do: false

  @doc "The signature of `settings` under `schema`; `directional?` reads `\"direction\"`."
  @spec derive([map()], map() | term(), boolean()) :: t()
  def derive(schema, settings, directional? \\ false)

  def derive(schema, settings, directional?) when is_map(settings) do
    acc = %__MODULE__{direction: if(directional?, do: direction(settings))}

    schema
    |> walk(settings, [], nil, acc)
    |> reverse()
  end

  def derive(_schema, _settings, _directional?), do: %__MODULE__{}

  defp direction(settings) do
    case Location.direction(Map.get(settings, "direction")) do
      {:ok, direction} -> direction
      _error -> nil
    end
  end

  defp walk(fields, settings, at, label, acc) do
    Enum.reduce(fields, acc, fn field, acc ->
      key = field.key
      field_at = at ++ [key]

      case {Map.get(field, :role), Map.fetch(settings, key)} do
        # A To list's single-row form (`Plugin.Targets.parse/3`): the
        # settings' `"target"` instead of `"targets"`.
        {:targets, :error} ->
          single_target(settings, at, acc)

        {_role, :error} ->
          acc

        {:location, {:ok, value}} ->
          located(:reads, value, field_at, acc)

        {:target, {:ok, value}} ->
          located(:writes, value, field_at, acc)

        {:template, {:ok, text}} when is_binary(text) ->
          template(field, text, field_at, label, acc)

        # A map of name to template (Rewrite's headers): each text value a
        # template, labelled by the field's `template_label` and its name.
        {:template, {:ok, %{} = values}} when :erlang.map_get(:type, field) == :map ->
          values
          |> Enum.sort_by(&to_string(elem(&1, 0)))
          |> Enum.reduce(acc, fn
            {name, text}, acc when is_binary(text) ->
              template(map_label(field, name), text, field_at ++ [to_string(name)], label, acc)

            _other, acc ->
              acc
          end)

        {role, {:ok, items}} when role in [nil, :targets] and is_list(items) ->
          items(field, items, field_at, acc)

        _other ->
          acc
      end
    end)
  end

  defp single_target(settings, at, acc) do
    case Map.fetch(settings, "target") do
      {:ok, value} -> located(:writes, value, at ++ ["target"], acc)
      :error -> acc
    end
  end

  defp located(kind, value, at, acc) do
    case Location.parse(value) do
      {:ok, location} -> Map.update!(acc, kind, &[%{location: location, at: at} | &1])
      {:error, _message} -> acc
    end
  end

  defp template(field, text, at, label, acc) do
    template = %{
      text: text,
      at: at,
      secrecy: secrecy(Map.get(field, :secrecy, :secret), acc.direction),
      label: template_label(field, label)
    }

    %{acc | templates: [template | acc.templates]}
  end

  # `:upstream`: secret where the value goes to the upstream (a request
  # step), plain where it goes to the client (a response or answer step).
  defp secrecy(:upstream, :request), do: :secret
  defp secrecy(:upstream, _direction), do: :plain
  defp secrecy(secrecy, _direction), do: secrecy

  defp map_label(%{template_label: prefix} = field, name) when is_binary(prefix),
    do: %{field | template_label: "#{prefix} #{name}"}

  defp map_label(field, _name), do: field

  # An item's template is labelled by its item (`"Set value 2"`) and the
  # field's `label_suffix`; any other by the field's `template_label`, or
  # not at all.
  defp template_label(field, nil), do: Map.get(field, :template_label)
  defp template_label(field, label), do: label <> Map.get(field, :label_suffix, "")

  defp items(%{type: :list, item: %{fields: fields}} = field, items, at, acc) do
    items
    |> Enum.with_index()
    |> Enum.reduce(acc, fn
      {%{} = item, index}, acc ->
        label = if field[:item_label], do: "#{field.item_label} #{index + 1}"
        walk(fields, item, at ++ [index], label, acc)

      {_other, _index}, acc ->
        acc
    end)
  end

  # A list of tagged items (`item: %{tag: "type", variants: [...]}`): each
  # item walked with the fields of the variant its tag names; an item of no
  # known variant adds nothing.
  defp items(%{type: :list, item: %{tag: tag, variants: variants}} = field, items, at, acc) do
    by_value = Map.new(variants, &{&1.value, Map.get(&1, :fields, [])})

    items
    |> Enum.with_index()
    |> Enum.reduce(acc, fn
      {%{} = item, index}, acc ->
        case Map.fetch(by_value, Map.get(item, tag)) do
          {:ok, fields} ->
            label = if field[:item_label], do: "#{field.item_label} #{index + 1}"
            walk(fields, item, at ++ [index], label, acc)

          :error ->
            acc
        end

      {_other, _index}, acc ->
        acc
    end)
  end

  defp items(_field, _items, _at, acc), do: acc

  defp reverse(acc),
    do: %{
      acc
      | reads: Enum.reverse(acc.reads),
        writes: Enum.reverse(acc.writes),
        templates: Enum.reverse(acc.templates)
    }

  ## What the runner asks, answered from the signature

  @doc "Whether the step touches the exchange at all (one that `reads_any` does)."
  @spec exchange?(t()) :: boolean()
  def exchange?(%__MODULE__{reads_any: true}), do: true

  def exchange?(%__MODULE__{reads: reads, writes: writes, templates: templates}),
    do: reads != [] or writes != [] or templates != []

  @doc """
  The phase the step runs in: its side's body phase when it reads or writes
  that side's own body, else its side's head phase. A step that touches
  nothing (Configuration, a static Return) runs in its side's head phase
  too, so it runs at all.
  """
  @spec requirements(t()) :: [AlterneraProxy.Plugin.phase()]
  def requirements(%__MODULE__{} = signature) do
    side = side(signature)
    if body_step?(signature), do: [Location.own_body(side)], else: [side]
  end

  @doc """
  Whether it can run in either phase of its side: it touches the exchange
  (`exchange?/1`), reads no body and writes only variables. A step that
  writes nothing but reads (a call that only sends) is neutral; one that
  touches nothing (Configuration) is not.
  """
  @spec neutral?(t()) :: boolean()
  def neutral?(%__MODULE__{writes: writes} = signature) do
    exchange?(signature) and requirements(signature) == [side(signature)] and
      Enum.all?(writes, &(&1.location.in in [:vars, :outer]))
  end

  @doc """
  Whether a head step must run after the body step before it: it reads a step
  output or a variable, and either is neutral or writes only what an
  Implementation's own steps make (`Location.answer_write?/1`).
  """
  @spec follows?(t()) :: boolean()
  def follows?(%__MODULE__{} = signature) do
    reads_earlier_step?(signature) and
      (neutral?(signature) or
         (requirements(signature) == [side(signature)] and signature.direction == :answer and
            Enum.all?(signature.writes, &Location.answer_write?(&1.location))))
  end

  @doc """
  The bodies the step reads or writes, each once. A host hands the step
  these in its view besides its phase's own, and no other
  (`Location.only_bodies/2`): a `reads_any` step names each body it reads
  as well, which strict inputs check (`Plugin.Inputs`).
  """
  @spec bodies(t()) :: [:request_body | :response_body]
  def bodies(%__MODULE__{reads: reads, writes: writes}) do
    (reads ++ writes)
    |> Enum.map(&Location.body(&1.location))
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  @doc """
  The bodies the step reads and writes only at a path: a host may hand it
  such a body held in a file as the handle it is, unread, since every read
  of it is a JSON path read, which `Location.read/2` makes from the file,
  and every write a JSON path write, which `Location.write/3` makes over
  the file without reading it whole (`JsonDoc`'s pieces). A `reads_any`
  step names none.
  """
  @spec path_only_bodies(t()) :: [:request_body | :response_body]
  def path_only_bodies(%__MODULE__{reads_any: true}), do: []

  def path_only_bodies(%__MODULE__{reads: reads, writes: writes}) do
    (reads ++ writes)
    |> Enum.group_by(&Location.body(&1.location), & &1.location)
    |> Enum.flat_map(fn
      {nil, _locations} ->
        []

      {kind, locations} ->
        if Enum.all?(locations, &(&1.path not in [nil, []])), do: [kind], else: []
    end)
  end

  @doc """
  The bodies of `path_only_bodies/1` the step never writes: a host may
  hand it such a body held in a file even where it does not take back
  what the step leaves in it (another phase's body in its view), since the
  step only reads it.
  """
  @spec path_read_bodies(t()) :: [:request_body | :response_body]
  def path_read_bodies(%__MODULE__{writes: writes} = signature) do
    written = Enum.map(writes, &Location.body(&1.location))
    Enum.reject(path_only_bodies(signature), &(&1 in written))
  end

  @doc "Whether a response-side step reads the request's body, which must then be kept."
  @spec keeps_request_body?(t()) :: boolean()
  def keeps_request_body?(%__MODULE__{direction: :response, reads: reads}),
    do: Enum.any?(reads, &(Location.body(&1.location) == :request_body))

  def keeps_request_body?(_signature), do: false

  @doc "The templates as `templates/1` answers them."
  @spec templates(t()) :: [{String.t(), :plain | :secret}]
  def templates(%__MODULE__{templates: templates}),
    do: for(t <- templates, do: {t.text, t.secrecy})

  @doc "The labelled templates as `exchange_templates/1` answers them."
  @spec exchange_templates(t()) :: [{String.t(), String.t()}]
  def exchange_templates(%__MODULE__{templates: templates}),
    do: for(%{label: label} = t <- templates, label != nil, do: {label, t.text})

  @doc "The parts it writes (`Provisional.Analysis.part/0`), each once."
  @spec parts(t()) :: [atom()]
  def parts(%__MODULE__{writes: writes}) do
    for %{location: %{in: kind}} <- writes,
        part = Analysis.location_part(Atom.to_string(kind)),
        part != nil,
        uniq: true,
        do: part
  end

  defp side(%__MODULE__{direction: direction}), do: Location.phase_side(direction || :request)

  defp body_step?(%__MODULE__{reads: reads, writes: writes} = signature) do
    own = Location.own_body(side(signature))
    Enum.any?(reads ++ writes, &(Location.body(&1.location) == own))
  end

  defp reads_earlier_step?(%__MODULE__{reads: reads, templates: templates}) do
    Enum.any?(reads, &(&1.location.in in [:steps, :vars])) or
      Enum.any?(templates, fn %{text: text} ->
        String.contains?(text, "${steps.") or String.contains?(text, "${var.")
      end)
  end
end
