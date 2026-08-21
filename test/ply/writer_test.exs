defmodule Ply.WriterTest do
  use ExUnit.Case, async: true

  alias Ply.{Element, Fixtures, Header, Property}

  defp vertex_header(format, count \\ 2) do
    Header.build(format, [
      Element.new("vertex", count, [
        Property.scalar("x", :float32),
        Property.scalar("flag", :uint8)
      ])
    ])
  end

  defp face_header(format, count \\ 2) do
    Header.build(format, [
      Element.new("face", count, [Property.list("vertex_indices", :uint8, :int32)])
    ])
  end

  describe "round trips across formats" do
    @tag :tmp_dir
    test "every format preserves scalar rows", %{tmp_dir: tmp_dir} do
      rows = [%{"x" => 1.5, "flag" => 7}, %{"x" => -2.25, "flag" => 255}]

      for format <- [:ascii, :binary_little_endian, :binary_big_endian] do
        path = Path.join(tmp_dir, "scalars_#{format}.ply")

        assert :ok = Ply.write(path, vertex_header(format), %{"vertex" => rows})
        assert {:ok, reread} = Ply.read(path)
        assert reread.elements["vertex"] == rows, "#{format} did not round-trip"
      end
    end

    @tag :tmp_dir
    test "every format preserves list rows", %{tmp_dir: tmp_dir} do
      rows = [%{"vertex_indices" => [0, 1, 2]}, %{"vertex_indices" => [3, 4, 5, 6]}]

      for format <- [:ascii, :binary_little_endian, :binary_big_endian] do
        path = Path.join(tmp_dir, "lists_#{format}.ply")

        assert :ok = Ply.write(path, face_header(format), %{"face" => rows})
        assert {:ok, reread} = Ply.read(path)
        assert reread.elements["face"] == rows, "#{format} did not round-trip lists"
      end
    end

    @tag :tmp_dir
    test "an empty list is preserved rather than dropped", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "empty_list.ply")
      rows = [%{"vertex_indices" => []}]

      assert :ok = Ply.write(path, face_header(:binary_little_endian, 1), %{"face" => rows})
      assert {:ok, reread} = Ply.read(path)
      assert reread.elements["face"] == rows
    end

    @tag :tmp_dir
    test "a zero-row element writes a header and no data", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "empty.ply")

      assert :ok = Ply.write(path, vertex_header(:ascii, 0), %{"vertex" => []})
      assert {:ok, reread} = Ply.read(path)
      assert reread.elements["vertex"] == []
    end

    @tag :tmp_dir
    test "written headers preserve comments", %{tmp_dir: tmp_dir} do
      header =
        Header.build(
          :ascii,
          [Element.new("vertex", 1, [Property.scalar("x", :float32)])],
          comments: [{:comment, "made by ply"}, {:obj_info, "answer 42"}]
        )

      path = Path.join(tmp_dir, "comments.ply")

      assert :ok = Ply.write(path, header, %{"vertex" => [%{"x" => 1.0}]})
      assert {:ok, reread} = Ply.info(path)
      assert reread.comments == [{:comment, "made by ply"}, {:obj_info, "answer 42"}]
    end

    @tag :tmp_dir
    test "ascii output is human-readable with space-separated values", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "readable.ply")

      assert :ok =
               Ply.write(path, vertex_header(:ascii, 1), %{
                 "vertex" => [%{"x" => 1.5, "flag" => 7}]
               })

      contents = File.read!(path)

      [data_line] =
        contents |> String.split("end_header\n") |> List.last() |> String.split("\n", trim: true)

      assert data_line == "1.5 7"
    end
  end

  describe "validation" do
    @tag :tmp_dir
    test "rejects a scalar supplied where a list is declared", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "bad_list.ply")

      assert {:error, %{kind: :bad_value, property: "vertex_indices"}} =
               Ply.write(path, face_header(:binary_little_endian, 1), %{
                 "face" => [%{"vertex_indices" => 3}]
               })
    end

    @tag :tmp_dir
    test "rejects more rows than the header declares", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "too_many.ply")
      rows = List.duplicate(%{"x" => 1.0, "flag" => 1}, 5)

      assert {:error, %{kind: :count_mismatch}} =
               Ply.write(path, vertex_header(:binary_little_endian, 2), %{"vertex" => rows})
    end

    @tag :tmp_dir
    test "treats a missing element as zero rows supplied", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "absent.ply")

      assert {:error, %{kind: :count_mismatch, element: "vertex"}} =
               Ply.write(path, vertex_header(:ascii, 2), %{})
    end

    test "reports an unwritable path" do
      assert {:error, reason} =
               Ply.write("/nonexistent-directory/out.ply", vertex_header(:ascii, 0), %{
                 "vertex" => []
               })

      assert reason in [:enoent, :eacces]
    end
  end

  describe "reading from in-memory contents" do
    test "read/2 accepts file contents directly" do
      contents = Fixtures.read("ascii_cube.ply")

      assert {:ok, from_binary} = Ply.read({:binary, contents})
      assert {:ok, from_path} = Ply.read(Fixtures.path("ascii_cube.ply"))
      assert from_binary == from_path
    end

    test "stream!/3 accepts file contents directly" do
      contents = Fixtures.read("binary_le_cube.ply")

      assert {:binary, contents} |> Ply.stream!("vertex") |> Enum.count() == 8
    end

    test "columns/3 accepts file contents directly" do
      contents = Fixtures.read("splat_sh0.ply")

      assert {:ok, columns} = Ply.columns({:binary, contents}, "vertex")
      assert byte_size(columns["x"]) == 16
    end
  end
end
