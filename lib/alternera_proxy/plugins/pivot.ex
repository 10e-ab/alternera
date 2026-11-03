defmodule AlterneraProxy.Plugins.Pivot do
  @moduledoc """
  What the two pivot plugins share (`Plugins.Continue`, `Plugins.Upstream`):
  no settings, the outputs of the response that came back up, and a phase
  function that only fails.

  A pivot is a marker for `Pipelines.Runner.prepare/2`, which takes it
  from the Implementation (`Pipelines.Flow.split/1`): it is never walked as
  a step, and a Call skips it. A walk reaches one only where a write
  refuses it (Before, After, On error, a Choice branch), in a pipeline
  stored some other way; the step then fails `pivot_misplaced`, which the
  pipeline's error handling takes.
  """

  @doc "What reaching the upstream can fail with (`Runner.Error.types/0`, source upstream)."
  @spec raises() :: [String.t()]
  def raises, do: ["connection", "tls", "timeout", "unavailable", "blocked"]

  @doc "The outputs of a pivot step: the response that came back up."
  @spec outputs() :: [AlterneraProxy.Plugin.output()]
  def outputs do
    [
      %{
        name: "status",
        label: "Status",
        description: "The status of the response that came back up",
        kind: :status,
        keyed?: false,
        default?: false
      },
      %{
        name: "headers",
        label: "Headers",
        description: "The headers of the response that came back up, by lower-case name",
        kind: :headers,
        keyed?: true,
        default?: false
      },
      %{
        name: "body",
        label: "Body",
        description: "The body of the response that came back up",
        kind: :body,
        keyed?: false,
        default?: true
      }
    ]
  end

  @doc "A pivot takes no settings."
  @spec init(term(), String.t()) :: {:ok, map()} | {:error, [String.t()]}
  def init(settings, _name) when settings in [nil, %{}], do: {:ok, %{}}
  def init(_settings, name), do: {:error, ["#{name} takes no settings"]}

  @doc "The failure of a pivot a walk reached."
  @spec misplaced(String.t()) :: {:error, String.t(), String.t()}
  def misplaced(name) do
    {:error, "pivot_misplaced",
     "#{name} stands only in Implementation, alone (or alone in a Try)"}
  end
end
