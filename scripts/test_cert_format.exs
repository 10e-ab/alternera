# Test what format der_decode returns
{:ok, key_pem} = File.read("priv/ssl/ca-key.pem")

IO.puts("Testing key decode formats:")

case :public_key.pem_decode(key_pem) do
  [{type, key_der, _}] ->
    IO.puts("PEM type: #{inspect(type)}")
    decoded = :public_key.der_decode(type, key_der)
    IO.puts("Decoded type: #{inspect(elem(decoded, 0))}")
    IO.puts("Decoded is tuple?: #{is_tuple(decoded)}")
    IO.puts("Decoded tuple size: #{tuple_size(decoded)}")
end
