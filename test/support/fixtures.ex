defmodule Ply.Fixtures do
  @moduledoc "Paths to the committed test fixtures."

  @dir Path.expand("../fixtures", __DIR__)

  def path(name), do: Path.join(@dir, name)
  def read(name), do: File.read!(path(name))
end
