defmodule ReactiveProxy.Assistant.Backends do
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
  an agent session cannot move between backends. `for_user/1` is what a
  new conversation gets: the user's choice when it is usable, else the
  installation's default when that is, else the first usable one.
  """

  alias ReactiveProxy.Assistant.Agent.AnthropicApi
  alias ReactiveProxy.Assistant.Agent.OpenaiApi
  alias ReactiveProxy.Assistant.Availability
  alias ReactiveProxy.Assistant.ContextWindow
  alias ReactiveProxy.SystemSettings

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

  @doc """
  The models a user may pick for a conversation on `id` (the sidebar's
  model picker), as the installation lists them (`backends[id]["models"]`):
  a CLI agent's model names or aliases, or an API's model ids. Empty: no
  picker, the backend's default only.
  """
  @spec models(String.t()) :: [String.t()]
  def models(id) do
    case config(id)["models"] do
      list when is_list(list) -> Enum.filter(list, &(is_binary(&1) and String.trim(&1) != ""))
      _ -> []
    end
  end

  @doc """
  The model a turn of a conversation on `id` runs with: the conversation's
  pick while the installation still lists it, else nil (the backend's
  default).
  """
  @spec effective_model(String.t(), String.t() | nil) :: String.t() | nil
  def effective_model(id, model) do
    if is_binary(model) and model in models(id), do: model, else: nil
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
  The reasoning levels a conversation on `id` may pick, as `{value, label}`
  in order: what the System tab offers as the installation's default and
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
  def default_effort_label(id) do
    effort = present(config(id)["effort"])

    case List.keyfind(efforts(id), effort, 0) do
      {_value, label} -> label
      nil -> "the model's own"
    end
  end

  @doc """
  The models the provider of `id` offers, for the System tab's **Fetch
  models**, read with the saved settings: an API backend asks its own API;
  the coding agent, which has no list of its own but takes any full model
  id, asks the Anthropic API when an Anthropic key is set, and otherwise
  offers its short names and the current model ids the proxy knows.
  """
  @spec fetch_models(String.t()) :: {:ok, [String.t()]} | {:error, term()}
  def fetch_models("claude_code") do
    case SystemSettings.assistant_api_key("anthropic_api") do
      # No API to ask: the CLI's short names and the model ids the proxy
      # knows (`ContextWindow.known_models/0`).
      nil -> {:ok, ~w(opus sonnet haiku) ++ ContextWindow.known_models()}
      _key -> AnthropicApi.list_models(api_config("anthropic_api"))
    end
  end

  def fetch_models(id) when id in ["anthropic_api", "openai_api"],
    do: adapter(id).list_models(api_config(id))

  @doc "What the backend's default model is, for the picker's first option."
  @spec default_model_label(String.t()) :: String.t()
  def default_model_label("claude_code"), do: "the agent's own"
  def default_model_label(id), do: present(config(id)["model"]) || default_model(id) || "none set"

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
  The backend a new conversation of `user` runs on: their choice
  (`assistant_backend`) when usable, else the installation's default when
  usable, else the first usable one; nil when none is.
  """
  @spec for_user(%{assistant_backend: String.t() | nil}) :: String.t() | nil
  def for_user(user) do
    usable = usable()
    default = SystemSettings.assistant().default_backend

    Enum.find([Map.get(user, :assistant_backend), default], &(&1 in usable)) || List.first(usable)
  end

  @doc """
  The `Agent.Api` config of an API backend: its key, model and address,
  the installation's defaults filled in.
  """
  @spec api_config(String.t()) :: map()
  def api_config(id) do
    config = config(id)
    adapter = adapter(id)

    %{
      api_key: SystemSettings.assistant_api_key(id),
      model: present(config["model"]) || default_model(id),
      base_url: present(config["base_url"]) || adapter.default_base_url(),
      effort: present(config["effort"])
    }
  end

  @doc "The model an API backend uses when none is set (none for the OpenAI-compatible one)."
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
end
