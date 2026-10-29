defmodule AlterneraProxy.Pipelines.Private do
  @moduledoc """
  Private pipelines: a pipeline whose `host_pattern` is `[private]` matches
  no request. Traffic never reaches it; it runs only when another
  pipeline's Call step names it (by id or name, `Pipelines.CallTargets`).

  `[private]` is reserved: brackets hold an IPv6 literal in a host, so no
  host the proxy sees is ever spelled that way, and
  `HostPattern.validate_match_host/1` refuses it as a host. The pipeline
  host validation accepts it before that check
  (`Pipelines.Validations.HostPattern`); `Pipelines.Matcher.parse_host_pattern/1`
  reads it as `{:error, :private}`, which the matcher, the compiler and the
  host index already treat as "matches no host"; and `Pipelines.Nesting`
  never lets one wrap or be wrapped.
  """

  @host "[private]"

  @doc "The reserved host pattern of a private pipeline."
  @spec host() :: String.t()
  def host, do: @host

  @doc """
  Whether a pipeline (or its host pattern) is private. Surrounding
  whitespace is ignored, like the host validation ignores it.
  """
  @spec private?(map() | String.t() | nil) :: boolean()
  def private?(%{} = pipeline), do: private?(Map.get(pipeline, :host_pattern))
  def private?(pattern) when is_binary(pattern), do: String.trim(pattern) == @host
  def private?(_pattern), do: false
end
