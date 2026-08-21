defmodule Ply.Element do
  @moduledoc """
  One element of a PLY file — a named, counted collection of rows sharing
  a property schema (`element vertex 8` followed by its properties).

  ## Fixed-width vs variable-width

  The distinction that governs everything downstream is whether an element
  contains any list property:

    * **Fixed width** — every row is the same number of bytes. The element
      is seekable, can be decoded columnar, and an arbitrary row can be
      addressed in constant time.

    * **Variable width** — a row's size depends on its own list counts, so
      the element can only be read sequentially, and there is no offset
      table in the format to help.

  This is a per-*element* property, not a per-file one: the common mesh
  layout has a fixed-width `vertex` element followed by a variable-width
  `face` element.

  A consequence worth stating plainly, because it is invisible from the
  outside: reaching element *N* means walking every element before it, so
  streaming a late element is only cheap when everything preceding it is
  fixed width.
  """

  alias Ply.Property

  @enforce_keys [:name, :count, :properties]
  defstruct [:name, :count, :properties, :record_size]

  @type t :: %__MODULE__{
          name: String.t(),
          count: non_neg_integer(),
          properties: [Property.t()],
          record_size: pos_integer() | :variable
        }

  @doc """
  Builds an element, computing `record_size` from the properties.
  """
  @spec new(String.t(), non_neg_integer(), [Property.t()]) :: t()
  def new(name, count, properties) when is_binary(name) and is_integer(count) and count >= 0 do
    %__MODULE__{
      name: Ply.Header.validate_name!(name, "element"),
      count: count,
      properties: properties,
      record_size: compute_record_size(properties)
    }
  end

  @doc """
  Whether every row of this element occupies the same number of bytes.

      iex> element = Ply.Element.new("vertex", 1, [Ply.Property.scalar("x", :float32)])
      iex> Ply.Element.fixed_width?(element)
      true
  """
  @spec fixed_width?(t()) :: boolean()
  def fixed_width?(%__MODULE__{record_size: :variable}), do: false
  def fixed_width?(%__MODULE__{}), do: true

  @doc """
  Total byte size of this element's data in a binary file, or `:variable`
  when it cannot be known without reading.

      iex> element = Ply.Element.new("vertex", 8, [Ply.Property.scalar("x", :float32)])
      iex> Ply.Element.byte_size(element)
      32
  """
  @spec byte_size(t()) :: non_neg_integer() | :variable
  def byte_size(%__MODULE__{record_size: :variable}), do: :variable
  def byte_size(%__MODULE__{record_size: size, count: count}), do: size * count

  @doc "Property names, in declaration order — which is also on-disk order."
  @spec property_names(t()) :: [String.t()]
  def property_names(%__MODULE__{properties: properties}), do: Enum.map(properties, & &1.name)

  @doc "Looks up a property by name."
  @spec property(t(), String.t()) :: {:ok, Property.t()} | :error
  def property(%__MODULE__{properties: properties}, name) do
    case Enum.find(properties, &(&1.name == name)) do
      nil -> :error
      property -> {:ok, property}
    end
  end

  @doc "Renders the element and its properties as PLY header lines."
  @spec to_header_lines(t()) :: [String.t()]
  def to_header_lines(%__MODULE__{name: name, count: count, properties: properties}) do
    ["element #{name} #{count}" | Enum.map(properties, &Property.to_header_line/1)]
  end

  @spec compute_record_size([Property.t()]) :: pos_integer() | :variable
  defp compute_record_size(properties) do
    Enum.reduce_while(properties, 0, fn property, acc ->
      case Property.width(property) do
        :variable -> {:halt, :variable}
        width -> {:cont, acc + width}
      end
    end)
  end
end
