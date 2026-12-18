defmodule Alternera.Matching.KeyExchangeConditionTest do
  @moduledoc """
  The `key_exchange` condition: what it compares on the request map
  (`:key_exchange` for the client connection, `:upstream_key_exchange` for
  the upstream's), the stored form it must take, where a pipeline may hold an
  upstream one, and the words `SSL.KeyExchange` gives a recorded connection.
  """
  use ExUnit.Case, async: true

  alias Alternera.Matching.Conditions
  alias Alternera.Pipelines.Changes.ValidateConditions
  alias Alternera.Pipelines.Condition
  alias Alternera.Pipelines.FlowCheck
  alias Alternera.Pipelines.Pipeline
  alias Alternera.SSL.KeyExchange

  defp condition(field, value, extra \\ %{}),
    do: Map.merge(%{"type" => "key_exchange", "field" => field, "value" => value}, extra)

  describe "evaluate" do
    test "the client connection is the request's key_exchange" do
      for value <- Conditions.key_exchange_values() do
        assert {:match, _} =
                 Conditions.evaluate(condition("client", value), %{key_exchange: value})
      end

      assert :no_match =
               Conditions.evaluate(condition("client", "post_quantum"), %{
                 key_exchange: "classical",
                 upstream_key_exchange: "post_quantum"
               })
    end

    test "the field defaults to the client connection" do
      condition = %{"type" => "key_exchange", "value" => "tls12"}
      assert {:match, _} = Conditions.evaluate(condition, %{key_exchange: "tls12"})
    end

    test "the upstream connection is the request's upstream_key_exchange" do
      assert {:match, _} =
               Conditions.evaluate(condition("upstream", "none"), %{
                 key_exchange: "post_quantum",
                 upstream_key_exchange: "none"
               })

      assert :no_match =
               Conditions.evaluate(condition("upstream", "post_quantum"), %{
                 key_exchange: "post_quantum"
               })
    end

    test "an unknown connection matches no value; negated, it matches" do
      for request <- [%{}, %{key_exchange: nil}] do
        assert :no_match = Conditions.evaluate(condition("client", "none"), request)

        assert {:match, _} =
                 Conditions.evaluate(condition("client", "none", %{"negate" => true}), request)
      end
    end

    test "negated, a classical connection matches 'is not post-quantum'" do
      negated = condition("client", "post_quantum", %{"negate" => true})
      assert {:match, _} = Conditions.evaluate(negated, %{key_exchange: "classical"})
      assert :no_match = Conditions.evaluate(negated, %{key_exchange: "post_quantum"})
    end
  end

  describe "a stored condition" do
    test "names a connection and a value the doors give" do
      for field <- [nil, "", "client", "upstream"], value <- Conditions.key_exchange_values() do
        attrs = %{"type" => "key_exchange", "field" => field, "value" => value}
        assert Condition.changeset(%Condition{}, attrs).valid?, inspect(attrs)
      end

      refute Condition.changeset(%Condition{}, condition("server", "none")).valid?
      refute Condition.changeset(%Condition{}, condition("client", "pq")).valid?
      refute Condition.changeset(%Condition{}, condition("client", "")).valid?
    end

    test "takes equals only" do
      refute Condition.changeset(
               %Condition{},
               condition("client", "none", %{"operator" => "contains"})
             ).valid?

      assert Condition.changeset(
               %Condition{},
               condition("client", "none", %{"operator" => "equals"})
             ).valid?
    end

    test "on the upstream connection is refused in the pipeline match" do
      validate = fn conditions ->
        Pipeline
        |> Ash.Changeset.new()
        |> Ash.Changeset.force_change_attribute(:conditions, conditions)
        |> ValidateConditions.change([], %{})
      end

      assert validate.(%{"0" => condition("client", "post_quantum")}).valid?

      refused = validate.(%{"0" => condition("upstream", "post_quantum")})
      refute refused.valid?
      assert inspect(refused.errors) =~ "before its upstream connection is made"
    end
  end

  describe "FlowCheck" do
    @pivot %{"id" => "next", "type" => "continue"}

    defp choice_on(condition),
      do: %{
        "type" => "choice",
        "branches" => [%{"when" => [condition], "steps" => []}]
      }

    test "an upstream condition stands on the response side and in On error only" do
      upstream = condition("upstream", "tls12")

      assert {:ok, _} =
               FlowCheck.check(
                 %{"implementation" => [@pivot], "after" => [choice_on(upstream)]},
                 %{},
                 []
               )

      assert {:ok, _} = FlowCheck.check(%{"on_error" => [choice_on(upstream)]}, %{}, [])

      assert {:error, [{_, message}]} =
               FlowCheck.check(
                 %{"before" => [choice_on(upstream)], "implementation" => [@pivot]},
                 %{},
                 []
               )

      assert message =~ "cannot be used on the request side"
    end

    test "a client condition stands on either side" do
      client = condition("client", "classical")

      for lists <- [
            %{"before" => [choice_on(client)], "implementation" => [@pivot]},
            %{"implementation" => [@pivot], "after" => [choice_on(client)]}
          ] do
        assert {:ok, _} = FlowCheck.check(lists, %{}, [])
      end
    end

    # The evaluator reads any connection but upstream as the client's, so
    # a branch's connection is checked on save as the match's is.
    test "a branch naming another connection or value is refused" do
      for {condition, words} <- [
            {condition("UPSTREAM", "tls12"), "client or upstream"},
            {condition("client", "weak"), "must be one of"}
          ] do
        assert {:error, [{_, message}]} =
                 FlowCheck.check(
                   %{"implementation" => [@pivot], "after" => [choice_on(condition)]},
                   %{},
                   []
                 )

        assert message =~ words
      end
    end
  end

  describe "a recorded connection" do
    test "reads as the words the condition compares" do
      assert KeyExchange.recorded_condition_value(nil, nil) == "none"
      assert KeyExchange.recorded_condition_value("", nil) == "none"
      assert KeyExchange.recorded_condition_value("TLSv1.2", "secp256r1") == "tls12"
      assert KeyExchange.recorded_condition_value("TLSv1.3", "x25519") == "classical"
      assert KeyExchange.recorded_condition_value("TLSv1.3", "x25519mlkem768") == "post_quantum"
    end

    test "a plain socket is Not TLS" do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false])
      assert KeyExchange.condition_value(listener) == "none"
      :gen_tcp.close(listener)
    end

    test "a term that is neither a plain nor a TLS socket cannot be told" do
      assert KeyExchange.condition_value(nil) == nil
      assert KeyExchange.condition_value({:other_transport, make_ref()}) == nil
    end
  end
end
