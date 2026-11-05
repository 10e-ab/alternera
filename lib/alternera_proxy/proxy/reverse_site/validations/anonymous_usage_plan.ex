defmodule AlterneraProxy.Proxy.ReverseSite.Validations.AnonymousUsagePlan do
  @moduledoc """
  Refuses an anonymous usage plan on a site whose `sign_in` is not
  `:optional`: an open site counts no one, and a site that requires sign-in
  has no anonymous callers. Reads the attributes as they will be stored, so
  a site moved off `:optional` must drop its anonymous plan in the same
  write.
  """
  use Ash.Resource.Validation

  alias Ash.Error.Changes.InvalidAttribute

  @impl true
  def validate(changeset, _opts, _context) do
    plan = Ash.Changeset.get_attribute(changeset, :anonymous_usage_plan_id)
    sign_in = Ash.Changeset.get_attribute(changeset, :sign_in)

    if is_nil(plan) or sign_in == :optional do
      :ok
    else
      {:error,
       InvalidAttribute.exception(
         field: :anonymous_usage_plan_id,
         message: "an anonymous plan applies only where sign-in is optional"
       )}
    end
  end
end
