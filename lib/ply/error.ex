defmodule Ply.Error do
  @moduledoc """
  Describes a failure to read or write a PLY file.

  Errors carry the **byte offset** where the problem was found, plus the
  element, row, and property when known. On a gigabyte file, knowing a
  float was malformed at byte 900,000,000 in row 3,600,000 of `vertex` is
  the difference between a fixable report and a shrug.

  This struct is also an exception, so the same value can be returned from
  `Ply.read/2` or raised by `Ply.read!/2`.
  """

  defexception [:kind, :offset, :element, :row, :property, :detail]

  @typedoc """
  What went wrong:

    * `:not_ply` — the file does not begin with the PLY magic number
    * `:bad_header` — the header is malformed or contains an unknown directive
    * `:unknown_type` — a property declares a type name we do not recognise
    * `:unsupported_format` — the format line is not one of the three PLY formats
    * `:truncated` — the data ends before the declared counts are satisfied
    * `:bad_value` — a value could not be decoded (malformed ASCII number, …)
    * `:invalid_list_count` — a list length exceeds the bytes remaining
    * `:variable_width` — an operation requiring fixed-width rows hit a list property
    * `:no_such_element` — the requested element is not present in the file
    * `:no_such_property` — the requested property is not present in the element
    * `:count_mismatch` — supplied rows disagree with the count the header declares
    * `:trailing_data` — data remains after every declared element was read
    * `:io_error` — the file could not be opened or read
  """
  @type kind ::
          :not_ply
          | :bad_header
          | :unknown_type
          | :unsupported_format
          | :truncated
          | :bad_value
          | :invalid_list_count
          | :variable_width
          | :no_such_element
          | :no_such_property
          | :count_mismatch
          | :trailing_data
          | :io_error

  @type t :: %__MODULE__{
          kind: kind(),
          offset: non_neg_integer() | nil,
          element: String.t() | nil,
          row: non_neg_integer() | nil,
          property: String.t() | nil,
          detail: String.t() | nil
        }

  @doc """
  Builds an error.

      iex> Ply.Error.new(:truncated, offset: 512) |> Map.take([:kind, :offset])
      %{kind: :truncated, offset: 512}
  """
  @spec new(kind(), keyword()) :: t()
  def new(kind, opts \\ []) do
    %__MODULE__{
      kind: kind,
      offset: opts[:offset],
      element: opts[:element],
      row: opts[:row],
      property: opts[:property],
      detail: opts[:detail]
    }
  end

  @impl true
  def message(%__MODULE__{} = error) do
    [describe(error.kind), error.detail && "(#{error.detail})" | location(error)]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end

  defp describe(:not_ply), do: "not a PLY file: missing the \"ply\" magic number"
  defp describe(:bad_header), do: "malformed PLY header"
  defp describe(:unknown_type), do: "unknown PLY property type"
  defp describe(:unsupported_format), do: "unsupported PLY format"
  defp describe(:truncated), do: "PLY data ended before the declared element counts"
  defp describe(:bad_value), do: "could not decode value"
  defp describe(:invalid_list_count), do: "list length exceeds the remaining data"
  defp describe(:variable_width), do: "operation requires fixed-width rows"
  defp describe(:no_such_element), do: "no such element"
  defp describe(:no_such_property), do: "no such property"
  defp describe(:count_mismatch), do: "supplied rows disagree with the declared count"
  defp describe(:trailing_data), do: "data remains after the last declared element"
  defp describe(:io_error), do: "could not read the file"

  defp location(error) do
    [
      error.element && "in element #{inspect(error.element)}",
      error.property && "property #{inspect(error.property)}",
      error.row && "row #{error.row}",
      error.offset && "at byte #{error.offset}"
    ]
  end
end
