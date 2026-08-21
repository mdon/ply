defmodule Ply.Header do
  @moduledoc """
  The PLY header: format, elements, properties, and where the data begins.

  ## Line endings are the format's sharpest edge

  The header is text, the body may be binary, and the boundary between them
  is a line terminator. Files in the wild end header lines with LF, CRLF, or
  (rarely) a lone CR. Locating the end of the header by counting lines, or by
  searching for `"end_header\\n"`, leaves a stray `\\r` in front of the body on
  CRLF files — which shifts **every** binary field by one byte and produces
  plausible-looking garbage rather than an error.

  There is one genuinely ambiguous case: a header terminated by a lone CR
  whose body's first byte happens to be `0x0A`. Those two bytes are
  indistinguishable from a CRLF terminator when read in isolation. The parser
  resolves it by remembering the terminator style the file has used so far —
  a file that has been ending lines with a lone CR keeps doing so — rather
  than guessing per line.

  `data_offset` is an absolute byte position and part of the public struct on
  purpose: it is the escape hatch for reading the body yourself with
  `:file.pread/3` when this library's API does not fit.

  ## Comments

  `comment` and `obj_info` lines may appear anywhere in the header, including
  before the format line and between property declarations, and tools do use
  them to carry metadata. They are preserved in `:comments` in the order
  encountered, tagged by kind. Their position *relative to elements* is not
  preserved.
  """

  require Logger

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
  @supported_version "1.0"

  @doc """
  Builds a header for writing.

  `data_offset` is set to `0` — it describes where data begins in a file being
  *read*, and is computed by the writer for a file being written.

  Comments may be given as `{:comment, text}` / `{:obj_info, text}` tuples or
  as bare strings, which are treated as comments.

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
      version: Keyword.get(opts, :version, @supported_version),
      elements: elements,
      comments: opts |> Keyword.get(:comments, []) |> Enum.map(&normalize_comment/1),
      data_offset: 0
    }
  end

  defp normalize_comment({kind, text}) when kind in [:comment, :obj_info] and is_binary(text),
    do: {kind, validate_line!(text, "comment")}

  defp normalize_comment(text) when is_binary(text),
    do: {:comment, validate_line!(text, "comment")}

  # The header is line-oriented, so a newline inside a comment does not stay
  # inside the comment — it becomes a new header line. A comment of
  # "hi\nelement ghost 99" writes a header declaring an element the caller
  # never asked for, and the reader believes it.
  defp validate_line!(text, what) do
    if String.contains?(text, ["\n", "\r"]) do
      raise ArgumentError,
            "a #{what} may not contain a line break — it would be read back as " <>
              "additional header directives (got #{inspect(text)})"
    end

    text
  end

  defp article("element"), do: "an element"
  defp article(what), do: "a #{what}"

  @doc false
  @spec validate_name!(String.t(), String.t()) :: String.t()
  def validate_name!(name, what) when is_binary(name) do
    cond do
      name == "" ->
        raise ArgumentError, "#{article(what)} name may not be empty"

      String.match?(name, ~r/\s/) ->
        raise ArgumentError,
              "#{article(what)} name may not contain whitespace — header fields are " <>
                "whitespace-delimited, so it would not read back (got #{inspect(name)})"

      true ->
        name
    end
  end

  @doc """
  Parses a PLY header from the start of a binary.

  The binary need only contain the header; anything after `end_header` is
  ignored, so callers can pass a bounded prefix of a large file.
  """
  @spec parse(binary(), keyword()) :: {:ok, t()} | {:error, Error.t()}
  def parse(binary, opts \\ []) when is_binary(binary) do
    complete? = Keyword.get(opts, :complete?, true)

    with {:ok, rest, offset, style} <- parse_magic(binary) do
      parse_preamble(rest, offset, style, [], complete?)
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

  Returns `:variable` when the position cannot be computed arithmetically and
  the preceding data has to be read instead. That happens when any preceding
  element has variable-width rows — and **always for ASCII files** past the
  first element, where a "fixed-width" record still occupies a variable number
  of bytes because its values are text of unpredictable length.

  Returns `:error` for an element the header does not declare.
  """
  @spec element_offset(t(), String.t()) :: {:ok, non_neg_integer()} | :variable | :error
  def element_offset(%__MODULE__{} = header, name) do
    case element(header, name) do
      :error -> :error
      {:ok, _} -> known_element_offset(header, name)
    end
  end

  defp known_element_offset(%__MODULE__{format: :ascii} = header, name) do
    # Byte arithmetic is meaningless over text values.
    if hd(header.elements).name == name, do: {:ok, header.data_offset}, else: :variable
  end

  defp known_element_offset(header, name) do
    Enum.reduce_while(header.elements, {:ok, header.data_offset}, fn element, {:ok, offset} ->
      cond do
        element.name == name -> {:halt, {:ok, offset}}
        not Element.fixed_width?(element) -> {:halt, :variable}
        true -> {:cont, {:ok, offset + Element.byte_size(element)}}
      end
    end)
  end

  @doc "Renders the header back to PLY text, including the trailing `end_header` line."
  @spec to_iodata(t()) :: iodata()
  def to_iodata(%__MODULE__{} = header) do
    lines =
      [@magic, "format #{header.format} #{header.version}"] ++
        Enum.map(header.comments, &comment_line/1) ++
        Enum.flat_map(header.elements, &Element.to_header_lines/1) ++
        ["end_header"]

    Enum.map(lines, &[&1, ?\n])
  end

  defp comment_line(comment) do
    case normalize_comment(comment) do
      {:comment, text} -> "comment #{text}"
      {:obj_info, text} -> "obj_info #{text}"
    end
  end

  # --- parsing ---------------------------------------------------------

  defp parse_magic(binary) do
    case take_line(binary, :unknown) do
      {line, rest, consumed, style, _terminated?} ->
        if String.trim_trailing(line) == @magic do
          {:ok, rest, consumed, style}
        else
          {:error,
           Error.new(:not_ply, offset: 0, detail: "found #{inspect(String.slice(line, 0, 20))}")}
        end

      :eof ->
        {:error, Error.new(:not_ply, offset: 0, detail: "empty input")}
    end
  end

  # The specification puts `format` on the second line, but exporters do emit
  # comments ahead of it, so they are collected rather than rejected.
  defp parse_preamble(binary, offset, style, comments, complete?) do
    case take_line(binary, style) do
      :eof ->
        {:error,
         Error.new(:bad_header, offset: offset, detail: "header ended before the format line")}

      {line, rest, consumed, style, _terminated?} ->
        next_offset = offset + consumed

        case String.split(String.trim(line), ~r/\s+/, trim: true) do
          ["format", format, version] ->
            start_body(format, version, rest, offset, next_offset, style, comments, complete?)

          ["comment" | words] ->
            parse_preamble(
              rest,
              next_offset,
              style,
              [comment(:comment, words, line) | comments],
              complete?
            )

          ["obj_info" | words] ->
            parse_preamble(
              rest,
              next_offset,
              style,
              [comment(:obj_info, words, line) | comments],
              complete?
            )

          [] ->
            # Skipped after the format line too; hand-edited files get blank
            # lines in either position and failing on only one is arbitrary.
            parse_preamble(rest, next_offset, style, comments, complete?)

          _ ->
            {:error,
             Error.new(:bad_header,
               offset: offset,
               detail: "expected a format line, got #{inspect(line)}"
             )}
        end
    end
  end

  defp start_body(format, version, rest, offset, next_offset, style, comments, complete?) do
    case decode_format(format) do
      {:ok, format} ->
        warn_unknown_version(version)

        acc = %{
          format: format,
          version: version,
          elements: [],
          comments: comments,
          style: style,
          complete?: complete?
        }

        parse_body(rest, next_offset, acc)

      :error ->
        {:error, Error.new(:unsupported_format, offset: offset, detail: format)}
    end
  end

  # Every real file declares 1.0. A newer version is more likely a typo than a
  # format this parser cannot read, so it is reported rather than rejected.
  defp warn_unknown_version(@supported_version), do: :ok

  defp warn_unknown_version(version) do
    Logger.warning(
      "PLY declares version #{inspect(version)}; parsing it as #{@supported_version}"
    )
  end

  defp decode_format("ascii"), do: {:ok, :ascii}
  defp decode_format("binary_little_endian"), do: {:ok, :binary_little_endian}
  defp decode_format("binary_big_endian"), do: {:ok, :binary_big_endian}
  defp decode_format(_), do: :error

  defp parse_body(binary, offset, acc) do
    case take_line(binary, acc.style) do
      :eof ->
        {:error,
         Error.new(:bad_header, offset: offset, detail: "header ended before \"end_header\"")}

      {line, rest, consumed, style, terminated?} ->
        words = String.split(String.trim(line), ~r/\s+/, trim: true)
        acc = %{acc | style: style}
        parse_directive(words, line, rest, offset, offset + consumed, acc, terminated?)
    end
  end

  # An `end_header` with no terminator is only trustworthy when the caller
  # passed the whole file. From a bounded probe it may be a fragment cut
  # mid-line, and accepting it would put `data_offset` one byte short — which
  # silently shifts every field of a binary body.
  defp parse_directive(["end_header"], _line, _rest, offset, _next, %{complete?: false}, false) do
    {:error,
     Error.new(:bad_header,
       offset: offset,
       detail: "header appears to be truncated: \"end_header\" has no line terminator"
     )}
  end

  defp parse_directive(["end_header"], _line, _rest, _offset, next_offset, acc, _terminated?) do
    finish(acc, next_offset)
  end

  # Trailing text on the terminator line means the file is not shaped the way
  # this parser assumes, and the body would start at the wrong byte.
  defp parse_directive(["end_header" | extra], _line, _rest, offset, _next, _acc, _terminated?) do
    {:error,
     Error.new(:bad_header,
       offset: offset,
       detail: "unexpected text after \"end_header\": #{inspect(Enum.join(extra, " "))}"
     )}
  end

  defp parse_directive(["comment" | words], line, rest, _offset, next_offset, acc, _terminated?) do
    parse_body(rest, next_offset, %{
      acc
      | comments: [comment(:comment, words, line) | acc.comments]
    })
  end

  defp parse_directive(["obj_info" | words], line, rest, _offset, next_offset, acc, _terminated?) do
    parse_body(rest, next_offset, %{
      acc
      | comments: [comment(:obj_info, words, line) | acc.comments]
    })
  end

  defp parse_directive(
         ["element", name, count],
         _line,
         rest,
         offset,
         next_offset,
         acc,
         _terminated?
       ) do
    cond do
      Enum.any?(acc.elements, fn {existing, _, _} -> existing == name end) ->
        {:error,
         Error.new(:bad_header,
           offset: offset,
           element: name,
           detail: "duplicate element name"
         )}

      match?({n, ""} when n >= 0, Integer.parse(count)) ->
        {n, ""} = Integer.parse(count)
        parse_body(rest, next_offset, %{acc | elements: [{name, n, []} | acc.elements]})

      true ->
        {:error,
         Error.new(:bad_header,
           offset: offset,
           element: name,
           detail: "element count #{inspect(count)} is not a non-negative integer"
         )}
    end
  end

  defp parse_directive(["property" | words], _line, rest, offset, next_offset, acc, _terminated?) do
    with {:ok, property} <- parse_property(words, offset),
         {:ok, elements} <- attach_property(acc.elements, property, offset) do
      parse_body(rest, next_offset, %{acc | elements: elements})
    end
  end

  # Blank lines are not legal, but they are harmless and appear in
  # hand-edited files. Skipping beats failing.
  defp parse_directive([], _line, rest, _offset, next_offset, acc, _terminated?) do
    parse_body(rest, next_offset, acc)
  end

  defp parse_directive([unknown | _], _line, _rest, offset, _next_offset, _acc, _terminated?) do
    {:error,
     Error.new(:bad_header,
       offset: offset,
       detail: "unknown header directive #{inspect(unknown)}"
     )}
  end

  defp finish(acc, data_offset) do
    {:ok,
     %__MODULE__{
       format: acc.format,
       version: acc.version,
       elements: acc.elements |> Enum.reverse() |> finalize_elements(),
       comments: Enum.reverse(acc.comments),
       data_offset: data_offset
     }}
  end

  # Header strings are slices of the source binary, and a sub-binary keeps its
  # whole parent alive — a short comment would otherwise pin a gigabyte-long
  # `File.read/1` result for as long as the header is referenced.
  defp comment(kind, words, line) do
    text =
      case words do
        [] -> ""
        _ -> line |> String.trim() |> String.split(~r/\s+/, parts: 2) |> Enum.at(1, "")
      end

    {kind, :binary.copy(text)}
  end

  defp parse_property(["list", count_type, value_type, name], offset) do
    with {:ok, count} <- normalize_type(count_type, offset, name),
         {:ok, value} <- normalize_type(value_type, offset, name) do
      {:ok, Property.list(:binary.copy(name), count, value)}
    end
  end

  defp parse_property([type, name], offset) do
    with {:ok, type} <- normalize_type(type, offset, name) do
      {:ok, Property.scalar(:binary.copy(name), type)}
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

  defp attach_property([{name, count, properties} | rest], property, offset) do
    if Enum.any?(properties, &(&1.name == property.name)) do
      {:error,
       Error.new(:bad_header,
         offset: offset,
         element: name,
         property: property.name,
         detail: "duplicate property name"
       )}
    else
      {:ok, [{name, count, [property | properties]} | rest]}
    end
  end

  defp finalize_elements(elements) do
    Enum.map(elements, fn {name, count, properties} ->
      Element.new(:binary.copy(name), count, Enum.reverse(properties))
    end)
  end

  # Takes one line, returning it without its terminator, the exact number of
  # bytes consumed, and the terminator style now established for the file.
  #
  # `style` disambiguates the one case that cannot be read locally: a lone CR
  # followed by a body whose first byte is 0x0A looks exactly like CRLF. Once
  # a file has shown itself to use lone CR, a following `\r\n` is read as a CR
  # terminator plus a data byte.
  @typep style :: :unknown | :lf | :crlf | :cr

  @spec take_line(binary(), style()) ::
          {String.t(), binary(), pos_integer(), style(), boolean()} | :eof
  defp take_line(<<>>, _style), do: :eof

  defp take_line(binary, style) do
    case :binary.match(binary, ["\r\n", "\n", "\r"]) do
      :nomatch ->
        {binary, <<>>, byte_size(binary), style, false}

      {pos, len} ->
        len = adjust_for_style(binary, pos, len, style)
        <<line::binary-size(pos), _terminator::binary-size(len), rest::binary>> = binary
        {line, rest, pos + len, detect_style(binary, pos, len, style), true}
    end
  end

  defp adjust_for_style(binary, pos, 2, :cr) do
    # A CR-terminated file: consume only the CR and leave the following byte
    # to the body.
    if :binary.at(binary, pos) == ?\r, do: 1, else: 2
  end

  defp adjust_for_style(_binary, _pos, len, _style), do: len

  # The style is re-detected on every line rather than locked by the first.
  # Locking it fixed consistent lone-CR files but silently mis-framed a header
  # that changes terminator part-way through; tracking the most recent one
  # handles both, because the ambiguous `\r\n` is only ever resolved against
  # what the *previous* line did.
  defp detect_style(_binary, _pos, 2, _style), do: :crlf

  defp detect_style(binary, pos, 1, _style) do
    if :binary.at(binary, pos) == ?\r, do: :cr, else: :lf
  end
end
