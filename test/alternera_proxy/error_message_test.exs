defmodule AlterneraProxy.ErrorMessageTest do
  @moduledoc """
  `human/1` renders for a flash message and `detailed/1` for an API/MCP
  client, and the point of one module is that both suppress the same things:
  an `Ash.Error.Forbidden` carries a policy breakdown (a whole
  `Policy Breakdown` report wherever `show_policy_breakdowns?` is on — dev and
  test) and an `Ash.Error.Unknown` carries bread crumbs, a raw
  `Postgrex.Error` dump and a stacktrace. Neither may reach a toast OR an MCP
  client; only `Ash.Error.Invalid`, whose messages are written for the
  operator, is rendered from its inner errors.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Accounts.Errors.TenantHasDependents
  alias AlterneraProxy.ErrorMessage
  alias Ash.Error.Changes.InvalidAttribute
  alias Ash.Error.Forbidden.Policy
  alias Ash.Error.Unknown.UnknownError

  defp blocked do
    Ash.Error.to_error_class(
      TenantHasDependents.exception(blockers: [%{kind: :environments, count: 3}]),
      bread_crumbs: ["Error returned from: Tenant.destroy"]
    )
  end

  defp forbidden do
    Ash.Error.to_error_class(
      Policy.exception(
        facts: %{},
        policies: [],
        resource: AlterneraProxy.Accounts.Tenant,
        action: :destroy
      )
    )
  end

  defp unknown do
    Ash.Error.to_error_class(
      UnknownError.exception(error: "** (Postgrex.Error) FATAL 57P01 (admin_shutdown)"),
      bread_crumbs: ["Error returned from: Tenant.destroy"]
    )
  end

  describe "human/1" do
    test "renders Invalid from its inner messages, without bread crumbs" do
      message = ErrorMessage.human(blocked())

      assert message =~ "3 environments"
      refute message =~ "Bread Crumbs"
    end

    test "prefixes a field-scoped error with its field" do
      message =
        ErrorMessage.human(
          Ash.Error.to_error_class(
            InvalidAttribute.exception(field: :name, message: "is required")
          )
        )

      assert String.starts_with?(message, "name: ")
      assert message =~ "is required"
    end

    # `Ash.Changeset.add_error/2` given a field and a message builds the
    # error with `value: nil`, which Ash then prints as "Value: nil": not the
    # value that was refused.
    test "leaves out a nil value, and keeps a real one" do
      without =
        ErrorMessage.human(
          InvalidAttribute.exception(field: :after, message: "needs a new field", value: nil)
        )

      with_value =
        ErrorMessage.human(
          InvalidAttribute.exception(field: :priority, message: "too high", value: 7)
        )

      assert without =~ "needs a new field"
      refute without =~ "Value:"
      assert with_value =~ "Value: 7"
    end

    test "renders Forbidden as a plain denial, never the policy breakdown" do
      message = ErrorMessage.human(forbidden())

      assert message == "You don't have permission to perform this action"
      refute message =~ "Policy Breakdown"
    end

    test "renders Unknown generically, never a stacktrace, dump or bread crumbs" do
      message = ErrorMessage.human(unknown())

      assert message =~ "unexpected error"
      refute message =~ "Bread Crumbs"
      refute message =~ "Postgrex"
    end

    test "passes strings through and strips bread crumbs from a bare exception" do
      assert ErrorMessage.human("plain message") == "plain message"

      message =
        ErrorMessage.human(
          TenantHasDependents.exception(
            blockers: [%{kind: :tests, count: 1}],
            bread_crumbs: ["Error returned from: Tenant.destroy"]
          )
        )

      assert message =~ "1 test"
      refute message =~ "Bread Crumbs"
    end
  end

  describe "detailed/1" do
    test "keeps each error's code so a client can branch on it" do
      message = ErrorMessage.detailed(blocked())

      assert message =~ "tenant_has_dependents: "
      assert message =~ "3 environments"
      refute message =~ "Bread Crumbs"
    end

    test "suppresses the Forbidden policy breakdown exactly like the UI does" do
      message = ErrorMessage.detailed(forbidden())

      assert message == "You don't have permission to perform this action"
      refute message =~ "Policy Breakdown"
      refute message =~ "facts"
    end

    test "suppresses the Unknown dump exactly like the UI does" do
      message = ErrorMessage.detailed(unknown())

      assert message =~ "unexpected error"
      refute message =~ "Postgrex"
      refute message =~ "Bread Crumbs"
    end
  end

  describe "field_message/1" do
    test "substitutes the error's vars into its placeholders" do
      error = %{field: :password, message: "must have length of at least %{min}", vars: [min: 12]}

      assert ErrorMessage.field_message(error) == "must have length of at least 12"
    end

    test "takes vars as a map, and leaves a placeholder with no var alone" do
      error = %{message: "%{one} and %{two}", vars: %{one: :atom_var}}

      assert ErrorMessage.field_message(error) == "atom_var and %{two}"
    end

    test "keeps the substitutions around a var that cannot be printed" do
      error = %{message: "%{min} then %{blob}", vars: [min: 12, blob: %{a: 1}]}

      assert ErrorMessage.field_message(error) == "12 then %{blob}"
    end

    test "renders anything without a message as is invalid" do
      assert ErrorMessage.field_message(%{field: :password}) == "is invalid"
      assert ErrorMessage.field_message(:nonsense) == "is invalid"
    end
  end
end
