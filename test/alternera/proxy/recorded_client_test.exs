defmodule Alternera.Proxy.RecordedClientTest do
  @moduledoc """
  The client columns an exchange is recorded with (`Proxy.RecordedClient`):
  the key usage plans count by, the name at request time and the plan, read
  from `auth_info` as each sign-in stamps it; and the plan names a Search
  row is shown with.
  """
  use Alternera.DataCase, async: true

  alias Alternera.Accounts.UsagePlan
  alias Alternera.Proxy.RecordedClient

  @user_id "0192f3a0-0000-7000-8000-000000000001"
  @issuer_id "0192f3a0-0000-7000-8000-0000000000aa"
  @plan_id "0192f3a0-0000-7000-8000-0000000000bb"

  describe "fields/1" do
    test "a client: its key and display name, whichever credential" do
      for method <- [:api_key, :jwt, :tenant_token, :client_certificate, "basic", "ip"] do
        assert RecordedClient.fields(%{
                 method: method,
                 client_id: @user_id,
                 display_name: "Partner A",
                 usage_plan_id: @plan_id
               }) == %{
                 client_ref: "client:" <> @user_id,
                 client_name: "Partner A",
                 usage_plan_id: @plan_id
               }
      end
    end

    test "a token client mapped to no client: its issuer and subject" do
      auth_info = %{
        method: :jwt,
        client_id: nil,
        display_name: "client-42",
        trusted_issuer_id: @issuer_id,
        subject: "client-42"
      }

      assert RecordedClient.fields(auth_info) == %{
               client_ref: "subject:#{@issuer_id}:client-42",
               client_name: "client-42",
               usage_plan_id: nil
             }

      # The subject names it when the sign-in gave no display name.
      assert %{client_name: "client-42"} =
               RecordedClient.fields(Map.delete(auth_info, :display_name))
    end

    test "a long name is capped; the key keeps its own rule" do
      long = String.duplicate("x", 400)

      assert %{client_name: name} =
               RecordedClient.fields(%{client_id: @user_id, display_name: long})

      assert String.length(name) == 255
    end

    test "an anonymous client has no key or name, but keeps its plan" do
      assert RecordedClient.fields(%{method: :reverse_site, usage_plan_id: @plan_id}) == %{
               client_ref: nil,
               client_name: nil,
               usage_plan_id: @plan_id
             }

      assert RecordedClient.fields(nil) == %{
               client_ref: nil,
               client_name: nil,
               usage_plan_id: nil
             }
    end

    test "an internal replay is no client" do
      assert %{client_ref: nil, client_name: nil} =
               RecordedClient.fields(%{method: "internal", client_id: @user_id})
    end
  end

  describe "put_plan/2" do
    test "sets the plan on every request, nil included, so none lingers" do
      assert RecordedClient.put_plan(%{client_id: @user_id}, @plan_id) ==
               %{client_id: @user_id, usage_plan_id: @plan_id}

      assert RecordedClient.put_plan(%{usage_plan_id: @plan_id}, nil) == %{usage_plan_id: nil}
      assert RecordedClient.put_plan(nil, @plan_id) == %{usage_plan_id: @plan_id}
      assert RecordedClient.put_plan(nil, nil) == nil
    end
  end

  describe "plan_names/2" do
    test "names the tenant's plans by id; a deleted or unknown one has none" do
      tenant = Alternera.TestHelpers.create_tenant()
      gold = plan!(tenant, "Gold")
      gone = plan!(tenant, "Gone")
      Ash.destroy!(gone, authorize?: false, tenant: tenant.id)

      assert RecordedClient.plan_names(tenant.id, [gold.id, gold.id, gone.id, nil]) ==
               %{gold.id => "Gold"}

      assert RecordedClient.plan_names(tenant.id, [nil]) == %{}
      assert RecordedClient.plan_names(nil, [gold.id]) == %{}
    end
  end

  describe "put_plan_names/2" do
    test "puts each record's plan name on it, nil for none or a deleted plan" do
      tenant = Alternera.TestHelpers.create_tenant()
      gold = plan!(tenant, "Gold")
      gone = plan!(tenant, "Gone")
      Ash.destroy!(gone, authorize?: false, tenant: tenant.id)

      assert [
               %{usage_plan_name: "Gold", usage_plan_deleted: false},
               %{usage_plan_name: nil, usage_plan_deleted: true},
               %{usage_plan_name: nil, usage_plan_deleted: false}
             ] =
               RecordedClient.put_plan_names(
                 [%{usage_plan_id: gold.id}, %{usage_plan_id: gone.id}, %{}],
                 tenant.id
               )

      assert %{usage_plan_name: "Gold"} =
               RecordedClient.put_plan_name(%{usage_plan_id: gold.id}, tenant.id)
    end

    test "a plan it could not look up is not marked deleted" do
      assert [%{usage_plan_name: nil, usage_plan_deleted: false}] =
               RecordedClient.put_plan_names([%{usage_plan_id: Ecto.UUID.generate()}], nil)
    end
  end

  defp plan!(tenant, name) do
    UsagePlan
    |> Ash.Changeset.for_create(
      :create,
      %{tenant_id: tenant.id, name: name, rate_requests: 1, rate_per_seconds: 1},
      tenant: tenant.id
    )
    |> Ash.create!(authorize?: false)
  end
end
