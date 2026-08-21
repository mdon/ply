defmodule Ply.TypesTest do
  use ExUnit.Case, async: true

  doctest Ply.Types

  alias Ply.Types

  describe "normalize/1" do
    test "accepts the eight canonical spec names" do
      assert {:ok, :int8} = Types.normalize("char")
      assert {:ok, :uint8} = Types.normalize("uchar")
      assert {:ok, :int16} = Types.normalize("short")
      assert {:ok, :uint16} = Types.normalize("ushort")
      assert {:ok, :int32} = Types.normalize("int")
      assert {:ok, :uint32} = Types.normalize("uint")
      assert {:ok, :float32} = Types.normalize("float")
      assert {:ok, :float64} = Types.normalize("double")
    end

    # These aliases are NOT in the canonical PLY specification, but real
    # tools emit them, so accepting them is a deliberate robustness choice.
    test "accepts width aliases that real writers emit" do
      assert {:ok, :int8} = Types.normalize("int8")
      assert {:ok, :uint8} = Types.normalize("uint8")
      assert {:ok, :int16} = Types.normalize("int16")
      assert {:ok, :uint16} = Types.normalize("uint16")
      assert {:ok, :int32} = Types.normalize("int32")
      assert {:ok, :uint32} = Types.normalize("uint32")
      assert {:ok, :float32} = Types.normalize("float32")
      assert {:ok, :float64} = Types.normalize("float64")
    end

    test "rejects unknown names" do
      assert :error = Types.normalize("quaternion")
      assert :error = Types.normalize("")
    end
  end

  describe "size/1" do
    test "matches the specification's byte widths" do
      assert Enum.map(Types.all() |> Enum.sort(), &{&1, Types.size(&1)}) ==
               Enum.sort(
                 float32: 4,
                 float64: 8,
                 int16: 2,
                 int32: 4,
                 int8: 1,
                 uint16: 2,
                 uint32: 4,
                 uint8: 1
               )
    end
  end

  describe "decode_scalar/3 — signedness" do
    test "char is a signed byte, not a character" do
      assert Types.decode_scalar(<<0xFF>>, :int8, :little) == -1
      assert Types.decode_scalar(<<0xFF>>, :uint8, :little) == 255
    end

    test "decodes integers in both byte orders" do
      assert Types.decode_scalar(<<1, 0>>, :uint16, :little) == 1
      assert Types.decode_scalar(<<1, 0>>, :uint16, :big) == 256
      assert Types.decode_scalar(<<0, 0, 0, 1>>, :int32, :big) == 1
      assert Types.decode_scalar(<<1, 0, 0, 0>>, :int32, :little) == 1
    end
  end

  # Pinning tests for the non-finite handling. BEAM floats cannot represent
  # NaN or infinity: `<<f::float-32>> = <<0x7F, 0xC0, 0, 0>>` raises
  # MatchError. Real Gaussian-splat exports contain NaN, so decoding these
  # bit patterns to atoms rather than crashing is load-bearing, and a naive
  # implementation fails every assertion here.
  describe "decode_scalar/3 — non-finite floats" do
    test "a bare float match would raise on these patterns" do
      assert_raise MatchError, fn ->
        <<_::big-float-32>> = <<0x7F, 0xC0, 0x00, 0x00>>
      end
    end

    test "float32 NaN decodes to :nan in both byte orders" do
      assert Types.decode_scalar(<<0x7F, 0xC0, 0x00, 0x00>>, :float32, :big) == :nan
      assert Types.decode_scalar(<<0x00, 0x00, 0xC0, 0x7F>>, :float32, :little) == :nan
    end

    test "float32 infinities decode to atoms" do
      assert Types.decode_scalar(<<0x7F, 0x80, 0x00, 0x00>>, :float32, :big) == :infinity
      assert Types.decode_scalar(<<0xFF, 0x80, 0x00, 0x00>>, :float32, :big) == :neg_infinity
    end

    test "float64 non-finite values decode to atoms" do
      assert Types.decode_scalar(<<0x7F, 0xF8, 0, 0, 0, 0, 0, 0>>, :float64, :big) == :nan
      assert Types.decode_scalar(<<0x7F, 0xF0, 0, 0, 0, 0, 0, 0>>, :float64, :big) == :infinity

      assert Types.decode_scalar(<<0xFF, 0xF0, 0, 0, 0, 0, 0, 0>>, :float64, :big) ==
               :neg_infinity
    end

    test "ordinary floats are unaffected" do
      assert_in_delta Types.decode_scalar(<<0x40, 0x49, 0x0F, 0xDB>>, :float32, :big),
                      3.14159,
                      0.0001

      assert Types.decode_scalar(<<0, 0, 0, 0>>, :float32, :big) == 0.0
    end

    test "non-finite values survive an encode/decode round trip" do
      for value <- [:nan, :infinity, :neg_infinity],
          type <- [:float32, :float64],
          endian <- [:little, :big] do
        round_tripped =
          value
          |> Types.encode_scalar(type, endian)
          |> Types.decode_scalar(type, endian)

        assert round_tripped == value, "#{value} / #{type} / #{endian}"
      end
    end
  end

  describe "parse_ascii/2" do
    test "parses C %g float output" do
      assert {:ok, 10_000_000.0} = Types.parse_ascii("1e+07", :float32)
      assert {:ok, -0.0} = Types.parse_ascii("-0", :float32)
      assert {:ok, 1.0} = Types.parse_ascii("1", :float32)
      assert {:ok, -2.5} = Types.parse_ascii("-2.5", :float64)
    end

    test "parses the unspecified-but-common non-finite spellings" do
      assert {:ok, :nan} = Types.parse_ascii("nan", :float32)
      assert {:ok, :nan} = Types.parse_ascii("NaN", :float32)
      assert {:ok, :infinity} = Types.parse_ascii("inf", :float32)
      assert {:ok, :neg_infinity} = Types.parse_ascii("-inf", :float32)
    end

    test "parses integers and rejects junk" do
      assert {:ok, 42} = Types.parse_ascii("42", :int32)
      assert {:ok, -7} = Types.parse_ascii("-7", :int16)
      assert :error = Types.parse_ascii("4.5", :int32)
      assert :error = Types.parse_ascii("banana", :float32)
      assert :error = Types.parse_ascii("12abc", :int32)
    end
  end

  # Exhaustive coverage of every type in both byte orders. Beyond raising
  # coverage this is a real property: any scalar this library can decode, it
  # must be able to re-encode to the identical bytes.
  describe "encode_scalar/3 and decode_scalar/3 round trips" do
    @representative %{
      int8: [-128, -1, 0, 1, 127],
      uint8: [0, 1, 128, 255],
      int16: [-32_768, -1, 0, 1, 32_767],
      uint16: [0, 1, 65_535],
      int32: [-2_147_483_648, -1, 0, 1, 2_147_483_647],
      uint32: [0, 1, 4_294_967_295],
      float32: [0.0, 1.0, -1.5, 3.5],
      float64: [0.0, 1.0, -1.5, 1.0e300]
    }

    test "every type round-trips in both byte orders" do
      for {type, values} <- @representative,
          endian <- [:little, :big],
          value <- values do
        encoded = Types.encode_scalar(value, type, endian)

        assert byte_size(encoded) == Types.size(type),
               "#{type}/#{endian}: encoded to the wrong width"

        assert Types.decode_scalar(encoded, type, endian) == value,
               "#{type}/#{endian}: #{value} did not survive the round trip"
      end
    end

    test "byte order actually differs for multi-byte types" do
      # The value must be byte-asymmetric: -1 encodes to <<0xFF, 0xFF>> in
      # both orders, so it would pass this assertion while proving nothing.
      for type <- Types.all(), Types.size(type) > 1 do
        value = if type in [:float32, :float64], do: 1.0, else: 1

        refute Types.encode_scalar(value, type, :little) ==
                 Types.encode_scalar(value, type, :big),
               "#{type}: little- and big-endian encodings should differ"
      end
    end

    test "decoding ignores trailing bytes beyond the scalar" do
      assert Types.decode_scalar(<<1, 0, 0, 0, 0xFF, 0xFF>>, :int32, :little) == 1
      assert Types.decode_scalar(<<0x3F, 0x80, 0, 0, 9, 9>>, :float32, :big) == 1.0
    end
  end

  describe "spec_name/1" do
    test "maps canonical atoms back to specification spellings" do
      assert Types.spec_name(:int8) == "char"
      assert Types.spec_name(:uint8) == "uchar"
      assert Types.spec_name(:int16) == "short"
      assert Types.spec_name(:uint16) == "ushort"
      assert Types.spec_name(:int32) == "int"
      assert Types.spec_name(:uint32) == "uint"
      assert Types.spec_name(:float32) == "float"
      assert Types.spec_name(:float64) == "double"
    end

    test "every type name normalizes back to itself" do
      for type <- Types.all() do
        assert {:ok, ^type} = type |> Types.spec_name() |> Types.normalize()
      end
    end
  end
end
