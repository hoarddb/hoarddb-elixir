# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Boeger IT Sh.p.k
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

defmodule Hoarddb.Conformance.Testdata do
  @moduledoc """
  Finds and loads the shared vector corpus: `clients/testdata/` in the monorepo,
  `testdata/` at the root of the exported repository. Nothing is copied into this
  tree.

  The root is the environment variable `HOARDDB_TESTDATA` when it is set, otherwise
  the first `testdata/` directory found in the project directory or any directory
  above it. A directory is the corpus only when it carries `driver-vectors/`, so a
  stray `testdata/` somewhere above the build output is not mistaken for it.
  """

  @environment_variable "HOARDDB_TESTDATA"
  @driver_vectors "driver-vectors"
  @vector_suffix "-vectors"

  @doc """
  The directory that holds the vector files, such as `bson-vectors/` and
  `driver-vectors/`.
  """
  @spec root() :: String.t()
  def root do
    case System.get_env(@environment_variable) do
      nil ->
        find_root(File.cwd!())

      from_environment ->
        cond do
          String.trim(from_environment) == "" ->
            find_root(File.cwd!())

          corpus_root?(from_environment) ->
            Path.expand(from_environment)

          true ->
            raise ArgumentError,
                  "#{@environment_variable} is set to #{inspect(from_environment)}, which is not " <>
                    "a testdata directory. Fix: point it at the directory that holds " <>
                    "#{@driver_vectors}/ and bson-vectors/, or unset it."
        end
    end
  end

  @doc """
  Every vector file of the corpus, relative to `root/0` and sorted: every `*.json`
  under every `*-vectors/` directory at the root, so a file added to the corpus is
  listed here before any test knows about it.
  """
  @spec files() :: [String.t()]
  def files do
    root = root()

    for directory <- vector_directories(root),
        file <- Path.wildcard(Path.join([root, directory, "*.json"])) do
      Path.relative_to(file, root)
    end
    |> Enum.sort()
  end

  @doc """
  The absolute path of the vector file `relative_path`, for example
  `driver-vectors/ring-inputs.json`.
  """
  @spec path(String.t()) :: String.t()
  def path(relative_path) when is_binary(relative_path) do
    if String.trim(relative_path) == "" do
      raise ArgumentError, "A vector file name is needed, such as \"driver-vectors/v1.json\"."
    end

    full_path = Path.join(root(), relative_path)

    if File.regular?(full_path) do
      full_path
    else
      raise ArgumentError,
            "Vector file #{inspect(relative_path)} was not found at #{inspect(full_path)}. " <>
              "Fix: check the name against the files under #{inspect(root())}."
    end
  end

  @doc """
  Loads the vector file `relative_path` as JSON.

  Integers keep their exact value: a 19-digit `bucket_id` is an integer, never a
  float, so it round-trips to the same digits.
  """
  @spec load(String.t()) :: term()
  def load(relative_path) do
    relative_path |> path() |> File.read!() |> :json.decode()
  end

  defp find_root(directory) do
    looked = candidates(directory)

    case Enum.find(looked, &corpus_root?/1) do
      nil ->
        raise ArgumentError,
              "No testdata directory was found. Looked in: #{Enum.join(looked, ", ")}. " <>
                "Fix: set #{@environment_variable} to the directory that holds " <>
                "#{@driver_vectors}/, or run the tests from inside the repository that " <>
                "carries testdata/."

      found ->
        found
    end
  end

  defp candidates(directory) do
    directory
    |> Path.expand()
    |> ancestors()
    |> Enum.map(&Path.join(&1, "testdata"))
    |> Enum.uniq()
  end

  defp ancestors(directory) do
    parent = Path.dirname(directory)
    if parent == directory, do: [directory], else: [directory | ancestors(parent)]
  end

  defp corpus_root?(directory), do: File.dir?(Path.join(directory, @driver_vectors))

  defp vector_directories(root) do
    root
    |> File.ls!()
    |> Enum.filter(fn entry ->
      String.ends_with?(entry, @vector_suffix) and File.dir?(Path.join(root, entry))
    end)
    |> Enum.sort()
  end
end
