defmodule Alternera.Assistant.Backends do
  @moduledoc """
  The backends the assistant runs on, which the installation enables and
  each user chooses between (spec 059):

  | id              | kind | runs as |
  |-----------------|------|---------|
  | `"claude_code"`   | CLI  | the coding agent CLI on the proxy's machine (`Agent.Claude`, `Turn`) |
  | `"anthropic_api"` | API  | the Anthropic Messages API (`Agent.AnthropicApi`, `Turn.Api`) |
  | `"openai_api"`    | API  | an OpenAI-compatible Chat Completions API (`Agent.OpenaiApi`, `Turn.Api`) |

  A backend is **usable** when the installation has it switched on
  (`SystemSettings.assistant/0`'s `backends`; Claude Code is on unless
  switched off, the API backends are off until switched on) and it can
  run: Claude Code needs the CLI found at boot (`Availability.found?/0`),
  an API backend needs its key (stored or from the environment) and, for
  the OpenAI-compatible one, a model.

  A conversation keeps the backend it started on (`Conversation.backend`):
  an agent session cannot move between backends. Which backends a user may
  start one on in a tenant, and whether each runs on the installation's
  settings or the tenant's own, is `Alternera.Assistant.Access`.

  ## Sources

  The functions that read a backend's settings come in two forms: the
  one-argument form reads the installation's (Admin → Assistant), the form
  that takes a `t:source/0` reads `:installation` or `{:tenant, tenant_id}`,
  a tenant's own API backend (`Alternera.Assistant.TenantConfig`). A
  tenant has no coding agent of its own.
  """

  require Logger

  alias Alternera.Assistant.Agent.AnthropicApi
  alias Alternera.Assistant.Agent.Claude
  alias Alternera.Assistant.Agent.OpenaiApi
  alias Alternera.Assistant.Availability
  alias Alternera.Assistant.ContextWindow
  alias Alternera.Assistant.TenantConfig
  alias Alternera.SsrfProtection
  alias Alternera.SystemSettings

  @typedoc "Whose settings a backend runs on: the installation's or a tenant's own."
  @type source :: :installation | {:tenant, String.t()}

  @ids ~w(claude_code anthropic_api openai_api)

  @labels %{
    "claude_code" => "Coding agent (local CLI)",
    "anthropic_api" => "Anthropic API",
    "openai_api" => "OpenAI-compatible API"
  }

  @doc "Every backend id, in the order the UI lists them."
  @spec ids() :: [String.t()]
  def ids, do: @ids

  @doc "The name the UI shows for a backend."
  @spec label(String.t()) :: String.t()
  def label(id), do: Map.get(@labels, id, id)

  @doc "`:cli` for an agent CLI the proxy runs, `:api` for a model API it calls."
  @spec kind(String.t()) :: :cli | :api
  def kind("claude_code"), do: :cli
  def kind(_api), do: :api

  @doc "The `Agent.Api` module of an API backend."
  @spec adapter(String.t()) :: module()
  def adapter("anthropic_api"), do: AnthropicApi
  def adapter("openai_api"), do: OpenaiApi

  @doc "The installation's config of `id` (string keys), with nothing set as `%{}`."
  @spec config(String.t()) :: map()
  def config(id), do: Map.get(SystemSettings.assistant().backends, id) || %{}

  @doc "The config of `id` from `source` (string keys), with nothing set as `%{}`."
  @spec config(String.t(), source()) :: map()
  def config(id, :installation), do: config(id)
  def config(id, {:tenant, tenant_id}), do: TenantConfig.backend(tenant_id, id)

  @doc """
  Whether the installation shares `id` with its tenants
  (`backends[id]["shared"]`): users who are not super admins may run on it
  only then. Off unless switched on.
  """
  @spec shared?(String.t()) :: boolean()
  def shared?(id), do: config(id)["shared"] == true

  @doc """
  The models a user may pick for a conversation on `id` (the sidebar's
  model picker), as the installation lists them (`backends[id]["models"]`):
  a CLI agent's model names or aliases, or an API's model ids. Empty: no
  picker, the backend's default only.
  """
  @spec models(String.t()) :: [String.t()]
  def models(id), do: models(id, :installation)

  @doc "The models of `id` as `source` lists them; see `models/1`."
  @spec models(String.t(), source()) :: [String.t()]
  def models(id, source) do
    case config(id, source)["models"] do
      list when is_list(list) -> Enum.filter(list, &(is_binary(&1) and String.trim(&1) != ""))
      _ -> []
    end
  end

  # Which models read images and PDFs when the settings say nothing: every
  # Claude model does, an OpenAI-compatible server's are unknown.
  @attachment_defaults %{
    "claude_code" => ["*"],
    "anthropic_api" => ["*"],
    "openai_api" => []
  }

  @doc """
  The model patterns of `id` from `source` that read attachments of `kind`
  (`:image` or `:pdf`): `backends[id]["image_models"]` or `"pdf_models"`,
  model ids or patterns where `*` stands for any run of characters. With
  nothing stored, `["*"]` for the coding agent and the Anthropic API and
  `[]` for an OpenAI-compatible one.
  """
  @spec attachment_models(String.t(), :image | :pdf, source()) :: [String.t()]
  def attachment_models(id, kind, source \\ :installation) when kind in [:image, :pdf] do
    case config(id, source)["#{kind}_models"] do
      list when is_list(list) -> Enum.filter(list, &(is_binary(&1) and String.trim(&1) != ""))
      _ -> Map.get(@attachment_defaults, id, [])
    end
  end

  @doc "`attachment_models/3` as a settings field shows it: a comma list."
  @spec attachment_models_text(String.t(), :image | :pdf, source()) :: String.t()
  def attachment_models_text(id, kind, source \\ :installation),
    do: Enum.join(attachment_models(id, kind, source), ", ")

  @doc """
  The `"image_models"` and `"pdf_models"` entries of backend `id`'s config
  from a settings form's `<id>_image_models` and `<id>_pdf_models` fields
  (comma lists; duplicates and blanks dropped, empty meaning none). A field
  the form did not send is left out, so the stored list, or the default,
  stays in force.
  """
  @spec attachment_params(map(), String.t()) :: map()
  def attachment_params(params, id) do
    for kind <- ["image", "pdf"],
        {:ok, value} <- [Map.fetch(params, "#{id}_#{kind}_models")],
        into: %{} do
      {"#{kind}_models", pattern_list(value)}
    end
  end

  @doc """
  Whether a conversation on backend `id` from `source` gets a suggested
  next message after each answer (`Completion.next_message/3`): on unless
  its config says `"suggest_next" => false`. Every backend has the switch;
  the coding agent answers it with a one-shot run of its own
  (`Agent.Claude.suggest/5`).
  """
  @spec suggest_next?(String.t(), source()) :: boolean()
  def suggest_next?(id, source \\ :installation), do: config(id, source)["suggest_next"] != false

  @doc """
  The `"suggest_next"` entry of backend `id`'s config from a settings
  form's `<id>_suggest_next` field (`"true"` or `"false"`); a field the
  form did not send is left out, so the stored value stays.
  """
  @spec suggest_next_params(map(), String.t()) :: map()
  def suggest_next_params(params, id) do
    case Map.fetch(params, "#{id}_suggest_next") do
      {:ok, value} when value in ["true", "false"] -> %{"suggest_next" => value == "true"}
      _ -> %{}
    end
  end

  defp pattern_list(value) when is_binary(value) do
    value
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp pattern_list(_value), do: []

  @doc """
  The kinds of attachment (`Assistant.Attachments`) a turn on `id` from
  `source` with `model` (the conversation's pick, nil for the backend's
  default) may carry: `:text` always, `:image` and `:pdf` when the model a
  turn runs with matches one of `attachment_models/3`. The coding agent's
  default model has no name here, so only `*` matches it.
  """
  @spec attachment_kinds(String.t() | nil, String.t() | nil, source()) :: [atom()]
  def attachment_kinds(id, model, source \\ :installation)
  def attachment_kinds(nil, _model, _source), do: [:text]

  def attachment_kinds(id, model, source) do
    name = running_model(id, effective_model(id, model, source), source)

    [:image, :pdf]
    |> Enum.filter(fn kind ->
      Enum.any?(attachment_models(id, kind, source), &model_matches?(&1, name))
    end)
    |> Kernel.++([:text])
  end

  defp running_model("claude_code", model, _source), do: model || ""

  defp running_model(id, nil, source),
    do: present(config(id, source)["model"]) || default_model(id) || ""

  defp running_model(_id, model, _source), do: model

  @doc "Whether `model` matches `pattern`, where `*` is any run of characters; case is ignored."
  @spec model_matches?(String.t(), String.t()) :: boolean()
  def model_matches?(pattern, model) do
    regex =
      pattern
      |> String.trim()
      |> String.split("*")
      |> Enum.map_join(".*", &Regex.escape/1)

    Regex.match?(~r/\A#{regex}\z/i, model)
  end

  @doc """
  The model a turn of a conversation on `id` runs with: the conversation's
  pick while the installation still lists it, else nil (the backend's
  default).
  """
  @spec effective_model(String.t(), String.t() | nil) :: String.t() | nil
  def effective_model(id, model), do: effective_model(id, model, :installation)

  @doc "The model a turn on `id` from `source` runs with; see `effective_model/2`."
  @spec effective_model(String.t(), String.t() | nil, source()) :: String.t() | nil
  def effective_model(id, model, source) do
    if is_binary(model) and model in models(id, source), do: model, else: nil
  end

  # The reasoning levels an API backend takes, in the order the pickers
  # show them, with their labels. Anthropic's go in `output_config.effort`;
  # an OpenAI-compatible one's go as `reasoning_effort`, where "none" turns
  # a thinking model's thinking off. The coding agent takes none: the proxy
  # has no way to pass one to that program.
  @efforts %{
    "anthropic_api" => [
      {"low", "Low"},
      {"medium", "Medium"},
      {"high", "High"},
      {"xhigh", "Extra high"},
      {"max", "Max"}
    ],
    "openai_api" => [{"none", "Off"}, {"low", "Low"}, {"medium", "Medium"}, {"high", "High"}]
  }

  @doc """
  The permission modes a conversation on `id` may pick, as `{value, label}`
  in order, the first being the default. Empty for an API backend, which
  the proxy runs itself: its tool loop has no modes.
  """
  @spec permission_modes(String.t()) :: [{String.t(), String.t()}]
  def permission_modes("claude_code"), do: Claude.modes()
  def permission_modes(_id), do: []

  @doc """
  The permission mode a turn of a conversation on `id` runs in: the
  conversation's pick when the backend offers it, else nil (the default).
  """
  @spec effective_permission_mode(String.t(), String.t() | nil) :: String.t() | nil
  def effective_permission_mode(id, mode) do
    if is_binary(mode) and List.keymember?(permission_modes(id), mode, 0), do: mode, else: nil
  end

  # The tool lists an API backend may offer its model
  # (`Assistant.Turn.ToolProfile`): every tool, or the compact list, about a
  # fifth of the size, for a local model that reads its whole prompt on a
  # cold cache. No value picks by the backend's address (`tool_profile/2`).
  # Empty for the coding agent, which lists its own tools.
  @tool_profiles [
    {"", "Default (Compact on a local server)"},
    {"compact", "Compact"},
    {"all", "All tools"}
  ]

  @doc """
  The tool lists an API backend may offer, as `{value, label}`; `""` is
  the default: the compact list when the backend's address is a local
  server, every tool otherwise. Empty for the coding agent.
  """
  @spec tool_profiles(String.t()) :: [{String.t(), String.t()}]
  def tool_profiles("anthropic_api"),
    do: @tool_profiles ++ [{"deferred", "Deferred (the API's tool search)"}]

  def tool_profiles("openai_api"), do: @tool_profiles
  def tool_profiles(_id), do: []

  @doc """
  Whether `id` takes a context window setting: the OpenAI-compatible
  backend, whose model's window the proxy cannot know (a local server sets
  its own). The Anthropic models' windows are known by id
  (`Assistant.ContextWindow.size/1`).
  """
  @spec context_window?(String.t()) :: boolean()
  def context_window?(id), do: id == "openai_api"

  @doc """
  Whether `id` takes the prompt caching switch: the Anthropic backend,
  whose requests mark their prefix for the provider's cache
  (`Agent.AnthropicApi`). On unless switched off (`"prompt_caching" =>
  false`), for a gateway in front of the API that refuses the field.
  """
  @spec prompt_caching?(String.t()) :: boolean()
  def prompt_caching?(id), do: id == "anthropic_api"

  @context_window_range 2_048..10_000_000

  @doc """
  Reads a context window as a form has it: `{:ok, nil}` for none, `{:ok,
  tokens}` for a whole number from #{Enum.min(@context_window_range)} to
  #{Enum.max(@context_window_range)}, `:error` otherwise.
  """
  @spec parse_context_window(term()) :: {:ok, pos_integer() | nil} | :error
  def parse_context_window(value) when is_integer(value) and value in @context_window_range,
    do: {:ok, value}

  def parse_context_window(value) when is_binary(value) do
    case value |> String.trim() |> String.replace(["_", ",", " "], "") do
      "" ->
        {:ok, nil}

      digits ->
        case Integer.parse(digits) do
          {tokens, ""} -> parse_context_window(tokens)
          _ -> :error
        end
    end
  end

  def parse_context_window(nil), do: {:ok, nil}
  def parse_context_window(_value), do: :error

  @doc """
  The reasoning levels a conversation on `id` may pick, as `{value, label}`
  in order: what the Admin Assistant page offers as the installation's default and
  the sidebar as the conversation's. Empty for the coding agent.
  """
  @spec efforts(String.t()) :: [{String.t(), String.t()}]
  def efforts(id), do: Map.get(@efforts, id, [])

  @doc """
  The reasoning level a turn of a conversation on `id` runs with: the
  conversation's pick when the backend takes it, else nil (the
  installation's default, `api_config/1`'s `:effort`).
  """
  @spec effective_effort(String.t(), String.t() | nil) :: String.t() | nil
  def effective_effort(id, effort) do
    if is_binary(effort) and List.keymember?(efforts(id), effort, 0), do: effort, else: nil
  end

  @doc "What the installation's default reasoning level is, for the sidebar's first option."
  @spec default_effort_label(String.t()) :: String.t()
  def default_effort_label(id), do: default_effort_label(id, :installation)

  @doc "What `source`'s default reasoning level of `id` is; see `default_effort_label/1`."
  @spec default_effort_label(String.t(), source()) :: String.t()
  def default_effort_label(id, source) do
    effort = present(config(id, source)["effort"])

    case List.keyfind(efforts(id), effort, 0) do
      {_value, label} -> label
      nil -> "the model's own"
    end
  end

  @doc """
  The backends with a key typed in on a settings page and not saved yet
  (`typed`: backend id to what its key input holds): a non-blank key is an
  unsaved change of its own, on Admin and on a tenant's page.
  """
  @spec typed_keys(%{optional(String.t()) => String.t() | nil}) :: [String.t()]
  def typed_keys(typed) do
    for {id, key} <- typed, is_binary(key) and String.trim(key) != "", do: id
  end

  @doc """
  The models the provider of `id` offers, for the Admin Assistant page's **Fetch
  models**, read with the saved settings: an API backend asks its own API;
  the coding agent, which has no list of its own but takes any full model
  id, asks the Anthropic API when an Anthropic key is set, and otherwise
  offers its short names and the current model ids the proxy knows.
  """
  @spec fetch_models(String.t()) :: {:ok, [String.t()]} | {:error, term()}
  def fetch_models(id), do: fetch_models(id, :installation, %{})

  @doc "The models `source`'s backend `id` offers, read with its saved settings and key."
  @spec fetch_models(String.t(), source()) :: {:ok, [String.t()]} | {:error, term()}
  def fetch_models(id, source), do: fetch_models(id, source, %{})

  @doc """
  The models `source`'s backend `id` offers, read with the saved settings
  overlaid by what a settings page holds unsaved, so that **Fetch models**
  works before **Save**. `unsaved` maps an API backend id to its form's
  values: `:api_key`, a key typed in (nil or blank keeps the stored one),
  `:clear_api_key`, true when the form removes the stored key, and
  `:base_url` (nil keeps the saved address, blank is the default). A
  tenant's stored OpenAI-compatible key is not sent to an unsaved address
  on another server: `{:error, {:openai_api_key, :reenter}}` unless a key
  is typed or the stored one removed. A key
  from the environment wins over a typed one, as it does over a stored
  one. The coding agent reads the Anthropic API backend's entry.
  """
  @spec fetch_models(String.t(), source(), %{optional(String.t()) => map()}) ::
          {:ok, [String.t()]} | {:error, term()}
  def fetch_models("claude_code", :installation, unsaved) do
    case api_key("anthropic_api", :installation, unsaved["anthropic_api"]) do
      # No API to ask: the CLI's short names and the model ids the proxy
      # knows (`ContextWindow.known_models/0`).
      nil ->
        {:ok, ~w(opus sonnet haiku) ++ ContextWindow.known_models()}

      key ->
        config = overlaid_config("anthropic_api", :installation, unsaved["anthropic_api"])
        AnthropicApi.list_models(installation_api_config("anthropic_api", config, key))
    end
  end

  def fetch_models(id, :installation, unsaved) when id in ["anthropic_api", "openai_api"] do
    config = overlaid_config(id, :installation, unsaved[id])
    key = api_key(id, :installation, unsaved[id])
    adapter(id).list_models(installation_api_config(id, config, key))
  end

  def fetch_models(id, {:tenant, _tenant_id} = source, unsaved)
      when id in ["anthropic_api", "openai_api"] do
    config = overlaid_config(id, source, unsaved[id])

    with :ok <- stored_key_stays(id, source, config, unsaved[id]),
         key = api_key(id, source, unsaved[id]),
         {:ok, config} <- tenant_api_config(id, source, config, key),
         do: adapter(id).list_models(config)
  end

  # A tenant's stored OpenAI-compatible key is write-only and goes only to
  # the server it was saved for: an unsaved base URL on another scheme,
  # host or port is asked with a key typed in the form, or with none when
  # the form removes the stored one, never with the stored key. The rule
  # `TenantConfig.put/3` holds a save to (`{:openai_api_key, :reenter}`).
  defp stored_key_stays("openai_api", {:tenant, tenant_id} = source, config, form) do
    moved? =
      TenantConfig.endpoint_moved?(config("openai_api", source)["base_url"], config["base_url"])

    if moved? and typed_key(form) == nil and not clearing?(form) and
         TenantConfig.api_key(tenant_id, "openai_api") != nil do
      Logger.warning(
        "[Assistant] tenant #{tenant_id}'s stored openai_api key not sent to the unsaved " <>
          "address #{config["base_url"]}: the key must be entered again"
      )

      {:error, {:openai_api_key, :reenter}}
    else
      :ok
    end
  end

  defp stored_key_stays(_id, _source, _config, _form), do: :ok

  # The saved config of `id` with the form's unsaved base URL over it.
  defp overlaid_config(id, source, %{base_url: url}) when is_binary(url),
    do: Map.put(config(id, source), "base_url", String.trim(url))

  defp overlaid_config(id, source, _form), do: config(id, source)

  # The key `id` runs with, the form's over the stored one: the
  # environment's first (installation only), then a typed one, then none
  # when the form clears the stored key, then the stored key.
  defp api_key(id, :installation, form) do
    cond do
      SystemSettings.assistant_api_key_from_env?(id) -> SystemSettings.assistant_api_key(id)
      typed = typed_key(form) -> typed
      clearing?(form) -> nil
      true -> SystemSettings.assistant_api_key(id)
    end
  end

  defp api_key(id, {:tenant, tenant_id}, form) do
    cond do
      typed = typed_key(form) -> typed
      clearing?(form) -> nil
      true -> TenantConfig.api_key(tenant_id, id)
    end
  end

  defp typed_key(%{api_key: key}) when is_binary(key), do: present(String.trim(key))
  defp typed_key(_form), do: nil

  defp clearing?(form), do: is_map(form) and Map.get(form, :clear_api_key) == true

  @doc "What the backend's default model is, for the picker's first option."
  @spec default_model_label(String.t()) :: String.t()
  def default_model_label(id), do: default_model_label(id, :installation)

  @doc "What `source`'s default model of `id` is; see `default_model_label/1`."
  @spec default_model_label(String.t(), source()) :: String.t()
  def default_model_label("claude_code", _source), do: "the agent's own"

  def default_model_label(id, source),
    do: present(config(id, source)["model"]) || default_model(id) || "none set"

  @doc """
  Whether the installation has `id` switched on. Claude Code is on unless
  switched off, except in a container (`Availability.in_container?/0`)
  that has no agent: the agent would run inside the container rather than
  on its host, so there it is off until switched on. An image that ships
  the agent gets it on, as anywhere else.
  """
  @spec enabled?(String.t()) :: boolean()
  def enabled?("claude_code"),
    do: Map.get(config("claude_code"), "enabled", claude_code_default?()) == true

  def enabled?(id) when id in @ids, do: Map.get(config(id), "enabled", false) == true
  def enabled?(_id), do: false

  @doc """
  Why `id` cannot run now, or nil when it can: `:disabled`, `:not_found`
  (no CLI), `:no_key`, `:no_model`.
  """
  @spec problem(String.t()) :: :disabled | :not_found | :no_key | :no_model | nil
  def problem(id) do
    cond do
      not enabled?(id) -> :disabled
      id == "claude_code" and not Availability.found?() -> :not_found
      id == "claude_code" -> nil
      not key_set?(id) -> :no_key
      id == "openai_api" and blank?(config(id)["model"]) -> :no_model
      true -> nil
    end
  end

  @doc "Whether `id` is switched on and can run now."
  @spec usable?(String.t()) :: boolean()
  def usable?(id), do: problem(id) == nil

  @doc "The usable backends, in the UI's order."
  @spec usable() :: [String.t()]
  def usable, do: Enum.filter(@ids, &usable?/1)

  @doc """
  The `Agent.Api` config of an API backend: its key, model and address,
  the installation's defaults filled in.
  """
  @spec api_config(String.t()) :: map()
  def api_config(id),
    do: installation_api_config(id, config(id), SystemSettings.assistant_api_key(id))

  defp installation_api_config(id, config, api_key) do
    base_url = present(config["base_url"]) || adapter(id).default_base_url()

    %{
      api_key: api_key,
      model: present(config["model"]) || default_model(id),
      base_url: base_url,
      effort: present(config["effort"]),
      tools: tool_profile(config["tools"], [base_url_host(base_url)]),
      context_window: context_window(id, config),
      prompt_caching: config["prompt_caching"] != false
    }
  end

  @doc """
  The `Agent.Api` config of API backend `id` from `source`. The
  installation's is `api_config/1`'s. A tenant's has the tenant's key,
  model and reasoning level; the Anthropic API always goes to its own
  address, and an OpenAI-compatible one goes to the tenant's base URL,
  checked as a reverse site's upstream is
  (`SsrfProtection.resolve_reverse_upstream/3`, the installation's SSRF
  allowlist applying) and dialed at the address that was checked:
  `:base_url` names that address and `:req_options` carries the name
  (`:server_name`, `Agent.PinnedCall`) for the `Host` header, SNI and certificate verification.

  `{:error, {:base_url, reason}}` (logged) when the address is refused or
  does not resolve.
  """
  @spec api_config(String.t(), source()) :: {:ok, map()} | {:error, term()}
  def api_config(id, :installation), do: {:ok, api_config(id)}

  def api_config(id, {:tenant, tenant_id} = source),
    do: tenant_api_config(id, source, config(id, source), TenantConfig.api_key(tenant_id, id))

  defp tenant_api_config(id, {:tenant, tenant_id}, config, api_key) do
    base_url =
      (id == "openai_api" && present(config["base_url"])) || adapter(id).default_base_url()

    case pin(base_url) do
      {:ok, pinned_url, req_options} ->
        {:ok,
         %{
           api_key: api_key,
           model: present(config["model"]) || default_model(id),
           base_url: pinned_url,
           effort: present(config["effort"]),
           tools:
             tool_profile(config["tools"], [base_url_host(base_url), base_url_host(pinned_url)]),
           context_window: context_window(id, config),
           prompt_caching: config["prompt_caching"] != false,
           req_options: req_options
         }}

      {:error, reason} ->
        Logger.warning(
          "[Assistant] tenant #{tenant_id}'s #{id} address #{base_url} refused: #{inspect(reason)}"
        )

        {:error, {:base_url, reason}}
    end
  end

  # The URL with its host replaced by the address the check passed, and the
  # name kept for the call (`Agent.PinnedCall`). An address in the URL is checked as
  # it stands. The check answers IPv4 addresses only, so a name with none
  # is `:no_address` (`TenantConfig.check_base_url/1` refuses an IPv6
  # address when it is saved).
  defp pin(url) do
    with {:ok, %URI{host: name} = uri} when is_binary(name) and name != "" <- URI.new(url),
         {:ok, [address | _]} <-
           SsrfProtection.resolve_reverse_upstream(name, uri.port,
             allowlist: SsrfProtection.allowlist()
           ) do
      ip = address |> :inet.ntoa() |> to_string()
      {:ok, URI.to_string(%{uri | host: ip}), [server_name: name]}
    else
      {:ok, []} -> {:error, :no_address}
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid}
    end
  end

  @doc "The model an API backend uses when none is set (none for the chat completions one)."
  @spec default_model(String.t()) :: String.t() | nil
  def default_model("anthropic_api"), do: AnthropicApi.default_model()
  def default_model(_id), do: nil

  defp key_set?("anthropic_api"), do: SystemSettings.assistant().anthropic_api_key_set?

  # A local OpenAI-compatible server (Ollama) needs no key; one at another
  # host does. A base URL on the loopback counts as keyless, and so does
  # `host.docker.internal` in a container, which is how a container reaches
  # a server on its host.
  defp key_set?("openai_api") do
    SystemSettings.assistant().openai_api_key_set? or loopback?(config("openai_api")["base_url"])
  end

  defp loopback?(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: host} when host in ["127.0.0.1", "localhost", "::1", "[::1]"] -> true
      %URI{host: "host.docker.internal"} -> Availability.in_container?()
      _ -> false
    end
  end

  defp loopback?(_url), do: false

  defp claude_code_default?, do: Availability.found?() or not Availability.in_container?()

  defp blank?(value), do: present(value) == nil

  defp present(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp present(_value), do: nil

  # The context window set for `id`, in tokens; nil when none is (or the
  # backend takes none), and the turn keeps its defaults.
  defp context_window(id, config) do
    with true <- context_window?(id),
         {:ok, tokens} <- parse_context_window(config["context_window"]) do
      tokens
    else
      _ -> nil
    end
  end

  # The tool list a turn offers: the one picked, or with none picked the
  # compact list when any of `hosts` (the address as written and, for a
  # tenant, the address it resolved to) is a local server, where a model
  # reads its whole prompt on a cold cache, and every tool otherwise.
  defp tool_profile("compact", _hosts), do: "compact"
  defp tool_profile("deferred", _hosts), do: "deferred"
  defp tool_profile("all", _hosts), do: nil

  defp tool_profile(_value, hosts),
    do: if(Enum.any?(hosts, &local_host?/1), do: "compact", else: nil)

  defp base_url_host(url) when is_binary(url) do
    case URI.new(url) do
      {:ok, %URI{host: host}} when is_binary(host) -> host
      _ -> nil
    end
  end

  defp base_url_host(_url), do: nil

  # A server on this machine, its container host or the private network:
  # a loopback, private, shared (carrier-grade, as a mesh VPN hands out) or
  # link-local address, or a name only a local network resolves.
  defp local_host?(host) when is_binary(host) do
    name = host |> String.trim_leading("[") |> String.trim_trailing("]") |> String.downcase()

    name in ["localhost", "host.docker.internal"] or
      String.ends_with?(name, [".localhost", ".local", ".internal", ".lan"]) or
      local_address?(:inet.parse_address(String.to_charlist(name)))
  end

  defp local_host?(_host), do: false

  defp local_address?({:ok, {127, _, _, _}}), do: true
  defp local_address?({:ok, {10, _, _, _}}), do: true
  defp local_address?({:ok, {172, b, _, _}}) when b in 16..31, do: true
  defp local_address?({:ok, {192, 168, _, _}}), do: true
  defp local_address?({:ok, {169, 254, _, _}}), do: true
  defp local_address?({:ok, {100, b, _, _}}) when b in 64..127, do: true
  defp local_address?({:ok, {0, 0, 0, 0, 0, 0, 0, 1}}), do: true
  defp local_address?({:ok, {a, _, _, _, _, _, _, _}}) when a in 0xFC00..0xFDFF, do: true
  defp local_address?({:ok, {a, _, _, _, _, _, _, _}}) when a in 0xFE80..0xFEBF, do: true
  defp local_address?(_address), do: false
end
