defmodule Alternera.Pipelines.Preparations.MaskExecutionUrls do
  @moduledoc """
  Masks a `Alternera.Pipelines.PipelineExecution`'s URLs for a reader who
  may not see the tenant's recorded values unmasked
  (`Alternera.MaskingAccess`), with the tenant's query-parameter list,
  the way the exchange the execution belongs to is masked.

  Only a user's read is masked. The system actor and actor-less internal
  reads see the stored values, as they do on every other recorded resource.
  """

  use Ash.Resource.Preparation

  alias Alternera.Accounts.User
  alias Alternera.DataMasker
  alias Alternera.MaskingAccess

  @impl true
  def prepare(query, _opts, %{actor: %User{} = actor} = context) do
    tenant_id = context.tenant || query.tenant

    Ash.Query.after_action(query, fn
      # Nothing to mask: the reader's standing is not read for it.
      _query, [] ->
        {:ok, []}

      _query, records ->
        case MaskingAccess.scope(actor, tenant_id) do
          :unmasked -> {:ok, records}
          scope -> {:ok, Enum.map(records, &mask(&1, scope))}
        end
    end)
  end

  def prepare(query, _opts, _context), do: query

  defp mask(execution, scope) do
    %{
      execution
      | original_url: DataMasker.mask_url_query(execution.original_url, scope),
        transformed_url: DataMasker.mask_url_query(execution.transformed_url, scope)
    }
  end
end
