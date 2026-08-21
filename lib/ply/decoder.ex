defmodule Ply.Decoder do
  @moduledoc """
  Decodes element rows from a PLY body.

  Row decoding is driven by a *layout* — a flat list of
  `{name, type_or_list_spec}` derived once from the element and reused for
  every row. Re-deriving it per row is the difference between one pass over a
  few dozen properties and one pass per row over millions.

  Binary loops thread the remaining binary as the **first** argument of a
  tail-recursive function, which keeps the BEAM's match-context optimisation
  alive; splitting the binary up front discards it and reintroduces copying.

  ASCII input is handled as a list of already-tokenised lines rather than a
  string that gets re-split on every call. Rejoining a remainder back into a
  string between chunks makes streaming quadratic — a large file would be
  re-tokenised once per chunk.
  """

  alias Ply.{Element, Error, Property, Types}

  @typedoc "A decoded row: property name to value (or list of values)."
  @type row :: %{String.t() => Types.value() | [Types.value()]}

  @typedoc "ASCII input, pre-split into lines of whitespace-separated tokens."
  @type lines :: [[String.t()]]

  @doc """
  Decodes `count` rows of `element` from the front of a binary body.

  Returns the rows, the unconsumed remainder, and the absolute byte offset
  reached, so errors can report where in the *file* they occurred rather than
  where in the chunk. `:first_row` keeps row numbers absolute across chunked
  reads.
  """
  @spec decode_rows(binary(), Element.t(), Types.endianness(), non_neg_integer(), keyword()) ::
          {:ok, [row()], binary(), non_neg_integer()} | {:error, Error.t()}
  def decode_rows(binary, %Element{} = element, endianness, base_offset, opts \\ []) do
    count = Keyword.get(opts, :count, element.count)
    first_row = Keyword.get(opts, :first_row, 0)
    layout = layout(element)

    decode_rows_loop(binary, layout, endianness, count, base_offset, element.name, first_row, [])
  end

  defp decode_rows_loop(rest, _layout, _endian, 0, offset, _name, _row_index, acc) do
    {:ok, Enum.reverse(acc), rest, offset}
  end

  defp decode_rows_loop(rest, layout, endian, remaining, offset, name, row_index, acc) do
    case decode_row(rest, layout, endian, offset, name, row_index, %{}) do
      {:ok, row, rest, offset} ->
        decode_rows_loop(rest, layout, endian, remaining - 1, offset, name, row_index + 1, [
          row | acc
        ])

      {:error, _} = error ->
        error
    end
  end

  defp decode_row(rest, [], _endian, offset, _name, _row_index, acc), do: {:ok, acc, rest, offset}

  defp decode_row(
         rest,
         [{name, {:list, count_type, value_type}} | layout],
         endian,
         offset,
         element,
         row_index,
         acc
       ) do
    count_size = Types.size(count_type)

    case rest do
      <<count_bin::binary-size(count_size), rest::binary>> ->
        count = Types.decode_scalar(count_bin, count_type, endian)

        decode_list(
          rest,
          {count, count_size, value_type},
          layout,
          endian,
          offset,
          {element, row_index, name},
          acc
        )

      _ ->
        {:error,
         Error.new(:truncated,
           offset: offset,
           element: element,
           row: row_index,
           property: name,
           detail: "ran out of data reading a list length"
         )}
    end
  end

  defp decode_row(rest, [{name, type} | layout], endian, offset, element, row_index, acc) do
    size = Types.size(type)

    case rest do
      <<value_bin::binary-size(size), rest::binary>> ->
        value = Types.decode_scalar(value_bin, type, endian)

        decode_row(
          rest,
          layout,
          endian,
          offset + size,
          element,
          row_index,
          Map.put(acc, name, value)
        )

      _ ->
        {:error,
         Error.new(:truncated,
           offset: offset,
           element: element,
           row: row_index,
           property: name,
           detail: "needed #{size} bytes, #{byte_size(rest)} remain"
         )}
    end
  end

  # The integer check must precede any arithmetic on `count`: a list whose
  # count type is a float can decode to :nan, and `:nan * 4` raises
  # ArithmeticError straight out of a function specced to return an error
  # tuple.
  defp decode_list(_rest, {count, _cs, _vt}, _layout, _endian, offset, {element, row, name}, _acc)
       when not is_integer(count) or count < 0 do
    {:error,
     Error.new(:invalid_list_count,
       offset: offset,
       element: element,
       row: row,
       property: name,
       detail: "count decoded as #{inspect(count)}"
     )}
  end

  defp decode_list(rest, {count, count_size, value_type}, layout, endian, offset, ctx, acc) do
    {element, row, name} = ctx
    needed = count * Types.size(value_type)

    if byte_size(rest) < needed do
      {:error,
       Error.new(:invalid_list_count,
         offset: offset + count_size,
         element: element,
         row: row,
         property: name,
         detail: "list of #{count} needs #{needed} bytes, #{byte_size(rest)} remain"
       )}
    else
      <<values_bin::binary-size(needed), rest::binary>> = rest
      values = decode_packed(values_bin, value_type, endian, count, [])
      offset = offset + count_size + needed
      decode_row(rest, layout, endian, offset, element, row, Map.put(acc, name, values))
    end
  end

  defp decode_packed(_bin, _type, _endian, 0, acc), do: Enum.reverse(acc)

  defp decode_packed(bin, type, endian, remaining, acc) do
    size = Types.size(type)
    <<value_bin::binary-size(size), rest::binary>> = bin

    decode_packed(rest, type, endian, remaining - 1, [
      Types.decode_scalar(value_bin, type, endian) | acc
    ])
  end

  @doc """
  Splits ASCII body text into lines of tokens.

  Done once per file; the resulting list is threaded through decoding so no
  chunk ever re-scans text it has already seen.
  """
  @spec tokenize(binary()) :: lines()
  def tokenize(text) do
    text
    |> String.split(["\r\n", "\n", "\r"])
    |> Enum.map(&String.split(&1, ~r/\s+/, trim: true))
    |> Enum.reject(&(&1 == []))
  end

  @doc """
  Decodes `count` rows from tokenised ASCII lines.

  A row normally occupies exactly one line. A row is allowed to continue onto
  the next line when the current one runs out of values, since the format
  defines the body as a value stream rather than a line-oriented table — but
  **leftover tokens on a line where a row ended are an error**. Ignoring them
  silently shifts every subsequent row by one value, which corrupts the whole
  element while still returning `{:ok, _}`.
  """
  @spec decode_ascii(lines(), Element.t(), non_neg_integer(), keyword()) ::
          {:ok, [row()], lines()} | {:error, Error.t()}
  def decode_ascii(lines, %Element{} = element, base_offset, opts \\ []) do
    count = Keyword.get(opts, :count, element.count)
    first_row = Keyword.get(opts, :first_row, 0)
    layout = layout(element)

    decode_ascii_loop(lines, layout, count, element.name, base_offset, first_row, [])
  end

  defp decode_ascii_loop(lines, _layout, 0, _element, _offset, _row_index, acc) do
    {:ok, Enum.reverse(acc), lines}
  end

  defp decode_ascii_loop(lines, layout, remaining, element, offset, row_index, acc) do
    case decode_ascii_row(lines, layout, element, offset, row_index, %{}) do
      {:ok, row, lines} ->
        decode_ascii_loop(lines, layout, remaining - 1, element, offset, row_index + 1, [
          row | acc
        ])

      {:error, _} = error ->
        error
    end
  end

  defp decode_ascii_row(lines, layout, element, offset, row_index, acc) do
    case take_row(lines, layout, element, offset, row_index, acc) do
      {:ok, acc, [], rest_lines} ->
        {:ok, acc, rest_lines}

      {:ok, _acc, leftover, _rest_lines} ->
        {:error,
         Error.new(:bad_value,
           offset: offset,
           element: element,
           row: row_index,
           detail:
             "row has #{length(leftover)} unexpected extra value(s): " <>
               inspect(Enum.take(leftover, 4))
         )}

      {:error, _} = error ->
        error
    end
  end

  defp take_row([], _layout, element, offset, row_index, _acc) do
    {:error,
     Error.new(:truncated,
       offset: offset,
       element: element,
       row: row_index,
       detail: "ASCII data ended before the declared row count"
     )}
  end

  defp take_row([line | rest_lines], layout, element, offset, row_index, acc) do
    consume(line, rest_lines, layout, element, offset, row_index, acc)
  end

  defp consume(tokens, rest_lines, [], _element, _offset, _row_index, acc) do
    {:ok, acc, tokens, rest_lines}
  end

  # A row may continue onto the following line when values remain to be read.
  defp consume([], [next | rest_lines], layout, element, offset, row_index, acc) do
    consume(next, rest_lines, layout, element, offset, row_index, acc)
  end

  defp consume([], [], _layout, element, offset, row_index, _acc) do
    {:error,
     Error.new(:truncated,
       offset: offset,
       element: element,
       row: row_index,
       detail: "ASCII row ended before all properties were read"
     )}
  end

  defp consume(
         [token | tokens],
         rest_lines,
         [{name, {:list, count_type, value_type}} | layout],
         element,
         offset,
         row_index,
         acc
       ) do
    with {:ok, count} <- parse_token(token, count_type, element, offset, row_index, name),
         :ok <- check_list_count(count, element, offset, row_index, name),
         {:ok, values, tokens, rest_lines} <-
           take_values(
             tokens,
             rest_lines,
             {value_type, count},
             {element, offset, row_index, name},
             []
           ) do
      consume(tokens, rest_lines, layout, element, offset, row_index, Map.put(acc, name, values))
    end
  end

  defp consume(
         [token | tokens],
         rest_lines,
         [{name, type} | layout],
         element,
         offset,
         row_index,
         acc
       ) do
    with {:ok, value} <- parse_token(token, type, element, offset, row_index, name) do
      consume(tokens, rest_lines, layout, element, offset, row_index, Map.put(acc, name, value))
    end
  end

  # The binary path guards this; without the same check here a negative count
  # never reaches zero and silently eats the rest of the file.
  defp check_list_count(count, _element, _offset, _row, _name)
       when is_integer(count) and count >= 0,
       do: :ok

  defp check_list_count(count, element, offset, row, name) do
    {:error,
     Error.new(:invalid_list_count,
       offset: offset,
       element: element,
       row: row,
       property: name,
       detail: "count decoded as #{inspect(count)}"
     )}
  end

  defp take_values(tokens, rest_lines, {_type, 0}, _ctx, acc) do
    {:ok, Enum.reverse(acc), tokens, rest_lines}
  end

  defp take_values([], [next | rest_lines], spec, ctx, acc) do
    take_values(next, rest_lines, spec, ctx, acc)
  end

  defp take_values([], [], _spec, {element, offset, row, name}, _acc) do
    {:error,
     Error.new(:truncated,
       offset: offset,
       element: element,
       row: row,
       property: name,
       detail: "ASCII list ended early"
     )}
  end

  defp take_values([token | tokens], rest_lines, {type, remaining}, ctx, acc) do
    {element, offset, row, name} = ctx

    with {:ok, value} <- parse_token(token, type, element, offset, row, name) do
      take_values(tokens, rest_lines, {type, remaining - 1}, ctx, [value | acc])
    end
  end

  defp parse_token(token, type, element, offset, row_index, name) do
    case Types.parse_ascii(token, type) do
      {:ok, value} ->
        {:ok, value}

      :error ->
        {:error,
         Error.new(:bad_value,
           offset: offset,
           element: element,
           row: row_index,
           property: name,
           detail: "could not parse #{inspect(token)} as #{type}"
         )}
    end
  end

  @doc """
  Decodes a fixed-width element into one packed binary per property.

  This is the path for large numeric elements such as Gaussian splats: it
  avoids materialising millions of boxed BEAM floats, and the result can be
  handed to `Nx.from_binary/2` without a copy.

  Output binaries are **little-endian regardless of the source file**, so
  callers get one predictable layout; big-endian input is byte-swapped during
  extraction.

  Returns `{:error, %Ply.Error{kind: :variable_width}}` for elements
  containing list properties, which have no columnar representation.

  `only` names the properties to extract; `nil` extracts all of them. Every
  property is still walked, because a column's offset depends on the widths of
  those before it — but the unwanted ones are never sliced, which is the whole
  saving on a splat file where three of sixty columns are wanted.
  """
  @spec columns(
          binary(),
          Element.t(),
          Types.endianness(),
          non_neg_integer(),
          MapSet.t(String.t()) | nil
        ) :: {:ok, %{String.t() => binary()}} | {:error, Error.t()}
  def columns(binary, element, endianness, base_offset, only \\ nil)

  def columns(binary, %Element{} = element, endianness, base_offset, only) do
    if Element.fixed_width?(element) do
      extract_columns(binary, element, endianness, base_offset, only)
    else
      {:error,
       Error.new(:variable_width,
         offset: base_offset,
         element: element.name,
         detail: "element contains a list property, which has no fixed columnar layout"
       )}
    end
  end

  defp extract_columns(binary, element, endianness, base_offset, only) do
    stride = element.record_size
    needed = stride * element.count

    if byte_size(binary) < needed do
      {:error,
       Error.new(:truncated,
         offset: base_offset + byte_size(binary),
         element: element.name,
         detail:
           "needed #{needed} bytes for #{element.count} rows, #{byte_size(binary)} available"
       )}
    else
      {columns, _} =
        Enum.map_reduce(element.properties, 0, fn property, prop_offset ->
          {
            column_entry(binary, property, prop_offset, stride, element.count, endianness, only),
            prop_offset + Property.width(property)
          }
        end)

      {:ok, columns |> Enum.concat() |> Map.new()}
    end
  end

  # Returns a single-entry list, or an empty one for a property that was not
  # asked for. Every property is still walked so the running offset stays
  # right; only the slicing is skipped.
  defp column_entry(binary, property, prop_offset, stride, count, endianness, only) do
    if wanted?(property.name, only) do
      width = Property.width(property)
      [{property.name, slice_column(binary, prop_offset, width, stride, count, endianness)}]
    else
      []
    end
  end

  defp wanted?(_name, nil), do: true
  defp wanted?(name, only), do: MapSet.member?(only, name)

  defp slice_column(binary, prop_offset, width, stride, count, endianness) do
    swap? = endianness == :big and width > 1

    0..(count - 1)//1
    |> Enum.reduce([], fn row, acc ->
      chunk = :binary.part(binary, row * stride + prop_offset, width)
      [maybe_swap(chunk, swap?) | acc]
    end)
    |> Enum.reverse()
    |> IO.iodata_to_binary()
  end

  defp maybe_swap(chunk, false), do: chunk
  defp maybe_swap(<<a, b>>, true), do: <<b, a>>
  defp maybe_swap(<<a, b, c, d>>, true), do: <<d, c, b, a>>
  defp maybe_swap(<<a, b, c, d, e, f, g, h>>, true), do: <<h, g, f, e, d, c, b, a>>

  @doc """
  The flat `{name, type}` layout used to drive row decoding.

  Derived once per element and reused for every row.
  """
  @spec layout(Element.t()) :: [{String.t(), Property.kind()}]
  def layout(%Element{properties: properties}) do
    Enum.map(properties, fn %Property{name: name, type: type} -> {name, type} end)
  end
end
