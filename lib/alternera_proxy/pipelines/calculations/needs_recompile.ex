defmodule AlterneraProxy.Pipelines.Calculations.NeedsRecompile do
  @moduledoc """
  `needs_recompile?` on both compilation-status resources: an active
  compiled version exists, and the last successful compilation was not made
  under the current matching semantics (`AlterneraProxy.Matching.semantics_version/0`),
  either because it recorded another version or because it predates the
  stamp (`semantics_version` is nil).

  The request path refuses such a module and evaluates interpreted
  (`Pipelines.Evaluator`, `Testing.TestsRuntime`); this calculation is what
  the status surfaces show for it.

  Option `:active` names the attribute that says whether a version is
  active: `:active_version` (pipelines, an integer or nil) or
  `:active_versions` (tests, a map of test type to version, where any
  non-nil value counts).

  Computed in Elixir rather than as an expression so the current version is
  read at load time, not baked into the resource when it compiles.
  """

  use Ash.Resource.Calculation

  alias AlterneraProxy.Matching

  @impl true
  def init(opts) do
    if opts[:active] in [:active_version, :active_versions] do
      {:ok, opts}
    else
      {:error, "option :active must be :active_version or :active_versions"}
    end
  end

  @impl true
  def load(_query, opts, _context), do: [opts[:active], :semantics_version]

  @impl true
  def calculate(records, opts, _context) do
    current = Matching.semantics_version()
    field = opts[:active]

    Enum.map(records, fn record ->
      needs_recompile?(Map.fetch!(record, field), record.semantics_version, current)
    end)
  end

  @doc """
  The same answer from the two attributes of a status record already in
  hand: `active` is `active_version` (pipelines) or `active_versions`
  (tests), `stamp` is `semantics_version`. For surfaces that render a
  status without loading the calculation.
  """
  @spec needs_recompile?(integer() | map() | nil, integer() | nil) :: boolean()
  def needs_recompile?(active, stamp),
    do: needs_recompile?(active, stamp, Matching.semantics_version())

  defp needs_recompile?(active, stamp, current), do: active?(active) and stamp != current

  defp active?(nil), do: false
  defp active?(versions) when is_map(versions), do: Enum.any?(versions, fn {_, v} -> v != nil end)
  defp active?(_version), do: true
end
