defmodule AlterneraProxy.Proxy.Streaming.HoldCapTest do
  @moduledoc """
  `BodyRewrite.hold_cap/3`: how much of one side's body a codec holds for
  the matched pipelines, and what it does with a larger one. The tenant's
  cap applies unless a pipeline that takes that side's body phase sets a
  larger `body_max_bytes`; the largest such limit wins, and a body over a
  pipeline's limit is refused unless every limit-setting pipeline says
  bypass. Over the tenant's own cap a body always goes through. No hold is
  larger than the instance's ceiling (`HeldDiskBudget.body_max_bytes/0`),
  which always refuses.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Proxy.HeldBytesBudget
  alias AlterneraProxy.Proxy.HeldDiskBudget
  alias AlterneraProxy.Proxy.Streaming.BodyRewrite

  @tenant_cap 1_048_576

  # Takes its own body as a handle and tells the test its size; with
  # `type` set, writes the content type and nothing else.
  defmodule HandleProbe do
    use AlterneraProxy.Plugin,
      sdk: 1,
      id: "hold_cap_handle_probe",
      name: "Handle probe",
      description: "Takes the request body as a handle and tells the test.",
      body_handles: true

    alias AlterneraProxy.Plugin.Body
    alias AlterneraProxy.Plugin.Inputs

    @own_body %{in: :request_body, path: nil}
    @content_type %{in: :request_headers, name: "content-type"}

    def settings_schema, do: []
    def init(settings), do: {:ok, settings}
    def describe(_settings), do: "handle probe"
    def editor, do: __MODULE__

    def signature(settings, derived) do
      writes = if settings[:type], do: [%{location: @content_type, at: []}], else: []

      %{
        derived
        | reads: derived.reads ++ [%{location: @own_body, at: []}],
          writes: derived.writes ++ writes
      }
    end

    def call(inputs, %{test: pid} = settings, _context) do
      {:ok, body} = Inputs.read(inputs, @own_body)
      size = if is_binary(body), do: byte_size(body), else: Body.size(body)
      send(pid, {:handle, size})
      if type = settings[:type], do: {:ok, [{@content_type, type}]}, else: {:ok, []}
    end
  end

  @append [%{"action" => "append", "value" => "!"}]

  # A pipeline with a request-body Transform step, prepared as the engine
  # hands it over, carrying the stored limit fields.
  defp body_pipeline(name, fields \\ %{}) do
    %{id: Ecto.UUID.generate(), name: name}
    |> Map.merge(
      Runner.prepare(%{
        on_receive: [%{"plugin" => "transform", "settings" => %{"actions" => @append}}]
      })
    )
    |> Map.merge(fields)
  end

  # A pipeline whose only step rewrites the request head: it takes no body
  # phase, so its limit cannot raise the hold.
  defp head_pipeline(name, fields) do
    %{id: Ecto.UUID.generate(), name: name}
    |> Map.merge(
      Runner.prepare(%{
        on_receive: [
          %{
            "plugin" => "rewrite",
            "settings" => %{"rewrites" => [%{"type" => "headers", "add" => %{"x-a" => "1"}}]}
          }
        ]
      })
    )
    |> Map.merge(fields)
  end

  test "no pipelines: the tenant's cap, bypass" do
    assert BodyRewrite.hold_cap([], :request, @tenant_cap) ==
             %{cap: @tenant_cap, over_limit: :bypass, source: :tenant}
  end

  test "a pipeline without a limit keeps the tenant's cap" do
    assert %{cap: @tenant_cap, over_limit: :bypass, source: :tenant} =
             BodyRewrite.hold_cap([body_pipeline("plain")], :request, @tenant_cap)
  end

  test "a pipeline's limit raises the hold and refuses by default" do
    pipeline = body_pipeline("large", %{body_max_bytes: 8_388_608, over_limit: "refuse"})

    assert BodyRewrite.hold_cap([pipeline], :request, @tenant_cap) ==
             %{cap: 8_388_608, over_limit: :refuse, source: {:pipeline, "large"}}
  end

  test "a missing over_limit is refuse" do
    pipeline = body_pipeline("large", %{body_max_bytes: 8_388_608})
    assert %{over_limit: :refuse} = BodyRewrite.hold_cap([pipeline], :request, @tenant_cap)
  end

  test "bypass is kept" do
    pipeline = body_pipeline("large", %{body_max_bytes: 8_388_608, over_limit: "bypass"})
    assert %{over_limit: :bypass} = BodyRewrite.hold_cap([pipeline], :request, @tenant_cap)
  end

  test "the largest limit among the matched pipelines wins" do
    small = body_pipeline("small", %{body_max_bytes: 4_194_304, over_limit: "bypass"})
    big = body_pipeline("big", %{body_max_bytes: 8_388_608, over_limit: "bypass"})

    assert %{cap: 8_388_608, source: {:pipeline, "big"}} =
             BodyRewrite.hold_cap([small, big], :request, @tenant_cap)
  end

  test "any limit-setting pipeline that refuses makes the hold refuse" do
    small = body_pipeline("small", %{body_max_bytes: 4_194_304, over_limit: "refuse"})
    big = body_pipeline("big", %{body_max_bytes: 8_388_608, over_limit: "bypass"})

    assert %{cap: 8_388_608, over_limit: :refuse} =
             BodyRewrite.hold_cap([small, big], :request, @tenant_cap)
  end

  test "a limit below the tenant's cap gives the tenant's cap, which never refuses" do
    pipeline = body_pipeline("tight", %{body_max_bytes: 1_024, over_limit: "refuse"})

    assert BodyRewrite.hold_cap([pipeline], :request, @tenant_cap) ==
             %{cap: @tenant_cap, over_limit: :bypass, source: :tenant}
  end

  test "a pipeline that takes no body phase on the side is ignored" do
    head = head_pipeline("head", %{body_max_bytes: 8_388_608, over_limit: "refuse"})

    assert %{cap: @tenant_cap, source: :tenant} =
             BodyRewrite.hold_cap([head], :request, @tenant_cap)
  end

  test "the other side's body phase does not count" do
    pipeline = body_pipeline("request only", %{body_max_bytes: 8_388_608})

    assert %{cap: @tenant_cap, source: :tenant} =
             BodyRewrite.hold_cap([pipeline], :response, @tenant_cap)
  end

  test "string keys from a compiled payload are read too" do
    pipeline =
      "compiled"
      |> body_pipeline()
      |> Map.merge(%{"body_max_bytes" => 8_388_608, "over_limit" => "bypass"})

    assert %{cap: 8_388_608, over_limit: :bypass} =
             BodyRewrite.hold_cap([pipeline], :request, @tenant_cap)
  end

  test "a limit of 0 holds up to the ceiling, refuses past it, and wins over every other" do
    ceiling = HeldDiskBudget.body_max_bytes()

    hold =
      BodyRewrite.hold_cap(
        [
          body_pipeline("unlimited", %{body_max_bytes: 0}),
          body_pipeline("large", %{body_max_bytes: 4 * @tenant_cap, over_limit: "bypass"})
        ],
        :request,
        @tenant_cap
      )

    assert hold == %{
             cap: ceiling,
             over_limit: :refuse,
             source: {:pipeline, "unlimited"},
             ceiling?: true
           }

    # A hold at the ceiling spools: it claims its threshold from the budget.
    assert {:ok, claim, _hold} =
             BodyRewrite.claim_hold(Map.put(hold, :spool, threshold: 65_536), nil)

    HeldBytesBudget.release(claim)
  end

  test "a limit past the ceiling holds up to it and refuses, even when it bypasses" do
    ceiling = HeldDiskBudget.body_max_bytes()

    hold =
      BodyRewrite.hold_cap(
        [body_pipeline("huge", %{body_max_bytes: 2 * ceiling, over_limit: "bypass"})],
        :request,
        @tenant_cap
      )

    assert %{cap: ^ceiling, over_limit: :refuse, ceiling?: true} = hold
  end

  test "a limit just under the ceiling is the pipeline's own" do
    ceiling = HeldDiskBudget.body_max_bytes()

    hold =
      BodyRewrite.hold_cap(
        [body_pipeline("near", %{body_max_bytes: ceiling - 1})],
        :request,
        @tenant_cap
      )

    assert hold == %{cap: ceiling - 1, over_limit: :refuse, source: {:pipeline, "near"}}
  end

  describe "a pipeline that warns" do
    test "raises the hold to the ceiling, carrying the exchange's number" do
      warns = body_pipeline("warns", %{over_limit: "warn"})
      hold = BodyRewrite.hold_cap([warns], :request, @tenant_cap)

      assert %{ceiling?: true, over_limit: :refuse, warn?: true} = hold
      assert hold.cap == HeldDiskBudget.body_max_bytes()
      assert %{cap: @tenant_cap, source: :tenant} = hold.number
    end

    test "always holds the body, even one whose steps could stream" do
      warns = body_pipeline("warns", %{over_limit: "warn"})
      hold = BodyRewrite.hold_cap([warns], :request, @tenant_cap)

      assert {:hold, "a pipeline warns on bodies over its limit"} =
               BodyRewrite.stream_or_hold([warns], :request, nil, nil, nil, hold: hold)

      assert {:stream, _plan} =
               BodyRewrite.stream_or_hold([body_pipeline("plain")], :request, nil, nil, nil,
                 hold: BodyRewrite.hold_cap([body_pipeline("plain")], :request, @tenant_cap)
               )
    end

    test "gives the runner the number and its refusal" do
      warns = body_pipeline("warns", %{over_limit: "warn"})
      hold = BodyRewrite.hold_cap([warns], :request, @tenant_cap)

      assert [cap: @tenant_cap, number: %{bytes: @tenant_cap, status: 413}] =
               BodyRewrite.run_opts(hold, :request)
    end

    test "sends on a body over the number its steps ran on and made larger" do
      warns = body_pipeline("warns", %{tenant_id: nil, over_limit: "warn"})
      hold = BodyRewrite.hold_cap([warns], :request, @tenant_cap)
      body = :binary.copy("x", @tenant_cap + 1)

      assert {:ok, sent, _decoded, [[applied]], _type, _exchange} =
               BodyRewrite.rewrite(
                 body,
                 nil,
                 hold,
                 [warns],
                 :request,
                 nil,
                 Runner.exchange(%{headers: %{}})
               )

      assert sent == body <> "!"
      assert applied.outcome == :applied
      assert applied.summary.over_limit =~ "over the #{@tenant_cap}-byte limit"
    end

    test "is not raised for a pipeline that warns on the other side only" do
      warns = body_pipeline("warns", %{over_limit: "warn"})
      refute Map.has_key?(BodyRewrite.hold_cap([warns], :response, @tenant_cap), :warn?)
    end
  end

  test "non-list input is the tenant's cap" do
    assert %{cap: @tenant_cap, source: :tenant} = BodyRewrite.hold_cap(nil, :request, @tenant_cap)
  end

  describe "a pipeline whose body steps all take handles" do
    # A Request step sending the request body: it takes it as a handle.
    defp request_step(id) do
      %{
        "id" => id,
        "plugin" => "request",
        "settings" => %{
          "method" => "POST",
          "url" => "https://upstream.test/echo",
          "source" => %{"in" => "request_body"},
          "proxy_user_id" => "00000000-0000-0000-0000-0000000000aa"
        }
      }
    end

    defp handles_pipeline(name, steps, fields \\ %{}) do
      %{id: Ecto.UUID.generate(), name: name}
      |> Map.merge(Runner.prepare(%{on_receive: steps}))
      |> Map.merge(fields)
    end

    test "raises the hold to the ceiling, carrying the exchange's number" do
      ceiling = HeldDiskBudget.body_max_bytes()
      handles = handles_pipeline("calls", [request_step("r")])

      assert Runner.handles_only?(handles, :request_body)
      # Prepare marks the side that has a handle step; one with none is
      # never all-handle, with no walk of its steps.
      assert handles.handle_steps == %{request: true, response: false}
      assert body_pipeline("plain").handle_steps == %{request: false, response: false}

      assert BodyRewrite.hold_cap([handles], :request, @tenant_cap) == %{
               cap: ceiling,
               over_limit: :refuse,
               ceiling?: true,
               source: :tenant,
               number: %{cap: @tenant_cap, over_limit: :bypass, source: :tenant}
             }
    end

    test "carries the largest limit of the cascade as the number" do
      handles = handles_pipeline("calls", [request_step("r")])
      large = body_pipeline("large", %{body_max_bytes: 4 * @tenant_cap, over_limit: "bypass"})

      assert %{ceiling?: true, number: %{cap: cap, over_limit: :bypass}} =
               BodyRewrite.hold_cap([handles, large], :request, @tenant_cap)

      assert cap == 4 * @tenant_cap
    end

    test "is not raised for a pipeline that also loads the body" do
      mixed =
        handles_pipeline("mixed", [
          request_step("r"),
          %{"id" => "t", "plugin" => "transform", "settings" => %{"actions" => @append}}
        ])

      refute Runner.handles_only?(mixed, :request_body)

      assert %{cap: @tenant_cap, source: :tenant} =
               hold = BodyRewrite.hold_cap([mixed], :request, @tenant_cap)

      refute Map.has_key?(hold, :number)
    end

    test "a hold already at the ceiling carries no number" do
      handles = handles_pipeline("calls", [request_step("r")])
      unlimited = body_pipeline("unlimited", %{body_max_bytes: 0})

      hold = BodyRewrite.hold_cap([handles, unlimited], :request, @tenant_cap)
      assert %{ceiling?: true} = hold
      refute Map.has_key?(hold, :number)
    end

    test "decides streaming by the number it carries" do
      handles = handles_pipeline("calls", [request_step("r")])
      refusing = body_pipeline("refuses", %{body_max_bytes: 4 * @tenant_cap})
      hold = BodyRewrite.hold_cap([handles, refusing], :request, @tenant_cap)

      assert %{ceiling?: true, number: %{over_limit: :refuse}} = hold

      assert {:hold, _reason} =
               BodyRewrite.stream_or_hold([handles, refusing], :request, nil, nil, nil,
                 hold: hold
               )
    end

    # A prepared handle-taking step, as Prepare hands it over.
    defp probe_pipeline(name, settings \\ %{}) do
      step =
        Runner.prepare_with(HandleProbe, settings, "on_receive/0", %{pipeline_name: name})

      step = %{step | id: "probe", opts: Map.put(step.opts, :test, self())}
      %{id: Ecto.UUID.generate(), name: name, tenant_id: nil, on_receive: [step]}
    end

    test "the raised hold takes a body past the number to the handle step and refuses the loader" do
      handles = probe_pipeline("calls")
      refusing = body_pipeline("refuses", %{body_max_bytes: 2 * @tenant_cap})

      hold = BodyRewrite.hold_cap([handles, refusing], :request, @tenant_cap)
      assert %{ceiling?: true, number: %{cap: number}} = hold
      assert number == 2 * @tenant_cap

      body = :binary.copy("x", number + 1)

      assert {:unchanged, [[probed], [failed]], exchange} =
               BodyRewrite.rewrite(
                 body,
                 nil,
                 hold,
                 [handles, refusing],
                 :request,
                 nil,
                 Runner.exchange(%{headers: %{}})
               )

      size = byte_size(body)
      assert_received {:handle, ^size}
      assert probed.outcome == :applied
      assert failed.outcome == :failed

      assert %{status: :error, error: %{type: "body_too_large", status: 413}} =
               Runner.stop(exchange)
    end

    test "a step that changes only the content type of a body past the number sends it on" do
      handles = probe_pipeline("typed", %{type: "text/plain"})
      hold = BodyRewrite.hold_cap([handles], :request, @tenant_cap)
      assert %{ceiling?: true, number: %{cap: @tenant_cap}} = hold

      body = :binary.copy("x", @tenant_cap + 1)

      assert {:ok, ^body, ^body, [[%{outcome: :applied}]], "text/plain", _exchange} =
               BodyRewrite.rewrite(
                 body,
                 nil,
                 hold,
                 [handles],
                 :request,
                 "application/octet-stream",
                 Runner.exchange(%{headers: %{}})
               )
    end

    # The options the codecs, a preview and a pipeline test run all run
    # the steps with.
    test "a raised hold runs the steps with the number as the cap and its refusal" do
      handles = handles_pipeline("calls", [request_step("r")])
      refusing = body_pipeline("refuses", %{body_max_bytes: 2 * @tenant_cap})
      hold = BodyRewrite.hold_cap([handles, refusing], :request, @tenant_cap)

      assert [cap: cap, number: number] = BodyRewrite.run_opts(hold, :request)
      assert cap == 2 * @tenant_cap
      assert %{bytes: ^cap, type: "body_too_large", status: 413} = number

      plain = BodyRewrite.hold_cap([body_pipeline("plain")], :request, @tenant_cap)
      assert BodyRewrite.run_opts(plain, :response) == [cap: @tenant_cap]
    end

    # A spy evaluates at most the number, never the raised hold.
    test "a body past the number a raised hold carries is past it for a spy" do
      handles = handles_pipeline("calls", [request_step("r")])
      hold = BodyRewrite.hold_cap([handles], :request, @tenant_cap)

      refute BodyRewrite.past_number?(hold, :binary.copy("x", @tenant_cap))
      assert BodyRewrite.past_number?(hold, {:inline, :binary.copy("x", @tenant_cap + 1)})
      assert BodyRewrite.past_number?(hold, {:file, "/never-opened", @tenant_cap + 1})

      plain = BodyRewrite.hold_cap([body_pipeline("plain")], :request, @tenant_cap)
      refute BodyRewrite.past_number?(plain, {:file, "/never-opened", 10 * @tenant_cap})
      refute BodyRewrite.past_number?(nil, "x")
    end

    test "a body over the number refuses a loading pipeline's step, at 413", %{} do
      handles = handles_pipeline("calls", [])
      refusing = body_pipeline("refuses", %{body_max_bytes: 2 * @tenant_cap})
      # Raised as for an all-handle pipeline, without running a Request.
      hold = %{
        cap: HeldDiskBudget.body_max_bytes(),
        over_limit: :refuse,
        ceiling?: true,
        source: :tenant,
        number: BodyRewrite.hold_cap([refusing], :request, @tenant_cap)
      }

      body = :binary.copy("x", 2 * @tenant_cap + 1)

      assert {:unchanged, [[], [failed]], exchange} =
               BodyRewrite.rewrite(
                 body,
                 nil,
                 hold,
                 [handles, refusing],
                 :request,
                 nil,
                 Runner.exchange(%{headers: %{}})
               )

      assert failed.outcome == :failed

      assert %{status: :error, error: %{type: "body_too_large", status: 413}} =
               Runner.stop(exchange)
    end
  end
end
