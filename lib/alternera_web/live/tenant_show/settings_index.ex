defmodule AlterneraWeb.TenantShow.SettingsIndex do
  @moduledoc """
  What the tenant page's **Find a setting** box searches: every setting, the
  page and card it is on, and its value.

  An entry is a field of one of the settings forms (`TenantShow.SettingsTab`,
  Key exchange, the assistant's settings, the Git repository), or a card or a
  page that is a list of its own (members, clients, variables), which is one
  entry without a value. The fields are written out here, since a form draws
  only the page that is open; `AlterneraWeb.TenantShow.SettingsIndexTest`
  renders every form and fails on a field that is drawn and not listed, or
  listed under another label or card.

  `entries/2` leaves out what this tenant does not have: a page the
  navigation hides (`tab_modes`) and a card licensing does not cover. A field
  the form draws only while another one has a certain value (Recorded hosts
  while the mode is Record selected) stays findable: its `note` says when it
  is used, and picking it opens the field that decides.

  No entry carries a secret. A key's value reads "stored" or "none", and a
  page of variables or tokens is found by its name, never by what it holds.
  """

  import AlterneraWeb.CoreComponents, only: [format_integer: 1]

  alias Alternera.Accounts.Tenant
  alias Alternera.Assistant.Backends
  alias Alternera.Licensing
  alias Alternera.TenantFeatures
  alias AlterneraWeb.TenantShow.AssistantSection
  alias AlterneraWeb.TenantShow.Groups
  alias AlterneraWeb.TenantShow.SettingsTab
  alias Ash.Resource.Info, as: ResourceInfo

  @type entry :: %{
          id: String.t(),
          tab: String.t(),
          card: String.t() | nil,
          card_title: String.t() | nil,
          label: String.t(),
          field: String.t() | nil,
          reveal: String.t() | nil,
          value: String.t() | nil,
          not_default?: boolean(),
          note: String.t() | nil,
          words: String.t()
        }

  # The navigation's sections: id, group, what the results call it.
  @tabs for {id, group, label} <- Groups.sections(), do: {id, Groups.name(group), label}

  @tab_order @tabs |> Enum.map(&elem(&1, 0)) |> Enum.with_index() |> Map.new()

  # The pages that are one entry each: tab, label, the words that find it.
  @pages [
    {"members", "Members", "users people roles invite tenant admin"},
    {"api", "Member API keys", "tokens keys access"},
    {"history", "Settings history", "versions restore audit changes"},
    {"plugins", "Plugins", "turn off plugin pipeline steps"},
    {"reverse_sites", "Reverse sites", "reverse proxy host upstream server certificates"},
    {"clients", "Clients", "proxy users passwords ip addresses access certificates"},
    {"usage_plans", "Usage plans", "quota limits per client"},
    {"certificates", "Domain certificates", "ca authority https tls ssl"},
    {"client_certificates", "Certificates Alternera presents to upstreams",
     "mtls upstream identity client certificate tls ssl"},
    {"simulator", "Simulator's allowed hosts", "simulate traffic hosts"},
    {"variables", "Variables", "secrets environment values"},
    {"authorization", "Authorization profiles", "oauth token login credentials"},
    {"environments", "Environments", "stages promote order"},
    {"notifications", "Notifications", "alerts messages"},
    {"assistant_conventions", "Conventions", "naming rules"},
    {"assistant_context", "Context", "prompt size tools parts"},
    {"assistant_recipes", "Recipes", "examples templates"}
  ]

  # Cards that are not a form of fields: tab, the card's DOM id, its title,
  # the words that find it.
  @cards [
    {"tokens", "trusted-issuers-tab", "Trusted issuers", "jwt jwks oidc sign-in"},
    {"tokens", "token-endpoint-section", "Token endpoint", "oauth access token lifetime"},
    {"tokens", "signing-keys-tab", "Signing keys", "jwks rotate identity token"},
    {"clients", "access-certificates-tab", "Access certificates", "mtls client certificate"},
    {"reverse_sites", "server-certificates-tab", "Server certificates", "tls ssl https"},
    {"ssl_verification", "tenant-verification-roots", "Trusted roots",
     "ca authority root store dropped by the operating system"},
    {"key_exchange", "key-exchange-exceptions", "Key exchange exceptions by host",
     "post-quantum tls"},
    {"storage", "retention-policies", "Retention",
     "how long traffic is kept delete cleanup partitions weeks days"},
    {"storage", "storage-limits", "Storage limits", "quota disk database gigabytes"}
  ]

  # The fields of `SettingsTab`'s forms: section, card's DOM id, its title,
  # and `{field, label, words}` in the order they are drawn.
  @form_cards [
    {"basic", "settings-card-basic", "Basic information",
     [
       {"name", "Tenant name", "rename title"},
       {"slug", "Slug", "short name address"}
     ]},
    {"proxy", "settings-card-proxy", "Protocols and bodies",
     [
       {"allowed_inbound_protocols", "Inbound protocols", "http websocket clients"},
       {"allowed_outbound_protocols", "Outbound protocols", "http upstream"},
       {"body_matching_enabled", "Allow body matching", "condition request content"},
       {"body_transformations_enabled", "Allow body transformations", "rewrite pipeline steps"},
       {"body_match_max_bytes", "Body matching cap (bytes)", "size limit maximum"},
       {"body_inspect_max_bytes", "Body inspection cap (bytes)",
        "size limit maximum assertions spy"},
       {"spool_threshold_bytes", "Spool threshold (bytes)", "disk memory large body"},
       {"script_cache_max_entries", "Script cache (scripts)", "lua compiled"}
     ]},
    {"proxy", "settings-card-recording", "Recording",
     [
       {"recording_mode", "Recording mode", "record all selected hosts traffic"},
       {"ignored_hosts", "Passthrough hosts", "ignore skip exclude not recorded"},
       {"recorded_hosts", "Recorded hosts", "include only"},
       {"websocket_close_on_recording_stop", "Close a WebSocket session when its recording stops",
        "ws"},
       {"correlation_header", "Correlation header", "trace request id"}
     ]},
    {"proxy", "settings-card-resilience", "Resilience",
     [
       {"retry_policy", "HTTP retry policy", "again failed idempotent"},
       {"database_outage_policy", "Database outage",
        "down unavailable offline hold back pressure pass refuse spool disk"},
       {"spool_full_policy", "If the disk fills",
        "database outage offline spool full hold back pressure pass refuse"},
       {"enable_response_decompression", "Decompress responses", "gzip brotli encoding"},
       {"protocol_bridging", "Protocol bridging", "http version translate"},
       {"allowed_protocol_bridges", "Allowed protocol bridges", "http version translate"},
       {"streaming_bridge_h2_to_h1", "H2 → H1 streaming bridge", "http/2 http/1.1"},
       {"streaming_bridge_h1_to_h2", "H1 → H2 streaming bridge", "http/1.1 http/2"},
       {"bridge_refusal_action", "Bridge refusal action", "502 error retry"},
       {"pipeline_calls_send_traceparent", "Send a traceparent on pipeline calls",
        "tracing opentelemetry"},
       {"pipeline_error_detail", "Pipeline error detail", "message failure answer"}
     ]},
    {"masking", "settings-card-masking", "Data masking",
     [
       {"mask_headers", "Masked headers", "hide sensitive secret privacy"},
       {"mask_query_params", "Masked query parameters", "hide sensitive secret url privacy"},
       {"mask_body_patterns", "Masked body patterns (regex)", "hide sensitive secret privacy"},
       {"allow_filter_on_masked_data", "Allow filtering on masked data", "search hidden values"}
     ]},
    {"redaction", "settings-card-redaction", "Data redaction",
     [
       {"redaction_enabled", "Redact before storing", "remove sensitive personal privacy"},
       {"redact_headers", "Redacted headers", "remove sensitive privacy"},
       {"redact_query_params", "Redacted query parameters", "remove sensitive url privacy"},
       {"redact_body_patterns", "Redacted body patterns (regex)", "remove sensitive privacy"}
     ]},
    {"rate_limits", "rate-limits-card", "Rate limits",
     [
       {"rate_limit_enabled", "Enforce rate limits", "throttle quota"}
       | for {kind, name} <- [{"http", "HTTP"}, {"websocket", "WebSocket"}],
             window <- ~w(second minute hour day week month) do
           {"rate_limit_#{kind}_per_#{window}", "#{name} traffic: per #{window}",
            "throttle quota rate limit"}
         end
     ]},
    {"testing", "settings-card-testing", "Tests from recorded traffic",
     [
       {"strip_mock_response_headers", "Headers left out of a mock", "strip remove cookie"}
       | for op <- ~w(create update delete) do
           {"auto_mock_#{op}_enabled",
            "Allow #{String.upcase(op)} (ALTERNERA-TEST-#{String.upcase(op)})",
            "auto-mock request header"}
         end
     ]},
    {"testing", "settings-card-staleness-checks", "Staleness checks",
     [
       {"mock_staleness_enabled", "Check mocks", "out of date stale"},
       {"pipeline_test_staleness_enabled", "Check pipeline tests", "out of date stale"}
     ]},
    {"testing", "settings-card-staleness", "Staleness detection",
     [
       {"staleness_sample_size", "Sample size", "stale candidates"},
       {"staleness_similarity_threshold", "Similarity threshold", "stale match score"},
       {"staleness_window_hours", "Lookback window (hours)", "stale time"},
       {"staleness_check_interval_hours", "Check interval (hours)", "stale how often"},
       {"staleness_max_pending_candidates", "Most pending candidates", "stale maximum"}
     ]},
    {"testing", "settings-card-staleness-ignore", "Staleness diff ignore rules",
     [
       {"ignored_diff_headers", "Ignored header names", "stale compare"},
       {"ignored_diff_header_patterns", "Ignored header patterns", "stale compare wildcard"},
       {"ignored_diff_body_fields", "Ignored body fields (JSON paths)", "stale compare"},
       {"ignored_diff_xml_elements", "Ignored body elements (XML paths)", "stale compare"},
       {"ignored_diff_text_lines", "Ignored text lines (line numbers or regex)", "stale compare"}
     ]},
    {"testing", "settings-card-assertion-ignore", "Assertion ignore rules",
     [{"assertion_ignored_fields", "Ignored assertion body fields (JSON paths)", "compare"}]},
    {"pool_tuning", "settings-card-pool-tuning", "Connection pools",
     [
       {"streaming_h1_pool_size", "HTTP/1.1: Streaming pool size", "workers connections"},
       {"http1_pool_timeout_ms", "HTTP/1.1: Pool timeout (ms)", "wait checkout"},
       {"http1_idle_timeout_ms", "HTTP/1.1: Idle timeout (ms)", "keep-alive close"},
       {"http2_max_connections_per_host", "HTTP/2: Connections per host", "maximum pool"},
       {"http2_busy_threshold", "HTTP/2: Busy threshold", "streams pool"},
       {"http2_idle_timeout_ms", "HTTP/2: Idle timeout (ms)", "keep-alive close"},
       {"http2_fallback_to_http1", "HTTP/2: Fall back to HTTP/1.1", "full refuse"},
       {"inbound_http2_max_concurrent_streams", "HTTP/2: Inbound concurrent streams", "maximum"},
       {"read_timeout_ms", "Read timeout (ms)", "slow upstream wait"},
       {"inbound_body_min_rate_bytes_per_sec", "Slowest request body (bytes/sec)",
        "slow upload timeout"},
       {"upstream_connect_timeout_ms", "Upstream connect timeout (ms)", "handshake dial"}
     ]},
    {"store", "settings-card-store", "Store and cache", :store},
    {"triggers", "settings-card-triggers", "Pipeline triggers",
     [{"max_trigger_runs", "Trigger runs in flight", "queue concurrency maximum"}]},
    {"async", "settings-card-async", "Async runs",
     [{"max_async_runs", "Async runs in flight per node", "background concurrency maximum"}]},
    {"file_storage", "settings-card-file-storage", "Large payload file storage",
     [
       {"save_large_payload_to_file_domains", "Domains whose large payloads are kept in files",
        "disk body hosts"}
     ]},
    {"storage_tuning", "settings-card-storage-tuning", "Body size limits",
     [
       {"body_max_size_bytes", "Max body size (bytes)", "maximum limit recorded truncated"},
       {"websocket_max_body_size_bytes", "Max WebSocket message size (bytes)",
        "maximum limit recorded ws"}
     ]},
    {"monitor", "settings-card-monitor", "Monitor and search",
     [
       {"monitor_max_scan_rows", "Max scan rows", "filter maximum limit slow"},
       {"search_sort_row_threshold", "Search sort limit", "order column maximum"}
     ]},
    {"tree_views", "settings-card-tree-views", "Tree views",
     [
       {"default_test_organize_by", "Tests", "organize group tree"},
       {"default_pipeline_organize_by", "Pipelines", "organize group tree"},
       {"default_search_organize_by", "Search", "organize group tree"}
     ]}
  ]

  # A field drawn only while another field of its form has this value.
  @drawn_while %{
    "ignored_hosts" => {"recording_mode", "record_all", "Used while everything is recorded"},
    "recorded_hosts" =>
      {"recording_mode", "record_selected", "Used while only selected hosts are recorded"},
    "spool_full_policy" =>
      {"database_outage_policy", "spool", "Used while recordings are spooled to disk"},
    "allowed_protocol_bridges" =>
      {"protocol_bridging", "explicit", "Used with an explicit bridge list"}
  }

  @protocols %{
    "http1" => "HTTP/1.1",
    "https1" => "HTTPS/1.1",
    "h2c" => "h2c",
    "h2" => "h2",
    "ws" => "ws",
    "wss" => "wss"
  }

  # The words of a choice, where the stored value is not one.
  @choices %{
    "recording_mode" => %{"record_all" => "Record all", "record_selected" => "Record selected"},
    "retry_policy" => %{
      "disabled" => "Disabled",
      "safe" => "Safe",
      "idempotent" => "Idempotent",
      "all_methods" => "All methods"
    },
    "database_outage_policy" => %{
      "hold" => "Back pressure",
      "pass" => "Pass traffic unrecorded",
      "refuse" => "Refuse traffic",
      "spool" => "Spool to disk"
    },
    "spool_full_policy" => %{
      "hold" => "Back pressure",
      "pass" => "Pass traffic unrecorded",
      "refuse" => "Refuse traffic"
    },
    "protocol_bridging" => %{
      "any" => "Allow all bridging",
      "same_only" => "Same protocol version only",
      "upgrade_only" => "Allow upgrades, block downgrades",
      "explicit" => "Explicit bridge list only"
    },
    "streaming_bridge_h2_to_h1" => %{
      "auto" => "Auto",
      "force_on" => "Force on",
      "disabled" => "Disabled"
    },
    "streaming_bridge_h1_to_h2" => %{
      "auto" => "Auto",
      "force_on" => "Force on",
      "disabled" => "Disabled"
    },
    "bridge_refusal_action" => %{"error" => "Error", "retry_on_h1" => "Retry on H1"},
    "pipeline_error_detail" => %{"none" => "None", "pipeline" => "Pipeline", "full" => "Full"},
    "ssl_verification_mode" => %{
      "verify_peer" => "Verify with trusted roots",
      "verify_peer_custom_ca" => "Verify with custom CA certificates",
      "verify_none" => "No verification"
    },
    "key_exchange_upstream" => %{"prefer" => "Prefer", "require" => "Require"},
    "key_exchange_client" => %{"prefer" => "Prefer", "require" => "Require"},
    "minimum_tls_version" => %{"tls12" => "TLS 1.2", "tls13" => "TLS 1.3"}
  }

  # Settings saved by other pages, straight from the tenant's attributes:
  # tab, card, its title, attribute, the element a pick goes to, label, words.
  @attributes [
    {"ssl_verification", "tenant-verification-mode", "Certificate verification mode",
     :ssl_verification_mode, "Certificate verification", "tls ssl upstream insecure custom ca"},
    {"ssl_verification", "tenant-verification-skip", "Skip verification",
     :ssl_skip_verification_hostnames, "Hostnames not verified", "tls ssl skip insecure hosts"},
    {"key_exchange", "key-exchange-upstream", "Key exchange", :key_exchange_upstream,
     "Upstream connections", "post-quantum tls require prefer"},
    {"key_exchange", "key-exchange-upstream", "Key exchange", :key_exchange_upstream_report_only,
     "Upstream connections: report only", "post-quantum tls refuse"},
    {"key_exchange", "key-exchange-client", "Key exchange", :key_exchange_client,
     "Client connections", "post-quantum tls require prefer"},
    {"key_exchange", "key-exchange-client", "Key exchange", :key_exchange_client_report_only,
     "Client connections: report only", "post-quantum tls refuse"},
    {"key_exchange", "key-exchange-minimum-tls", "Key exchange", :minimum_tls_version,
     "Minimum TLS version", "tls 1.2 1.3 ssl"}
  ]

  @assistant_fields [
    {"enabled", "Offer the assistant in this tenant", "turn on ai"},
    {"users", "Who may use it", "members roles assistant"},
    {"default_backend", "Default backend", "model provider assistant"},
    {"assistant_data_access", "What it may read of recorded traffic", "privacy data assistant"},
    {"pipeline_suggestions", "Suggest in the Text layouts of pipelines and tests",
     "completion assistant"},
    {"auto_approve", "Members may let these run without asking", "approval confirm assistant"}
  ]

  @backend_fields [
    {"enabled", "Use this backend", "turn on"},
    {"base_url", "Base URL", "address server"},
    {"key", "API key", "secret token credentials"},
    {"model", "Model", "default"},
    {"effort", "Effort", "reasoning thinking"},
    {"models", "Models members may pick", "list picker"},
    {"suggest_next", "Suggest what to say next", "reply"},
    {"image_models", "Models that read images", "picture attachments"},
    {"pdf_models", "Models that read PDFs", "attachments"},
    {"tools", "Tools", "compact prompt"},
    {"prompt_caching", "Prompt caching", "price"},
    {"context_window", "Context window (tokens)", "size maximum"}
  ]

  @git_fields [
    {"git-connection-form", "Repository", "url remote branch"},
    {"git-connection-form", "Authentication", "ssh key token deploy credentials"},
    {"git-connection-poll-interval", "Poll interval (seconds)", "how often fetch"},
    {"git-connection-frozen-tests", "Frozen tests in releases", "masked left out"}
  ]

  @doc "The navigation's entries as the results name them: `{id, group, label}`."
  @spec tabs() :: [{String.t(), String.t(), String.t()}]
  def tabs, do: @tabs

  @doc "The fields listed for `SettingsTab`'s forms: `{section, card id, card title, field, label}`."
  @spec form_fields() :: [{String.t(), String.t(), String.t(), String.t(), String.t()}]
  def form_fields do
    for {section, card, title, fields} <- @form_cards,
        {field, label, _words} <- fields_of(fields) do
      {section, card, title, field, label}
    end
  end

  @doc "The words the index has for a choice field's values, by field."
  @spec choices() :: %{String.t() => %{String.t() => String.t()}}
  def choices, do: @choices

  @doc "What a field of `SettingsTab`'s forms is called."
  @spec label_of(String.t()) :: String.t()
  def label_of(field) do
    Enum.find_value(form_fields(), field, fn {_section, _card, title, name, label} ->
      if name == field,
        do: if(label in ~w(Tests Pipelines Search), do: "#{title}: #{label}", else: label)
    end)
  end

  @doc """
  The settings `tenant` has, in the navigation's order. `tab_modes` is the
  tenant page's own: which of the pages that can be hidden are.
  """
  @spec entries(Tenant.t(), map()) :: [entry()]
  def entries(%Tenant{} = tenant, tab_modes) do
    [
      form_entries(tenant),
      attribute_entries(tenant),
      feature_entries(tenant),
      assistant_entries(tenant),
      git_entries(),
      card_entries(),
      page_entries()
    ]
    |> Enum.concat()
    |> Enum.filter(&Groups.shown?(&1.tab, tab_modes))
    |> Enum.sort_by(&Map.fetch!(@tab_order, &1.tab))
  end

  @doc "How many settings a group's form draws that are not at their default."
  @spec not_default_count(String.t(), Tenant.t()) :: non_neg_integer()
  def not_default_count(group, tenant) do
    pages = Groups.form_pages(group)

    tenant
    |> form_entries()
    |> Enum.count(&(&1.tab in pages and &1.not_default? and is_nil(&1.note)))
  end

  @doc """
  The entries every word of `query` is found in, the ones whose label holds
  them all first within their page, grouped by page:
  `{tab, group, page label, entries}`.
  """
  @spec search([entry()], String.t(), map()) :: [{String.t(), String.t(), String.t(), [entry()]}]
  def search(entries, query, tab_modes \\ %{}) do
    case words(query) do
      [] ->
        []

      words ->
        found = Enum.filter(entries, &found?(haystack(&1), words))

        for {tab, _group, label} <- @tabs,
            in_tab = Enum.filter(found, &(&1.tab == tab)),
            in_tab != [] do
          {tab, tab |> Groups.group_of(tab_modes) |> Groups.name(), label,
           Enum.sort_by(in_tab, &(not found?(String.downcase(&1.label), words)))}
        end
    end
  end

  @doc """
  The unsaved changes of a settings form, old and new value in words, for the
  save bar's Review. A list of lines says what was added and removed.
  """
  @spec changes(Enumerable.t(), map(), map()) :: [
          %{field: String.t(), label: String.t(), from: String.t(), to: String.t()}
        ]
  def changes(fields, saved, form) do
    order = form_fields() |> Enum.map(&elem(&1, 3)) |> Enum.with_index() |> Map.new()

    fields
    |> Enum.sort_by(&Map.get(order, &1, map_size(order)))
    |> Enum.map(fn field ->
      {from, to} = from_to(field, saved[field], form[field])
      %{field: field, label: label_of(field), from: from, to: to}
    end)
  end

  ## The entries

  defp form_entries(tenant) do
    for {section, card, title, fields} <- @form_cards,
        card_shown?(card, tenant),
        form = SettingsTab.stored_form(section, tenant),
        not_default = SettingsTab.not_default(section, tenant),
        {field, label, words} <- fields_of(fields) do
      {reveal, note} = drawn_at(field, form)

      %{
        id: "#{section}.#{field}",
        tab: SettingsTab.page_of(section),
        card: card,
        card_title: title,
        label: label,
        field: field,
        reveal: reveal,
        value: describe(field, SettingsTab.in_force(field, form[field])),
        not_default?: field in not_default,
        note: note,
        words: words
      }
    end
  end

  defp card_shown?("rate-limits-card", tenant), do: SettingsTab.rate_limits_shown?(tenant)

  defp card_shown?("settings-card-staleness", _tenant),
    do: Licensing.feature_enabled?(:advanced_staleness)

  defp card_shown?(_card, _tenant), do: true

  defp drawn_at(field, form) do
    case @drawn_while do
      %{^field => {other, value, note}} ->
        if form[other] == value, do: {field, nil}, else: {other, note}

      _ ->
        {field, nil}
    end
  end

  defp attribute_entries(tenant) do
    for {tab, card, title, attribute, label, words} <- @attributes do
      value = Map.get(tenant, attribute)
      field = Atom.to_string(attribute)

      entry(tab, card, title, label, words, %{
        id: field,
        value: describe(field, value),
        not_default?: value != ResourceInfo.attribute(Tenant, attribute).default
      })
    end
  end

  defp feature_entries(tenant) do
    off = tenant.features_off || []
    off_by_default = Enum.map(TenantFeatures.off_by_default(), &to_string/1)

    for %{id: id} = feature <- TenantFeatures.all(), id != :assistant do
      name = Atom.to_string(id)
      unavailable? = TenantFeatures.unavailable(id) != nil
      off? = name in off

      entry("features", "feature-#{name}", feature.group, feature.name, feature.description, %{
        id: "feature.#{name}",
        value: if(unavailable?, do: "Not available", else: on_off(not off?)),
        not_default?: not unavailable? and off? != name in off_by_default
      })
    end
  end

  defp assistant_entries(tenant) do
    values = AssistantSection.stored_values(tenant)
    multi_user? = Licensing.feature_enabled?(:multi_user)

    own =
      for {field, label, words} <- @assistant_fields,
          multi_user? or field not in ~w(users default_backend) do
        assistant_entry("tenant-settings-assistant", "Assistant", field, label, words, values)
      end

    backends =
      for backend <- AssistantSection.api_backends(),
          multi_user?,
          {suffix, label, words} <- @backend_fields,
          backend_field?(backend, suffix) do
        title = Backends.label(backend)
        field = "#{backend}_#{suffix}"
        label = if field == "openai_api_effort", do: "Reasoning", else: label
        card = "tenant-assistant-backend-#{backend}"
        assistant_entry(card, title, field, label, words <> " assistant backend", values)
      end

    own ++ backends
  end

  defp backend_field?(backend, "base_url"), do: backend == "openai_api"
  defp backend_field?(backend, "prompt_caching"), do: Backends.prompt_caching?(backend)
  defp backend_field?(backend, "context_window"), do: Backends.context_window?(backend)
  defp backend_field?(_backend, _suffix), do: true

  defp assistant_entry(card, title, field, label, words, values) do
    # A switched-off backend's fields are not on screen; its switch is.
    switch = String.replace_prefix(card, "tenant-assistant-backend-", "") <> "_enabled"
    reveal = if values[switch] == "false", do: switch, else: field

    entry("assistant", card, title, label, words, %{
      id: "assistant.#{field}",
      field: field,
      reveal: reveal,
      value: describe(field, values[field])
    })
  end

  defp git_entries do
    for {{card, label, words}, index} <- Enum.with_index(@git_fields) do
      entry("git_repository", card, "Git repository", label, words <> " git", %{
        id: "git.#{index}"
      })
    end
  end

  defp card_entries do
    for {tab, card, title, words} <- @cards, do: entry(tab, card, nil, title, words, %{id: card})
  end

  defp page_entries do
    for {tab, label, words} <- @pages,
        do: entry(tab, nil, nil, label, words, %{id: "page.#{tab}"})
  end

  defp entry(tab, card, title, label, words, more) do
    Map.merge(
      %{
        tab: tab,
        card: card,
        card_title: title,
        label: label,
        field: nil,
        reveal: nil,
        value: nil,
        not_default?: false,
        note: nil,
        words: words
      },
      more
    )
  end

  defp fields_of(:store) do
    for {field, label} <- SettingsTab.store_field_labels(),
        do: {field, label, "pipeline cache memory limit maximum"}
  end

  defp fields_of(fields), do: fields

  ## What is hidden

  ## Searching

  defp words(query), do: query |> String.downcase() |> String.split(~r/\s+/, trim: true)

  defp found?(text, words), do: Enum.all?(words, &String.contains?(text, &1))

  defp haystack(entry) do
    {_tab, group, page} = List.keyfind(@tabs, entry.tab, 0)

    [entry.label, entry.card_title, page, group, entry.words, entry.field]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
    |> String.downcase()
  end

  ## Values in words

  defp from_to(field, from, to) do
    if lines?(from) or lines?(to) do
      {lines(field, from), lines(field, to)} |> added_removed()
    else
      {describe(field, SettingsTab.in_force(field, from)),
       describe(field, SettingsTab.in_force(field, to))}
    end
  end

  defp added_removed({from, to}) do
    {listed(from -- to, "nothing removed", "removed "),
     listed(to -- from, "nothing added", "added ")}
  end

  defp listed([], none, _verb), do: none
  defp listed(values, _none, verb), do: verb <> Enum.join(values, ", ")

  defp lines?(value) when is_binary(value), do: String.contains?(value, "\n")
  defp lines?(value), do: is_list(value)

  defp lines(field, values) when is_list(values),
    do: values |> Enum.reject(&(&1 == "")) |> Enum.map(&choice(field, &1))

  defp lines(_field, value), do: value |> to_string() |> String.split(~r/\R/, trim: true)

  # A stored or typed value as the results and Review show it.
  defp describe(_field, true), do: "On"
  defp describe(_field, false), do: "Off"
  defp describe(field, nil), do: describe(field, "")
  defp describe(field, []), do: describe(field, "")

  defp describe("rate_limit_" <> _, ""), do: "No limit"
  defp describe(_field, ""), do: "none"
  defp describe(_field, "true"), do: "On"
  defp describe(_field, "false"), do: "Off"

  defp describe(field, values) when is_list(values) do
    case values do
      [_, _, _, _, _, _, _ | _] ->
        "#{values |> Enum.take(6) |> Enum.map_join(", ", &choice(field, &1))} and #{length(values) - 6} more"

      values ->
        Enum.map_join(values, ", ", &choice(field, &1))
    end
  end

  defp describe(field, value) when is_atom(value), do: choice(field, Atom.to_string(value))

  defp describe(field, value) when is_binary(value) do
    case Integer.parse(value) do
      {number, ""} -> number_label(field, number)
      _ -> describe_text(field, value)
    end
  end

  defp describe_text(field, value) do
    case String.split(value, ~r/\R/, trim: true) do
      [_, _ | _] = lines -> describe(field, lines)
      _ -> choice(field, value)
    end
  end

  defp number_label(field, number) do
    if String.ends_with?(field, "_bytes") and number > 0,
      do: SettingsTab.size_label(number),
      else: format_integer(number)
  end

  defp choice("allowed_protocol_bridges", value) do
    value |> String.split("_") |> Enum.map_join(" → ", &Map.get(@protocols, &1, &1))
  end

  defp choice("allowed_" <> _, value), do: Map.get(@protocols, value, value)

  defp choice(field, value), do: get_in(@choices, [field, value]) || value

  defp on_off(true), do: "On"
  defp on_off(false), do: "Off"
end
