defmodule Alternera.ErrorMessageTest do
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

  alias Alternera.Accounts.Errors.TenantHasDependents
  alias Alternera.ErrorMessage
  alias Ash.Error.Changes.InvalidArgument
  alias Ash.Error.Changes.InvalidAttribute
  alias Ash.Error.Changes.Required
  alias Ash.Error.Forbidden
  alias Ash.Error.Forbidden.Policy
  alias Ash.Error.Unknown.UnknownError
  alias AshAuthentication.Errors.AuthenticationFailed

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
        resource: Alternera.Accounts.Tenant,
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

    test "says that the database is read-only or not answering, for people and for clients" do
      for {error, said} <- [
            {"** (Postgrex.Error) ERROR 25006 (read_only_sql_transaction) cannot execute UPDATE",
             "the database is read-only"},
            {"** (DBConnection.ConnectionError) tcp connect: connection refused",
             "the database is not answering"}
          ] do
        unknown = Ash.Error.to_error_class([UnknownError.exception(error: error)])
        assert ErrorMessage.human(unknown) == said
        assert ErrorMessage.detailed(unknown) == said
      end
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

    # A form's empty required field (a trigger's name, its pipeline) said
    # "is invalid", which reads as a value that is wrong, not one missing.
    test "renders a missing required value as is required" do
      error = Required.exception(field: :name, type: :attribute)
      assert ErrorMessage.field_message(error) == "is required"
    end

    test "renders anything without a message as is invalid" do
      assert ErrorMessage.field_message(%{field: :password}) == "is invalid"
      assert ErrorMessage.field_message(:nonsense) == "is invalid"
    end
  end

  # Ash keeps a refused value in the error even for a `sensitive?`
  # argument: a mismatched confirmation carries the confirmation, a short
  # password the password (F36: both reached logs/error.log).
  describe "a secret's value" do
    test "is never rendered, for an attribute or an argument" do
      mismatch =
        InvalidAttribute.exception(
          field: :password_confirmation,
          message: "confirmation did not match value",
          value: "typed-secret-9"
        )

      short =
        InvalidArgument.exception(
          field: :password,
          message: "length must be greater than or equal to %{min}",
          vars: [min: 8],
          value: "abc"
        )

      for error <- [mismatch, short, Ash.Error.to_error_class([mismatch, short])],
          render <- [&ErrorMessage.human/1, &ErrorMessage.detailed/1, &ErrorMessage.loggable/1] do
        message = render.(error)
        refute message =~ "typed-secret-9"
        refute message =~ "\"abc\""
      end

      assert ErrorMessage.human(short) =~ "length must be greater than or equal to 8"
      assert ErrorMessage.human(mismatch) =~ "confirmation did not match value"
    end

    test "names a secret field by its name" do
      assert ErrorMessage.secret_field?(:current_password)
      assert ErrorMessage.secret_field?("api_key")
      assert ErrorMessage.secret_field?(:refresh_token)
      refute ErrorMessage.secret_field?(:priority)
      refute ErrorMessage.secret_field?(nil)
    end
  end

  describe "loggable/1" do
    test "names the class and each inner error, without values or a changeset" do
      error =
        Forbidden.exception(
          errors: [
            InvalidAttribute.exception(field: :priority, message: "too high", value: 7),
            AuthenticationFailed.exception(field: :current_password)
          ]
        )

      line = ErrorMessage.loggable(error)

      assert line =~ "forbidden: "
      assert line =~ "priority: "
      assert line =~ "too high"
      assert line =~ "Authentication failed"
      refute line =~ "Value: 7"
      refute line =~ "Changeset"
    end

    test "with the input, cuts a typed secret out of a free-form message" do
      error =
        UnknownError.exception(
          error: "boom: %{password: \"hunter2-long\", email: \"a@example.com\"}"
        )

      line =
        ErrorMessage.loggable(error, %{
          "password" => "hunter2-long",
          "password_confirmation" => "hunter2",
          "email" => "a@example.com"
        })

      refute line =~ "hunter2"
      assert line =~ "[redacted]"
      assert line =~ "a@example.com"
    end

    test "shows no field of a struct that is not an error" do
      assert ErrorMessage.loggable(%URI{host: "secret.example"}) == "URI (not shown)"
      assert ErrorMessage.loggable(:timeout) == ":timeout"
    end
  end
end
