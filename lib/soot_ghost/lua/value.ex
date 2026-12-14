defmodule SootGhost.Lua.Value do
  @moduledoc false
  # Conversions between Lua values and the plain, JSON-shaped Elixir terms the
  # device APIs take and return.

  @doc "A decoded Lua value as maps, lists and scalars (a table decodes to pairs)."
  @spec from_lua(Lua.t(), term()) :: term()
  def from_lua(lua, value), do: lua |> Lua.decode!(value) |> normalize()

  defp normalize([]), do: %{}

  defp normalize(pairs) when is_list(pairs) do
    cond do
      not Enum.all?(pairs, &match?({_, _}, &1)) -> Enum.map(pairs, &normalize/1)
      sequence?(pairs) -> Enum.map(pairs, fn {_index, value} -> normalize(value) end)
      true -> Map.new(pairs, fn {key, value} -> {key_string(key), normalize(value)} end)
    end
  end

  # Lua has one number type; a whole float is an integer to everything else.
  defp normalize(number) when is_float(number) do
    if Float.floor(number) == number and abs(number) < 1.0e15, do: trunc(number), else: number
  end

  defp normalize(scalar), do: scalar

  defp sequence?(pairs), do: Enum.map(pairs, &elem(&1, 0)) == Enum.to_list(1..length(pairs))

  defp key_string(key) when is_binary(key), do: key
  defp key_string(key) when is_float(key), do: key |> normalize() |> to_string()
  defp key_string(key), do: to_string(key)

  @doc "Encodes any Elixir term as a Lua value, after making it plain data."
  @spec to_lua(Lua.t(), term()) :: {term(), Lua.t()}
  def to_lua(lua, value) do
    case plain(value) do
      nil -> {nil, lua}
      plain -> Lua.encode!(lua, plain)
    end
  end

  @doc """
  Plain data for the model: atoms and structs become strings and maps, tuples
  lists, and anything opaque (pids, functions, references) its `inspect`.
  """
  @spec plain(term()) :: term()
  def plain(value) when is_nil(value) or is_boolean(value) or is_number(value), do: value

  def plain(value) when is_binary(value),
    do: if(String.valid?(value), do: value, else: inspect(value))

  def plain(value) when is_atom(value), do: Atom.to_string(value)
  def plain(%DateTime{} = value), do: DateTime.to_iso8601(value)

  def plain(%_{} = struct),
    do: struct |> Map.from_struct() |> Map.delete(:__spark_metadata__) |> plain()

  def plain(value) when is_map(value),
    do: Map.new(value, fn {k, v} -> {plain_key(k), plain(v)} end)

  def plain(value) when is_list(value) do
    if Keyword.keyword?(value) and value != [],
      do: Map.new(value, fn {k, v} -> {plain_key(k), plain(v)} end),
      else: Enum.map(value, &plain/1)
  end

  def plain(value) when is_tuple(value), do: value |> Tuple.to_list() |> Enum.map(&plain/1)
  def plain(value), do: inspect(value)

  defp plain_key(key) when is_binary(key), do: key
  defp plain_key(key) when is_atom(key), do: Atom.to_string(key)
  defp plain_key(key) when is_number(key), do: to_string(key)
  defp plain_key(key), do: inspect(key)

  @doc "A short, readable rendering of an error reason."
  @spec reason(term()) :: String.t()
  def reason(reason) when is_binary(reason), do: reason
  def reason(reason) when is_atom(reason), do: Atom.to_string(reason)

  def reason(reason) do
    case Jason.encode(plain(reason)) do
      {:ok, json} -> json
      _ -> inspect(reason)
    end
  end
end
