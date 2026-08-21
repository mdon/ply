defmodule Ply.Decoder do
  @moduledoc """
  Decodes element rows from a PLY body.

  Row decoding is driven by a *layout* — a flat list of
  `{name, type_or_list_spec}` derived once from the element and reused for
  every row. Re-deriving it per row is the difference between one pass over
  a few dozen properties and one pass per row over millions.

  Loops thread the remaining binary as the **first** argument of a
  tail-recursive function, which keeps the BEAM's match-context
  optimisation alive; splitting the binary up front (for example with
  `:erlang.split_binary/2`) discards it and reintroduces copying.
  """

  alias Ply.{Element, Error, Property, Types}

  @typedoc "A decoded row: property name to value (or list of values)."
  @type row :: %{String.t() => Types.value() | [Types.value()]}

  @doc """
  Decodes `count` rows of `element` from the front of a binary body.

  Returns the rows, the unconsumed remainder, and the absolute byte offset
  reached — the offset is threaded through so errors can report where in
  the file they occurred rather than where in the chunk.
  """
  @spec decode_rows(binary(), Element.t(), Types.endianness(), non_neg_integer(), keyword()) ::
          {:ok, [row()], binary(), non_neg_integer()} | {:error, Error.t()}
  def decode_rows(binary, %Element{} = element, endianness, base_offset, opts \\ []) do
    count = Keyword.get(opts, :count, element.count)
    layout = layout(element)

    decode_rows_loop(binary, layout, endianness, count, base_offset, element.name, 0, [])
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
        value_size = Types.size(value_type)
        needed = count * value_size

        cond do
          not is_integer(count) or count < 0 ->
            {:error,
             Error.new(:invalid_list_count,
               offset: offset,
               element: element,
               row: row_index,
               property: name,
               detail: "count decoded as #{inspect(count)}"
             )}

          byte_size(rest) < needed ->
            {:error,
             Error.new(:invalid_list_count,
               offset: offset + count_size,
               element: element,
               row: row_index,
               property: name,
               detail: "list of #{count} needs #{needed} bytes, #{byte_size(rest)} remain"
             )}

          true ->
            <<values_bin::binary-size(needed), rest::binary>> = rest
            values = decode_packed(values_bin, value_type, endian, count, [])
            offset = offset + count_size + needed

            decode_row(
              rest,
              layout,
              endian,
              offset,
              element,
              row_index,
              Map.put(acc, name, values)
            )
        end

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

  defp decode_packed(_bin, _type, _endian, 0, acc), do: Enum.reverse(acc)

  defp decode_packed(bin, type, endian, remaining, acc) do
    size = Types.size(type)
    <<value_bin::binary-size(size), rest::binary>> = bin

    decode_packed(rest, type, endian, remaining - 1, [
      Types.decode_scalar(value_bin, type, endian) | acc
    ])
  end

  @doc """
  Decodes rows from ASCII text.

  Values are whitespace-separated; a list property consumes a count
  followed by that many values. Rows may span lines in principle, so
  parsing is driven by the layout rather than by line boundaries.
  """
  @spec decode_ascii(binary(), Element.t(), non_neg_integer(), keyword()) ::
          {:ok, [row()], binary()} | {:error, Error.t()}
  def decode_ascii(text, %Element{} = element, base_offset, opts \\ []) do
    count = Keyword.get(opts, :count, element.count)
    layout = layout(element)
    tokens = tokenize(text)

    decode_ascii_loop(tokens, layout, count, element.name, base_offset, 0, [])
  end

  defp decode_ascii_loop(tokens, _layout, 0, _element, _offset, _row_index, acc) do
    {:ok, Enum.reverse(acc), rebuild(tokens)}
  end

  defp decode_ascii_loop(tokens, layout, remaining, element, offset, row_index, acc) do
    case decode_ascii_row(tokens, layout, element, offset, row_index, %{}) do
      {:ok, row, tokens} ->
        decode_ascii_loop(tokens, layout, remaining - 1, element, offset, row_index + 1, [
          row | acc
        ])

      {:error, _} = error ->
        error
    end
  end

  defp decode_ascii_row(tokens, [], _element, _offset, _row_index, acc), do: {:ok, acc, tokens}

  defp decode_ascii_row([], _layout, element, offset, row_index, _acc) do
    {:error,
     Error.new(:truncated,
       offset: offset,
       element: element,
       row: row_index,
       detail: "ASCII data ended before the declared row count"
     )}
  end

  defp decode_ascii_row(
         [token | tokens],
         [{name, {:list, count_type, value_type}} | layout],
         element,
         offset,
         row_index,
         acc
       ) do
    with {:ok, count} <- parse_token(token, count_type, element, offset, row_index, name),
         {:ok, values, tokens} <-
           take_ascii_values(tokens, value_type, count, element, offset, row_index, name, []) do
      decode_ascii_row(tokens, layout, element, offset, row_index, Map.put(acc, name, values))
    end
  end

  defp decode_ascii_row(
         [token | tokens],
         [{name, type} | layout],
         element,
         offset,
         row_index,
         acc
       ) do
    with {:ok, value} <- parse_token(token, type, element, offset, row_index, name) do
      decode_ascii_row(tokens, layout, element, offset, row_index, Map.put(acc, name, value))
    end
  end

  defp take_ascii_values(tokens, _type, 0, _element, _offset, _row_index, _name, acc) do
    {:ok, Enum.reverse(acc), tokens}
  end

  defp take_ascii_values([], _type, _remaining, element, offset, row_index, name, _acc) do
    {:error,
     Error.new(:truncated,
       offset: offset,
       element: element,
       row: row_index,
       property: name,
       detail: "ASCII list ended early"
     )}
  end

  defp take_ascii_values([token | tokens], type, remaining, element, offset, row_index, name, acc) do
    with {:ok, value} <- parse_token(token, type, element, offset, row_index, name) do
      take_ascii_values(tokens, type, remaining - 1, element, offset, row_index, name, [
        value | acc
      ])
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

  defp tokenize(text) do
    text
    |> String.split(~r/\s+/, trim: true)
  end

  # ASCII parsing consumes tokens, so the "remainder" is only meaningful
  # as the untouched tail; callers that need byte-exact remainders should
  # use the binary path.
  defp rebuild(tokens), do: Enum.join(tokens, " ")

  @doc """
  Decodes a fixed-width element into one packed binary per property.

  This is the path for large numeric elements such as Gaussian splats: it
  avoids materialising millions of boxed BEAM floats, and the result can
  be handed to `Nx.from_binary/2` without a copy.

  Output binaries are **little-endian regardless of the source file**, so
  callers get one predictable layout; big-endian inputs are byte-swapped
  during extraction.

  Returns `{:error, %Ply.Error{kind: :variable_width}}` for elements
  containing list properties, which have no columnar representation.
  """
  @spec columns(binary(), Element.t(), Types.endianness(), non_neg_integer()) ::
          {:ok, %{String.t() => binary()}} | {:error, Error.t()}
  def columns(binary, %Element{} = element, endianness, base_offset) do
    if Element.fixed_width?(element) do
      extract_columns(binary, element, endianness, base_offset)
    else
      {:error,
       Error.new(:variable_width,
         offset: base_offset,
         element: element.name,
         detail: "element contains a list property, which has no fixed columnar layout"
       )}
    end
  end

  defp extract_columns(binary, element, endianness, base_offset) do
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
          width = Property.width(property)

          column =
            slice_column(
              binary,
              prop_offset,
              width,
              stride,
              element.count,
              property.type,
              endianness
            )

          {{property.name, column}, prop_offset + width}
        end)

      {:ok, Map.new(columns)}
    end
  end

  defp slice_column(binary, prop_offset, width, stride, count, type, endianness) do
    swap? = endianness == :big and width > 1

    0..(count - 1)//1
    |> Enum.reduce([], fn row, acc ->
      chunk = :binary.part(binary, row * stride + prop_offset, width)
      # `:binary.part/2` yields a sub-binary that pins the whole body, so
      # each field is copied out; the copies are tiny and the parent is
      # released once the caller drops the source binary.
      chunk = :binary.copy(chunk)
      [maybe_swap(chunk, swap?, type) | acc]
    end)
    |> Enum.reverse()
    |> IO.iodata_to_binary()
  end

  defp maybe_swap(chunk, false, _type), do: chunk

  defp maybe_swap(chunk, true, _type) do
    chunk |> :binary.bin_to_list() |> Enum.reverse() |> :binary.list_to_bin()
  end

  @doc """
  The flat `{name, type}` layout used to drive row decoding.

  Derived once per element and reused for every row.
  """
  @spec layout(Element.t()) :: [{String.t(), Property.kind()}]
  def layout(%Element{properties: properties}) do
    Enum.map(properties, fn %Property{name: name, type: type} -> {name, type} end)
  end
end
