defmodule AlterneraProxy.SystemActor do
  @moduledoc """
  Actor for internal system operations that bypasses authorization.

  Use this actor for:
  - Background jobs and workers (Oban, GenServers)
  - Internal system operations (compilation, cleanup, stats aggregation)
  - Service-to-service calls within the application

  ## Usage

      # In workers/background jobs
      Ash.read(query, actor: AlterneraProxy.SystemActor.new())

      # In internal functions
      Ash.create(Resource, attrs, actor: AlterneraProxy.SystemActor.new())

  ## Policy Configuration

  Resources that need to allow system operations should include this bypass policy:

      policies do
        bypass actor_attribute_equals(:system, true) do
          authorize_if always()
        end
        # ... other policies
      end

  ## Why Use This Instead of authorize?: false

  1. **Explicit intent** - Makes it clear this is a system operation, not a forgotten auth check
  2. **Auditable** - The actor is logged and traceable
  3. **Consistent** - One pattern for all internal operations
  4. **Policy-based** - Resources explicitly opt-in to system access via bypass policies
  """

  defstruct system: true

  @doc """
  Creates a new SystemActor for internal operations.

  ## Examples

      iex> AlterneraProxy.SystemActor.new()
      %AlterneraProxy.SystemActor{system: true}
  """
  def new, do: %__MODULE__{}
end
