defmodule Ply.Property do
  @moduledoc """
  One property of a PLY element.

  A property is either a **scalar** (`property float x`) or a
  **variable-length list** (`property list uchar int vertex_indices`),
  where the count is stored inline before the values.

  Property names are kept as strings. They come from the file and are
  arbitrary, so converting them to atoms would let an untrusted file
  exhaust the VM's atom table.
  """

  alias Ply.Types

  @enforce_keys [:name, :type]
  defstruct [:name, :type]

  @typedoc """
  Either a scalar type, or `{:list, count_type, value_type}` for a
  variable-length list.
  """
  @type kind :: Types.t() | {:list, Types.t(), Types.t()}

  @type t :: %__MODULE__{name: String.t(), type: kind()}

  @doc """
  Builds a scalar property.

      iex> Ply.Property.scalar("x", :float32)
      %Ply.Property{name: "x", type: :float32}
  """
  @spec scalar(String.t(), Types.t()) :: t()
  def scalar(name, type) when is_binary(name) do
    %__MODULE__{name: Ply.Header.validate_name!(name, "property"), type: type}
  end

  @doc """
  Builds a list property.

      iex> Ply.Property.list("vertex_indices", :uint8, :int32)
      %Ply.Property{name: "vertex_indices", type: {:list, :uint8, :int32}}
  """
  @spec list(String.t(), Types.t(), Types.t()) :: t()
  def list(name, count_type, value_type) when is_binary(name) do
    %__MODULE__{
      name: Ply.Header.validate_name!(name, "property"),
      type: {:list, count_type, value_type}
    }
  end

  @doc """
  Whether this property is a variable-length list.

      iex> Ply.Property.list?(Ply.Property.scalar("x", :float32))
      false
  """
  @spec list?(t()) :: boolean()
  def list?(%__MODULE__{type: {:list, _, _}}), do: true
  def list?(%__MODULE__{}), do: false

  @doc """
  Byte width of a scalar property, or `:variable` for a list.

      iex> Ply.Property.width(Ply.Property.scalar("x", :float32))
      4
  """
  @spec width(t()) :: pos_integer() | :variable
  def width(%__MODULE__{type: {:list, _, _}}), do: :variable
  def width(%__MODULE__{type: type}), do: Types.size(type)

  @doc "Renders the property as a PLY header line (without a trailing newline)."
  @spec to_header_line(t()) :: String.t()
  def to_header_line(%__MODULE__{name: name, type: {:list, count_type, value_type}}) do
    "property list #{Types.spec_name(count_type)} #{Types.spec_name(value_type)} #{name}"
  end

  def to_header_line(%__MODULE__{name: name, type: type}) do
    "property #{Types.spec_name(type)} #{name}"
  end
end
