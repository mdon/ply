defmodule Ply.HeaderTest do
  use ExUnit.Case, async: true

  doctest Ply.Header
  doctest Ply.Element
  doctest Ply.Property
  doctest Ply.Error

  alias Ply.{Element, Fixtures, Header}

  describe "parse/1 — formats" do
    test "reads all three PLY formats" do
      assert {:ok, %{format: :ascii}} = Header.parse(Fixtures.read("ascii_cube.ply"))

      assert {:ok, %{format: :binary_little_endian}} =
               Header.parse(Fixtures.read("binary_le_cube.ply"))

      assert {:ok, %{format: :binary_big_endian}} =
               Header.parse(Fixtures.read("binary_be_cube.ply"))
    end

    test "maps format to endianness" do
      assert Header.endianness(Header.build(:binary_little_endian, [])) == :little
      assert Header.endianness(Header.build(:binary_big_endian, [])) == :big
      assert Header.endianness(Header.build(:ascii, [])) == nil
    end
  end

  # The single sharpest edge in the format. Locating the header terminator
  # by searching for "end_header\n" leaves a stray \r on CRLF files, which
  # shifts every subsequent binary field by one byte and yields plausible
  # garbage instead of an error. These assertions fail on that implementation.
  describe "parse/1 — line endings and data_offset" do
    test "data_offset lands exactly on the first body byte for LF files" do
      binary = Fixtures.read("binary_le_cube.ply")
      {:ok, header} = Header.parse(binary)

      body = :binary.part(binary, header.data_offset, byte_size(binary) - header.data_offset)

      refute String.starts_with?(body, "\n")
      refute String.starts_with?(body, "\r")
      assert byte_size(body) == 8 * 15 + 6 * (1 + 4 * 4)
    end

    test "CRLF headers leave no stray carriage return before the body" do
      binary = Fixtures.read("crlf.ply")
      {:ok, header} = Header.parse(binary)

      body = :binary.part(binary, header.data_offset, byte_size(binary) - header.data_offset)

      refute String.starts_with?(body, "\r")
      refute String.starts_with?(body, "\n")
      assert body == "1.5\n"
    end

    test "handles a lone carriage return as a terminator" do
      source = "ply\rformat ascii 1.0\relement vertex 1\rproperty float x\rend_header\r1.0"
      assert {:ok, header} = Header.parse(source)
      assert :binary.part(source, header.data_offset, 3) == "1.0"
    end

    test "handles a header with no trailing newline after end_header" do
      assert {:ok, header} = Header.parse("ply\nformat ascii 1.0\nend_header")
      assert header.data_offset == byte_size("ply\nformat ascii 1.0\nend_header")
    end
  end

  describe "parse/1 — elements and properties" do
    test "records element counts, property order, and record size" do
      {:ok, header} = Header.parse(Fixtures.read("ascii_cube.ply"))

      assert [vertex, face] = header.elements
      assert vertex.name == "vertex"
      assert vertex.count == 8
      assert Element.property_names(vertex) == ~w(x y z red green blue)
      # 3 float32 + 3 uint8
      assert vertex.record_size == 15
      assert Element.fixed_width?(vertex)

      assert face.name == "face"
      assert face.record_size == :variable
      refute Element.fixed_width?(face)
    end

    test "normalizes alias type names into canonical record sizes" do
      {:ok, header} = Header.parse(Fixtures.read("alias_types.ply"))
      {:ok, vertex} = Header.element(header, "vertex")

      # float32 + float32 + float64 + uint8 + int16
      assert vertex.record_size == 4 + 4 + 8 + 1 + 2
    end

    test "accepts elements declaring zero rows" do
      {:ok, header} = Header.parse(Fixtures.read("obj_info_and_empty.ply"))
      assert Enum.map(header.elements, & &1.count) == [0, 0]
    end

    test "list count type is not assumed to be uchar" do
      source = """
      ply
      format ascii 1.0
      element face 1
      property list int uint vertex_indices
      end_header
      3 0 1 2
      """

      {:ok, header} = Header.parse(source)
      {:ok, face} = Header.element(header, "face")
      assert [%{type: {:list, :int32, :uint32}}] = face.properties
    end
  end

  describe "parse/1 — comments" do
    test "preserves comment and obj_info lines in order, tagged by kind" do
      {:ok, header} = Header.parse(Fixtures.read("obj_info_and_empty.ply"))

      assert header.comments == [
               {:comment, "a comment"},
               {:obj_info, "num_cols 3"},
               {:obj_info, "num_rows 0"}
             ]
    end

    test "accepts comments interleaved between property declarations" do
      source = """
      ply
      format ascii 1.0
      element vertex 1
      property float x
      comment interleaved
      property float y
      end_header
      1.0 2.0
      """

      assert {:ok, header} = Header.parse(source)
      {:ok, vertex} = Header.element(header, "vertex")
      assert Element.property_names(vertex) == ~w(x y)
      assert header.comments == [{:comment, "interleaved"}]
    end
  end

  describe "parse/1 — errors" do
    test "rejects a file without the magic number" do
      assert {:error, %{kind: :not_ply}} = Header.parse(Fixtures.read("not_a_ply.ply"))
      assert {:error, %{kind: :not_ply}} = Header.parse("")
    end

    test "rejects an unsupported format" do
      assert {:error, %{kind: :unsupported_format, detail: "binary_middle_endian"}} =
               Header.parse("ply\nformat binary_middle_endian 1.0\nend_header\n")
    end

    test "rejects an unknown property type and names it" do
      source = "ply\nformat ascii 1.0\nelement vertex 1\nproperty quaternion q\nend_header\n"

      assert {:error, %{kind: :unknown_type, property: "q", detail: "quaternion"}} =
               Header.parse(source)
    end

    test "rejects a property declared before any element" do
      source = "ply\nformat ascii 1.0\nproperty float x\nend_header\n"
      assert {:error, %{kind: :bad_header}} = Header.parse(source)
    end

    test "rejects a header that never terminates" do
      assert {:error, %{kind: :bad_header}} =
               Header.parse("ply\nformat ascii 1.0\nelement vertex 1\n")
    end

    test "rejects a non-numeric element count" do
      source = "ply\nformat ascii 1.0\nelement vertex lots\nend_header\n"
      assert {:error, %{kind: :bad_header, element: "vertex"}} = Header.parse(source)
    end

    test "error messages carry the location" do
      source = "ply\nformat ascii 1.0\nelement vertex 1\nproperty quaternion q\nend_header\n"
      {:error, error} = Header.parse(source)
      message = Exception.message(error)

      assert message =~ "unknown PLY property type"
      assert message =~ "quaternion"
      assert message =~ "at byte"
    end
  end

  describe "element_offset/2" do
    test "computes offsets arithmetically for binary files" do
      {:ok, header} = Header.parse(Fixtures.read("binary_le_cube.ply"))

      assert {:ok, offset} = Header.element_offset(header, "vertex")
      assert offset == header.data_offset

      assert {:ok, face_offset} = Header.element_offset(header, "face")
      assert face_offset == header.data_offset + 8 * 15
    end

    test "reports :variable once a list element intervenes" do
      source = """
      ply
      format binary_little_endian 1.0
      element face 1
      property list uchar int i
      element extra 1
      property float x
      end_header
      """

      {:ok, header} = Header.parse(source)
      assert Header.element_offset(header, "extra") == :variable
    end

    # Byte arithmetic is meaningless over ASCII values, whose text length
    # varies per row. Returning an offset here would place the reader inside
    # the middle of a number.
    test "never computes byte arithmetic past the first element in ASCII files" do
      {:ok, header} = Header.parse(Fixtures.read("ascii_cube.ply"))

      assert {:ok, offset} = Header.element_offset(header, "vertex")
      assert offset == header.data_offset
      assert Header.element_offset(header, "face") == :variable
    end

    test "reports :error for an unknown element" do
      {:ok, header} = Header.parse(Fixtures.read("ascii_cube.ply"))
      assert Header.element_offset(header, "nope") == :error
    end
  end

  describe "to_iodata/1" do
    test "round-trips through parse" do
      {:ok, header} = Header.parse(Fixtures.read("ascii_cube.ply"))
      rendered = header |> Header.to_iodata() |> IO.iodata_to_binary()

      assert {:ok, reparsed} = Header.parse(rendered)
      assert reparsed.format == header.format
      assert reparsed.comments == header.comments
      assert Enum.map(reparsed.elements, & &1.name) == Enum.map(header.elements, & &1.name)

      assert Enum.map(reparsed.elements, & &1.record_size) ==
               Enum.map(header.elements, & &1.record_size)
    end

    test "writes canonical spec type names rather than aliases" do
      {:ok, header} = Header.parse(Fixtures.read("alias_types.ply"))
      rendered = header |> Header.to_iodata() |> IO.iodata_to_binary()

      assert rendered =~ "property float x"
      assert rendered =~ "property double z"
      assert rendered =~ "property uchar flag"
      refute rendered =~ "float32"
    end
  end
end
