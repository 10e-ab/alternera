defmodule AlterneraProxy.Accounts.UsagePlan.Validations.Limits do
  @moduledoc """
  A plan has a rate, a quota or both; a rate's count and window go together,
  as a quota's count and period do, and a burst comes only with a rate.
  """
  use Ash.Resource.Validation

  @impl true
  def validate(changeset, _opts, _context) do
    get = &Ash.Changeset.get_attribute(changeset, &1)
    rate = {get.(:rate_requests), get.(:rate_per_seconds)}
    quota = {get.(:quota_requests), get.(:quota_period)}

    cond do
      rate == {nil, nil} and quota == {nil, nil} ->
        {:error, field: :rate_requests, message: "a plan needs a rate, a quota or both"}

      half?(rate) ->
        {:error,
         field: if(elem(rate, 0), do: :rate_per_seconds, else: :rate_requests),
         message: "a rate needs both a request count and a window"}

      half?(quota) ->
        {:error,
         field: if(elem(quota, 0), do: :quota_period, else: :quota_requests),
         message: "a quota needs both a request count and a period"}

      rate == {nil, nil} and not is_nil(get.(:rate_burst)) ->
        {:error, field: :rate_burst, message: "a burst needs a rate"}

      true ->
        :ok
    end
  end

  defp half?({nil, nil}), do: false
  defp half?({_, nil}), do: true
  defp half?({nil, _}), do: true
  defp half?(_pair), do: false
end
