defmodule Ply.Header do
  @moduledoc """
  The PLY header: format, elements, properties, and where the data begins.

  ## Line endings are the format's sharpest edge

  The header is text, the body may be binary, and the boundary between
  them is a line terminator. Files in the wild end header lines with LF,
  CRLF, or (rarely) a lone CR. Locating the end of the header by counting
  lines, or by searching for `"end_header\\n"`, leaves a stray `\\r` in
  front of the body on CRLF files — which shifts **every** binary field by
  one byte and produces plausible-looking garbage rather than an error.

  This parser therefore tracks the exact byte length of each terminator it
  consumes and reports `data_offset` as an absolute byte position. That
  offset is part of the public struct on purpose: it is the escape hatch
  for reading the body yourself with `:file.pread/3` when this library's
  API does not fit.

  ## Comments

  `comment` and `obj_info` lines may appear anywhere in the header,
  including between property declarations, and tools do use them to carry
  metadata. They are preserved in `:comments` in the order encountered,
  tagged by kind. Their position *relative to elements* is not preserved.
  """

  alias Ply.{Element, Error, Property, Types}

  @enforce_keys [:format, :version, :elements, :data_offset]
  defstruct [:format, :version, :elements, :data_offset, comments: []]

  @type format :: :ascii | :binary_little_endian | :binary_big_endian

  @type comment :: {:comment, String.t()} | {:obj_info, String.t()}

  @type t :: %__MODULE__{
          format: format(),
          version: String.t(),
          elements: [Element.t()],
          data_offset: non_neg_integer(),
          comments: [comment()]
        }

  @magic "ply"

  @doc """
  Builds a header for writing.

  `data_offset` is set to `0` — it describes where data begins in a file
  being *read*, and is computed by the writer for a file being written.

      iex> header = Ply.Header.build(:ascii, [
      ...>   Ply.Element.new("vertex", 1, [Ply.Property.scalar("x", :float32)])
      ...> ])
      iex> header.format
      :ascii
  """
  @spec build(format(), [Element.t()], keyword()) :: t()
  def build(format, elements, opts \\ []) do
    %__MODULE__{
      format: format,
      version: Keyword.get(opts, :version, "1.0"),
      elements: elements,
      comments: Keyword.get(opts, :comments, []),
      data_offset: 0
    }
  end

  @doc """
  Parses a PLY header from the start of a binary.

  The binary need only contain the header; anything after `end_header` is
  ignored, so callers can pass a bounded prefix of a large file.
  """
  @spec parse(binary()) :: {:ok, t()} | {:error, Error.t()}
  def parse(binary) when is_binary(binary) do
    with {:ok, rest, offset} <- parse_magic(binary),
         {:ok, format, version, rest, offset} <- parse_format(rest, offset) do
      parse_body(rest, offset, %{format: format, version: version, elements: [], comments: []})
    end
  end

  @doc """
  Endianness implied by the header's format.

  Returns `nil` for ASCII files, which have no byte order.

      iex> {:ok, header} = Ply.Header.parse("ply\\nformat binary_big_endian 1.0\\nend_header\\n")
      iex> Ply.Header.endianness(header)
      :big
  """
  @spec endianness(t()) :: Types.endianness() | nil
  def endianness(%__MODULE__{format: :binary_little_endian}), do: :little
  def endianness(%__MODULE__{format: :binary_big_endian}), do: :big
  def endianness(%__MODULE__{format: :ascii}), do: nil

  @doc "Whether the body is binary rather than ASCII text."
  @spec binary?(t()) :: boolean()
  def binary?(%__MODULE__{format: :ascii}), do: false
  def binary?(%__MODULE__{}), do: true

  @doc "Looks up an element by name."
  @spec element(t(), String.t()) :: {:ok, Element.t()} | :error
  def element(%__MODULE__{elements: elements}, name) do
    case Enum.find(elements, &(&1.name == name)) do
      nil -> :error
      element -> {:ok, element}
    end
  end

  @doc """
  Byte offset of an element's data, relative to the start of the file.

  Returns `:variable` when the position cannot be computed arithmetically
  and the preceding data has to be read instead. That happens when any
  preceding element has variable-width rows — and **always for ASCII
  files**, where a "fixed-width" record still occupies a variable number
  of bytes because its values are text of unpredictable length.
  """
  @spec element_offset(t(), String.t()) :: {:ok, non_neg_integer()} | :variable | :error
  def element_offset(%__MODULE__{format: :ascii} = header, name) do
    # Byte arithmetic is meaningless over text values.
    case element(header, name) do
      {:ok, _} ->
        if hd(header.elements).name == name, do: {:ok, header.data_offset}, else: :variable

      :error ->
        :error
    end
  end

  def element_offset(%__MODULE__{} = header, name) do
    Enum.reduce_while(header.elements, {:ok, header.data_offset}, fn element, {:ok, offset} ->
      cond do
        element.name == name -> {:halt, {:ok, offset}}
        not Element.fixed_width?(element) -> {:halt, :variable}
        true -> {:cont, {:ok, offset + Element.byte_size(element)}}
      end
    end)
    |> case do
      {:ok, _} = ok -> if element(header, name) == :error, do: :error, else: ok
      other -> other
    end
  end

  @doc "Renders the header back to PLY text, including the trailing `end_header` line."
  @spec to_iodata(t()) :: iodata()
  def to_iodata(%__MODULE__{} = header) do
    lines =
      [@magic, "format #{header.format} #{header.version}"] ++
        Enum.map(header.comments, fn
          {:comment, text} -> "comment #{text}"
          {:obj_info, text} -> "obj_info #{text}"
        end) ++
        Enum.flat_map(header.elements, &Element.to_header_lines/1) ++
        ["end_header"]

    Enum.map(lines, &[&1, ?\n])
  end

  # --- parsing ---------------------------------------------------------

  defp parse_magic(binary) do
    case take_line(binary) do
      {line, rest, consumed} ->
        if String.trim_trailing(line) == @magic do
          {:ok, rest, consumed}
        else
          {:error,
           Error.new(:not_ply, offset: 0, detail: "found #{inspect(String.slice(line, 0, 20))}")}
        end

      :eof ->
        {:error, Error.new(:not_ply, offset: 0, detail: "empty input")}
    end
  end

  defp parse_format(binary, offset) do
    case take_line(binary) do
      {line, rest, consumed} ->
        parse_format_line(line, rest, offset, consumed)

      :eof ->
        {:error,
         Error.new(:bad_header, offset: offset, detail: "header ended before the format line")}
    end
  end

  defp parse_format_line(line, rest, offset, consumed) do
    case String.split(String.trim(line), ~r/\s+/, trim: true) do
      ["format", format, version] ->
        build_format(format, version, rest, offset, consumed)

      _ ->
        {:error,
         Error.new(:bad_header,
           offset: offset,
           detail: "expected a format line, got #{inspect(line)}"
         )}
    end
  end

  defp build_format(format, version, rest, offset, consumed) do
    case decode_format(format) do
      {:ok, format} -> {:ok, format, version, rest, offset + consumed}
      :error -> {:error, Error.new(:unsupported_format, offset: offset, detail: format)}
    end
  end

  defp decode_format("ascii"), do: {:ok, :ascii}
  defp decode_format("binary_little_endian"), do: {:ok, :binary_little_endian}
  defp decode_format("binary_big_endian"), do: {:ok, :binary_big_endian}
  defp decode_format(_), do: :error

  defp parse_body(binary, offset, acc) do
    case take_line(binary) do
      :eof ->
        {:error,
         Error.new(:bad_header, offset: offset, detail: "header ended before \"end_header\"")}

      {line, rest, consumed} ->
        words = String.split(String.trim(line), ~r/\s+/, trim: true)
        parse_directive(words, line, rest, offset, offset + consumed, acc)
    end
  end

  defp parse_directive(["end_header" | _], _line, _rest, _offset, next_offset, acc) do
    {:ok,
     %__MODULE__{
       format: acc.format,
       version: acc.version,
       elements: acc.elements |> Enum.reverse() |> finalize_elements(),
       comments: Enum.reverse(acc.comments),
       data_offset: next_offset
     }}
  end

  defp parse_directive(["comment" | words], line, rest, _offset, next_offset, acc) do
    parse_body(rest, next_offset, add_comment(acc, :comment, words, line))
  end

  defp parse_directive(["obj_info" | words], line, rest, _offset, next_offset, acc) do
    parse_body(rest, next_offset, add_comment(acc, :obj_info, words, line))
  end

  defp parse_directive(["element", name, count], _line, rest, offset, next_offset, acc) do
    case Integer.parse(count) do
      {n, ""} when n >= 0 ->
        parse_body(rest, next_offset, %{acc | elements: [{name, n, []} | acc.elements]})

      _ ->
        {:error,
         Error.new(:bad_header,
           offset: offset,
           element: name,
           detail: "element count #{inspect(count)} is not a non-negative integer"
         )}
    end
  end

  defp parse_directive(["property" | words], _line, rest, offset, next_offset, acc) do
    with {:ok, property} <- parse_property(words, offset),
         {:ok, elements} <- attach_property(acc.elements, property, offset) do
      parse_body(rest, next_offset, %{acc | elements: elements})
    end
  end

  # Blank lines are not legal, but they are harmless and appear in
  # hand-edited files. Skipping beats failing.
  defp parse_directive([], _line, rest, _offset, next_offset, acc) do
    parse_body(rest, next_offset, acc)
  end

  defp parse_directive([unknown | _], _line, _rest, offset, _next_offset, _acc) do
    {:error,
     Error.new(:bad_header,
       offset: offset,
       detail: "unknown header directive #{inspect(unknown)}"
     )}
  end

  defp add_comment(acc, kind, words, line) do
    text =
      case words do
        [] -> ""
        _ -> line |> String.trim() |> String.split(~r/\s+/, parts: 2) |> Enum.at(1, "")
      end

    %{acc | comments: [{kind, text} | acc.comments]}
  end

  defp parse_property(["list", count_type, value_type, name], offset) do
    with {:ok, count} <- normalize_type(count_type, offset, name),
         {:ok, value} <- normalize_type(value_type, offset, name) do
      {:ok, Property.list(name, count, value)}
    end
  end

  defp parse_property([type, name], offset) do
    with {:ok, type} <- normalize_type(type, offset, name) do
      {:ok, Property.scalar(name, type)}
    end
  end

  defp parse_property(words, offset) do
    {:error,
     Error.new(:bad_header,
       offset: offset,
       detail: "malformed property line: #{inspect(Enum.join(words, " "))}"
     )}
  end

  defp normalize_type(name, offset, property_name) do
    case Types.normalize(name) do
      {:ok, type} ->
        {:ok, type}

      :error ->
        {:error, Error.new(:unknown_type, offset: offset, property: property_name, detail: name)}
    end
  end

  defp attach_property([], _property, offset) do
    {:error,
     Error.new(:bad_header, offset: offset, detail: "property declared before any element")}
  end

  defp attach_property([{name, count, properties} | rest], property, _offset) do
    {:ok, [{name, count, [property | properties]} | rest]}
  end

  defp finalize_elements(elements) do
    Enum.map(elements, fn {name, count, properties} ->
      Element.new(name, count, Enum.reverse(properties))
    end)
  end

  # Takes one line, returning it without its terminator plus the exact
  # number of bytes consumed. Handles LF, CRLF, and a lone CR; a final
  # line with no terminator is still returned.
  @spec take_line(binary()) :: {String.t(), binary(), pos_integer()} | :eof
  defp take_line(<<>>), do: :eof

  defp take_line(binary) do
    case :binary.match(binary, ["\r\n", "\n", "\r"]) do
      :nomatch ->
        {binary, <<>>, byte_size(binary)}

      {pos, len} ->
        <<line::binary-size(pos), _terminator::binary-size(len), rest::binary>> = binary
        {line, rest, pos + len}
    end
  end
end
