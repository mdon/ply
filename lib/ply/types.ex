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

  # Float decoding goes through the raw bit pattern so non-finite values
  # (which BEAM floats cannot hold) are detected instead of raising.
  # Exponent all-ones means NaN or infinity; the mantissa distinguishes them.
  @spec decode_float32(binary(), endianness()) :: float() | :nan | :infinity | :neg_infinity
  defp decode_float32(raw, endian) do
    <<sign::1, exp::8, mantissa::23>> =
      case endian do
        :little -> reverse_bytes(raw)
        :big -> raw
      end

    cond do
      exp != 0xFF -> decode_finite_float(raw, endian, 32)
      mantissa != 0 -> :nan
      sign == 1 -> :neg_infinity
      true -> :infinity
    end
  end

  @spec decode_float64(binary(), endianness()) :: float() | :nan | :infinity | :neg_infinity
  defp decode_float64(raw, endian) do
    <<sign::1, exp::11, mantissa::52>> =
      case endian do
        :little -> reverse_bytes(raw)
        :big -> raw
      end

    cond do
      exp != 0x7FF -> decode_finite_float(raw, endian, 64)
      mantissa != 0 -> :nan
      sign == 1 -> :neg_infinity
      true -> :infinity
    end
  end

  defp decode_finite_float(raw, :little, 32) do
    <<v::little-float-32>> = raw
    v
  end

  defp decode_finite_float(raw, :big, 32) do
    <<v::big-float-32>> = raw
    v
  end

  defp decode_finite_float(raw, :little, 64) do
    <<v::little-float-64>> = raw
    v
  end

  defp decode_finite_float(raw, :big, 64) do
    <<v::big-float-64>> = raw
    v
  end

  @spec reverse_bytes(binary()) :: binary()
  defp reverse_bytes(bin) do
    bin |> :binary.bin_to_list() |> Enum.reverse() |> :binary.list_to_bin()
  end

  @doc """
  Encodes a scalar value to its binary representation.

  Accepts the non-finite atoms produced by `decode_scalar/3`, so a
  decode/encode round trip preserves them.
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
      _ -> parse_ascii_float(text)
    end
  end

  def parse_ascii(text, _integer_type) do
    case Integer.parse(text) do
      {v, ""} -> {:ok, v}
      _ -> :error
    end
  end

  defp parse_ascii_float(text) do
    case Float.parse(text) do
      {v, ""} ->
        {:ok, v}

      _ ->
        # `Float.parse/1` rejects integer-looking text such as "1" or "-0",
        # which C's %g emits for whole numbers.
        case Integer.parse(text) do
          {v, ""} -> {:ok, v * 1.0}
          _ -> :error
        end
    end
  end
end
