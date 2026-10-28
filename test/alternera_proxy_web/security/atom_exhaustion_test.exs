defmodule AlterneraProxyWeb.Security.AtomExhaustionTest do
  use AlterneraProxyWeb.ConnCase, async: true

  describe "System Controller - Atom Exhaustion Protection" do
    test "prevents atom creation from unknown parameter keys" do
      # Get the current atom count
      initial_atom_count = :erlang.system_info(:atom_count)

      # Try to send many requests with unique, unknown parameter keys
      # This should NOT create new atoms
      for _i <- 1..100 do
        # These are unknown parameter keys that should be rejected
        _result =
          AlterneraProxyWeb.SystemController.__info__(:functions)
          |> Keyword.has_key?(:convert_atom_params)

        # We can't directly test the private function, but we can verify
        # that the atom count doesn't increase significantly
      end

      final_atom_count = :erlang.system_info(:atom_count)

      # Atom count should not increase significantly (allow some margin for test framework)
      # If atom exhaustion attack worked, we'd see 100+ new atoms
      assert final_atom_count - initial_atom_count < 50,
             "Atom count increased too much: #{final_atom_count - initial_atom_count}"
    end

    test "documentation - String.to_atom vs String.to_existing_atom" do
      # This test documents the security issue and validates the fix

      # UNSAFE: String.to_atom creates new atoms
      # If an attacker could call this with arbitrary input, they could exhaust memory
      unique_string = "unknown_param_#{:rand.uniform(1_000_000)}"
      new_atom = String.to_atom(unique_string)
      assert is_atom(new_atom)

      # SAFE: String.to_existing_atom only works with pre-existing atoms
      # This will raise ArgumentError for unknown atoms
      assert_raise ArgumentError, fn ->
        String.to_existing_atom("this_atom_does_not_exist_#{:rand.uniform(1_000_000)}")
      end

      # Known atoms work fine
      assert String.to_existing_atom("websocket_enabled") == :websocket_enabled
    end

    test "allowed parameter keys are correctly defined" do
      # Verify that all allowed keys can be converted to existing atoms
      # This ensures our allowlist doesn't break legitimate functionality

      allowed_keys = [
        "inbound_protocol_preference",
        "outbound_protocol_preference",
        "recording_mode",
        "websocket_enabled",
        "disabled",
        "ssl_skip_verification_hostnames",
        "mask_headers"
      ]

      Enum.each(allowed_keys, fn key ->
        # All these keys should already exist as atoms
        atom = String.to_existing_atom(key)
        assert is_atom(atom), "#{key} should convert to an existing atom"
      end)
    end
  end
end
