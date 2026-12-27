defmodule Alternera.Intakes.AgreedInPlace do
  @moduledoc """
  The builder's word on a request's tests in place of the requester's, for
  a tenant where nobody else can give it: without it, a requester who is
  away stops the build.

  `may?/3` allows it to a builder who is a tenant admin while no other
  enabled tenant admin is there to say it (the requester does not count:
  they are the one who is away). `TestAgreements.may_agree/2` asks it
  last, `:agree_tests` takes the word only with `in_place: true`, which
  the page sends once the builder has confirmed `question/2`, and the
  agreement (`"in_place_of"`) and the history name the requester.

  To take it out: this module, its clause in `TestAgreements.may_agree/2`,
  the `in_place` argument, and what reads `"in_place_of"`.
  """

  require Ash.Query
  require Logger

  alias Alternera.Accounts.UserTenantMembership
  alias Alternera.Intakes.Intake

  @doc "Whether `user_id`, one of `builders`, may agree in the requester's place."
  @spec may?(Intake.t(), String.t(), [String.t()]) :: boolean()
  def may?(%Intake{tenant_id: tenant_id, requester_id: requester_id}, user_id, builders) do
    if user_id in builders do
      UserTenantMembership
      |> Ash.Query.filter(
        tenant_id == ^tenant_id and role == :tenant_admin and disabled == false and
          user.disabled == false
      )
      |> Ash.Query.select([:user_id])
      |> Ash.read(authorize?: false)
      |> case do
        {:ok, admins} ->
          ids = Enum.map(admins, & &1.user_id)
          user_id in ids and ids -- [requester_id | builders] == []

        {:error, error} ->
          Logger.error("Intakes: the admins of #{tenant_id} were not read: #{inspect(error)}")
          false
      end
    else
      false
    end
  end

  @doc "What the builder is asked before it counts."
  @spec question(String.t(), boolean()) :: String.t()
  def question(requester, note?) do
    what = if note?, do: "that the note is enough", else: "that the test is right"

    "Agree in place of #{requester}? You build this request, and no other tenant admin can say " <>
      "#{what}. The request will show that you agreed in place of #{requester}."
  end
end
