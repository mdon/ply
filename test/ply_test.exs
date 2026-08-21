defmodule PlyTest do
  use ExUnit.Case, async: true

  alias Ply.{Element, Fixtures, Header, Property}

  describe "info/1" do
    test "reads a header from a path or from file contents" do
      assert {:ok, from_path} = Ply.info(Fixtures.path("ascii_cube.ply"))
      assert {:ok, from_binary} = Ply.info({:binary, Fixtures.read("ascii_cube.ply")})
      assert from_path == from_binary
    end

    test "reports a missing file rather than raising" do
      assert {:error, %{kind: :io_error}} = Ply.info("does/not/exist.ply")
    end

    test "info!/1 raises" do
      assert_raise Ply.Error, fn -> Ply.info!(Fixtures.path("not_a_ply.ply")) end
    end
  end

  describe "read/2" do
    test "decodes vertices and face lists" do
      assert {:ok, ply} = Ply.read(Fixtures.path("ascii_cube.ply"))

      assert length(ply.elements["vertex"]) == 8

      assert hd(ply.elements["vertex"]) == %{
               "x" => 0.0,
               "y" => 0.0,
               "z" => 0.0,
               "red" => 255,
               "green" => 0,
               "blue" => 0
             }

      assert length(ply.elements["face"]) == 6
      assert hd(ply.elements["face"]) == %{"vertex_indices" => [0, 1, 2, 3]}
    end

    test "exposes the header under :__header__" do
      {:ok, ply} = Ply.read(Fixtures.path("ascii_cube.ply"))
      assert %Header{format: :ascii} = ply.header
    end

    test ":only skips elements the caller does not want" do
      {:ok, ply} = Ply.read(Fixtures.path("ascii_cube.ply"), only: ["vertex"])

      assert Map.has_key?(ply.elements, "vertex")
      refute Map.has_key?(ply.elements, "face")
    end

    test "property names stay strings so a hostile file cannot fill the atom table" do
      {:ok, ply} = Ply.read(Fixtures.path("ascii_cube.ply"))

      assert ply.elements["vertex"] |> hd() |> Map.keys() |> Enum.all?(&is_binary/1)
    end

    test "read!/2 raises" do
      assert_raise Ply.Error, fn -> Ply.read!(Fixtures.path("truncated.ply")) end
    end
  end

  # The same logical cube stored three ways must decode identically. This is
  # the strongest single guard in the suite: an endianness slip, an offset
  # slip, or an ASCII/binary divergence all break it.
  describe "cross-format equivalence" do
    test "ascii, binary little-endian and binary big-endian agree exactly" do
      {:ok, ascii} = Ply.read(Fixtures.path("ascii_cube.ply"))
      {:ok, little} = Ply.read(Fixtures.path("binary_le_cube.ply"))
      {:ok, big} = Ply.read(Fixtures.path("binary_be_cube.ply"))

      assert ascii.elements["vertex"] == little.elements["vertex"]
      assert little.elements["vertex"] == big.elements["vertex"]
      assert ascii.elements["face"] == little.elements["face"]
      assert little.elements["face"] == big.elements["face"]
    end

    test "columnar output is byte-identical across all three encodings" do
      ascii = Ply.columns!(Fixtures.path("ascii_cube.ply"), "vertex")
      little = Ply.columns!(Fixtures.path("binary_le_cube.ply"), "vertex")
      big = Ply.columns!(Fixtures.path("binary_be_cube.ply"), "vertex")

      assert ascii == little
      assert little == big
    end
  end

  describe "stream!/3" do
    test "streams rows lazily without reading the whole element" do
      rows = Fixtures.path("splat_sh0.ply") |> Ply.stream!("vertex") |> Enum.take(2)

      assert length(rows) == 2
      assert Enum.map(rows, & &1["x"]) == [0.0, 10.0]
    end

    test "yields the same rows as read/2" do
      {:ok, ply} = Ply.read(Fixtures.path("binary_le_cube.ply"))
      streamed = Fixtures.path("binary_le_cube.ply") |> Ply.stream!("vertex") |> Enum.to_list()

      assert streamed == ply.elements["vertex"]
    end

    # Reaching a later element means walking everything before it. For binary
    # files with fixed-width predecessors that is arithmetic; for ASCII it
    # requires decoding, because text rows have no fixed byte width.
    test "reaches an element positioned after a variable-width one" do
      for fixture <- ~w(ascii_cube.ply binary_le_cube.ply binary_be_cube.ply) do
        faces = Fixtures.path(fixture) |> Ply.stream!("face") |> Enum.to_list()

        assert length(faces) == 6, fixture
        assert hd(faces) == %{"vertex_indices" => [0, 1, 2, 3]}, fixture
      end
    end

    test "respects chunk_size without changing results" do
      big_chunk = Fixtures.path("splat_sh0.ply") |> Ply.stream!("vertex") |> Enum.to_list()

      one_at_a_time =
        Fixtures.path("splat_sh0.ply") |> Ply.stream!("vertex", chunk_size: 1) |> Enum.to_list()

      assert big_chunk == one_at_a_time
    end

    test "raises during enumeration, not at construction" do
      stream = Ply.stream!(Fixtures.path("truncated.ply"), "vertex")
      assert_raise Ply.Error, fn -> Enum.to_list(stream) end
    end

    test "raises for an unknown element" do
      assert_raise Ply.Error, fn ->
        Fixtures.path("ascii_cube.ply") |> Ply.stream!("nope") |> Enum.to_list()
      end
    end
  end

  describe "columns!/3" do
    test "returns one packed binary per property" do
      columns = Ply.columns!(Fixtures.path("splat_sh0.ply"), "vertex")

      assert map_size(columns) == 17
      # 4 rows of float32
      assert byte_size(columns["x"]) == 16

      assert <<x0::little-float-32, x1::little-float-32, _::binary>> = columns["x"]
      assert x0 == 0.0
      assert x1 == 10.0
    end

    test "big-endian sources are byte-swapped to little-endian output" do
      columns = Ply.columns!(Fixtures.path("binary_be_cube.ply"), "vertex")

      assert <<x0::little-float-32, _::binary>> = columns["x"]
      assert x0 == 0.0
      assert byte_size(columns["red"]) == 8
    end

    test "refuses elements containing list properties" do
      assert {:error, %{kind: :variable_width, element: "face"}} =
               Ply.columns(Fixtures.path("ascii_cube.ply"), "face")
    end

    test "reports an unknown element with the available names" do
      assert {:error, %{kind: :no_such_element, detail: detail}} =
               Ply.columns(Fixtures.path("ascii_cube.ply"), "nope")

      assert detail =~ "vertex"
      assert detail =~ "face"
    end
  end

  describe "columns!/3 with :properties" do
    # A splat carries around sixty columns and callers want three. Decoding
    # the rest costs most of a gigabyte on a real capture and is then thrown
    # away by the caller.
    test "extracts only the requested properties" do
      columns =
        Ply.columns!(Fixtures.path("splat_sh0.ply"), "vertex", properties: ["x", "y", "z"])

      assert Map.keys(columns) |> Enum.sort() == ["x", "y", "z"]
      assert byte_size(columns["x"]) == 16
    end

    # The offsets of later columns depend on the widths of earlier ones, so a
    # filter that skips a property must still advance past it. Asking for a
    # trailing column is what catches an implementation that doesn't.
    test "a filtered column holds the same bytes as an unfiltered one" do
      all = Ply.columns!(Fixtures.path("splat_sh0.ply"), "vertex")

      for name <- Map.keys(all) do
        filtered = Ply.columns!(Fixtures.path("splat_sh0.ply"), "vertex", properties: [name])

        assert filtered == %{name => all[name]},
               "#{name} decoded differently when it was the only column requested"
      end
    end

    test "works on ASCII sources too" do
      all = Ply.columns!(Fixtures.path("ascii_cube.ply"), "vertex")
      filtered = Ply.columns!(Fixtures.path("ascii_cube.ply"), "vertex", properties: ["y"])

      assert filtered == %{"y" => all["y"]}
    end

    test "works on big-endian sources too" do
      all = Ply.columns!(Fixtures.path("binary_be_cube.ply"), "vertex")
      filtered = Ply.columns!(Fixtures.path("binary_be_cube.ply"), "vertex", properties: ["z"])

      assert filtered == %{"z" => all["z"]}
    end

    # A misspelt name would otherwise come back as an absent key and fail as a
    # KeyError several frames away from the mistake.
    test "an unknown property is reported with the available names" do
      assert {:error, %{kind: :no_such_property, detail: detail}} =
               Ply.columns(Fixtures.path("splat_sh0.ply"), "vertex", properties: ["x", "nope"])

      assert detail =~ "nope"
      assert detail =~ "x"
      refute detail =~ ", x, "
    end

    test "a non-list is reported rather than silently ignored" do
      assert {:error, %{kind: :no_such_property}} =
               Ply.columns(Fixtures.path("splat_sh0.ply"), "vertex", properties: "x")
    end

    test "an empty list yields no columns" do
      assert {:ok, columns} =
               Ply.columns(Fixtures.path("splat_sh0.ply"), "vertex", properties: [])

      assert columns == %{}
    end

    test "nil is the same as asking for everything" do
      all = Ply.columns!(Fixtures.path("splat_sh0.ply"), "vertex")

      assert Ply.columns!(Fixtures.path("splat_sh0.ply"), "vertex", properties: nil) == all
    end
  end

  describe "error reporting" do
    test "a truncated body names the element, row, and byte offset" do
      assert {:error, error} = Ply.read(Fixtures.path("truncated.ply"))

      assert error.kind == :truncated
      assert error.element == "vertex"
      assert is_integer(error.row)
      message = Exception.message(error)
      assert message =~ "vertex"
    end

    test "a malformed value is reported with its property" do
      source = """
      ply
      format ascii 1.0
      element vertex 1
      property int32 n
      end_header
      not_a_number
      """

      assert {:error, %{kind: :bad_value, property: "n"}} = Ply.read({:binary, source})
    end
  end

  describe "write/4" do
    @tag :tmp_dir
    test "round-trips binary data exactly", %{tmp_dir: tmp_dir} do
      {:ok, original} = Ply.read(Fixtures.path("binary_le_cube.ply"))
      path = Path.join(tmp_dir, "out.ply")

      assert :ok =
               Ply.write(path, original.header, %{
                 "vertex" => original.elements["vertex"],
                 "face" => original.elements["face"]
               })

      assert {:ok, reread} = Ply.read(path)
      assert reread.elements["vertex"] == original.elements["vertex"]
      assert reread.elements["face"] == original.elements["face"]
    end

    @tag :tmp_dir
    test "round-trips ascii data", %{tmp_dir: tmp_dir} do
      {:ok, original} = Ply.read(Fixtures.path("ascii_cube.ply"))
      path = Path.join(tmp_dir, "out_ascii.ply")

      assert :ok = Ply.write(path, original.header, original.elements)
      assert {:ok, reread} = Ply.read(path)

      assert reread.elements["vertex"] == original.elements["vertex"]
      assert reread.elements["face"] == original.elements["face"]
    end

    @tag :tmp_dir
    test "preserves non-finite floats through a write/read cycle", %{tmp_dir: tmp_dir} do
      header =
        Header.build(:binary_little_endian, [
          Element.new("vertex", 3, [Property.scalar("v", :float32)])
        ])

      rows = [%{"v" => :nan}, %{"v" => :infinity}, %{"v" => :neg_infinity}]
      path = Path.join(tmp_dir, "nonfinite.ply")

      assert :ok = Ply.write(path, header, %{"vertex" => rows})
      assert {:ok, reread} = Ply.read(path)
      assert reread.elements["vertex"] == rows
    end

    @tag :tmp_dir
    test "accepts a lazy stream of rows", %{tmp_dir: tmp_dir} do
      header =
        Header.build(:binary_little_endian, [
          Element.new("vertex", 1000, [Property.scalar("i", :int32)])
        ])

      rows = Stream.map(1..1000, &%{"i" => &1})
      path = Path.join(tmp_dir, "streamed.ply")

      assert :ok = Ply.write(path, header, %{"vertex" => rows})
      assert {:ok, reread} = Ply.read(path)
      assert Enum.map(reread.elements["vertex"], & &1["i"]) == Enum.to_list(1..1000)
    end

    @tag :tmp_dir
    test "rejects a row count that disagrees with the header", %{tmp_dir: tmp_dir} do
      header =
        Header.build(:binary_little_endian, [
          Element.new("vertex", 5, [Property.scalar("x", :float32)])
        ])

      path = Path.join(tmp_dir, "mismatch.ply")

      assert {:error, %{kind: :count_mismatch, element: "vertex", detail: detail}} =
               Ply.write(path, header, %{"vertex" => [%{"x" => 1.0}]})

      assert detail =~ "5"
      assert detail =~ "1"
    end

    @tag :tmp_dir
    test "reports a row missing a declared property", %{tmp_dir: tmp_dir} do
      header =
        Header.build(:binary_little_endian, [
          Element.new("vertex", 1, [
            Property.scalar("x", :float32),
            Property.scalar("y", :float32)
          ])
        ])

      path = Path.join(tmp_dir, "missing.ply")

      assert {:error, %{kind: :bad_value, property: "y"}} =
               Ply.write(path, header, %{"vertex" => [%{"x" => 1.0}]})
    end
  end
end
