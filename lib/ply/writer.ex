defmodule Ply.Writer do
  @moduledoc """
  Writes PLY files.

  Rows are accumulated as iodata and handed to the file in batches. Building
  output by appending binaries (`acc <> row`) copies the whole accumulator on
  every row, turning a linear write into a quadratic one; iodata avoids that.

  Element data is written in the header's declared order, and each row is
  serialised in property order — that order *is* the on-disk layout.

  ## Values are validated before they are encoded

  Binary encoding silently truncates: `300` written as `uchar` becomes `44`,
  a float too large for `float32` becomes infinity, and a 256-item list with a
  `uchar` count writes a length of zero — which then reads back as an empty
  list through this library's own reader, losing the data without ever
  reporting an error. Every value is therefore range-checked first, and a
  violation returns `{:error, %Ply.Error{}}` naming the row and property.

  ## Writing is atomic

  Output goes to a temporary file in the destination directory and is renamed
  into place only after every row has been written and the declared counts
  verified. A validation failure part-way through would otherwise leave a
  truncated file with a header that lies about its contents — and would
  destroy an existing valid file at that path.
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
    tmp_path = temp_path(path)

    case File.open(tmp_path, [:write, :binary, :raw]) do
      {:ok, fd} ->
        # An exception from user data — a row that is not a map, an
        # enumerable that raises — must not leave the temporary file behind,
        # so cleanup happens on the raising path too and the error is
        # re-raised unchanged.
        result =
          try do
            with :ok <- :file.write(fd, Header.to_iodata(header)) do
              write_elements(fd, header, data)
            end
          rescue
            exception ->
              :file.close(fd)
              File.rm(tmp_path)
              reraise exception, __STACKTRACE__
          catch
            kind, reason ->
              :file.close(fd)
              File.rm(tmp_path)
              :erlang.raise(kind, reason, __STACKTRACE__)
          else
            result ->
              :file.close(fd)
              result
          end

        finalize(result, tmp_path, path)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp temp_path(path) do
    unique = :erlang.unique_integer([:positive])
    Path.join(Path.dirname(path), ".#{Path.basename(path)}.#{unique}.tmp")
  end

  defp finalize(:ok, tmp_path, path) do
    case File.rename(tmp_path, path) do
      :ok ->
        :ok

      {:error, reason} ->
        File.rm(tmp_path)
        {:error, reason}
    end
  end

  defp finalize({:error, _} = error, tmp_path, _path) do
    File.rm(tmp_path)
    error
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

    # Take one more than declared so a surplus is detected without walking an
    # arbitrarily long — or infinite — enumerable to its end.
    rows
    |> Stream.take(element.count + 1)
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

  defp verify_count(written, %Element{count: count}) when written == count, do: :ok

  defp verify_count(written, %Element{count: count, name: name}) do
    described = if written > count, do: "at least #{written}", else: "#{written}"

    {:error,
     Error.new(:count_mismatch,
       element: name,
       detail: "header declares #{count} rows but #{described} were supplied"
     )}
  end

  defp encode_batch(batch, element, endianness, ascii?, written) do
    batch
    |> Enum.reduce_while({:ok, [], written}, fn row, {:ok, acc, written} ->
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
          {:error, detail} -> {:halt, invalid(element_name, property.name, row_index, detail)}
        end

      :error ->
        {:halt, invalid(element_name, property.name, row_index, "row is missing this property")}
    end
  end

  # Values are accumulated one per property and joined here, rather than each
  # carrying its own separator — a leading separator is invisible in nested
  # iodata and survives naive trimming.
  defp finish_row(values, true), do: [Enum.intersperse(values, " "), ?\n]
  defp finish_row(values, false), do: values

  defp invalid(element, property, row, detail) do
    {:error,
     Error.new(:bad_value, element: element, property: property, row: row, detail: detail)}
  end

  defp encode_value(values, %Property{type: {:list, count_type, value_type}}, endianness, ascii?)
       when is_list(values) do
    count = length(values)

    with :ok <- check_list_length(count, count_type),
         :ok <- check_all(values, value_type) do
      if ascii? do
        # A list occupies several whitespace-separated tokens: the count,
        # then its values.
        {:ok,
         Enum.intersperse([Integer.to_string(count) | Enum.map(values, &ascii_value/1)], " ")}
      else
        encoded = Enum.map(values, &Types.encode_scalar(&1, value_type, endianness))
        {:ok, [Types.encode_scalar(count, count_type, endianness) | encoded]}
      end
    end
  end

  defp encode_value(_value, %Property{type: {:list, _, _}}, _endianness, _ascii?) do
    {:error, "expected a list"}
  end

  defp encode_value(value, %Property{type: type}, endianness, ascii?) do
    with :ok <- Types.check(value, type) do
      if ascii? do
        {:ok, ascii_value(value)}
      else
        {:ok, Types.encode_scalar(value, type, endianness)}
      end
    end
  end

  # A length that overflows its count type is the most damaging possible
  # write: 256 items with a `uchar` count writes a length of zero, and the
  # reader then returns an empty list with no error at all.
  defp check_list_length(count, count_type) do
    case Types.check(count, count_type) do
      :ok ->
        :ok

      {:error, _} ->
        {:error,
         "list of #{count} items does not fit its count type #{count_type}; " <>
           "declare a wider count type in the header"}
    end
  end

  defp check_all(values, type) do
    Enum.reduce_while(values, :ok, fn value, :ok ->
      case Types.check(value, type) do
        :ok -> {:cont, :ok}
        {:error, detail} -> {:halt, {:error, "list value invalid: #{detail}"}}
      end
    end)
  end

  defp ascii_value(:nan), do: "nan"
  defp ascii_value(:infinity), do: "inf"
  defp ascii_value(:neg_infinity), do: "-inf"
  defp ascii_value(value) when is_integer(value), do: Integer.to_string(value)
  defp ascii_value(value) when is_float(value), do: :erlang.float_to_binary(value, [:short])
end
