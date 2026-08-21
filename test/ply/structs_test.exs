defmodule Ply.StructsTest do
  use ExUnit.Case, async: true

  alias Ply.{Element, Error, Property}

  describe "Ply.Property" do
    test "distinguishes scalars from lists" do
      scalar = Property.scalar("x", :float32)
      list = Property.list("vertex_indices", :uint8, :int32)

      refute Property.list?(scalar)
      assert Property.list?(list)
    end

    test "reports scalar width and :variable for lists" do
      assert Property.width(Property.scalar("x", :float32)) == 4
      assert Property.width(Property.scalar("f", :uint8)) == 1
      assert Property.width(Property.scalar("d", :float64)) == 8
      assert Property.width(Property.list("i", :uint8, :int32)) == :variable
    end

    test "renders header lines with specification type names" do
      assert Property.to_header_line(Property.scalar("x", :float32)) == "property float x"
      assert Property.to_header_line(Property.scalar("r", :uint8)) == "property uchar r"

      assert Property.to_header_line(Property.list("vertex_indices", :uint8, :int32)) ==
               "property list uchar int vertex_indices"
    end
  end

  describe "Ply.Element" do
    setup do
      fixed =
        Element.new("vertex", 4, [
          Property.scalar("x", :float32),
          Property.scalar("y", :float32),
          Property.scalar("flag", :uint8)
        ])

      variable = Element.new("face", 2, [Property.list("vertex_indices", :uint8, :int32)])

      %{fixed: fixed, variable: variable}
    end

    test "computes record size by summing property widths", %{fixed: fixed} do
      assert fixed.record_size == 4 + 4 + 1
      assert Element.fixed_width?(fixed)
    end

    test "a single list property makes the whole element variable width", %{variable: variable} do
      assert variable.record_size == :variable
      refute Element.fixed_width?(variable)
    end

    test "a list property poisons an otherwise fixed-width element" do
      mixed =
        Element.new("mixed", 1, [
          Property.scalar("x", :float32),
          Property.list("i", :uint8, :int32)
        ])

      refute Element.fixed_width?(mixed)
    end

    test "byte_size multiplies record size by count", %{fixed: fixed, variable: variable} do
      assert Element.byte_size(fixed) == 9 * 4
      assert Element.byte_size(variable) == :variable
    end

    test "exposes property names in declaration order", %{fixed: fixed} do
      assert Element.property_names(fixed) == ~w(x y flag)
    end

    test "looks up properties by name", %{fixed: fixed} do
      assert {:ok, %Property{name: "y", type: :float32}} = Element.property(fixed, "y")
      assert Element.property(fixed, "nope") == :error
    end

    test "renders element and property header lines", %{variable: variable} do
      assert Element.to_header_lines(variable) == [
               "element face 2",
               "property list uchar int vertex_indices"
             ]
    end

    test "accepts a zero-row element" do
      empty = Element.new("vertex", 0, [Property.scalar("x", :float32)])
      assert Element.byte_size(empty) == 0
    end
  end

  describe "Ply.Error" do
    test "is an exception carrying structured location data" do
      error = Error.new(:truncated, offset: 900, element: "vertex", row: 12, property: "x")

      assert %Ply.Error{kind: :truncated, offset: 900, row: 12} = error
      assert is_binary(Exception.message(error))
    end

    test "messages name every location field that is present" do
      message =
        Error.new(:bad_value,
          offset: 512,
          element: "vertex",
          row: 3,
          property: "opacity",
          detail: "expected a float"
        )
        |> Exception.message()

      assert message =~ "could not decode value"
      assert message =~ "expected a float"
      assert message =~ "vertex"
      assert message =~ "opacity"
      assert message =~ "row 3"
      assert message =~ "byte 512"
    end

    test "messages omit absent fields rather than printing nil" do
      message = Error.new(:not_ply) |> Exception.message()

      assert message =~ "not a PLY file"
      refute message =~ "nil"
    end

    test "every error kind has a human-readable description" do
      kinds = [
        :not_ply,
        :bad_header,
        :unknown_type,
        :unsupported_format,
        :truncated,
        :bad_value,
        :invalid_list_count,
        :variable_width,
        :no_such_element
      ]

      for kind <- kinds do
        message = kind |> Error.new() |> Exception.message()
        assert is_binary(message) and message != "", "#{kind} produced no message"
      end
    end

    test "can be raised" do
      assert_raise Ply.Error, fn -> raise Error.new(:truncated, element: "vertex") end
    end
  end
end
