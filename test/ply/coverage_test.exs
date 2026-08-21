defmodule Ply.CoverageTest do
  @moduledoc """
  Exercises paths the behaviour-focused suites leave untouched — mostly error
  branches that only fire on malformed input.
  """

  use ExUnit.Case, async: true

  alias Ply.{Element, Error, Fixtures, Header, Property}

  describe "error messages" do
    test "every kind renders with and without location fields" do
      kinds = [
        :not_ply,
        :bad_header,
        :unknown_type,
        :unsupported_format,
        :truncated,
        :bad_value,
        :invalid_list_count,
        :variable_width,
        :no_such_element,
        :count_mismatch,
        :trailing_data,
        :io_error
      ]

      for kind <- kinds do
        bare = kind |> Error.new() |> Exception.message()

        located =
          kind |> Error.new(offset: 0, element: "v", row: 0, property: "x") |> Exception.message()

        assert is_binary(bare) and bare != ""
        assert located =~ "row 0"
        assert located =~ "byte 0"
      end
    end
  end

  describe "header edge cases" do
    test "a header with no elements is valid" do
      assert {:ok, %{elements: []}} = Header.parse("ply\nformat ascii 1.0\nend_header\n")
    end

    test "blank lines inside the header are skipped" do
      source = "ply\nformat ascii 1.0\n\nelement v 1\nproperty float x\n\nend_header\n1.0\n"
      assert {:ok, ply} = Ply.read({:binary, source})
      assert ply.elements["v"] == [%{"x" => 1.0}]
    end

    test "an unknown directive is rejected" do
      assert {:error, %{kind: :bad_header}} =
               Header.parse("ply\nformat ascii 1.0\nsurprise 1\nend_header\n")
    end

    test "a malformed property line is rejected" do
      assert {:error, %{kind: :bad_header, detail: detail}} =
               Header.parse("ply\nformat ascii 1.0\nelement v 1\nproperty\nend_header\n")

      assert detail =~ "malformed property"
    end

    test "a header ending mid-stream is rejected" do
      assert {:error, %{kind: :bad_header}} = Header.parse("ply\nformat ascii 1.0\nelement v 1\n")
      assert {:error, %{kind: :bad_header}} = Header.parse("ply\n")
    end

    test "an unparseable list count type is rejected" do
      assert {:error, %{kind: :unknown_type}} =
               Header.parse(
                 "ply\nformat ascii 1.0\nelement f 1\nproperty list nope int i\nend_header\n"
               )
    end

    test "an unsupported version is accepted with a warning" do
      assert {:ok, %{version: "2.0"}} = Header.parse("ply\nformat ascii 2.0\nend_header\n")
    end

    test "binary?/1 distinguishes the formats" do
      refute Header.binary?(Header.build(:ascii, []))
      assert Header.binary?(Header.build(:binary_little_endian, []))
      assert Header.binary?(Header.build(:binary_big_endian, []))
    end

    test "element_offset stops at a variable-width predecessor" do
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
  end

  describe "reader edge cases" do
    test "an empty file is not a PLY file" do
      assert {:error, %{kind: :not_ply}} = Ply.read({:binary, ""})
    end

    test "reading an element that exists but is empty yields no rows" do
      assert {:ok, ply} = Ply.read(Fixtures.path("obj_info_and_empty.ply"))
      assert ply.elements["vertex"] == []
      assert ply.elements["face"] == []
    end

    test "columns on an empty element yields empty binaries" do
      assert {:ok, columns} = Ply.columns(Fixtures.path("obj_info_and_empty.ply"), "vertex")
      assert columns["x"] == <<>>
    end

    test "a binary body that stops mid-row reports the property" do
      source =
        "ply\nformat binary_little_endian 1.0\nelement v 2\nproperty float x\nproperty float y\n" <>
          "end_header\n" <> <<1.0::little-float-32, 2.0::little-float-32, 3.0::little-float-32>>

      assert {:error, %{kind: :truncated, property: "y", row: 1}} = Ply.read({:binary, source})
    end

    test "an ASCII list that ends early is reported" do
      source =
        "ply\nformat ascii 1.0\nelement f 1\nproperty list uchar int i\nend_header\n4 1 2\n"

      assert {:error, %{kind: :truncated}} = Ply.read({:binary, source})
    end

    test "a binary list whose length exceeds the file is reported" do
      source =
        "ply\nformat binary_little_endian 1.0\nelement f 1\nproperty list uchar int i\n" <>
          "end_header\n" <> <<200, 1, 2, 3>>

      assert {:error, %{kind: :invalid_list_count}} = Ply.read({:binary, source})
    end

    test "an ASCII row may continue onto the next line" do
      # The body is a value stream, so a row is permitted to wrap.
      source =
        "ply\nformat ascii 1.0\nelement v 1\nproperty float x\nproperty float y\nend_header\n1.0\n2.0\n"

      assert {:ok, ply} = Ply.read({:binary, source})
      assert ply.elements["v"] == [%{"x" => 1.0, "y" => 2.0}]
    end
  end

  describe "writer edge cases" do
    @tag :tmp_dir
    test "a non-list value for a list property is rejected", %{tmp_dir: tmp_dir} do
      header =
        Header.build(:ascii, [Element.new("f", 1, [Property.list("i", :uint8, :int32)])])

      assert {:error, %{kind: :bad_value, detail: "expected a list"}} =
               Ply.write(Path.join(tmp_dir, "x.ply"), header, %{"f" => [%{"i" => 3}]})
    end

    @tag :tmp_dir
    test "non-finite values round-trip through ASCII too", %{tmp_dir: tmp_dir} do
      header = Header.build(:ascii, [Element.new("v", 3, [Property.scalar("x", :float32)])])
      rows = [%{"x" => :nan}, %{"x" => :infinity}, %{"x" => :neg_infinity}]
      path = Path.join(tmp_dir, "nonfinite_ascii.ply")

      assert :ok = Ply.write(path, header, %{"v" => rows})
      assert Ply.read!(path).elements["v"] == rows
    end

    @tag :tmp_dir
    test "an integer is accepted for a float property", %{tmp_dir: tmp_dir} do
      header =
        Header.build(:binary_little_endian, [
          Element.new("v", 1, [Property.scalar("x", :float32)])
        ])

      path = Path.join(tmp_dir, "intfloat.ply")

      assert :ok = Ply.write(path, header, %{"v" => [%{"x" => 2}]})
      assert Ply.read!(path).elements["v"] == [%{"x" => 2.0}]
    end
  end

  describe "info!/read!/columns! raise" do
    test "each bang variant raises Ply.Error" do
      assert_raise Ply.Error, fn -> Ply.info!("nope.ply") end
      assert_raise Ply.Error, fn -> Ply.read!("nope.ply") end
      assert_raise Ply.Error, fn -> Ply.columns!(Fixtures.path("ascii_cube.ply"), "nope") end
    end
  end
end
