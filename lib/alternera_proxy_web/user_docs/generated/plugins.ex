defmodule AlterneraProxyWeb.UserDocs.Generated.Plugins do
  @moduledoc """
  The `reference-plugins` page of the user guide: every plugin
  `AlterneraProxy.Plugins` ships, with its id, display name, description, licence
  feature, the phases it implements and the settings it takes (its
  `settings_schema/0`) — emitted as Markdown at compile time
  and built by `AlterneraProxyWeb.UserDocs` like a written page.

  It lists `AlterneraProxy.Pipelines.StepKinds.shipped/0`, not `all/0` or `available/0`:
  the page is compiled once for every installation, so an experimental
  plugin (installed only with `:experimental_plugins` set) is never
  documented, and a gated plugin gets a ` [pro]`
  heading, which the Free edition leaves out and the licensable edition
  shows with a badge. The settings table sits under an h3 below that
  heading, so it is gated with it.
  """

  alias AlterneraProxy.Pipelines.Catalogue
  alias AlterneraProxy.Pipelines.StepKinds
  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxyWeb.UserDocs.Generated.Markdown
  alias AlterneraProxyWeb.UserDocs.PluginPages

  @side_labels %{
    request: "Request side",
    response: "Response side",
    on_error: "On error",
    pivot: "The pivot"
  }

  @doc "The complete page, front matter included."
  @spec markdown() :: String.t()
  def markdown do
    Markdown.front_matter(
      title: "Pipeline plugins",
      section: "Reference",
      order: 50,
      summary:
        "Every plugin a pipeline step can use: its id, what it changes and the settings it takes."
    ) <>
      """
      A pipeline step names a plugin by its plugin id and holds that
      plugin's settings; see [Pipelines](pipelines.md) for how steps run.
      The plugin checks a step's settings on every write, from the editor,
      the JSON:API, MCP or an import, and a step it refuses is not saved. A
      step's `plugin` key, in an exported pipeline and in the `steps` field
      of the APIs, carries the plugin id listed below.

      Besides `plugin` and `settings`, a step has a step id, `id`: optional
      on every write, letters, digits, `-` and `_` (at most 64
      characters), unique within the pipeline regardless of case. A step without one gets
      `<plugin id>-<n>` (`rewrite-1`, `transform-2`), and keeps that step id
      when steps are reordered. A step may also carry a free-text
      `description`, and `enabled`: `false` keeps the step but stops it
      from running; see [Step ids](pipelines.md#step-ids) and [Disabling a
      step](pipelines.md#disabling-a-step).

      A step stands where its plugin's "Stands on" column allows: on the
      request side (above the flow's pivot, or anywhere in a flow without
      one), on the response side (below the pivot) or in On error; a save
      that puts it anywhere else is refused. It runs in the phases listed
      for the plugin, and only in those its settings ask for: a Rewrite,
      Transform or Script step runs on the request above the pivot and on
      the response below it. A body phase runs only on a body the proxy
      can hold within the tenant's limits.

      Each plugin's settings table lists the keys a step's `settings` object
      takes; a key marked required must be there, and a step whose
      `settings` hold a key the table does not list is refused. A list of objects tells its entries apart by
      one key, and the tables below it give the fields of each kind.

      A section also holds containers, which name no plugin and take no
      `settings`: a `choice` runs the first branch whose conditions hold, a
      `try` catches its steps' failures (see [Choice and
      try](pipelines.md#choice-and-try)), and a `cache` runs its steps on a
      miss and replays what they did on a hit; with an Upstream as its only
      step it caches the upstream's response (see [Cache
      containers](caching-and-store.md#cache-containers)). A container is
      stored with a `type` instead of a `plugin`, and the steps it holds are
      the plugins below.

      ## Locations

      A field that names where a value is read or written (`from`, `to`,
      `source`, `target` and their like) takes a location. #{Location.schema_note()}

      """ <> Enum.map_join(StepKinds.shipped(), "\n", &section/1)
  end

  @doc "The phases `plugin` implements, in the order they run (`Pipelines.Catalogue.phases/1`)."
  @spec phases(module()) :: [String.t()]
  def phases(plugin), do: Catalogue.phases(plugin)

  @doc "Where a step of `plugin` may stand, in words (\"Request side, Response side, On error\")."
  @spec sides_label(module()) :: String.t()
  def sides_label(plugin),
    do: Enum.map_join(plugin.sides(), ", ", &Map.fetch!(@side_labels, &1))

  defp section(plugin) do
    meta = StepKinds.meta(plugin)
    marker = if meta.feature, do: " [pro]", else: ""
    feature = if meta.feature, do: Markdown.code(meta.feature), else: "none"

    "## #{meta.name}#{marker}\n\n" <>
      meta.description <>
      "\n\n" <>
      page_link(plugin, meta) <>
      Markdown.table(["Plugin id", "Licence feature", "Stands on", "Phases", "Reaches outside"], [
        [
          Markdown.code(meta.id),
          feature,
          sides_label(plugin),
          Enum.join(phases(plugin), ", "),
          if(Catalogue.side_effect?(plugin), do: "yes, can be run", else: "no")
        ]
      ]) <> settings_section(meta, documented_fields(plugin, meta))
  end

  defp page_link(plugin, meta) do
    if PluginPages.page?(plugin),
      do: "See [#{meta.name}](#{PluginPages.slug(plugin)}.md).\n\n",
      else: ""
  end

  @doc """
  The settings fields the reference lists for `plugin`: its
  `settings_schema/0`, without `direction` for a directional plugin, whose
  direction is the section its step sits in (a stored step carries none;
  `Pipelines.Catalogue.settings_fields/2`).
  """
  @spec documented_fields(module(), map()) :: [map()]
  def documented_fields(plugin, meta), do: Catalogue.settings_fields(plugin, meta)

  defp direction_note(%{directional: true}),
    do:
      "The step takes its direction from its section (Before, Implementation or After); " <>
        "its settings name none.\n\n"

  defp direction_note(_meta), do: ""

  @settings_headers ["Key", "Type", "Required", "Values", "Description"]

  defp settings_section(_meta, []), do: ""

  defp settings_section(meta, fields) do
    "### #{meta.name} settings\n\n" <>
      direction_note(meta) <>
      fields_table(fields) <> Enum.map_join(fields, "", &variants_section/1)
  end

  defp fields_table(fields) do
    Markdown.table(
      @settings_headers,
      for field <- fields do
        [
          Markdown.code(field.key),
          type_label(field),
          if(field.required, do: "yes", else: "no"),
          values_cell(field),
          location_cell(field.description) <> feature_note(field)
        ]
      end
    )
  end

  # The kinds of object a list holds: a paragraph naming each, then its
  # fields besides the tag.
  defp variants_section(%{key: key, item: %{tag: tag, variants: variants}}) do
    "Each entry of #{Markdown.code(key)} names its #{Markdown.code(tag)}:\n\n" <>
      Enum.map_join(variants, "", fn variant ->
        "**#{Markdown.code(variant.value)}**#{only(variant)}: #{variant.description}\n\n" <>
          fields_table(variant.fields)
      end)
  end

  defp variants_section(%{key: key, item: %{fields: fields}}) do
    "Each entry of #{Markdown.code(key)} is an object:\n\n" <> fields_table(fields)
  end

  defp variants_section(_field), do: ""

  defp only(%{only: only}) when map_size(only) > 0 do
    conditions =
      only
      |> Enum.sort()
      |> Enum.map_join(" and ", fn {key, values} ->
        "#{Markdown.code(key)} #{Enum.map_join(values, " or ", &Markdown.code/1)}"
      end)

    " (only with #{conditions})"
  end

  defp only(_variant), do: ""

  # A field gated on a licence feature of its own (Configuration's proxy keys).
  defp feature_note(%{feature: feature}) when is_atom(feature) and not is_nil(feature),
    do: " Needs the #{Markdown.code(feature)} licence feature."

  defp feature_note(_field), do: ""

  # A location field's shape is printed once, under Locations.
  defp location_cell(description),
    do: String.replace(description, Location.schema_note(), "A [location](#locations).")

  defp type_label(%{type: :enum}), do: "string"
  defp type_label(%{type: :map}), do: "object"
  defp type_label(%{type: :list, item: :string}), do: "list of strings"
  defp type_label(%{type: :list, item: %{}}), do: "list of objects"
  defp type_label(%{type: type}), do: Atom.to_string(type)

  defp values_cell(%{type: :enum, values: values} = field) do
    one_of = Enum.map_join(values, ", ", &Markdown.code/1)

    case Map.get(field, :aliases, %{}) |> Enum.sort() do
      [] ->
        one_of

      aliases ->
        one_of <>
          "; also read: " <>
          Enum.map_join(aliases, ", ", fn {alias, value} ->
            "#{Markdown.code(alias)} as #{Markdown.code(value)}"
          end)
    end
  end

  defp values_cell(%{type: :integer, range: {min, max}}), do: "#{min}–#{max}"
  defp values_cell(%{type: :map}), do: "name to value"

  defp values_cell(%{type: :list, item: %{tag: tag, variants: variants}}),
    do: "by #{Markdown.code(tag)}: " <> Enum.map_join(variants, ", ", &Markdown.code(&1.value))

  defp values_cell(_field), do: ""
end
