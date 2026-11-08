defmodule AlterneraProxy.Assistant.MigrationGuides do
  @moduledoc """
  The migration guides a model may read when a user brings an integration
  from another platform: each maps that platform's pieces onto the
  proxy's, names the recipe to copy per mapping and lists what has no
  equivalent. A guide costs nothing until the model reads it: it is found
  by a search on the platform's name and vocabulary (`get_pipeline_guide`
  with `query`) and read as a topic (`migrate:<slug>`). Three sources:

    * **shipped**: one per `#####` section of
      `lib/alternera_proxy/assistant/docs/migration_guides.md`, built at
      compile time. They name no product: "from another API gateway",
      "from a hand-written reverse proxy configuration", "from a request
      collection";
    * **plugin**: the guides an installed plugin declares with `use
      AlterneraProxy.Plugin, migration_guides: "…"`, slugged
      `<plugin id>/<slug>`;
    * **tenant**: the tenant's own (`Assistant.GuideTopic`, kind
      `migration`), slugged `tenant/<slug>`.

  A plugin's and a tenant's guide may name the platform it is a migration
  from: the platform is its subject.

  A tenant edits a shipped or plugin guide as it edits any shipped part
  (`Assistant.ContextOverrides`, part `migrate:<slug>`, stale when a
  release changes the shipped text) and turns one off with a switch (item
  `migrate:<slug>`); its own guides carry their own `enabled`. A tenant
  guide under a shipped guide's slug replaces it, as a tenant recipe
  replaces a shipped one (`RecipeIndex.shadowed/1`).

  **Search.** `search/3` takes a guide only when the query is about a
  migration from its platform: it names the platform or the title by a
  word that tells it apart (not "gateway" or "proxy"), or it says
  "migrate" and names a word of either, or it holds three of the
  platform's own phrases (`words:`, "server block", "key auth"). A query
  for a plain change ("add a header") finds none, whatever words of a
  guide it shares. The ones taken are ranked with `TextSearch` over the
  recipes' words (`RecipeIndex.tokens/1`): title and platform 12, the
  vocabulary and the description 6, the text 1 per word.

  **Hint.** `hint/2` names a guide beside the user's message only
  when the message names the platform of one of the tenant's or a
  plugin's guides by a word that tells it apart (not "gateway" or
  "proxy"): nothing is added to any other message.
  """

  require Logger

  alias AlterneraProxy.Assistant.ContextOverrides
  alias AlterneraProxy.Assistant.GuideTopic
  alias AlterneraProxy.Pipelines.PluginRegistry
  alias AlterneraProxy.Pipelines.RecipeIndex
  alias AlterneraProxy.Plugin.MigrationGuides, as: Format
  alias AlterneraProxy.TextSearch

  @path Path.join(__DIR__, "docs/migration_guides.md")
  @external_resource @path
  @file_text File.read!(@path)

  @typedoc """
  One guide: its slug (`<plugin id>/<slug>` for a plugin's, `tenant/<slug>`
  for a tenant's), where it comes from, and its text as the tenant reads
  it (`text`; for a shipped or plugin guide the tenant edited, the
  tenant's), the shipped text beside it (`shipped`, nil for a tenant's),
  and whether it is on in the tenant. `id` is a tenant guide's row id.
  """
  @type entry :: %{
          slug: String.t(),
          title: String.t(),
          platform: String.t() | nil,
          words: [String.t()],
          description: String.t(),
          text: String.t(),
          shipped: String.t() | nil,
          source: :shipped | :plugin | :tenant,
          plugin: String.t() | nil,
          id: String.t() | nil,
          enabled?: boolean()
        }

  @shipped (for entry <- Format.parse(@file_text) do
              Map.merge(entry, %{
                shipped: entry.text,
                source: :shipped,
                plugin: nil,
                id: nil,
                enabled?: true
              })
            end)

  @intro @file_text |> String.split(~r/^(?=##### )/m, parts: 2) |> hd() |> String.trim()

  @title 12
  @platform 12
  @words 6
  @description 6

  # Words a platform's name shares with many messages: "migrate our
  # gateway config" names no platform of a tenant's.
  @generic ~w(api apis gateway gateways proxy proxies reverse server servers config
              configs configuration configurations platform platforms cloud service
              services edge manager management http https web collection collections
              request requests file files hand written another legacy old our their)

  @doc "The shipped guides, in file order."
  @spec shipped() :: [entry()]
  def shipped, do: @shipped

  @doc "The prose before the shipped file's first guide: how a guide is used."
  @spec intro() :: String.t()
  def intro, do: @intro

  @doc """
  The guides the installed plugins declare (`migration_guides/0`), in the
  registry's order; none for a plugin without, or one written against an
  SDK that had no such callback.
  """
  @spec plugin_entries() :: [entry()]
  def plugin_entries, do: Enum.flat_map(PluginRegistry.all(), &plugin_guides/1)

  @doc "The guides of one plugin `module`, slugged `<plugin id>/<slug>`; none for one without."
  @spec plugin_guides(module()) :: [entry()]
  def plugin_guides(module) do
    Code.ensure_loaded(module)

    case function_exported?(module, :migration_guides, 0) && module.migration_guides() do
      text when is_binary(text) ->
        id = module.__plugin__().id

        for entry <- Format.parse(text) do
          Map.merge(entry, %{
            slug: id <> "/" <> entry.slug,
            shipped: entry.text,
            source: :plugin,
            plugin: id,
            id: nil,
            enabled?: true
          })
        end

      _none ->
        []
    end
  end

  @doc """
  Every guide in the tenant, on and off: the tenant's own (by title), then
  the shipped, then the plugins'. A shipped or plugin guide carries the
  tenant's text where it edited one, and `enabled?` from its switch.
  Without a tenant, the shipped and the plugins' as shipped.
  """
  @spec entries(String.t() | nil) :: [entry()]
  def entries(tenant_id) do
    tenant_entries(tenant_id) ++
      Enum.map(@shipped ++ plugin_entries(), &as_tenant_reads(&1, tenant_id))
  end

  defp as_tenant_reads(entry, nil), do: entry

  defp as_tenant_reads(entry, tenant_id) do
    key = part(entry)

    %{
      entry
      | text: ContextOverrides.text(tenant_id, key, entry.shipped),
        enabled?: ContextOverrides.enabled?(tenant_id, key)
    }
  end

  @doc "The tenant's own migration guides (`Assistant.GuideTopic`), on and off, as entries."
  @spec tenant_entries(String.t() | nil) :: [entry()]
  def tenant_entries(nil), do: []

  def tenant_entries(tenant_id) do
    for %GuideTopic{kind: :migration} = row <- ContextOverrides.guide_topics(tenant_id),
        do: entry(row)
  end

  @doc "A tenant's guide as an entry: slug `tenant/<slug>`, its text laid out as a shipped guide's."
  @spec entry(GuideTopic.t()) :: entry()
  def entry(%GuideTopic{} = row) do
    %{
      slug: "tenant/" <> row.slug,
      title: row.title,
      platform: row.source_platform,
      words: [],
      description: description(row.text),
      text:
        "##### #{row.title}\n\nA migration from #{row.source_platform}.\n\n" <>
          String.trim(row.text),
      shipped: nil,
      source: :tenant,
      plugin: nil,
      id: row.id,
      enabled?: row.enabled
    }
  end

  # The first paragraph that is prose, cut short: a tenant writes no
  # description of its own.
  defp description(text) do
    text
    |> String.split(~r/\n\s*\n/)
    |> Enum.map(&String.trim/1)
    |> Enum.find("", &(&1 != "" and not String.starts_with?(&1, ["#", "|", "-", "*", "```"])))
    |> String.replace(~r/\s+/, " ")
    |> truncate(160)
  end

  defp truncate(text, max) do
    if String.length(text) > max,
      do: String.slice(text, 0, max - 1) <> "…",
      else: text
  end

  @doc "The override part and switch item of a shipped or plugin guide, nil for a tenant's."
  @spec part(entry()) :: String.t() | nil
  def part(%{source: :tenant}), do: nil
  def part(%{slug: slug}), do: "migrate:" <> slug

  @doc """
  The guides a search or a hint ranks, in tie order: the tenant's own
  that are on, then the shipped and the plugins' that are on and that no
  tenant guide of the same bare slug replaces.
  """
  @spec candidates(String.t() | nil) :: [entry()]
  def candidates(tenant_id) do
    {tenant, others} =
      tenant_id
      |> entries()
      |> Enum.filter(& &1.enabled?)
      |> Enum.split_with(&(&1.source == :tenant))

    replaced = MapSet.new(tenant, &String.replace_prefix(&1.slug, "tenant/", ""))
    tenant ++ Enum.reject(others, &MapSet.member?(replaced, &1.slug))
  end

  @doc """
  The guide `slug` that is on in the tenant, or nil: `tenant/<slug>` the
  tenant's own; a bare slug the tenant's of that slug first, then the
  shipped; `<plugin id>/<slug>` a plugin's.
  """
  @spec fetch(String.t(), String.t() | nil) :: entry() | nil
  def fetch(slug, tenant_id) do
    slug = slug |> String.trim() |> String.downcase()
    found = candidates(tenant_id)

    Enum.find(found, &(&1.slug == slug)) ||
      Enum.find(found, &(&1.slug == "tenant/" <> slug))
  end

  @doc """
  A guide as `get_pipeline_guide` serves it (topic `migrate:<slug>`): its
  text, then what to do with it.
  """
  @spec serve(entry()) :: String.t()
  def serve(entry) do
    String.trim_trailing(entry.text) <>
      "\n\nMap each piece of the user's configuration with this guide: copy the recipe " <>
      "each mapping names (get_pipeline_guide topic recipe:<slug>), check the pipelines " <>
      "with check_pipeline_text, and tell the user which pieces have no equivalent here " <>
      "rather than leaving them out.\n"
  end

  @doc "One line naming a guide, for the index or a search result."
  @spec line(entry()) :: String.t()
  def line(entry) do
    # "From another API gateway" says its platform already.
    from =
      if entry.platform in [nil, ""] or
           String.contains?(String.downcase(entry.title), String.downcase(entry.platform)),
         do: "",
         else: " (from #{entry.platform})"

    description =
      if entry.description == "", do: "", else: " " <> truncate(entry.description, 140)

    "- migrate:#{entry.slug}: #{entry.title}#{from}.#{description}"
  end

  @doc """
  The `migrate` topic: how a guide is used, and one line per guide that
  is on in the tenant.
  """
  @spec index(String.t() | nil) :: String.t()
  def index(tenant_id) do
    "#### Migration guides\n" <>
      @intro <>
      "\nRead one with get_pipeline_guide topic migrate:<slug>; a query naming the platform " <>
      "finds one too.\n" <> Enum.map_join(candidates(tenant_id), "\n", &line/1) <> "\n"
  end

  @doc """
  The guides `query` is about (see the module's Search), best first: at
  most `limit` (default 2), and at least half the best one's score, so a
  guide that shares a word or two with the query does not ride along with
  the one it names.
  """
  @spec search(String.t(), String.t() | nil, keyword()) :: [entry()]
  def search(query, tenant_id, opts \\ []) do
    limit = Keyword.get(opts, :limit, 2)

    case RecipeIndex.tokens(query || "") do
      [] ->
        []

      tokens ->
        tenant_id
        |> candidates()
        |> Enum.filter(&about?(&1, tokens))
        |> Enum.with_index()
        |> Enum.map(fn {entry, position} -> {score(entry, tokens), position, entry} end)
        |> Enum.sort_by(fn {score, position, _entry} -> {-score, position} end)
        |> within_half()
        |> Enum.take(limit)
        |> Enum.map(&elem(&1, 2))
    end
  end

  # Whether the query's `tokens` are about a migration from this guide's
  # platform (the module's Search).
  defp about?(entry, tokens) do
    named = TextSearch.words("#{entry.title} #{entry.platform}")
    intent? = Enum.any?(tokens, &String.starts_with?(&1, "migrat"))
    tokens = Enum.filter(tokens, &(String.length(&1) >= 3))

    names?(tokens, named -- @generic) or (intent? and names?(tokens, named)) or
      phrases(entry.words, tokens) >= if(intent?, do: 1, else: 3)
  end

  # A token names a word it is a prefix of, as `TextSearch` scores.
  defp names?(tokens, words),
    do: Enum.any?(tokens, fn token -> Enum.any?(words, &String.starts_with?(&1, token)) end)

  # How many of the platform's phrases the query holds whole.
  defp phrases(phrases, tokens) do
    Enum.count(phrases, fn phrase ->
      phrase
      |> TextSearch.words()
      |> Enum.all?(fn word -> Enum.any?(tokens, &String.starts_with?(word, &1)) end)
    end)
  end

  defp within_half([]), do: []

  defp within_half([{best, _, _} | _] = ranked),
    do: Enum.filter(ranked, fn {score, _position, _entry} -> score * 2 >= best end)

  defp score(entry, tokens) do
    TextSearch.score(
      [
        {entry.title, @title},
        {entry.platform, @platform},
        {Enum.join(entry.words, " "), @words},
        {entry.description, @description},
        {entry.text, :count}
      ],
      tokens
    )
  end

  @doc """
  The tenant's and the plugins' guides whose platform the user's message
  `text` names, by a word of the platform's name that tells it apart
  (`@generic` words, "gateway" or "proxy", never count): what the line
  beside the message names (`PageContext.api_message/3`). Empty for
  every other message, and for the shipped guides, which name no
  platform of their own.
  """
  @spec hint(String.t(), String.t() | nil) :: [entry()]
  def hint(text, tenant_id) do
    said = MapSet.new(TextSearch.words(text || ""))

    if MapSet.size(said) == 0 do
      []
    else
      tenant_id
      |> candidates()
      |> Enum.filter(&(&1.source in [:tenant, :plugin] and names_platform?(&1, said)))
      |> Enum.take(2)
    end
  end

  defp names_platform?(%{platform: platform}, said) when is_binary(platform) do
    case TextSearch.words(platform) -- @generic do
      [] -> false
      # "acme" is named by "acme" and "acme's" ("acme", "s"), not by "acmes".
      words -> Enum.any?(words, &(String.length(&1) >= 3 and MapSet.member?(said, &1)))
    end
  end

  defp names_platform?(_entry, _said), do: false

  ## The tenant's own guides

  @doc "The tenant's guide of row id `id`, as `actor` may read it."
  @spec get(String.t(), String.t(), term()) :: {:ok, GuideTopic.t()} | {:error, term()}
  def get(tenant_id, id, actor), do: Ash.get(GuideTopic, id, actor: actor, tenant: tenant_id)

  @doc """
  Adds a migration guide to the tenant as `actor`: `attrs` with `title`,
  `source_platform`, `text` and optionally `enabled`. Refused over the
  budget, past `GuideTopic.max_per_tenant/0` topics, under a title whose slug the tenant has, and
  for a conversation key.
  """
  @spec create(String.t(), map(), term()) :: {:ok, GuideTopic.t()} | {:error, term()}
  def create(tenant_id, attrs, actor) do
    attrs
    |> Map.take([:title, :source_platform, :text, :enabled])
    |> Map.merge(%{tenant_id: tenant_id, kind: :migration})
    |> GuideTopic.create(actor: actor, tenant: tenant_id)
  end

  @doc "Changes the tenant's guide `row` as `actor`."
  @spec update(GuideTopic.t(), map(), term()) :: {:ok, GuideTopic.t()} | {:error, term()}
  def update(%GuideTopic{} = row, attrs, actor) do
    GuideTopic.update(row, Map.take(attrs, [:title, :source_platform, :text, :enabled]),
      actor: actor
    )
  end

  @doc "Deletes the tenant's guide `row` as `actor`."
  @spec delete(GuideTopic.t(), term()) :: :ok | {:error, term()}
  def delete(%GuideTopic{} = row, actor), do: GuideTopic.destroy(row, actor: actor)

  @doc """
  Every guide topic of the tenant, read without authorization: for an
  export and the import's preview. A read that fails is logged and
  returned.
  """
  @spec list(String.t()) :: {:ok, [GuideTopic.t()]} | {:error, term()}
  def list(tenant_id) do
    GuideTopic
    |> Ash.Query.sort(slug: :asc)
    |> Ash.read(tenant: tenant_id, actor: AlterneraProxy.SystemActor.new(), authorize?: false)
    |> case do
      {:ok, rows} ->
        {:ok, rows}

      {:error, error} ->
        Logger.error("Could not read the guide topics of tenant #{tenant_id}: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc """
  Writes the guide topics of an import, each `%{"slug" => _, "kind" => _,
  "title" => _, "source_platform" => _, "text" => _, "enabled" => _}`, as
  `actor`: one of the same slug is replaced, a new slug added. `{:ok,
  written}`, or the first refusal as `{:error, slug, error}` with nothing
  written: one transaction (the importer logs the refusal). New slugs past
  `GuideTopic.max_per_tenant/0` beside the tenant's are refused, as a
  create past it is. The tenant's topics the file does not name stay as
  they are.
  """
  @spec import(String.t(), [map()], term()) ::
          {:ok, non_neg_integer()} | {:error, String.t(), term()}
  def import(tenant_id, topics, actor) do
    AlterneraProxy.Repo.transaction(fn ->
      check_room!(tenant_id, topics)

      Enum.reduce(topics, 0, fn
        %{"slug" => slug, "title" => title, "text" => text} = topic, count
        when is_binary(slug) and is_binary(title) and is_binary(text) ->
          attrs = %{
            tenant_id: tenant_id,
            kind: kind(topic["kind"]),
            slug: slug,
            title: title,
            source_platform: topic["source_platform"],
            text: text,
            enabled: topic["enabled"] != false
          }

          case GuideTopic.put(attrs, actor: actor, tenant: tenant_id) do
            {:ok, _row} -> count + 1
            {:error, error} -> AlterneraProxy.Repo.rollback({slug, error})
          end

        other, _count ->
          AlterneraProxy.Repo.rollback(
            {inspect(other), "a guide topic is a slug, a title and a text"}
          )
      end)
    end)
    |> case do
      {:ok, count} ->
        ContextOverrides.refresh(tenant_id)
        {:ok, count}

      {:error, {slug, error}} ->
        {:error, slug, error}
    end
  end

  # The import's upsert (`GuideTopic.put`) skips the create action's room
  # check, so the cap is held here: the slugs the tenant does not have yet
  # must fit beside the ones it has. Past it, the first slug over the cap
  # refuses the section.
  defp check_room!(tenant_id, topics) do
    existing =
      case list(tenant_id) do
        {:ok, rows} -> MapSet.new(rows, & &1.slug)
        # Logged by list/1.
        {:error, error} -> AlterneraProxy.Repo.rollback({"assistant_guides", error})
      end

    cap = GuideTopic.max_per_tenant()

    new =
      for %{"slug" => slug} when is_binary(slug) <- topics,
          not MapSet.member?(existing, slug),
          uniq: true,
          do: slug

    # A tenant over the cap already (a cap lowered since) has room for none:
    # a negative count would drop from the end of the list.
    case Enum.drop(new, max(cap - MapSet.size(existing), 0)) do
      [] ->
        :ok

      [over | _] ->
        AlterneraProxy.Repo.rollback({over, "a tenant has at most #{cap} guide topics"})
    end
  end

  # The kinds there are; an unknown one is refused by the resource.
  defp kind("migration"), do: :migration
  defp kind(nil), do: :migration
  defp kind(other), do: other
end
