defmodule Ply.Writer do
  @moduledoc """
  Writes PLY files.

  Rows are accumulated as iodata and handed to the file in batches.
  Building output by appending binaries (`acc <> row`) copies the whole
  accumulator on every row, which turns a linear write into a quadratic
  one; iodata avoids that entirely.

  Element data is written in the header's declared order, and each row is
  serialised in property order — that order *is* the on-disk layout.
  """

  alias Ply.{Element, Error, Header, Property, Types}

  @batch_rows 4_096

  @doc """
  Writes a header and its element data to `path`.

  `data` maps element names to Enumerables of rows, so a caller can stream
  millions of rows without materialising them.
  """
  @spec write(Path.t(), Header.t(), %{String.t() => Enumerable.t()}, keyword()) ::
          :ok | {:error, Error.t() | File.posix()}
  def write(path, %Header{} = header, data, _opts \\ []) do
    case File.open(path, [:write, :binary, :raw]) do
      {:ok, fd} ->
        try do
          with :ok <- :file.write(fd, Header.to_iodata(header)) do
            write_elements(fd, header, data)
          end
        after
          :file.close(fd)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp write_elements(fd, header, data) do
    endianness = Header.endianness(header) || :little

    Enum.reduce_while(header.elements, :ok, fn element, :ok ->
      rows = Map.get(data, element.name, [])

      case write_element(fd, element, rows, header, endianness) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp write_element(fd, %Element{} = element, rows, header, endianness) do
    ascii? = not Header.binary?(header)

    rows
    |> Stream.chunk_every(@batch_rows)
    |> Enum.reduce_while({:ok, 0}, &write_batch(&1, &2, fd, element, endianness, ascii?))
    |> case do
      {:ok, written} -> verify_count(written, element)
      {:error, _} = error -> error
    end
  end

  defp write_batch(batch, {:ok, written}, fd, element, endianness, ascii?) do
    case encode_batch(batch, element, endianness, ascii?, written) do
      {:ok, iodata, written} -> flush(fd, iodata, written)
      {:error, _} = error -> {:halt, error}
    end
  end

  defp flush(fd, iodata, written) do
    case :file.write(fd, iodata) do
      :ok -> {:cont, {:ok, written}}
      {:error, reason} -> {:halt, {:error, reason}}
    end
  end

  defp verify_count(written, %Element{count: count, name: name}) when written != count do
    {:error,
     Error.new(:truncated,
       element: name,
       detail: "header declares #{count} rows but #{written} were supplied"
     )}
  end

  defp verify_count(_written, _element), do: :ok

  defp encode_batch(batch, element, endianness, ascii?, written) do
    Enum.reduce_while(batch, {:ok, [], written}, fn row, {:ok, acc, written} ->
      case encode_row(row, element, endianness, ascii?, written) do
        {:ok, iodata} -> {:cont, {:ok, [acc, iodata], written + 1}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, iodata, written} -> {:ok, iodata, written}
      {:error, _} = error -> error
    end
  end

  defp encode_row(
         row,
         %Element{properties: properties, name: element_name},
         endianness,
         ascii?,
         row_index
       ) do
    properties
    |> Enum.reduce_while(
      {:ok, []},
      &encode_property(&1, &2, row, element_name, endianness, ascii?, row_index)
    )
    |> case do
      {:ok, encoded} -> {:ok, finish_row(Enum.reverse(encoded), ascii?)}
      {:error, _} = error -> error
    end
  end

  defp encode_property(property, {:ok, acc}, row, element_name, endianness, ascii?, row_index) do
    case Map.fetch(row, property.name) do
      {:ok, value} ->
        case encode_value(value, property, endianness, ascii?) do
          {:ok, encoded} -> {:cont, {:ok, [encoded | acc]}}
          {:error, detail} -> {:halt, missing(element_name, property.name, row_index, detail)}
        end

      :error ->
        {:halt, missing(element_name, property.name, row_index, "row is missing this property")}
    end
  end

  # Values are accumulated one per property and joined here, rather than each
  # carrying its own separator — a leading separator is invisible in nested
  # iodata and survives naive trimming.
  defp finish_row(values, true), do: [Enum.intersperse(values, " "), ?\n]
  defp finish_row(values, false), do: values

  defp missing(element, property, row, detail) do
    {:error,
     Error.new(:bad_value, element: element, property: property, row: row, detail: detail)}
  end

  defp encode_value(values, %Property{type: {:list, count_type, value_type}}, endianness, ascii?)
       when is_list(values) do
    count = length(values)

    if ascii? do
      # A list occupies several whitespace-separated tokens: the count,
      # then its values.
      {:ok, Enum.intersperse([Integer.to_string(count) | Enum.map(values, &ascii_value/1)], " ")}
    else
      encoded = Enum.map(values, &Types.encode_scalar(&1, value_type, endianness))
      {:ok, [Types.encode_scalar(count, count_type, endianness) | encoded]}
    end
  end

  defp encode_value(_value, %Property{type: {:list, _, _}}, _endianness, _ascii?) do
    {:error, "expected a list"}
  end

  defp encode_value(value, %Property{type: type}, endianness, ascii?) do
    if ascii? do
      {:ok, ascii_value(value)}
    else
      {:ok, Types.encode_scalar(value, type, endianness)}
    end
  end

  defp ascii_value(:nan), do: "nan"
  defp ascii_value(:infinity), do: "inf"
  defp ascii_value(:neg_infinity), do: "-inf"
  defp ascii_value(value) when is_integer(value), do: Integer.to_string(value)
  defp ascii_value(value) when is_float(value), do: :erlang.float_to_binary(value, [:short])
end
