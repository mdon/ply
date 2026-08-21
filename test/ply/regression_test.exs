defmodule Ply.RegressionTest do
  @moduledoc """
  One test per defect found in review, so none of them can return silently.

  Each block names the failure mode rather than the fix, because a future
  refactor will re-introduce the failure long before it re-introduces the
  code.
  """

  use ExUnit.Case, async: true

  alias Ply.{Element, Fixtures, Header, Property}

  describe "source disambiguation" do
    # A path is a binary and so is a file's contents, so sniffing for the PLY
    # magic number to tell them apart routed every path beginning with "ply"
    # — plymouth.ply, plydir/a.ply — into "parse this path as a file".
    @tag :tmp_dir
    test "a path beginning with the magic number is still a path", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "plymouth.ply")
      File.cp!(Fixtures.path("ascii_cube.ply"), path)

      assert {:ok, header} = Ply.info(path)
      assert length(header.elements) == 2
    end

    test "in-memory contents must be tagged" do
      contents = Fixtures.read("ascii_cube.ply")
      assert {:ok, _} = Ply.info({:binary, contents})
    end

    test "a missing file reports an IO error, not a malformed-PLY error" do
      # Callers matching :not_ply to skip non-PLY inputs would otherwise
      # silently skip unreadable ones too.
      assert {:error, %{kind: :io_error, detail: detail}} = Ply.info("does/not/exist.ply")
      assert detail =~ "does/not/exist.ply"
    end
  end

  describe "header terminators" do
    # A lone CR followed by a body whose first byte is 0x0A is byte-identical
    # to a CRLF terminator. Reading each line in isolation consumed the first
    # data byte, shifting every binary field by one.
    test "a lone-CR header followed by a 0x0A data byte keeps the right offset" do
      header_text =
        Enum.join(
          [
            "ply",
            "format binary_little_endian 1.0",
            "element vertex 1",
            "property uchar a",
            "property uchar b",
            "property uchar c",
            "property uchar d",
            "end_header"
          ],
          "\r"
        ) <> "\r"

      source = header_text <> <<0x0A, 0x01, 0x02, 0x03>>

      assert {:ok, parsed} = Header.parse(source)
      assert parsed.data_offset == byte_size(header_text)

      assert {:ok, ply} = Ply.read({:binary, source})
      assert ply.elements["vertex"] == [%{"a" => 0x0A, "b" => 1, "c" => 2, "d" => 3}]
    end

    test "all three terminator styles round-trip" do
      for terminator <- ["\n", "\r\n", "\r"] do
        source =
          Enum.join(
            ["ply", "format ascii 1.0", "element vertex 1", "property float x", "end_header"],
            terminator
          ) <> terminator <> "1.5" <> terminator

        assert {:ok, ply} = Ply.read({:binary, source})
        assert ply.elements["vertex"] == [%{"x" => 1.5}], "terminator #{inspect(terminator)}"
      end
    end
  end

  describe "header validation" do
    test "duplicate property names are rejected rather than collapsed" do
      # Two `property float x` decoded into one map key, silently dropping the
      # first value while the record size stayed correct.
      source = """
      ply
      format ascii 1.0
      element vertex 1
      property float x
      property float x
      end_header
      1.0 2.0
      """

      assert {:error, %{kind: :bad_header, detail: "duplicate property name"}} =
               Header.parse(source)
    end

    test "duplicate element names are rejected" do
      source = """
      ply
      format ascii 1.0
      element v 1
      property float x
      element v 1
      property float y
      end_header
      1.0
      2.0
      """

      assert {:error, %{kind: :bad_header, detail: "duplicate element name"}} =
               Header.parse(source)
    end

    test "text after end_header is rejected" do
      assert {:error, %{kind: :bad_header}} =
               Header.parse("ply\nformat ascii 1.0\nend_header AND MORE\n")
    end

    test "comments before the format line are accepted" do
      assert {:ok, header} = Header.parse("ply\ncomment early\nformat ascii 1.0\nend_header\n")
      assert header.comments == [{:comment, "early"}]
    end

    test "element_offset reports :error for an unknown element" do
      {:ok, header} = Header.parse(Fixtures.read("ascii_cube.ply"))
      assert Header.element_offset(header, "nope") == :error
    end

    test "build/3 accepts bare-string comments" do
      rendered =
        :ascii
        |> Header.build([], comments: ["plain string"])
        |> Header.to_iodata()
        |> IO.iodata_to_binary()

      assert rendered =~ "comment plain string"
    end

    # Header strings are slices of the source; a sub-binary keeps its whole
    # parent alive, so a short comment could pin a gigabyte read.
    test "header strings do not retain the source binary" do
      padding = String.duplicate("x", 400_000)

      source =
        "ply\nformat ascii 1.0\ncomment a reasonably long comment here\nelement v 0\n" <>
          "property float x\nend_header\n" <> padding

      {:ok, header} = Header.parse(source)
      {_kind, text} = hd(header.comments)

      assert :binary.referenced_byte_size(text) == byte_size(text)
    end
  end

  describe "decoder guards" do
    # `needed = count * value_size` ran before the integer check, so a list
    # whose count type is a float and decodes to :nan raised ArithmeticError
    # out of a function specced to return an error tuple.
    test "a non-finite list count returns an error instead of raising" do
      header =
        "ply\nformat binary_little_endian 1.0\nelement f 1\nproperty list float int i\nend_header\n"

      nan = <<0x7F, 0xC0, 0x00, 0x00>>
      source = header <> :binary.copy(nan) <> <<0, 0, 0, 0>>

      assert {:error, %{kind: :invalid_list_count}} = Ply.read({:binary, source})
    end

    test "a negative ASCII list count is rejected" do
      # Without the guard the countdown never reaches zero and the row
      # consumes the rest of the file.
      source = """
      ply
      format ascii 1.0
      element face 1
      property list int int i
      end_header
      -1 0 1 2
      """

      assert {:error, %{kind: :invalid_list_count}} = Ply.read({:binary, source})
    end

    # Layout-driven parsing consumed values across line boundaries, so one
    # extra value shifted every subsequent row without any error.
    test "extra values on an ASCII row are an error, not a silent shift" do
      source = """
      ply
      format ascii 1.0
      element vertex 2
      property float x
      property float y
      end_header
      1.0 2.0 99.0
      3.0 4.0
      """

      assert {:error, %{kind: :bad_value, row: 0, detail: detail}} = Ply.read({:binary, source})
      assert detail =~ "extra"
    end

    test "data past the last declared element is reported" do
      source = """
      ply
      format ascii 1.0
      element vertex 1
      property float x
      end_header
      1.0
      2.0
      3.0
      """

      assert {:error, %{kind: :trailing_data}} = Ply.read({:binary, source})
    end

    test "a truncated fixed-width predecessor returns an error, not ArgumentError" do
      source =
        "ply\nformat binary_little_endian 1.0\nelement a 100\nproperty float x\n" <>
          "element b 1\nproperty float y\nend_header\n" <> <<0, 0, 0, 0>>

      assert {:error, %{kind: :truncated}} = Ply.columns({:binary, source}, "b")
    end
  end

  describe "cross-format value agreement" do
    # ASCII was parsed at float64 precision, so "0.1" decoded to 0.1 while the
    # same value stored as binary float32 decoded to 0.10000000149011612.
    test "float32 decodes identically from ASCII and from binary" do
      ascii = "ply\nformat ascii 1.0\nelement v 1\nproperty float x\nend_header\n0.1\n"

      binary =
        "ply\nformat binary_little_endian 1.0\nelement v 1\nproperty float x\nend_header\n" <>
          <<0.1::little-float-32>>

      assert Ply.read!({:binary, ascii}).elements["v"] ==
               Ply.read!({:binary, binary}).elements["v"]
    end

    test "float64 keeps full precision" do
      source = "ply\nformat ascii 1.0\nelement v 1\nproperty double x\nend_header\n0.1\n"
      assert [%{"x" => 0.1}] = Ply.read!({:binary, source}).elements["v"]
    end
  end

  describe "writer validation" do
    setup do
      %{
        uchar:
          Header.build(:binary_little_endian, [
            Element.new("v", 1, [Property.scalar("c", :uint8)])
          ]),
        float:
          Header.build(:binary_little_endian, [
            Element.new("v", 1, [Property.scalar("x", :float32)])
          ]),
        list:
          Header.build(:binary_little_endian, [
            Element.new("f", 1, [Property.list("i", :uint8, :int32)])
          ])
      }
    end

    @tag :tmp_dir
    test "an out-of-range integer is rejected, not truncated", %{tmp_dir: tmp_dir, uchar: header} do
      # 300 written as uchar silently became 44.
      path = Path.join(tmp_dir, "range.ply")

      assert {:error, %{kind: :bad_value, property: "c", detail: detail}} =
               Ply.write(path, header, %{"v" => [%{"c" => 300}]})

      assert detail =~ "0..255"
    end

    @tag :tmp_dir
    test "a float too large for float32 is rejected", %{tmp_dir: tmp_dir, float: header} do
      # 1.0e40 silently became :infinity on the way back in.
      path = Path.join(tmp_dir, "overflow.ply")

      assert {:error, %{kind: :bad_value, detail: detail}} =
               Ply.write(path, header, %{"v" => [%{"x" => 1.0e40}]})

      assert detail =~ "overflow"
    end

    @tag :tmp_dir
    test "a non-integer for an integer property is rejected, not raised", %{
      tmp_dir: tmp_dir,
      uchar: header
    } do
      # This escaped as a raw ArgumentError from the bit-syntax construction.
      path = Path.join(tmp_dir, "type.ply")

      assert {:error, %{kind: :bad_value}} = Ply.write(path, header, %{"v" => [%{"c" => 1.5}]})
    end

    # The worst defect found: 256 items with a uchar count wrote a length of
    # zero, and the reader then returned an empty list with no error at all —
    # total data loss that round-tripped cleanly through this library.
    @tag :tmp_dir
    test "a list too long for its count type is rejected", %{tmp_dir: tmp_dir, list: header} do
      path = Path.join(tmp_dir, "list.ply")

      assert {:error, %{kind: :bad_value, detail: detail}} =
               Ply.write(path, header, %{"f" => [%{"i" => Enum.to_list(1..256)}]})

      assert detail =~ "count type"
    end

    @tag :tmp_dir
    test "255 items still fit a uchar count", %{tmp_dir: tmp_dir, list: header} do
      path = Path.join(tmp_dir, "list255.ply")
      values = Enum.to_list(1..255)

      assert :ok = Ply.write(path, header, %{"f" => [%{"i" => values}]})
      assert Ply.read!(path).elements["f"] == [%{"i" => values}]
    end

    @tag :tmp_dir
    test "an out-of-range value inside a list is rejected", %{tmp_dir: tmp_dir} do
      header =
        Header.build(:binary_little_endian, [
          Element.new("f", 1, [Property.list("i", :uint8, :uint8)])
        ])

      path = Path.join(tmp_dir, "listvals.ply")

      assert {:error, %{kind: :bad_value}} =
               Ply.write(path, header, %{"f" => [%{"i" => [1, 999]}]})
    end

    # A failure part-way through used to leave a truncated file whose header
    # lied — and destroyed whatever was already at that path.
    @tag :tmp_dir
    test "a failed write leaves the existing file untouched", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "precious.ply")
      File.write!(path, "PRECIOUS")

      header = Header.build(:ascii, [Element.new("v", 3, [Property.scalar("x", :float32)])])

      assert {:error, _} = Ply.write(path, header, %{"v" => [%{"x" => 1.0}]})
      assert File.read!(path) == "PRECIOUS"
    end

    @tag :tmp_dir
    test "a failed write leaves no temporary files behind", %{tmp_dir: tmp_dir} do
      header = Header.build(:ascii, [Element.new("v", 3, [Property.scalar("x", :float32)])])

      assert {:error, _} = Ply.write(Path.join(tmp_dir, "out.ply"), header, %{"v" => []})
      assert File.ls!(tmp_dir) == []
    end

    # Writing consumed the enumerable to its end before comparing counts, so
    # an unbounded stream filled the disk.
    @tag :tmp_dir
    test "an infinite enumerable stops at the declared count", %{tmp_dir: tmp_dir, float: header} do
      path = Path.join(tmp_dir, "infinite.ply")

      assert {:error, %{kind: :count_mismatch}} =
               Ply.write(path, header, %{"v" => Stream.cycle([%{"x" => 1.0}])})
    end
  end

  describe "streaming" do
    # `stream!/3` read the whole file up front while the docs promised the
    # opposite. A file whose later rows are corrupt proves laziness: an eager
    # implementation raises before yielding anything.
    @tag :tmp_dir
    test "rows are decoded lazily, not read eagerly", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "corrupt_tail.ply")

      good = for i <- 1..64, into: <<>>, do: <<i * 1.0::little-float-32>>

      header =
        "ply\nformat binary_little_endian 1.0\nelement v 128\nproperty float x\nend_header\n"

      # Declares 128 rows, supplies 64 — the tail is missing entirely.
      File.write!(path, header <> good)

      assert path |> Ply.stream!("v", chunk_size: 1) |> Enum.take(1) == [%{"x" => 1.0}]
      assert_raise Ply.Error, fn -> path |> Ply.stream!("v", chunk_size: 1) |> Enum.to_list() end
    end

    test "row numbers stay absolute across chunk boundaries" do
      # Row indices restarted at 0 for every chunk, so an error in row 900
      # was reported as row 0.
      source =
        "ply\nformat binary_little_endian 1.0\nelement v 8\nproperty float x\nend_header\n" <>
          for i <- 1..5, into: <<>>, do: <<i * 1.0::little-float-32>>

      error =
        assert_raise Ply.Error, fn ->
          {:binary, source} |> Ply.stream!("v", chunk_size: 1) |> Enum.to_list()
        end

      assert error.row == 5
    end

    test "chunk_size must be a positive integer" do
      # `chunk_size: 0` made `take` zero, so `remaining` never decreased.
      for bad <- [0, -1, 1.5, nil] do
        assert_raise ArgumentError, fn ->
          Fixtures.path("ascii_cube.ply") |> Ply.stream!("vertex", chunk_size: bad)
        end
      end
    end

    test "streaming agrees with reading for every fixture and format" do
      for fixture <- ~w(ascii_cube.ply binary_le_cube.ply binary_be_cube.ply splat_sh0.ply),
          element <- ["vertex"] do
        read = Ply.read!(Fixtures.path(fixture)).elements[element]
        streamed = Fixtures.path(fixture) |> Ply.stream!(element) |> Enum.to_list()

        assert read == streamed, "#{fixture}/#{element}"
      end
    end
  end

  describe ":only" do
    test "an unknown element name is an error rather than an empty result" do
      assert {:error, %{kind: :no_such_element, element: "vertx"}} =
               Ply.read(Fixtures.path("ascii_cube.ply"), only: ["vertx"])
    end

    test "unwanted elements are skipped without being built" do
      assert {:ok, ply} = Ply.read(Fixtures.path("ascii_cube.ply"), only: ["face"])
      assert Map.keys(ply.elements) == ["face"]
    end
  end

  describe "non-finite comparison hazard" do
    # Term ordering puts every number below every atom, so `:nan > 0.5` is
    # true and a naive filter keeps exactly the rows it meant to drop.
    test "finite?/1 exists because comparisons silently mislead" do
      # Shown through Enum.max/1 rather than a bare `:nan > 0.5`, because the
      # compiler now rejects comparing an atom with a float directly — while
      # the same comparison inside a sort or a max is exactly how this reaches
      # real code, and there it still passes silently.
      assert Enum.max([1.0, :nan, 3.0]) == :nan
      assert Enum.filter([1.0, :nan, 3.0], &(&1 > 2.0)) == [:nan, 3.0]

      refute Ply.finite?(:nan)
      refute Ply.finite?(:infinity)
      assert Ply.finite?(0.5)
      assert Ply.finite?(1)
    end
  end

  # Defects introduced by the first round of fixes, found by the re-review.
  describe "second-pass regressions" do
    # A file opened with :raw is a {:file_descriptor, :prim_file, _} tuple —
    # neither a pid nor a port — so a guard on those never fired and every
    # stream leaked its descriptor until the VM hit :emfile.
    test "streaming closes its file descriptor" do
      count = fn ->
        case File.ls("/dev/fd") do
          {:ok, entries} -> length(entries)
          _ -> nil
        end
      end

      if before = count.() do
        for _ <- 1..200 do
          Fixtures.path("binary_le_cube.ply") |> Ply.stream!("vertex") |> Enum.take(1)
        end

        assert count.() - before < 50, "descriptors were not released"
      end
    end

    test "a stream that raises still closes its descriptor" do
      count = fn ->
        case File.ls("/dev/fd") do
          {:ok, entries} -> length(entries)
          _ -> nil
        end
      end

      if before = count.() do
        for _ <- 1..100 do
          try do
            Fixtures.path("truncated.ply") |> Ply.stream!("vertex") |> Enum.to_list()
          rescue
            Ply.Error -> :ok
          end
        end

        assert count.() - before < 50
      end
    end

    # Narrowing ASCII to float32 fails on the *left-hand* match for an
    # out-of-range value, which raises MatchError — not the ArgumentError the
    # original rescue was written for.
    test "an ASCII float beyond float32 range decodes to infinity, not a crash" do
      for {text, expected} <- [
            {"1e40", :infinity},
            {"-1e40", :neg_infinity},
            {"1e300", :infinity}
          ] do
        source = "ply\nformat ascii 1.0\nelement v 1\nproperty float x\nend_header\n#{text}\n"
        assert Ply.read!({:binary, source}).elements["v"] == [%{"x" => expected}], text
      end
    end

    test "a float64 property still accepts large values" do
      source = "ply\nformat ascii 1.0\nelement v 1\nproperty double x\nend_header\n1e300\n"
      assert [%{"x" => 1.0e300}] = Ply.read!({:binary, source}).elements["v"]
    end

    # An ASCII file could hold values the binary format cannot express, and
    # columns/3 then truncated them — resurrecting the 300-becomes-44 defect
    # on the read side.
    test "an out-of-range ASCII integer is rejected rather than truncated" do
      source = "ply\nformat ascii 1.0\nelement v 1\nproperty uchar r\nend_header\n300\n"

      assert {:error, %{kind: :bad_value}} = Ply.read({:binary, source})
      assert {:error, %{kind: :bad_value}} = Ply.columns({:binary, source}, "v")
    end

    test "a negative ASCII value for an unsigned property is rejected" do
      source = "ply\nformat ascii 1.0\nelement v 1\nproperty uchar r\nend_header\n-1\n"
      assert {:error, %{kind: :bad_value}} = Ply.read({:binary, source})
    end

    # check/2 coerced with `value / 1`, which raises on an integer too large
    # to convert, and had no float64 bound at all.
    test "check/2 handles integers too large to convert to a float" do
      huge = String.to_integer(String.duplicate("9", 400))

      assert {:error, _} = Ply.Types.check(huge, :float32)
      assert {:error, _} = Ply.Types.check(huge, :float64)
      assert Ply.Types.check(1.5, :float64) == :ok
    end

    @tag :tmp_dir
    test "writing an unrepresentable value returns an error rather than raising", %{
      tmp_dir: tmp_dir
    } do
      huge = String.to_integer(String.duplicate("9", 400))

      header =
        Header.build(:binary_little_endian, [
          Element.new("v", 1, [Property.scalar("x", :float64)])
        ])

      assert {:error, %{kind: :bad_value}} =
               Ply.write(Path.join(tmp_dir, "huge.ply"), header, %{"v" => [%{"x" => huge}]})

      assert File.ls!(tmp_dir) == []
    end

    # The writer's `after` only closed the descriptor, so an exception from
    # user data skipped temp-file cleanup entirely.
    @tag :tmp_dir
    test "a raising write leaves no temporary file", %{tmp_dir: tmp_dir} do
      header = Header.build(:ascii, [Element.new("v", 1, [Property.scalar("x", :float32)])])

      assert_raise BadMapError, fn ->
        Ply.write(Path.join(tmp_dir, "out.ply"), header, %{"v" => [:not_a_map]})
      end

      assert File.ls!(tmp_dir) == []
    end

    # Locking the terminator style to the first line fixed consistent lone-CR
    # files but silently mis-framed a header that switches part-way.
    test "a header with mixed terminators keeps a correct data offset" do
      head =
        "ply\n" <>
          "format binary_little_endian 1.0\relement v 1\rproperty uchar a\rproperty uchar b\rend_header\r"

      source = head <> <<0x0A, 0x01>>

      assert {:ok, header} = Header.parse(source)
      assert header.data_offset == byte_size(head)
      assert Ply.read!({:binary, source}).elements["v"] == [%{"a" => 0x0A, "b" => 1}]
    end

    # A bounded probe can be cut mid-line, and accepting an unterminated
    # `end_header` puts data_offset one byte short — catastrophic on a binary
    # body and invisible on an ASCII one.
    test "a header larger than the probe window is reported, not silently mis-read" do
      padding = String.duplicate("x", 1_048_576)

      source =
        "ply\nformat binary_little_endian 1.0\ncomment " <>
          padding <> "\nelement v 1\nproperty uchar x\nend_header\n" <> <<42>>

      assert {:error, %{kind: :bad_header}} = Ply.info({:binary, source})
    end

    test "reading past the end of an in-memory source does not raise ArgumentError" do
      source =
        "ply\nformat binary_little_endian 1.0\nelement v 4\nproperty float x\nend_header\n" <>
          <<1.0::little-float-32>>

      assert_raise Ply.Error, fn ->
        {:binary, source} |> Ply.stream!("v", chunk_size: 1) |> Enum.to_list()
      end
    end

    test ":only rejects a bare string instead of crashing" do
      assert {:error, %{kind: :no_such_element}} =
               Ply.read(Fixtures.path("ascii_cube.ply"), only: "vertex")
    end

    # A one-byte data_offset slip is catastrophic on a binary body and
    # invisible on an ASCII one, and the suite had no CRLF binary fixture.
    test "a CRLF-terminated binary header frames its body correctly" do
      head =
        Enum.join(
          [
            "ply",
            "format binary_little_endian 1.0",
            "element v 2",
            "property float x",
            "property uchar flag",
            "end_header"
          ],
          "\r\n"
        ) <> "\r\n"

      body = <<1.5::little-float-32, 7, -2.5::little-float-32, 9>>

      assert {:ok, header} = Header.parse(head <> body)
      assert header.data_offset == byte_size(head)

      assert Ply.read!({:binary, head <> body}).elements["v"] == [
               %{"x" => 1.5, "flag" => 7},
               %{"x" => -2.5, "flag" => 9}
             ]
    end
  end

  # Findings from the re-review's supplementary pass.
  describe "third-pass regressions" do
    # The exact mirror of the overflow case, which was already rejected with
    # its own message and test. A nonzero value flushes to zero, the write
    # reports :ok, and the value is simply gone — finite?/1 cannot spot it,
    # because 0.0 is a perfectly ordinary float.
    test "a float too small for float32 is rejected rather than flushed to zero" do
      assert {:error, detail} = Ply.Types.check(1.0e-50, :float32)
      assert detail =~ "underflows"
    end

    test "float64 has range for values float32 cannot hold" do
      assert Ply.Types.check(1.0e-50, :float64) == :ok
    end

    test "ordinary float32 rounding is still accepted" do
      # 0.1 loses digits in float32. That is inherent to the format; rejecting
      # it would make the type unusable. Only total loss is an error.
      assert Ply.Types.check(0.1, :float32) == :ok
      assert Ply.Types.check(1.2e-38, :float32) == :ok
      assert Ply.Types.check(0.0, :float32) == :ok
      assert Ply.Types.check(0, :float32) == :ok
    end

    @tag :tmp_dir
    test "writing an underflowing value returns an error", %{tmp_dir: tmp_dir} do
      header =
        Header.build(:binary_little_endian, [
          Element.new("v", 1, [Property.scalar("x", :float32)])
        ])

      assert {:error, %{kind: :bad_value}} =
               Ply.write(Path.join(tmp_dir, "u.ply"), header, %{"v" => [%{"x" => 1.0e-50}]})
    end

    # The header is line-oriented, so a newline in a comment does not stay in
    # the comment. "hi\nelement ghost 99" wrote a header declaring an element
    # the caller never asked for, and the reader believed it.
    test "a comment containing a line break is refused" do
      for text <- ["hi\nelement ghost 99", "carriage\rreturn"] do
        assert_raise ArgumentError, ~r/line break/, fn ->
          Header.build(:ascii, [], comments: [text])
        end
      end
    end

    test "element and property names may not contain whitespace or be empty" do
      assert_raise ArgumentError, ~r/whitespace/, fn -> Element.new("bad name", 1, []) end
      assert_raise ArgumentError, ~r/whitespace/, fn -> Property.scalar("bad name", :float32) end

      assert_raise ArgumentError, ~r/whitespace/, fn ->
        Property.list("bad name", :uint8, :int32)
      end

      assert_raise ArgumentError, ~r/empty/, fn -> Element.new("", 1, []) end
      assert_raise ArgumentError, ~r/empty/, fn -> Property.scalar("", :float32) end
    end

    test "ordinary names are unaffected" do
      assert Element.new("vertex", 1, []).name == "vertex"
      assert Property.scalar("f_dc_0", :float32).name == "f_dc_0"
      assert Property.list("vertex_indices", :uint8, :int32).name == "vertex_indices"
    end

    test "a built header round-trips through parse without gaining elements" do
      header =
        Header.build(:ascii, [Element.new("v", 1, [Property.scalar("x", :float32)])],
          comments: ["a normal comment"]
        )

      rendered = header |> Header.to_iodata() |> IO.iodata_to_binary()
      {:ok, reparsed} = Header.parse(rendered <> "1.0\n")

      assert Enum.map(reparsed.elements, & &1.name) == ["v"]
    end

    # Blank lines were skipped after the format line but hard-failed before
    # it, which is exactly where a hand-edited file puts one.
    test "a blank line is tolerated on either side of the format line" do
      assert {:ok, _} = Header.parse("ply\n\nformat ascii 1.0\nend_header\n")
      assert {:ok, _} = Header.parse("ply\nformat ascii 1.0\n\nend_header\n")
    end
  end
end
