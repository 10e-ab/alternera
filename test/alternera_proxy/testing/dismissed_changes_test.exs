defmodule AlterneraProxy.Testing.DismissedChangesTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Testing.DismissedChanges

  # Fingerprints are read back from JSONB, so compare against round-tripped
  # copies, never the in-memory maps.
  defp stored(fingerprint), do: fingerprint |> Jason.encode!() |> Jason.decode!()

  defp mock(attrs \\ %{}) do
    Map.merge(
      %{
        status_code: 200,
        response_text_body: ~s({"a":1}),
        response_binary_body: nil,
        response_body_file_path: nil,
        response_headers: %{"content-type" => "application/json"}
      },
      attrs
    )
  end

  defp diff_result(headers_diff) do
    %{
      diff_summary: %{content_type: "json", fields_changed: 1},
      headers_diff: headers_diff,
      status_code_changed: false,
      status_code_new: 200
    }
  end

  describe "mock_digest/1" do
    test "a file-backed body is identified by its path, without reading it" do
      a = mock(%{response_text_body: nil, response_body_file_path: "/nonexistent/a.bin"})
      b = mock(%{response_text_body: nil, response_body_file_path: "/nonexistent/b.bin"})

      assert DismissedChanges.mock_digest(a) == DismissedChanges.mock_digest(a)
      refute DismissedChanges.mock_digest(a) == DismissedChanges.mock_digest(b)
    end

    test "status, body and headers all count" do
      digest = DismissedChanges.mock_digest(mock())

      refute digest == DismissedChanges.mock_digest(mock(%{status_code: 201}))
      refute digest == DismissedChanges.mock_digest(mock(%{response_text_body: ~s({"a":2})}))
      refute digest == DismissedChanges.mock_digest(mock(%{response_headers: %{}}))
    end
  end

  describe "exchange fingerprints" do
    defp exchange_fp(json, value_paths, volatile, headers_diff \\ %{}, digest \\ 1) do
      DismissedChanges.exchange_fingerprint(
        digest,
        %{presence: [], value: value_paths},
        json,
        volatile,
        diff_result(headers_diff)
      )
    end

    test "the same new value is covered, another value is not" do
      dismissed = [stored(exchange_fp(%{"v" => 2}, ["$.v"], []))]

      assert DismissedChanges.covered?(exchange_fp(%{"v" => 2}, ["$.v"], []), dismissed)
      refute DismissedChanges.covered?(exchange_fp(%{"v" => 3}, ["$.v"], []), dismissed)
    end

    test "a volatile path is judged by name only, on either side" do
      dismissed = [stored(exchange_fp(%{"ts" => 2}, ["$.ts"], ["$.ts"]))]
      assert DismissedChanges.covered?(exchange_fp(%{"ts" => 9}, ["$.ts"], []), dismissed)

      dismissed = [stored(exchange_fp(%{"ts" => 2}, ["$.ts"], []))]
      assert DismissedChanges.covered?(exchange_fp(%{"ts" => 9}, ["$.ts"], ["$.ts"]), dismissed)
    end

    test "fewer changed paths are covered, a new path is not" do
      dismissed = [stored(exchange_fp(%{"a" => 1, "b" => 1}, ["$.a", "$.b"], []))]

      assert DismissedChanges.covered?(exchange_fp(%{"a" => 1, "b" => 0}, ["$.a"], []), dismissed)
      refute DismissedChanges.covered?(exchange_fp(%{"a" => 1, "c" => 1}, ["$.c"], []), dismissed)
    end

    test "headers are judged by name and new value" do
      changed = fn value -> %{"X-Version" => %{change: "changed", old: "1", new: value}} end
      dismissed = [stored(exchange_fp(%{}, [], [], changed.("2")))]

      assert DismissedChanges.covered?(exchange_fp(%{}, [], [], changed.("2")), dismissed)
      refute DismissedChanges.covered?(exchange_fp(%{}, [], [], changed.("3")), dismissed)
    end

    test "a removed header is not the same as a header whose value is \"removed\"" do
      removed = %{"X-Mode" => %{change: "removed", value: "on"}}
      literal = %{"X-Mode" => %{change: "changed", old: "on", new: "removed"}}
      dismissed = [stored(exchange_fp(%{}, [], [], removed))]

      refute DismissedChanges.covered?(exchange_fp(%{}, [], [], literal), dismissed)
    end

    test "a header value that is a struct, or not JSON at all, still fingerprints" do
      at = ~U[2026-10-24 10:00:00Z]
      as_struct = %{"X-At" => %{change: "changed", old: "x", new: at}}
      dismissed = [stored(exchange_fp(%{}, [], [], as_struct))]

      assert DismissedChanges.covered?(exchange_fp(%{}, [], [], as_struct), dismissed)

      not_json = %{"X-Ref" => %{change: "changed", old: "x", new: {:tuple, self()}}}

      ExUnit.CaptureLog.capture_log(fn ->
        assert %{"headers" => %{"x-ref" => hash}} = exchange_fp(%{}, [], [], not_json)
        assert is_binary(hash)
      end)
    end

    test "a dismissal against another mock covers nothing" do
      dismissed = [stored(exchange_fp(%{"v" => 2}, ["$.v"], [], %{}, 1))]
      refute DismissedChanges.covered?(exchange_fp(%{"v" => 2}, ["$.v"], [], %{}, 2), dismissed)
    end
  end

  describe "finding fingerprints" do
    test "a status finding returns when its share grows by 25 points or becomes the majority" do
      dismissed = [stored(DismissedChanges.status_fingerprint(1, [{201, 1}], 10))]
      fp = &DismissedChanges.status_fingerprint(1, [{201, &1}], 10)

      assert DismissedChanges.covered?(fp.(3), dismissed)
      refute DismissedChanges.covered?(fp.(4), dismissed)

      near_half = [stored(DismissedChanges.status_fingerprint(1, [{201, 4}], 10))]
      refute DismissedChanges.covered?(fp.(6), near_half)
    end

    test "the majority boundary: reaching half is not growth, passing it is" do
      fp = &DismissedChanges.status_fingerprint(1, [{201, &1}], 100)

      # Dismissed just below half: reaching exactly half is still covered.
      assert DismissedChanges.covered?(fp.(50), [stored(fp.(49))])

      # Dismissed at exactly half: any share above it is a new majority.
      assert DismissedChanges.covered?(fp.(50), [stored(fp.(50))])
      refute DismissedChanges.covered?(fp.(51), [stored(fp.(50))])

      # Dismissed as a majority already: only 25 more points bring it back.
      assert DismissedChanges.covered?(fp.(75), [stored(fp.(51))])
      refute DismissedChanges.covered?(fp.(76), [stored(fp.(51))])
    end

    test "a status finding with another status is not covered" do
      dismissed = [stored(DismissedChanges.status_fingerprint(1, [{201, 1}], 10))]

      refute DismissedChanges.covered?(
               DismissedChanges.status_fingerprint(1, [{201, 1}, {202, 1}], 10),
               dismissed
             )
    end

    test "a drift finding is judged by its paths and their shares" do
      drift = fn added, removed ->
        DismissedChanges.drift_fingerprint(1, added, removed, %{"$.x" => 10, "$.y" => 10})
      end

      dismissed = [stored(drift.(%{"$.x" => 3}, %{"$.gone" => 10}))]

      assert DismissedChanges.covered?(drift.(%{"$.x" => 4}, %{}), dismissed)
      refute DismissedChanges.covered?(drift.(%{"$.x" => 6}, %{}), dismissed)
      refute DismissedChanges.covered?(drift.(%{"$.y" => 3}, %{}), dismissed)
      refute DismissedChanges.covered?(drift.(%{"$.x" => 3}, %{"$.other" => 10}), dismissed)
    end
  end
end
