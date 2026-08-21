defmodule Ply do
  @moduledoc """
  Reader and writer for the PLY (Stanford Polygon) 3D format.

  PLY stores named, counted *elements* — typically `vertex` and `face` —
  each with a declared property schema. The header is always ASCII; the
  body is ASCII, binary little-endian, or binary big-endian.

  ## Choosing a function

  PLY spans two workloads that want opposite handling, so the API splits
  along that line rather than pretending one call fits both:

      Ply.info/1       header only — cheap and safe on any file, any size
      Ply.read/2       everything, as maps — for meshes and ordinary files
      Ply.stream!/3    one element, lazily — for files too large to hold
      Ply.columns!/3   packed binaries per property — for large numeric data
      Ply.write/4      write a header plus rows

  A mesh is kilobytes and wants `read/2`. A Gaussian-splat capture is
  62 float32 per vertex — 248 bytes each, so a gigabyte file holds about
  4.2 million rows and 260 million values — and wants `stream!/3` or
  `columns!/3`. Calling `read/2` on one will not fail; it will just try to
  build 260 million boxed floats.

  ## Examples

      # What's in this file?
      {:ok, header} = Ply.info("model.ply")
      Enum.map(header.elements, & &1.name)
      #=> ["vertex", "face"]

      # Read a mesh
      {:ok, ply} = Ply.read("model.ply")
      ply["vertex"] |> hd()
      #=> %{"x" => 0.0, "y" => 0.0, "z" => 0.0}

      # Walk a large file without loading it
      "capture.ply"
      |> Ply.stream!("vertex")
      |> Stream.filter(&(&1["opacity"] > 0.5))
      |> Enum.count()

  ## Non-finite floats

  BEAM floats cannot represent IEEE NaN or infinity, and real captures
  contain both. Rather than crashing, those values decode to the atoms
  `:nan`, `:infinity`, and `:neg_infinity`. Numeric code should expect
  them — filtering NaN is usually the first thing a splat pipeline does.

  ## Errors

  Reading functions return `{:ok, _} | {:error, %Ply.Error{}}`; the bang
  variants raise instead. Errors carry the byte offset, element, row, and
  property, because "malformed float" is not an actionable report on a
  gigabyte file.

  `stream!/3` raises **during enumeration** — a lazy stream has no way to
  hand back an error tuple once it has started producing rows.
  """

  alias Ply.{Decoder, Element, Error, Header, Types}

  @typedoc "A decoded row: property name to value (or list of values)."
  @type row :: Decoder.row()

  @typedoc """
  Decoded file contents: element name to its rows, plus the header under
  `:__header__`.
  """
  @type t :: %{optional(String.t()) => [row()], optional(:__header__) => Header.t()}

  @typedoc "Anything readable: a path, or the file contents themselves."
  @type source :: Path.t() | binary()

  # Enough for any sane header; a file whose header exceeds this is either
  # corrupt or hostile, and reading it all would be the bug.
  @header_probe_bytes 1_048_576

  @doc """
  Reads only the header.

  Cheap and safe on any file: at most #{@header_probe_bytes} bytes are
  read regardless of file size.

      {:ok, header} = Ply.info("capture.ply")
      header.format       #=> :binary_little_endian
      header.data_offset  #=> 411
  """
  @spec info(source()) :: {:ok, Header.t()} | {:error, Error.t()}
  def info(source) do
    with {:ok, probe} <- read_probe(source) do
      Header.parse(probe)
    end
  end

  @doc """
  Same as `info/1`, raising on error.
  """
  @spec info!(source()) :: Header.t()
  def info!(source) do
    case info(source) do
      {:ok, header} -> header
      {:error, error} -> raise error
    end
  end

  @doc """
  Reads an entire file into memory.

  Suitable for meshes and ordinary files. For very large numeric elements,
  prefer `stream!/3` or `columns!/3` — see the module docs.

  ## Options

    * `:only` — element names to decode; others are skipped. Skipping still
      requires walking variable-width elements, since PLY has no offset table.

  ## Examples

      {:ok, ply} = Ply.read("cube.ply", only: ["vertex"])
      length(ply["vertex"])
      #=> 8
  """
  @spec read(source(), keyword()) :: {:ok, t()} | {:error, Error.t()}
  def read(source, opts \\ []) do
    with {:ok, binary} <- read_all(source),
         {:ok, header} <- Header.parse(binary) do
      only = opts[:only]
      body = binary_part_from(binary, header.data_offset)

      case decode_elements(body, header, only) do
        {:ok, decoded} -> {:ok, Map.put(decoded, :__header__, header)}
        {:error, _} = error -> error
      end
    end
  end

  @doc "Same as `read/2`, raising on error."
  @spec read!(source(), keyword()) :: t()
  def read!(source, opts \\ []) do
    case read(source, opts) do
      {:ok, ply} -> ply
      {:error, error} -> raise error
    end
  end

  @doc """
  Streams one element's rows lazily.

  Raises `Ply.Error` **during enumeration** rather than returning an error
  tuple, because a stream cannot signal failure once it has begun.

  Reaching element *N* requires walking everything before it, so this is
  only cheap when all preceding elements are fixed width. The usual mesh
  layout (fixed `vertex`, then variable `face`) satisfies that for
  `vertex` but not for anything after `face`.

      "capture.ply"
      |> Ply.stream!("vertex")
      |> Stream.map(& &1["x"])
      |> Enum.take(10)
  """
  @spec stream!(source(), String.t(), keyword()) :: Enumerable.t()
  def stream!(source, element_name, opts \\ []) do
    chunk_size = Keyword.get(opts, :chunk_size, 16_384)

    Stream.resource(
      fn -> stream_start(source, element_name) end,
      fn state -> stream_next(state, chunk_size) end,
      fn _ -> :ok end
    )
  end

  @doc """
  Decodes a fixed-width element into one packed binary per property.

  This is the path for large numeric data. Instead of millions of boxed
  floats it returns raw bytes per property, ready for `Nx.from_binary/2`:

      columns = Ply.columns!("capture.ply", "vertex")
      Nx.from_binary(columns["x"], :f32)

  Output is **little-endian regardless of the source file's byte order**,
  so consumers get one predictable layout.

  Raises for elements containing list properties — they have no columnar
  layout.
  """
  @spec columns!(source(), String.t(), keyword()) :: %{String.t() => binary()}
  def columns!(source, element_name, opts \\ []) do
    case columns(source, element_name, opts) do
      {:ok, columns} -> columns
      {:error, error} -> raise error
    end
  end

  @doc "Non-raising form of `columns!/3`."
  @spec columns(source(), String.t(), keyword()) ::
          {:ok, %{String.t() => binary()}} | {:error, Error.t()}
  def columns(source, element_name, _opts \\ []) do
    with {:ok, binary} <- read_all(source),
         {:ok, header} <- Header.parse(binary),
         {:ok, element} <- fetch_element(header, element_name),
         {:ok, rest, offset} <- locate_element(binary, header, element_name) do
      if Header.binary?(header) do
        Decoder.columns(rest, element, Header.endianness(header), offset)
      else
        pack_ascii_columns(rest, element, offset)
      end
    end
  end

  # ASCII has no packed representation to slice, so the rows are decoded and
  # then packed. The result is identical; only the speed advantage is absent,
  # which is inherent to the format rather than a gap in the implementation.
  defp pack_ascii_columns(text, element, offset) do
    if Element.fixed_width?(element) do
      case Decoder.decode_ascii(text, element, offset) do
        {:ok, rows, _rest} -> {:ok, pack_rows(rows, element)}
        {:error, _} = error -> error
      end
    else
      {:error,
       Error.new(:variable_width,
         offset: offset,
         element: element.name,
         detail: "element contains a list property, which has no fixed columnar layout"
       )}
    end
  end

  @doc """
  Writes a PLY file.

  Takes an explicit header because PLY requires element counts and a
  property schema up front — neither can be inferred reliably from data
  (map key order is not a schema).

  `data` maps element names to their rows. Rows may be any Enumerable, so
  large writes can stream.

      header = Ply.Header.build(:binary_little_endian, [
        Ply.Element.new("vertex", 2, [
          Ply.Property.scalar("x", :float32),
          Ply.Property.scalar("y", :float32)
        ])
      ])

      Ply.write("out.ply", header, %{"vertex" => [%{"x" => 1.0, "y" => 2.0}, ...]})
  """
  @spec write(Path.t(), Header.t(), %{String.t() => Enumerable.t()}, keyword()) ::
          :ok | {:error, Error.t() | File.posix()}
  def write(path, %Header{} = header, data, opts \\ []) do
    Ply.Writer.write(path, header, data, opts)
  end

  defp pack_rows(rows, element) do
    Map.new(element.properties, fn property ->
      packed =
        rows
        |> Enum.map(&Types.encode_scalar(Map.fetch!(&1, property.name), property.type, :little))
        |> IO.iodata_to_binary()

      {property.name, packed}
    end)
  end

  # --- internals -------------------------------------------------------

  defp read_probe(source) do
    if ply_binary?(source) do
      {:ok, binary_part(source, 0, min(byte_size(source), @header_probe_bytes))}
    else
      probe_file(source)
    end
  end

  defp probe_file(path) do
    case File.open(path, [:read, :binary, :raw]) do
      {:ok, fd} ->
        result = :file.pread(fd, 0, @header_probe_bytes)
        :file.close(fd)
        interpret_probe(result)

      {:error, reason} ->
        {:error, Error.new(:not_ply, detail: "could not open: #{inspect(reason)}")}
    end
  end

  defp interpret_probe({:ok, probe}), do: {:ok, probe}

  defp interpret_probe(:eof),
    do: {:error, Error.new(:not_ply, offset: 0, detail: "file is empty")}

  defp interpret_probe({:error, reason}),
    do: {:error, Error.new(:not_ply, detail: "could not read: #{inspect(reason)}")}

  defp read_all(source) do
    if ply_binary?(source) do
      {:ok, source}
    else
      case File.read(source) do
        {:ok, binary} ->
          {:ok, binary}

        {:error, reason} ->
          {:error, Error.new(:not_ply, detail: "could not read: #{inspect(reason)}")}
      end
    end
  end

  # A source is file *contents* rather than a path when it already starts
  # with the PLY magic number. Paths never do.
  defp ply_binary?(source) when is_binary(source) do
    match?(<<"ply", _::binary>>, source)
  end

  defp binary_part_from(binary, offset) do
    binary_part(binary, offset, byte_size(binary) - offset)
  end

  defp fetch_element(header, name) do
    case Header.element(header, name) do
      {:ok, element} -> {:ok, element}
      :error -> {:error, Error.new(:no_such_element, element: name, detail: available(header))}
    end
  end

  defp available(header) do
    "available: " <> Enum.map_join(header.elements, ", ", & &1.name)
  end

  # Positions an element's data, returning both the remaining input and the
  # byte offset. Binary files with fixed-width predecessors resolve
  # arithmetically; everything else — variable-width predecessors, and all
  # ASCII — has to read what comes before to find out where the target starts.
  #
  # The remainder is returned rather than re-sliced by the caller because
  # ASCII decoding consumes tokens, so there is no byte offset to slice at.
  @spec locate_element(binary(), Header.t(), String.t()) ::
          {:ok, binary(), non_neg_integer()} | {:error, Error.t()}
  defp locate_element(binary, header, name) do
    case Header.element_offset(header, name) do
      {:ok, offset} ->
        {:ok, binary_part_from(binary, offset), offset}

      :variable ->
        walk_to_element(binary, header, name)

      :error ->
        {:error, Error.new(:no_such_element, element: name, detail: available(header))}
    end
  end

  defp walk_to_element(binary, header, target) do
    endianness = Header.endianness(header) || :little
    body = binary_part_from(binary, header.data_offset)

    header.elements
    |> Enum.reduce_while(
      {:cont, body, header.data_offset},
      &walk_step(&1, &2, target, endianness, header)
    )
    |> case do
      {:ok, _rest, _offset} = ok ->
        ok

      {:cont, _, _} ->
        {:error, Error.new(:no_such_element, element: target, detail: available(header))}

      {:error, _} = error ->
        error
    end
  end

  defp walk_step(element, {:cont, rest, offset}, target, _endianness, _header)
       when element.name == target do
    {:halt, {:ok, rest, offset}}
  end

  defp walk_step(element, {:cont, rest, offset}, _target, endianness, header) do
    case skip_element(rest, element, endianness, offset, header) do
      {:ok, rest, offset} -> {:cont, {:cont, rest, offset}}
      {:error, _} = error -> {:halt, error}
    end
  end

  defp skip_element(rest, element, endianness, offset, header) do
    # ASCII rows have no fixed byte width even when the schema is fixed
    # width, so only binary files can skip by arithmetic.
    if Header.binary?(header) and Element.fixed_width?(element) do
      size = Element.byte_size(element)

      if byte_size(rest) >= size do
        {:ok, binary_part(rest, size, byte_size(rest) - size), offset + size}
      else
        {:error,
         Error.new(:truncated,
           offset: offset,
           element: element.name,
           detail: "cannot skip past end of data"
         )}
      end
    else
      skip_by_decoding(rest, element, endianness, offset, header)
    end
  end

  defp skip_by_decoding(rest, element, endianness, offset, header) do
    if Header.binary?(header) do
      case Decoder.decode_rows(rest, element, endianness, offset) do
        {:ok, _rows, rest, offset} -> {:ok, rest, offset}
        {:error, _} = error -> error
      end
    else
      # ASCII consumes tokens rather than bytes, so the offset stops being a
      # true byte position once text has been skipped. It is retained only as
      # a rough locator for error messages.
      case Decoder.decode_ascii(rest, element, offset) do
        {:ok, _rows, rest} -> {:ok, rest, offset}
        {:error, _} = error -> error
      end
    end
  end

  defp decode_elements(body, header, only) do
    endianness = Header.endianness(header) || :little

    if Header.binary?(header) do
      decode_binary_elements(body, header.elements, endianness, header.data_offset, only, %{})
    else
      decode_ascii_elements(body, header.elements, header.data_offset, only, %{})
    end
  end

  defp decode_binary_elements(_body, [], _endian, _offset, _only, acc), do: {:ok, acc}

  defp decode_binary_elements(body, [element | rest_elements], endian, offset, only, acc) do
    case Decoder.decode_rows(body, element, endian, offset) do
      {:ok, rows, rest, offset} ->
        acc = if wanted?(element.name, only), do: Map.put(acc, element.name, rows), else: acc
        decode_binary_elements(rest, rest_elements, endian, offset, only, acc)

      {:error, _} = error ->
        error
    end
  end

  defp decode_ascii_elements(_text, [], _offset, _only, acc), do: {:ok, acc}

  defp decode_ascii_elements(text, [element | rest_elements], offset, only, acc) do
    case Decoder.decode_ascii(text, element, offset) do
      {:ok, rows, rest} ->
        acc = if wanted?(element.name, only), do: Map.put(acc, element.name, rows), else: acc
        decode_ascii_elements(rest, rest_elements, offset, only, acc)

      {:error, _} = error ->
        error
    end
  end

  defp wanted?(_name, nil), do: true
  defp wanted?(name, only), do: name in only

  # --- streaming -------------------------------------------------------

  defp stream_start(source, element_name) do
    header = info!(source)

    element =
      case Header.element(header, element_name) do
        {:ok, element} ->
          element

        :error ->
          raise Error.new(:no_such_element, element: element_name, detail: available(header))
      end

    binary =
      case read_all(source) do
        {:ok, binary} -> binary
        {:error, error} -> raise error
      end

    {rest, offset} =
      case locate_element(binary, header, element_name) do
        {:ok, rest, offset} -> {rest, offset}
        {:error, error} -> raise error
      end

    %{
      header: header,
      element: element,
      rest: rest,
      offset: offset,
      remaining: element.count
    }
  end

  defp stream_next(%{remaining: 0}, _chunk_size), do: {:halt, :done}

  defp stream_next(state, chunk_size) do
    take = min(chunk_size, state.remaining)
    endianness = Header.endianness(state.header) || :little

    result =
      if Header.binary?(state.header) do
        Decoder.decode_rows(state.rest, state.element, endianness, state.offset, count: take)
      else
        case Decoder.decode_ascii(state.rest, state.element, state.offset, count: take) do
          {:ok, rows, rest} -> {:ok, rows, rest, state.offset}
          other -> other
        end
      end

    case result do
      {:ok, rows, rest, offset} ->
        {rows, %{state | rest: rest, offset: offset, remaining: state.remaining - take}}

      {:error, error} ->
        raise error
    end
  end
end
