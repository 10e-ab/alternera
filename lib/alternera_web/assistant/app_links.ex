defmodule AlterneraWeb.Assistant.AppLinks do
  @moduledoc """
  `app:` links: in-app paths written as `[text](app:/monitor?monitor_tab=http)`
  (spec 058, decisions R2 and R3).

  Two readers share one table of the application's screens:

    * the user guide, whose `app:` links
      `test/alternera_web/user_docs_app_links_test.exs` resolves with
      `resolve/2` and `query_problems/3`, and
    * the assistant: `agent_link/2` decides whether a link the agent wrote
      in its answer becomes a live link in the sidebar. A link it refuses
      stays plain text, so a path the agent was talked into (an admin page,
      another tenant, a parameter the page does not read) is never followed.

  The table is the router plus the query parameter that selects a tab on
  each LiveView, with the tab ids read at compile time from the page
  templates' `<:tab id="…">` literals (as the user-guide coverage test reads
  them), or a fixed list.

  The agent may link to fewer screens and with more parameters than the
  guide: only the monitor, search, the pipelines and tests lists and
  editors, migrations, specs and requests, its own tenant's page, and a page of the user guide, optionally
  at one of its headings (`/docs/<slug>#<anchor>`, the only link that may
  carry a fragment; page and heading must be ones this installation's
  edition shows, `AlterneraWeb.UserDocs.edition/0`); with each page's selection
  parameters (`agent_params/0`), whose values must be id-like, on the
  monitor and Search four list filters (`url`, `status`, `methods[]`,
  `time_range`), each checked by its own rule, and on Search an
  `advanced_query`, the encoded query tree `create_saved_search` and
  `get_saved_search` return in their `search_url` (it must decode to a
  tree; Search checks it against the search type's fields when it opens,
  and runs it at the user's own access). It never
  links to Admin, the user's own settings, the Observatory or another
  tenant.
  """

  alias Alternera.Search.QueryEncoder
  alias AlterneraWeb.ProxyMonitor.FilterHelpers

  alias AlterneraWeb.UserDocs
  alias AlterneraWeb.UserDocs.Page

  alias AlterneraWeb.{
    DocsLive,
    PipelinesLive,
    ProxyMonitorLive,
    SearchLive,
    SettingsLive,
    TenantShowLive,
    TestsLive
  }

  require Logger

  @router AlterneraWeb.Router
  @live_dir Path.expand("../live", __DIR__)

  # The page templates whose `<:tab id="…">` literals `tab_params/0` names
  # (`{:template, …}`), read here at compile time. Listed on their own rather
  # than collected from `tab_params/0`: a LiveView named in a module
  # attribute is a compile-time reference, and every LiveView reaches the
  # proxy core, so the table as an attribute recompiled this file on every
  # core edit. `tab_ids/1` raises on a template missing here.
  @templates ~w(
    proxy_monitor_live.html.heex
    admin_live.html.heex
    tenant_show_live.html.heex
    tests_live.html.heex
    pipelines_live/index.html.heex
    search_live.html.heex
    settings_live.html.heex
  )

  for template <- @templates do
    @external_resource Path.join(@live_dir, template)
  end

  @template_tab_ids Map.new(@templates, fn template ->
                      source = File.read!(Path.join(@live_dir, template))

                      ids =
                        for [_, id] <- Regex.scan(~r/<:tab\b[^>]*?\bid="([a-z_]+)"/s, source),
                            do: id

                      {template, ids}
                    end)

  # A few list filters of the monitor's HTTP tab and of Search, with the rule
  # each value must meet (`value_ok?/2`). Header, body and query-parameter
  # filters stay out: their values are patterns over recorded content. Both
  # pages read a list of methods from repeated `methods[]` keys.
  @traffic_filters [
    {"url", :url},
    {"status", :status},
    {"methods[]", :method},
    {"time_range", :time_range}
  ]

  @id_like ~r/\A[\w:.\-]{1,80}\z/u
  # Status terms as `QueryBuilder.apply_status_filter/2` reads them: codes or
  # classes, separated by `|`.
  @status ~r/\A(?:[1-5]xx|[1-5]\d\d)(?:\|(?:[1-5]xx|[1-5]\d\d)){0,9}\z/
  # A URL fragment: printable, one line.
  @url_text ~r/\A[^\x00-\x1f\x7f]{1,200}\z/u
  @methods ~w(GET POST PUT PATCH DELETE HEAD OPTIONS CONNECT TRACE)
  @max_repeats 9
  # An encoded advanced query takes most of a link's length: a link that
  # carries one may be longer than any other.
  @max_advanced_query 2_000
  @max_href 600
  @max_href_advanced 2_400

  @typedoc "A route an `app:` path resolved to."
  @type resolved :: %{
          module: module(),
          action: atom(),
          path: String.t(),
          path_params: map(),
          query: [{String.t(), String.t()}]
        }

  @doc """
  The tab-selecting parameter(s) of each LiveView, as `{param, source}`. A
  page with more than one selector (Search: the traffic type strip and the
  Simple/Advanced mode; Pipelines: its tabs and the Executions tab's
  Started by filter) lists them all.
  """
  @spec tab_params() :: %{module() => {String.t(), term()} | [{String.t(), term()}]}
  def tab_params do
    %{
      ProxyMonitorLive => {"monitor_tab", {:template, "proxy_monitor_live.html.heex"}},
      AlterneraWeb.AdminLive => {"admin_tab", {:template, "admin_live.html.heex"}},
      TenantShowLive => {"tenants_tab", {:template, "tenant_show_live.html.heex"}},
      TestsLive => {"tests_tab", {:template, "tests_live.html.heex"}},
      PipelinesLive.Index => [
        {"pipelines_tab", {:template, "pipelines_live/index.html.heex"}},
        # The Executions tab's Started by filter (a select, not a tab bar).
        {"pipelines_source", {:ids, ~w(traffic triggered async all)}}
      ],
      SettingsLive => {"settings_tab", {:template, "settings_live.html.heex"}},
      # Requests and Tasks, two tabs of the Specs section (`/specs` is the third).
      AlterneraWeb.WorkLive => {"list", {:ids, ~w(requests tasks)}},
      SearchLive => [
        {"search_tab", {:ids, ~w(simple advanced)}},
        {"search_type", {:template, "search_live.html.heex"}}
      ]
    }
  end

  @doc "The tab ids a tab source names."
  @spec tab_ids({:template, String.t()} | {:ids, [String.t()]}) ::
          [String.t()]
  def tab_ids({:template, template}), do: Map.fetch!(@template_tab_ids, template)
  def tab_ids({:ids, ids}), do: ids

  @doc """
  Resolves an in-app path (without the `app:` prefix) against the router.
  `opts`: `:tenant_id`, which replaces the user guide's `{tenant}`
  placeholder.
  """
  @spec resolve(String.t(), keyword()) :: {:ok, resolved()} | {:error, String.t()}
  def resolve(href, opts \\ []) when is_binary(href) do
    uri = URI.parse(href)
    path = String.replace(uri.path || "", "{tenant}", opts[:tenant_id] || "{tenant}")

    query =
      if uri.query, do: uri.query |> URI.query_decoder() |> Enum.to_list(), else: []

    case Phoenix.Router.route_info(@router, "GET", path, "localhost") do
      %{phoenix_live_view: live, path_params: path_params} when is_tuple(live) ->
        {:ok,
         %{
           module: elem(live, 0),
           action: elem(live, 1),
           path: path,
           path_params: path_params,
           query: query
         }}

      %{} ->
        {:error, "#{path} is not a LiveView route"}

      :error ->
        {:error, "#{path} is not a route"}
    end
  end

  @doc """
  Everything wrong with a link's query for `module`, as messages; `[]` when
  it is fine. A tab parameter must name one of the page's tabs; any other
  parameter must be in `extra` (`[]` for the user guide, which links to
  screens only): a bare name with an id-like value, or `{name, rule}` with a
  value its rule accepts.
  """
  @spec query_problems(module(), [{String.t(), String.t()}], [String.t() | {String.t(), atom()}]) ::
          [String.t()]
  def query_problems(module, query, extra \\ []) do
    selectors = tab_params() |> Map.get(module, []) |> List.wrap()
    params = Enum.map(selectors, fn {param, _source} -> param end)

    Enum.flat_map(query, fn {key, value} ->
      case List.keyfind(selectors, key, 0) do
        {^key, source} ->
          ids = tab_ids(source)

          if value in ids,
            do: [],
            else: ["#{inspect(module)} has no tab #{inspect(value)} (has #{inspect(ids)})"]

        nil ->
          rule = rule_for(extra, key)

          cond do
            rule && value_ok?(rule, value) ->
              []

            rule ->
              ["#{key} does not take #{inspect(value)}"]

            params == [] ->
              ["#{inspect(module)} takes no #{key} parameter from a link"]

            true ->
              ["#{inspect(module)} selects its tab with #{Enum.join(params, " or ")}, not #{key}"]
          end
      end
    end)
  end

  @doc """
  `{tab bar template, tab id}` for each tab a link's query selects, for the
  user-guide test's check against `UserDocs.Coverage.undocumented/0`.
  """
  @spec tab_selections(module(), [{String.t(), String.t()}]) :: [{String.t(), String.t()}]
  def tab_selections(module, query) do
    selectors = tab_params() |> Map.get(module, []) |> List.wrap()

    for {key, value} <- query,
        {^key, {:template, template}} <- [List.keyfind(selectors, key, 0)],
        do: {Path.basename(template), value}
  end

  @doc """
  The live path for an `app:` link the agent wrote in the conversation of
  `tenant_id`, or `:error` when the sidebar must show it as text. The path
  is rebuilt from the parsed parts, so nothing but the route and the checked
  parameters reaches the page.
  """
  @spec agent_link(String.t(), String.t() | nil) :: {:ok, String.t()} | :error
  def agent_link("app:" <> href, tenant_id)
      when is_binary(tenant_id) and byte_size(href) <= @max_href_advanced do
    with true <- String.starts_with?(href, "/"),
         %URI{scheme: nil, host: nil, userinfo: nil, fragment: fragment} <- URI.parse(href),
         {:ok, route} <- resolve(href, tenant_id: tenant_id),
         true <- byte_size(href) <= max_href(route.query),
         true <- valid_text?(route),
         {:ok, extra} <- Map.fetch(agent_params(), {route.module, route.action}),
         true <- own_tenant?(route, tenant_id),
         [] <- query_problems(route.module, route.query, extra),
         true <- unique_keys?(route.query),
         {:ok, fragment} <- guide_fragment(route, fragment) do
      {:ok, build(route.path, route.query) <> fragment}
    else
      _ -> :error
    end
  rescue
    # The agent's text can carry anything recorded traffic talked it into,
    # and this runs while the sidebar renders: a link that trips the URI
    # decoder or a regex is refused, never a crashed page.
    error in ArgumentError ->
      Logger.warning(
        "[AppLinks] refused an agent link that could not be read: " <>
          "#{inspect(String.slice(href, 0, 120))}: #{Exception.message(error)}"
      )

      :error
  end

  def agent_link(_href, _tenant_id), do: :error

  # The screens the agent may link to, by LiveView and live action, and the
  # parameters each reads besides its tab parameter: a bare name takes an
  # id-like value, `{name, rule}` a value `value_ok?/2` accepts. `step` is the
  # pipeline flow's (R2: a step's stored id), `group` the tenant settings
  # tab's. The test editor has no steps to bring into view, so it takes none.
  # Each route's viewer-modal parameters (`trace` on the monitor,
  # `certificate` on the tenant page, spec 066) are added from
  # `AlterneraWeb.ViewerModals`, the list the assistant's page context is
  # read from, so a modal the context names is one it can link to; the test
  # version history is a route of its own. Built per call rather than held
  # in an attribute, for the reason given at `@templates`.
  defp agent_params do
    %{
      {ProxyMonitorLive, :index} => ~w(id http_expanded websocket_expanded) ++ @traffic_filters,
      {SearchLive, :index} =>
        ~w(exchange_id search_expanded) ++
          @traffic_filters ++ [{"advanced_query", :advanced_query}],
      {PipelinesLive.Index, :index} => ~w(pipelines_row_expanded),
      {PipelinesLive.Flow, :show} => ~w(step),
      {TestsLive, :index} => ~w(tests_row_expanded),
      {AlterneraWeb.ItemLive, :test} => [],
      {AlterneraWeb.MigrationsLive, :index} => [],
      {AlterneraWeb.MigrationsLive.Show, :show} => [],
      {AlterneraWeb.RequestLive.Show, :show} => [],
      {AlterneraWeb.SpecsLive, :index} => [],
      {AlterneraWeb.SpecsLive.Show, :show} => [],
      {TestsLive, :history} => [],
      {AlterneraWeb.SimulationLive, :show} => [],
      {AlterneraWeb.SimulationRunLive, :show} => [],
      {TenantShowLive, :show} => ~w(group),
      # A page of the user guide; its heading goes in the fragment, see
      # guide_fragment/2.
      {DocsLive, :show} => []
    }
    |> Map.new(fn {{module, action} = route, params} ->
      {route, params ++ AlterneraWeb.ViewerModals.params_for_route(module, action)}
    end)
  end

  # By the parsed keys, so the text inside another parameter's value does
  # not earn the longer limit.
  defp max_href(query),
    do: if(List.keymember?(query, "advanced_query", 0), do: @max_href_advanced, else: @max_href)

  # Percent-escapes can decode to bytes that are not UTF-8, which the
  # unicode regexes below would raise on: such a path or query is refused.
  # The route's own parameters (a pipeline's, a test's or the tenant's id)
  # must be ids, as the page will read them.
  defp valid_text?(%{path: path, path_params: path_params, query: query}) do
    String.valid?(path) and
      Enum.all?(path_params, fn {_name, value} -> id?(value) end) and
      Enum.all?(query, fn {key, value} -> String.valid?(key) and String.valid?(value) end)
  end

  defp id?(value), do: is_binary(value) and String.valid?(value) and Regex.match?(@id_like, value)

  # Only a user-guide page takes a fragment, and the page and the heading it
  # names must be ones this edition shows: a gated page or section of the
  # Free edition, or a heading the page does not have, stays text. The
  # page's `DocsHash` hook scrolls to the heading once it has mounted.
  defp guide_fragment(%{module: DocsLive, path_params: %{"slug" => slug}}, fragment) do
    edition = UserDocs.edition()

    with {:ok, page} <- UserDocs.fetch(slug),
         true <- Page.visible?(page, edition) do
      # The fragment as written may be percent-encoded (a heading id keeps
      # its non-ASCII letters); the link carries the id as the page has it.
      anchor = fragment && URI.decode(fragment)

      cond do
        anchor in [nil, ""] -> {:ok, ""}
        not String.valid?(anchor) -> :error
        Enum.any?(Page.toc(page, edition), &(elem(&1, 1) == anchor)) -> {:ok, "#" <> anchor}
        true -> :error
      end
    else
      _ -> :error
    end
  end

  defp guide_fragment(_route, nil), do: {:ok, ""}
  defp guide_fragment(_route, _fragment), do: :error

  # The tenant page only for the conversation's own tenant.
  defp own_tenant?(%{module: TenantShowLive, path_params: %{"id" => id}}, tenant_id),
    do: id == tenant_id

  defp own_tenant?(_route, _tenant_id), do: true

  defp rule_for(extra, key) do
    Enum.find_value(extra, fn
      ^key -> :id
      {^key, rule} -> rule
      _other -> nil
    end)
  end

  @doc false
  # Whether a parameter's value meets its rule.
  def value_ok?(:id, value), do: Regex.match?(@id_like, value)
  def value_ok?(:status, value), do: Regex.match?(@status, value)
  def value_ok?(:method, value), do: value in @methods
  def value_ok?(:url, value), do: Regex.match?(@url_text, value)

  # Base64 of the query tree's JSON (`QueryEncoder`): it must decode to a
  # tree; whether its fields fit the search type, Search decides.
  def value_ok?(:advanced_query, value) do
    byte_size(value) <= @max_advanced_query and
      match?({:ok, %{"combinator" => _}}, QueryEncoder.decode(value))
  end

  # The time ranges the filter forms offer, but `custom`, which needs dates.
  def value_ok?(:time_range, value),
    do: value != "custom" and List.keymember?(FilterHelpers.time_range_options(), value, 1)

  # A key appears once, but `methods[]`, which carries a list.
  defp unique_keys?(query) do
    {lists, single} = Enum.split_with(query, fn {key, _value} -> key == "methods[]" end)
    keys = Enum.map(single, &elem(&1, 0))

    length(keys) == length(Enum.uniq(keys)) and length(lists) <= @max_repeats and
      length(lists) == length(Enum.uniq(lists))
  end

  defp build(path, []), do: path
  defp build(path, query), do: path <> "?" <> URI.encode_query(query)
end
