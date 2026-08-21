defmodule Ply do
  @moduledoc """
  Reader and writer for the PLY (Stanford Polygon) 3D format.

  PLY stores named, counted *elements* — typically `vertex` and `face` — each
  with a declared property schema. The header is always ASCII; the body is
  ASCII, binary little-endian, or binary big-endian.

  ## Choosing a function

  PLY spans two workloads that want opposite handling, so the API splits along
  that line rather than pretending one call fits both:

      Ply.info/1       header only — cheap and safe on any file, any size
      Ply.read/2       everything, as maps — for meshes and ordinary files
      Ply.stream!/3    one element, lazily — for files too large to hold
      Ply.columns!/3   packed binaries per property — for large numeric data
      Ply.write/4      write a header plus rows

  A mesh is kilobytes and wants `read/2`. A Gaussian-splat capture is 62
  float32 per vertex — 248 bytes each, so a gigabyte file holds about 4.2
  million rows and 260 million values — and wants `stream!/3` or `columns!/3`.

  ## Sources

  A plain string is **always a filesystem path**. To read bytes you already
  hold, wrap them: `{:binary, contents}`. PLY files begin with the letters
  `ply`, and so do plenty of paths (`plymouth.ply`), so guessing between the
  two silently opens the wrong thing.

      Ply.info("model.ply")                 # reads the file
      Ply.info({:binary, contents})         # reads what you pass

  ## Examples

      # What's in this file?
      {:ok, header} = Ply.info("model.ply")
      Enum.map(header.elements, & &1.name)
      #=> ["vertex", "face"]

      # Read a mesh
      {:ok, ply} = Ply.read("model.ply")
      hd(ply.elements["vertex"])
      #=> %{"x" => 0.0, "y" => 0.0, "z" => 0.0}

      # Walk a large file without loading it
      "capture.ply"
      |> Ply.stream!("vertex")
      |> Stream.reject(&(&1["opacity"] == :nan))
      |> Enum.count()

  ## Non-finite floats

  BEAM floats cannot represent IEEE NaN or infinity, and real captures contain
  both. Rather than crashing, those values decode to the atoms `:nan`,
  `:infinity`, and `:neg_infinity`.

  Numeric code must expect them, and comparison operators will not do what you
  want: BEAM term ordering places every number below every atom, so `:nan > 0.5`
  is `true`. Filter with `Ply.finite?/1` rather than relying on comparisons.

  ## Errors

  Reading functions return `{:ok, _} | {:error, %Ply.Error{}}`; the bang
  variants raise instead. Errors carry the byte offset, element, row, and
  property, because "malformed float" is not an actionable report on a
  gigabyte file.

  `stream!/3` raises **during enumeration** — a lazy stream has no way to hand
  back an error tuple once it has started producing rows.
  """

  alias Ply.{Decoder, Element, Error, Header}

  @enforce_keys [:header]
  defstruct [:header, elements: %{}]

  @typedoc "A decoded row: property name to value (or list of values)."
  @type row :: Decoder.row()

  @typedoc "A decoded file: its header, and each element's rows by name."
  @type t :: %__MODULE__{header: Header.t(), elements: %{String.t() => [row()]}}

  @typedoc """
  A filesystem path, or `{:binary, contents}` for bytes already in memory.
  """
  @type source :: Path.t() | {:binary, binary()}

  # Enough for any sane header; a file whose header exceeds this is either
  # corrupt or hostile, and reading it all would be the bug.
  @header_probe_bytes 1_048_576

  @doc """
  Whether a decoded value is an ordinary finite number.

  Non-finite floats decode to atoms, and comparing an atom against a number
  does not raise in Elixir — it returns a confident wrong answer, since every
  number sorts below every atom. This is the guard to use instead.

      iex> Ply.finite?(1.5)
      true

      iex> Ply.finite?(:nan)
      false
  """
  @spec finite?(term()) :: boolean()
  def finite?(value), do: is_number(value)

  @doc """
  Reads only the header.

  Cheap and safe on any file: at most #{@header_probe_bytes} bytes are read
  regardless of file size.

      {:ok, header} = Ply.info("capture.ply")
      header.format       #=> :binary_little_endian
      header.data_offset  #=> 411
  """
  @spec info(source()) :: {:ok, Header.t()} | {:error, Error.t()}
  def info(source) do
    with {:ok, probe} <- read_probe(source) do
      # A probe that filled the buffer may have been cut mid-line, so the
      # parser must not treat an unterminated `end_header` as complete.
      Header.parse(probe, complete?: byte_size(probe) < @header_probe_bytes)
    end
  end

  @doc "Same as `info/1`, raising on error."
  @spec info!(source()) :: Header.t()
  def info!(source), do: unwrap(info(source))

  @doc """
  Reads an entire file into memory.

  Suitable for meshes and ordinary files. For very large numeric elements,
  prefer `stream!/3` or `columns!/3` — see the module docs.

  ## Options

    * `:only` — element names to decode. Others are skipped without building
      their rows, though variable-width elements must still be walked because
      PLY has no offset table. Unknown names are an error rather than a
      silently empty result.

  ## Examples

      {:ok, ply} = Ply.read("cube.ply", only: ["vertex"])
      length(ply.elements["vertex"])
      #=> 8
  """
  @spec read(source(), keyword()) :: {:ok, t()} | {:error, Error.t()}
  def read(source, opts \\ []) do
    with {:ok, binary} <- read_all(source),
         {:ok, header} <- Header.parse(binary),
         {:ok, only} <- validate_only(header, opts[:only]),
         {:ok, elements} <- decode_elements(binary, header, only) do
      {:ok, %__MODULE__{header: header, elements: elements}}
    end
  end

  @doc "Same as `read/2`, raising on error."
  @spec read!(source(), keyword()) :: t()
  def read!(source, opts \\ []), do: unwrap(read(source, opts))

  @doc """
  Streams one element's rows lazily.

  Binary files are read incrementally: only `:chunk_size` rows are held at a
  time, and the file is opened once and closed when enumeration ends. Reaching
  element *N* requires knowing where it starts, which is arithmetic when every
  preceding element is fixed width, and a sequential walk otherwise.

  Raises `Ply.Error` **during enumeration** rather than returning an error
  tuple, because a stream cannot signal failure once it has begun.

      "capture.ply"
      |> Ply.stream!("vertex")
      |> Stream.map(& &1["x"])
      |> Enum.take(10)
  """
  @spec stream!(source(), String.t(), keyword()) :: Enumerable.t()
  def stream!(source, element_name, opts \\ []) do
    chunk_size = Keyword.get(opts, :chunk_size, 4_096)

    unless is_integer(chunk_size) and chunk_size > 0 do
      raise ArgumentError, ":chunk_size must be a positive integer, got #{inspect(chunk_size)}"
    end

    Stream.resource(
      fn -> stream_open(source, element_name, chunk_size) end,
      &stream_next/1,
      &stream_close/1
    )
  end

  @doc """
  Decodes a fixed-width element into one packed binary per property.

  This is the path for large numeric data. Instead of millions of boxed floats
  it returns raw bytes per property, ready for `Nx.from_binary/2`:

      columns = Ply.columns!("capture.ply", "vertex")
      Nx.from_binary(columns["x"], :f32)

  Output is **little-endian regardless of the source file's byte order**, so
  consumers get one predictable layout.

  Raises for elements containing list properties — they have no columnar
  layout.

  ## Options

    * `:properties` — property names to extract. Others are skipped without
      building a binary for them. A Gaussian splat carries around sixty
      columns and a caller usually wants three, so this is the difference
      between a few megabytes and most of a gigabyte:

          Ply.columns!("capture.ply", "vertex", properties: ["x", "y", "z"])
  """
  @spec columns!(source(), String.t(), keyword()) :: %{String.t() => binary()}
  def columns!(source, element_name, opts \\ []), do: unwrap(columns(source, element_name, opts))

  @doc "Non-raising form of `columns!/3`."
  @spec columns(source(), String.t(), keyword()) ::
          {:ok, %{String.t() => binary()}} | {:error, Error.t()}
  def columns(source, element_name, opts \\ []) do
    with {:ok, binary} <- read_all(source),
         {:ok, header} <- Header.parse(binary),
         {:ok, element} <- fetch_element(header, element_name),
         {:ok, only} <- validate_properties(element, opts[:properties]),
         {:ok, rest, offset} <- locate_element(binary, header, element_name) do
      if Header.binary?(header) do
        Decoder.columns(rest, element, Header.endianness(header), offset, only)
      else
        pack_ascii_columns(rest, element, offset, only)
      end
    end
  end

  defp validate_properties(_element, nil), do: {:ok, nil}

  defp validate_properties(_element, names) when not is_list(names) do
    {:error,
     Error.new(:no_such_property,
       detail: ":properties expects a list of property names, got #{inspect(names)}"
     )}
  end

  # A misspelt property would otherwise come back as a silently absent key,
  # and a caller reaching for `columns["nx"]` on a file that spells it
  # `n_x` deserves to be told rather than handed a KeyError three frames later.
  defp validate_properties(element, names) do
    known = MapSet.new(element.properties, & &1.name)

    case Enum.reject(names, &MapSet.member?(known, &1)) do
      [] ->
        {:ok, MapSet.new(names)}

      missing ->
        {:error,
         Error.new(:no_such_property,
           element: element.name,
           detail:
             "requested via :properties: #{Enum.join(missing, ", ")} — " <>
               "#{element.name} has #{Enum.map_join(element.properties, ", ", & &1.name)}"
         )}
    end
  end

  @doc """
  Writes a PLY file.

  Takes an explicit header because PLY requires element counts and a property
  schema up front — neither can be inferred reliably from data (map key order
  is not a schema).

  `data` maps element names to their rows. Rows may be any Enumerable, so
  large writes can stream. Values are range-checked before encoding, and the
  file is written atomically: a validation failure leaves any existing file at
  `path` untouched.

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
  defdelegate write(path, header, data, opts \\ []), to: Ply.Writer

  # --- sources ---------------------------------------------------------

  defp unwrap({:ok, value}), do: value
  defp unwrap({:error, error}), do: raise(error)

  defp read_probe({:binary, contents}) when is_binary(contents) do
    {:ok, binary_part(contents, 0, min(byte_size(contents), @header_probe_bytes))}
  end

  defp read_probe(path) when is_binary(path) do
    case File.open(path, [:read, :binary, :raw]) do
      {:ok, fd} ->
        result = :file.pread(fd, 0, @header_probe_bytes)
        :file.close(fd)
        interpret_probe(result, path)

      {:error, reason} ->
        {:error, io_error(path, reason)}
    end
  end

  defp interpret_probe({:ok, probe}, _path), do: {:ok, probe}

  defp interpret_probe(:eof, path),
    do: {:error, Error.new(:not_ply, offset: 0, detail: "#{path} is empty")}

  defp interpret_probe({:error, reason}, path), do: {:error, io_error(path, reason)}

  defp read_all({:binary, contents}) when is_binary(contents), do: {:ok, contents}

  defp read_all(path) when is_binary(path) do
    case File.read(path) do
      {:ok, binary} -> {:ok, binary}
      {:error, reason} -> {:error, io_error(path, reason)}
    end
  end

  defp io_error(path, reason) do
    Error.new(:io_error, detail: "#{path}: #{:file.format_error(reason)}")
  end

  # --- element location ------------------------------------------------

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
  # Returns the element's data in the shape its decoder expects — raw bytes
  # for binary bodies, tokenised lines for ASCII — plus the byte offset.
  # Both branches must agree on that shape; returning text down one path and
  # tokens down the other is invisible until a caller hits the rarer branch.
  defp locate_element(binary, header, name) do
    case Header.element_offset(header, name) do
      {:ok, offset} when offset > byte_size(binary) ->
        # The offset is arithmetic over the header's declared counts, so a
        # file shorter than it claims produces a position past the end. Left
        # unchecked this surfaces as ArgumentError from binary_part/3.
        {:error,
         Error.new(:truncated,
           offset: byte_size(binary),
           element: name,
           detail:
             "the header places this element at byte #{offset}, " <>
               "but the file is only #{byte_size(binary)} bytes"
         )}

      {:ok, offset} ->
        rest = binary_part_from(binary, offset)
        {:ok, as_decoder_input(rest, header), offset}

      :variable ->
        walk_to_element(binary, header, name)

      :error ->
        {:error, Error.new(:no_such_element, element: name, detail: available(header))}
    end
  end

  defp as_decoder_input(rest, header) do
    if Header.binary?(header), do: rest, else: Decoder.tokenize(rest)
  end

  defp walk_to_element(binary, header, target) do
    endianness = Header.endianness(header) || :little
    body = binary_part_from(binary, header.data_offset)

    start =
      if Header.binary?(header),
        do: {:cont, body, header.data_offset},
        else: {:cont, Decoder.tokenize(body), header.data_offset}

    header.elements
    |> Enum.reduce_while(start, &walk_step(&1, &2, target, endianness, header))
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
    # ASCII rows have no fixed byte width even when the schema is fixed width,
    # so only binary files can skip by arithmetic.
    if Header.binary?(header) and Element.fixed_width?(element) do
      skip_bytes(rest, Element.byte_size(element), element, offset)
    else
      skip_by_decoding(rest, element, endianness, offset, header)
    end
  end

  defp skip_bytes(rest, size, element, offset) do
    if byte_size(rest) >= size do
      {:ok, binary_part(rest, size, byte_size(rest) - size), offset + size}
    else
      {:error,
       Error.new(:truncated,
         offset: offset + byte_size(rest),
         element: element.name,
         detail: "needed #{size} bytes to skip this element, #{byte_size(rest)} remain"
       )}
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
        {:ok, _rows, lines} -> {:ok, lines, offset}
        {:error, _} = error -> error
      end
    end
  end

  defp binary_part_from(binary, offset) do
    binary_part(binary, offset, byte_size(binary) - offset)
  end

  # --- whole-file reading ----------------------------------------------

  defp validate_only(_header, nil), do: {:ok, nil}

  defp validate_only(_header, only) when not is_list(only) do
    {:error,
     Error.new(:no_such_element,
       detail: ":only expects a list of element names, got #{inspect(only)}"
     )}
  end

  defp validate_only(header, only) when is_list(only) do
    case Enum.reject(only, &match?({:ok, _}, Header.element(header, &1))) do
      [] ->
        {:ok, only}

      unknown ->
        {:error,
         Error.new(:no_such_element,
           element: hd(unknown),
           detail: "requested via :only — " <> available(header)
         )}
    end
  end

  defp decode_elements(binary, header, only) do
    body = binary_part_from(binary, header.data_offset)
    endianness = Header.endianness(header) || :little

    if Header.binary?(header) do
      decode_all(body, header.elements, endianness, header.data_offset, only, header, %{})
    else
      decode_all(
        Decoder.tokenize(body),
        header.elements,
        endianness,
        header.data_offset,
        only,
        header,
        %{}
      )
    end
  end

  defp decode_all(rest, [], _endian, offset, _only, header, acc) do
    with :ok <- check_no_trailing_data(rest, offset, header), do: {:ok, acc}
  end

  defp decode_all(rest, [element | elements], endian, offset, only, header, acc) do
    if wanted?(element.name, only) do
      case decode_one(rest, element, endian, offset, header) do
        {:ok, rows, rest, offset} ->
          decode_all(
            rest,
            elements,
            endian,
            offset,
            only,
            header,
            Map.put(acc, element.name, rows)
          )

        {:error, _} = error ->
          error
      end
    else
      case skip_element(rest, element, endian, offset, header) do
        {:ok, rest, offset} -> decode_all(rest, elements, endian, offset, only, header, acc)
        {:error, _} = error -> error
      end
    end
  end

  defp decode_one(rest, element, endian, offset, header) do
    if Header.binary?(header) do
      Decoder.decode_rows(rest, element, endian, offset)
    else
      case Decoder.decode_ascii(rest, element, offset) do
        {:ok, rows, lines} -> {:ok, rows, lines, offset}
        {:error, _} = error -> error
      end
    end
  end

  # Data past the last declared element means the header and the body
  # disagree. Ignoring it is what lets a corrupt file read back cleanly.
  defp check_no_trailing_data(rest, offset, header) do
    leftover =
      if Header.binary?(header) do
        byte_size(rest)
      else
        rest |> List.flatten() |> length()
      end

    if leftover == 0 do
      :ok
    else
      unit = if Header.binary?(header), do: "byte(s)", else: "value(s)"

      {:error,
       Error.new(:trailing_data,
         offset: offset,
         detail: "#{leftover} #{unit} remain after the last declared element"
       )}
    end
  end

  defp wanted?(_name, nil), do: true
  defp wanted?(name, only), do: name in only

  # ASCII has no packed representation to slice, so the rows are decoded and
  # then packed. The result is identical; only the speed advantage is absent,
  # which is inherent to the format rather than a gap in the implementation.
  defp pack_ascii_columns(lines, element, offset, only) do
    if Element.fixed_width?(element) do
      case Decoder.decode_ascii(lines, element, offset) do
        {:ok, rows, _rest} -> {:ok, pack_rows(rows, element, only)}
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

  defp pack_rows(rows, element, only) do
    element.properties
    |> Enum.filter(&selected?(&1.name, only))
    |> Map.new(fn property ->
      packed =
        rows
        |> Enum.map(
          &Ply.Types.encode_scalar(Map.fetch!(&1, property.name), property.type, :little)
        )
        |> IO.iodata_to_binary()

      {property.name, packed}
    end)
  end

  defp selected?(_name, nil), do: true
  defp selected?(name, only), do: MapSet.member?(only, name)

  # --- streaming -------------------------------------------------------

  defp stream_open(source, element_name, chunk_size) do
    header = info!(source)
    element = unwrap(fetch_element(header, element_name))

    base = %{
      header: header,
      element: element,
      endianness: Header.endianness(header) || :little,
      chunk_size: chunk_size,
      remaining: element.count,
      row: 0,
      fd: nil
    }

    offset = Header.element_offset(header, element_name)

    if Header.binary?(header) and Element.fixed_width?(element) and match?({:ok, _}, offset) do
      # The common case, and the only one that can stream without reading what
      # comes before: a known start offset and a known row size mean each pull
      # is one `pread` of exactly the bytes it needs.
      {:ok, start} = offset
      Map.merge(base, %{mode: :pread, fd: open!(source), offset: start})
    else
      # ASCII, a variable-width element, or a variable-width predecessor. The
      # preceding data has to be read to find where this element starts, and
      # rows have no fixed size to seek by.
      binary = unwrap(read_all(source))
      {rest, offset} = unwrap_pair(locate_element(binary, header, element_name))
      Map.merge(base, %{mode: :in_memory, rest: rest, offset: offset})
    end
  end

  defp unwrap_pair({:ok, rest, offset}), do: {rest, offset}
  defp unwrap_pair({:error, error}), do: raise(error)

  defp open!({:binary, contents}), do: {:memory, contents}

  defp open!(path) do
    case File.open(path, [:read, :binary, :raw, {:read_ahead, 262_144}]) do
      {:ok, fd} -> fd
      {:error, reason} -> raise io_error(path, reason)
    end
  end

  # A file opened with `:raw` is a `{:file_descriptor, :prim_file, _}` tuple —
  # neither a pid nor a port — so guarding on those never fired and every
  # stream leaked its descriptor until the VM hit :emfile.
  defp stream_close(%{fd: nil}), do: :ok
  defp stream_close(%{fd: {:memory, _}}), do: :ok
  defp stream_close(%{fd: fd}), do: close_quietly(fd)
  defp stream_close(_state), do: :ok

  defp close_quietly(fd) do
    _ = :file.close(fd)
    :ok
  end

  defp stream_next(%{remaining: 0} = state), do: {:halt, state}

  defp stream_next(%{mode: :pread} = state) do
    take = min(state.chunk_size, state.remaining)
    bytes = state.element.record_size * take
    chunk = read_at(state, state.offset, bytes)

    result =
      Decoder.decode_rows(chunk, state.element, state.endianness, state.offset,
        count: take,
        first_row: state.row
      )

    case result do
      {:ok, rows, _rest, offset} ->
        {rows,
         %{state | offset: offset, remaining: state.remaining - take, row: state.row + take}}

      {:error, error} ->
        stream_close(state)
        raise error
    end
  end

  defp stream_next(%{mode: :in_memory} = state) do
    take = min(state.chunk_size, state.remaining)

    result =
      if Header.binary?(state.header) do
        Decoder.decode_rows(state.rest, state.element, state.endianness, state.offset,
          count: take,
          first_row: state.row
        )
      else
        case Decoder.decode_ascii(state.rest, state.element, state.offset,
               count: take,
               first_row: state.row
             ) do
          {:ok, rows, lines} -> {:ok, rows, lines, state.offset}
          other -> other
        end
      end

    emit(result, state, take)
  end

  defp emit({:ok, rows, rest, offset}, %{mode: :in_memory} = state, take) do
    {rows,
     %{
       state
       | rest: rest,
         offset: offset,
         remaining: state.remaining - take,
         row: state.row + take
     }}
  end

  defp emit({:error, error}, state, _take) do
    stream_close(state)
    raise error
  end

  defp read_at(%{fd: {:memory, contents}}, offset, want) do
    # `binary_part/3` is badarg once offset passes the end, so the offset is
    # clamped and a short read is returned — the same shape `:file.pread/3`
    # gives at EOF, so both paths fail identically downstream.
    if offset >= byte_size(contents) do
      <<>>
    else
      binary_part(contents, offset, min(want, byte_size(contents) - offset))
    end
  end

  defp read_at(%{fd: fd}, offset, want) do
    case :file.pread(fd, offset, want) do
      {:ok, data} -> data
      :eof -> <<>>
      {:error, reason} -> raise Error.new(:io_error, detail: inspect(reason))
    end
  end
end
