defmodule ReactiveProxy.EmailTest do
  @moduledoc """
  Covers `ReactiveProxy.Email`, the one place outbound mail is actually sent
  from: it refuses to deliver (and sends nothing) while email is disabled,
  and `sender/0` reflects the stored settings.
  """
  use ReactiveProxy.DataCase, async: true

  import Swoosh.Email, only: [new: 0, to: 2, subject: 2, html_body: 2]
  import Swoosh.TestAssertions

  alias ReactiveProxy.Email
  alias ReactiveProxy.SystemSettings

  setup do
    SystemSettings.delete_test_override(:email)
    :ok
  end

  describe "deliver/1 while email is disabled" do
    test "returns {:error, :email_disabled} and sends nothing" do
      SystemSettings.put_test_override(:email, %{enabled: false})

      email =
        new()
        |> Swoosh.Email.from({"Reactive Proxy", "noreply@example.com"})
        |> to("someone@example.com")
        |> subject("hello")
        |> html_body("<p>hi</p>")

      assert {:error, :email_disabled} = Email.deliver(email)
      assert_no_email_sent()
    end
  end

  describe "deliver/1 while email is enabled" do
    test "delivers through the configured test mailer" do
      SystemSettings.put_test_override(:email, %{
        enabled: true,
        sender_name: "Reactive Proxy",
        sender_address: "noreply@example.com"
      })

      email =
        new()
        |> Swoosh.Email.from({"Reactive Proxy", "noreply@example.com"})
        |> to("someone@example.com")
        |> subject("hello enabled")
        |> html_body("<p>hi</p>")

      assert {:ok, _} = Email.deliver(email)
      assert_email_sent(subject: "hello enabled")
    end
  end

  describe "sender/0" do
    test "reflects the stored sender name and address" do
      SystemSettings.put_test_override(:email, %{
        enabled: true,
        sender_name: "Custom Sender",
        sender_address: "custom@example.com"
      })

      assert Email.sender() == {"Custom Sender", "custom@example.com"}
    end
  end

  describe "send_test/1" do
    test "sends nothing while disabled" do
      SystemSettings.put_test_override(:email, %{enabled: false})

      assert {:error, :email_disabled} = Email.send_test("someone@example.com")
      assert_no_email_sent()
    end

    test "delivers a short test email while enabled" do
      SystemSettings.put_test_override(:email, %{
        enabled: true,
        sender_name: "Reactive Proxy",
        sender_address: "noreply@example.com"
      })

      assert {:ok, _} = Email.send_test("someone@example.com")
      assert_email_sent(subject: "Reactive Proxy test email")
    end
  end
end
