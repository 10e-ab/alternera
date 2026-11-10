defmodule AlterneraProxy.Proxy.RecordedCallerTest do
  @moduledoc """
  The caller columns an exchange is recorded with (`Proxy.RecordedCaller`):
  the key usage plans count by, the name at request time and the plan, read
  from `auth_info` as each sign-in stamps it; and the plan names a Search
  row is shown with.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Accounts.UsagePlan
  alias AlterneraProxy.Proxy.RecordedCaller

  @user_id "0192f3a0-0000-7000-8000-000000000001"
  @issuer_id "0192f3a0-0000-7000-8000-0000000000aa"
  @plan_id "0192f3a0-0000-7000-8000-0000000000bb"

  describe "fields/1" do
    test "a proxy user: its key and display name, whichever credential" do
      for method <- [:api_key, :jwt, :tenant_token, :client_certificate, "basic", "ip"] do
        assert RecordedCaller.fields(%{
                 method: method,
                 proxy_user_id: @user_id,
                 display_name: "Partner A",
                 usage_plan_id: @plan_id
               }) == %{
                 caller_key: "user:" <> @user_id,
                 caller_name: "Partner A",
                 usage_plan_id: @plan_id
               }
      end
    end

    test "a token caller mapped to no proxy user: its issuer and subject" do
      auth_info = %{
        method: :jwt,
        proxy_user_id: nil,
        display_name: "client-42",
        trusted_issuer_id: @issuer_id,
        subject: "client-42"
      }

      assert RecordedCaller.fields(auth_info) == %{
               caller_key: "subject:#{@issuer_id}:client-42",
               caller_name: "client-42",
               usage_plan_id: nil
             }

      # The subject names it when the sign-in gave no display name.
      assert %{caller_name: "client-42"} =
               RecordedCaller.fields(Map.delete(auth_info, :display_name))
    end

    test "a long name is capped; the key keeps its own rule" do
      long = String.duplicate("x", 400)

      assert %{caller_name: name} =
               RecordedCaller.fields(%{proxy_user_id: @user_id, display_name: long})

      assert String.length(name) == 255
    end

    test "an anonymous caller has no key or name, but keeps its plan" do
      assert RecordedCaller.fields(%{method: :reverse_site, usage_plan_id: @plan_id}) == %{
               caller_key: nil,
               caller_name: nil,
               usage_plan_id: @plan_id
             }

      assert RecordedCaller.fields(nil) == %{
               caller_key: nil,
               caller_name: nil,
               usage_plan_id: nil
             }
    end

    test "an internal replay is no caller" do
      assert %{caller_key: nil, caller_name: nil} =
               RecordedCaller.fields(%{method: "internal", proxy_user_id: @user_id})
    end
  end

  describe "put_plan/2" do
    test "sets the plan on every request, nil included, so none lingers" do
      assert RecordedCaller.put_plan(%{proxy_user_id: @user_id}, @plan_id) ==
               %{proxy_user_id: @user_id, usage_plan_id: @plan_id}

      assert RecordedCaller.put_plan(%{usage_plan_id: @plan_id}, nil) == %{usage_plan_id: nil}
      assert RecordedCaller.put_plan(nil, @plan_id) == %{usage_plan_id: @plan_id}
      assert RecordedCaller.put_plan(nil, nil) == nil
    end
  end

  describe "plan_names/2" do
    test "names the tenant's plans by id; a deleted or unknown one has none" do
      tenant = AlterneraProxy.TestHelpers.create_tenant()
      gold = plan!(tenant, "Gold")
      gone = plan!(tenant, "Gone")
      Ash.destroy!(gone, authorize?: false, tenant: tenant.id)

      assert RecordedCaller.plan_names(tenant.id, [gold.id, gold.id, gone.id, nil]) ==
               %{gold.id => "Gold"}

      assert RecordedCaller.plan_names(tenant.id, [nil]) == %{}
      assert RecordedCaller.plan_names(nil, [gold.id]) == %{}
    end
  end

  describe "put_plan_names/2" do
    test "puts each record's plan name on it, nil for none or a deleted plan" do
      tenant = AlterneraProxy.TestHelpers.create_tenant()
      gold = plan!(tenant, "Gold")
      gone = plan!(tenant, "Gone")
      Ash.destroy!(gone, authorize?: false, tenant: tenant.id)

      assert [
               %{usage_plan_name: "Gold", usage_plan_deleted: false},
               %{usage_plan_name: nil, usage_plan_deleted: true},
               %{usage_plan_name: nil, usage_plan_deleted: false}
             ] =
               RecordedCaller.put_plan_names(
                 [%{usage_plan_id: gold.id}, %{usage_plan_id: gone.id}, %{}],
                 tenant.id
               )

      assert %{usage_plan_name: "Gold"} =
               RecordedCaller.put_plan_name(%{usage_plan_id: gold.id}, tenant.id)
    end

    test "a plan it could not look up is not marked deleted" do
      assert [%{usage_plan_name: nil, usage_plan_deleted: false}] =
               RecordedCaller.put_plan_names([%{usage_plan_id: Ecto.UUID.generate()}], nil)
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
