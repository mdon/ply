defmodule Ply.Types do
  @moduledoc """
  PLY scalar types: names, sizes, and decoding.

  ## Type names

  The [canonical PLY specification](https://paulbourke.net/dataformats/ply/)
  defines eight scalar types under C names — `char`, `uchar`, `short`,
  `ushort`, `int`, `uint`, `float`, `double`. Real files also use explicit
  width aliases (`int8`, `uint8`, `float32`, …) which are *not* in the spec
  but are emitted by common tooling. Both spellings are accepted and
  normalised to a single canonical atom:

      iex> Ply.Types.normalize("float")
      {:ok, :float32}

      iex> Ply.Types.normalize("float32")
      {:ok, :float32}

  Note that `char` is a **signed 8-bit integer**, not a character.

  ## Non-finite floats

  BEAM floats cannot represent IEEE NaN or infinity — a bit-syntax match
  such as `<<f::float-32>> = <<0x7F, 0xC0, 0, 0>>` raises `MatchError`
  rather than producing a value. Since real Gaussian-splat exports do
  contain NaN (hence `splat-transform`'s `--filter-nan` flag), decoding
  checks for those bit patterns first and yields `:nan`, `:infinity`, or
  `:neg_infinity` instead of crashing.

      iex> Ply.Types.decode_scalar(<<0x7F, 0xC0, 0x00, 0x00>>, :float32, :big)
      :nan
  """

  @type t ::
          :int8 | :uint8 | :int16 | :uint16 | :int32 | :uint32 | :float32 | :float64

  @type endianness :: :little | :big

  @typedoc """
  A decoded scalar. Floats may decode to a non-finite atom — see the
  module docs.
  """
  @type value :: integer() | float() | :nan | :infinity | :neg_infinity

  @names %{
    "char" => :int8,
    "int8" => :int8,
    "uchar" => :uint8,
    "uint8" => :uint8,
    "short" => :int16,
    "int16" => :int16,
    "ushort" => :uint16,
    "uint16" => :uint16,
    "int" => :int32,
    "int32" => :int32,
    "uint" => :uint32,
    "uint32" => :uint32,
    "float" => :float32,
    "float32" => :float32,
    "double" => :float64,
    "float64" => :float64
  }

  @sizes %{
    int8: 1,
    uint8: 1,
    int16: 2,
    uint16: 2,
    int32: 4,
    uint32: 4,
    float32: 4,
    float64: 8
  }

  # Canonical spec spelling, used when writing headers.
  @spec_names %{
    int8: "char",
    uint8: "uchar",
    int16: "short",
    uint16: "ushort",
    int32: "int",
    uint32: "uint",
    float32: "float",
    float64: "double"
  }

  @doc """
  Normalises a PLY type name to its canonical atom.

  Accepts both spec names and width aliases (see the module docs).
  """
  @spec normalize(String.t()) :: {:ok, t()} | :error
  def normalize(name) when is_binary(name) do
    case Map.fetch(@names, name) do
      {:ok, type} -> {:ok, type}
      :error -> :error
    end
  end

  @doc """
  Size in bytes of a scalar type.

      iex> Ply.Types.size(:float32)
      4
  """
  @spec size(t()) :: pos_integer()
  def size(type), do: Map.fetch!(@sizes, type)

  @doc """
  The canonical specification spelling for a type, used when writing headers.

      iex> Ply.Types.spec_name(:float32)
      "float"
  """
  @spec spec_name(t()) :: String.t()
  def spec_name(type), do: Map.fetch!(@spec_names, type)

  @doc "All canonical type atoms."
  @spec all() :: [t()]
  def all, do: Map.keys(@sizes)

  @doc """
  Decodes one scalar from the front of a binary.

  The binary must be at least `size(type)` bytes; callers are expected to
  have checked. Floats that carry a non-finite bit pattern decode to
  `:nan` / `:infinity` / `:neg_infinity` rather than raising.
  """
  @spec decode_scalar(binary(), t(), endianness()) :: value()
  def decode_scalar(bin, :float32, :little) do
    <<raw::binary-size(4), _::binary>> = bin
    decode_float32(raw, :little)
  end

  def decode_scalar(bin, :float32, :big) do
    <<raw::binary-size(4), _::binary>> = bin
    decode_float32(raw, :big)
  end

  def decode_scalar(bin, :float64, :little) do
    <<raw::binary-size(8), _::binary>> = bin
    decode_float64(raw, :little)
  end

  def decode_scalar(bin, :float64, :big) do
    <<raw::binary-size(8), _::binary>> = bin
    decode_float64(raw, :big)
  end

  def decode_scalar(<<v::little-signed-8, _::binary>>, :int8, :little), do: v
  def decode_scalar(<<v::big-signed-8, _::binary>>, :int8, :big), do: v
  def decode_scalar(<<v::little-unsigned-8, _::binary>>, :uint8, :little), do: v
  def decode_scalar(<<v::big-unsigned-8, _::binary>>, :uint8, :big), do: v
  def decode_scalar(<<v::little-signed-16, _::binary>>, :int16, :little), do: v
  def decode_scalar(<<v::big-signed-16, _::binary>>, :int16, :big), do: v
  def decode_scalar(<<v::little-unsigned-16, _::binary>>, :uint16, :little), do: v
  def decode_scalar(<<v::big-unsigned-16, _::binary>>, :uint16, :big), do: v
  def decode_scalar(<<v::little-signed-32, _::binary>>, :int32, :little), do: v
  def decode_scalar(<<v::big-signed-32, _::binary>>, :int32, :big), do: v
  def decode_scalar(<<v::little-unsigned-32, _::binary>>, :uint32, :little), do: v
  def decode_scalar(<<v::big-unsigned-32, _::binary>>, :uint32, :big), do: v

  # Float decoding inspects the raw bit pattern so non-finite values (which
  # BEAM floats cannot hold) are detected instead of raising. Exponent
  # all-ones means NaN or infinity; the mantissa distinguishes them.
  #
  # Little-endian input is byte-swapped once with a fixed-width match rather
  # than a list round trip — this is the hottest path in the library.
  @spec decode_float32(binary(), endianness()) :: float() | :nan | :infinity | :neg_infinity
  defp decode_float32(<<a, b, c, d>>, :little), do: float32_from_big(<<d, c, b, a>>)
  defp decode_float32(raw, :big), do: float32_from_big(raw)

  defp float32_from_big(<<0::1, 0xFF::8, 0::23>>), do: :infinity
  defp float32_from_big(<<1::1, 0xFF::8, 0::23>>), do: :neg_infinity
  defp float32_from_big(<<_::1, 0xFF::8, _::23>>), do: :nan

  defp float32_from_big(bits) do
    <<value::big-float-32>> = bits
    value
  end

  @spec decode_float64(binary(), endianness()) :: float() | :nan | :infinity | :neg_infinity
  defp decode_float64(<<a, b, c, d, e, f, g, h>>, :little),
    do: float64_from_big(<<h, g, f, e, d, c, b, a>>)

  defp decode_float64(raw, :big), do: float64_from_big(raw)

  defp float64_from_big(<<0::1, 0x7FF::11, 0::52>>), do: :infinity
  defp float64_from_big(<<1::1, 0x7FF::11, 0::52>>), do: :neg_infinity
  defp float64_from_big(<<_::1, 0x7FF::11, _::52>>), do: :nan

  defp float64_from_big(bits) do
    <<value::big-float-64>> = bits
    value
  end

  @spec reverse_bytes(binary()) :: binary()
  defp reverse_bytes(<<a, b>>), do: <<b, a>>
  defp reverse_bytes(<<a, b, c, d>>), do: <<d, c, b, a>>
  defp reverse_bytes(<<a, b, c, d, e, f, g, h>>), do: <<h, g, f, e, d, c, b, a>>

  @ranges %{
    int8: {-128, 127},
    uint8: {0, 255},
    int16: {-32_768, 32_767},
    uint16: {0, 65_535},
    int32: {-2_147_483_648, 2_147_483_647},
    uint32: {0, 4_294_967_295}
  }

  # Largest magnitude representable as float32. Beyond this, encoding
  # silently produces infinity.
  @float32_max 3.402_823_466_385_288_6e38

  # Largest finite float64. An integer beyond this cannot be converted to a
  # float at all, so it is compared as an integer.
  @float64_max 1.797_693_134_862_315_7e308

  @doc """
  Checks that a value can be stored by a type without being destroyed.

  `encode_scalar/3` assumes valid input for speed; this is the gate callers
  use before writing. Without it an out-of-range integer wraps silently —
  `300` stored as `uchar` becomes `44` — an oversized float becomes infinity,
  and an undersized one becomes zero; all three corrupt a file that reports
  as written cleanly.

  This checks *representability*, not precision. Storing `0.1` as `float32`
  loses digits and is accepted, because that rounding is inherent to the
  format; rejecting it would make the type unusable. What is rejected is a
  value that cannot survive at all.

      iex> Ply.Types.check(300, :uint8)
      {:error, "300 is outside the range of uint8 (0..255)"}

      iex> Ply.Types.check(200, :uint8)
      :ok
  """
  @spec check(term(), t()) :: :ok | {:error, String.t()}
  def check(value, type) when value in [:nan, :infinity, :neg_infinity] do
    if type in [:float32, :float64] do
      :ok
    else
      {:error, "#{value} cannot be represented by the integer type #{type}"}
    end
  end

  def check(value, type) when type in [:float32, :float64] and is_number(value) do
    # `abs(value / 1)` raises ArithmeticError on an integer too large to
    # convert, so magnitude is compared without coercing first.
    cond do
      overflows?(value, type) ->
        {:error, "#{inspect(value)} overflows #{type} and would be written as infinity"}

      underflows?(value, type) ->
        {:error, "#{inspect(value)} underflows #{type} and would be written as zero"}

      true ->
        :ok
    end
  end

  def check(value, type) when type in [:float32, :float64] do
    {:error, "expected a number for #{type}, got #{inspect(value)}"}
  end

  def check(value, type) when is_integer(value) do
    {min, max} = Map.fetch!(@ranges, type)

    if value >= min and value <= max do
      :ok
    else
      {:error, "#{value} is outside the range of #{type} (#{min}..#{max})"}
    end
  end

  def check(value, type) do
    {:error, "expected an integer for #{type}, got #{inspect(value)}"}
  end

  # An integer beyond float64's range cannot be converted at all, so the
  # conversion itself is the test; anything that survives it is compared as a
  # float. Writing the bounds as literals would mean two 300-digit constants.
  defp overflows?(value, type) when is_integer(value) do
    overflows?(value * 1.0, type)
  rescue
    ArithmeticError -> true
  end

  defp overflows?(value, :float32), do: abs(value) > @float32_max
  defp overflows?(value, :float64), do: abs(value) > @float64_max

  # The mirror of overflow, and the more insidious direction: a nonzero value
  # too small for the type flushes to zero, so the write succeeds and the
  # value is simply gone. `finite?/1` cannot detect it either — 0.0 is a
  # perfectly ordinary float. Ordinary rounding (0.1 losing digits in
  # float32) is not an error; total loss of the value is.
  defp underflows?(0, _type), do: false
  defp underflows?(+0.0, _type), do: false
  defp underflows?(value, :float32), do: encodes_to_zero?(value, :float32)
  defp underflows?(_value, :float64), do: false

  defp encodes_to_zero?(value, :float32) do
    <<encoded::little-float-32>> = <<value::little-float-32>>
    encoded == 0.0
  end

  @doc """
  Encodes a scalar value to its binary representation.

  Accepts the non-finite atoms produced by `decode_scalar/3`, so a
  decode/encode round trip preserves them.

  Assumes the value fits the type — call `check/2` first for untrusted input.
  """
  @spec encode_scalar(value(), t(), endianness()) :: binary()
  def encode_scalar(value, type, endian)
      when value in [:nan, :infinity, :neg_infinity] and type in [:float32, :float64] do
    bits = if type == :float32, do: 32, else: 64
    exp_bits = if type == :float32, do: 8, else: 11
    mantissa_bits = bits - exp_bits - 1
    exp = if type == :float32, do: 0xFF, else: 0x7FF

    {sign, mantissa} =
      case value do
        :nan -> {0, 1}
        :infinity -> {0, 0}
        :neg_infinity -> {1, 0}
      end

    big = <<sign::1, exp::size(exp_bits), mantissa::size(mantissa_bits)>>
    if endian == :big, do: big, else: reverse_bytes(big)
  end

  def encode_scalar(v, :float32, :little), do: <<v::little-float-32>>
  def encode_scalar(v, :float32, :big), do: <<v::big-float-32>>
  def encode_scalar(v, :float64, :little), do: <<v::little-float-64>>
  def encode_scalar(v, :float64, :big), do: <<v::big-float-64>>
  def encode_scalar(v, :int8, :little), do: <<v::little-signed-8>>
  def encode_scalar(v, :int8, :big), do: <<v::big-signed-8>>
  def encode_scalar(v, :uint8, :little), do: <<v::little-unsigned-8>>
  def encode_scalar(v, :uint8, :big), do: <<v::big-unsigned-8>>
  def encode_scalar(v, :int16, :little), do: <<v::little-signed-16>>
  def encode_scalar(v, :int16, :big), do: <<v::big-signed-16>>
  def encode_scalar(v, :uint16, :little), do: <<v::little-unsigned-16>>
  def encode_scalar(v, :uint16, :big), do: <<v::big-unsigned-16>>
  def encode_scalar(v, :int32, :little), do: <<v::little-signed-32>>
  def encode_scalar(v, :int32, :big), do: <<v::big-signed-32>>
  def encode_scalar(v, :uint32, :little), do: <<v::little-unsigned-32>>
  def encode_scalar(v, :uint32, :big), do: <<v::big-unsigned-32>>

  @doc """
  Parses a scalar from ASCII text.

  Handles the C `%g` output real writers emit — exponent notation, `-0`,
  and the unspecified-but-common `nan` / `inf` spellings.
  """
  @spec parse_ascii(String.t(), t()) :: {:ok, value()} | :error
  def parse_ascii(text, type) when type in [:float32, :float64] do
    case String.downcase(text) do
      "nan" -> {:ok, :nan}
      "-nan" -> {:ok, :nan}
      "inf" -> {:ok, :infinity}
      "+inf" -> {:ok, :infinity}
      "infinity" -> {:ok, :infinity}
      "-inf" -> {:ok, :neg_infinity}
      "-infinity" -> {:ok, :neg_infinity}
      _ -> text |> parse_ascii_float() |> narrow(type)
    end
  end

  def parse_ascii(text, integer_type) do
    # The declared type is enforced here rather than ignored: without it an
    # ASCII file can hold 300 in a `uchar`, which no binary file can express
    # and which this library's own writer rejects.
    case Integer.parse(text) do
      {value, ""} -> if check(value, integer_type) == :ok, do: {:ok, value}, else: :error
      _ -> :error
    end
  end

  defp parse_ascii_float(text) do
    case Float.parse(text) do
      {value, ""} -> {:ok, value}
      _ -> :error
    end
  end

  # Elixir parses ASCII text at float64 precision, so "0.1" in an ASCII file
  # would decode to 0.1 while the same value in a binary float32 file decodes
  # to 0.10000000149011612. Rounding through float32 keeps the two formats
  # agreeing, which is what a reader of the same model in two encodings
  # expects. Overflow is left as infinity rather than raising, matching how
  # the binary path reports an out-of-range float.
  # Rounding through float32 keeps ASCII and binary agreeing. A value beyond
  # float32's range encodes to an infinity bit pattern, which then fails the
  # left-hand match rather than raising ArgumentError — so the magnitude is
  # checked first instead of relying on a rescue.
  defp narrow({:ok, value}, :float32) when is_float(value) do
    cond do
      value > @float32_max -> {:ok, :infinity}
      value < -@float32_max -> {:ok, :neg_infinity}
      true -> {:ok, round_to_float32(value)}
    end
  end

  defp narrow(result, _type), do: result

  defp round_to_float32(value) do
    <<narrowed::little-float-32>> = <<value::little-float-32>>
    narrowed
  end
end
