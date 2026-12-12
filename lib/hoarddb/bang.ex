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

defmodule Hoarddb.Bang do
  @moduledoc false

  # Defines `name!` beside `name`: the same call returning the result itself and
  # raising the `Hoarddb.Client.Error` when there is one. `arity` counts the
  # arguments before the options.
  defmacro bang(name, arity) do
    bang_name = :"#{name}!"
    args = Macro.generate_arguments(arity, __CALLER__.module)
    module = inspect(__CALLER__.module)

    doc = """
    Like `#{name}/#{arity + 1}`, but returns the result itself and raises
    `Hoarddb.Client.Error` when the call is refused or fails.

    ```elixir
    result = #{module}.#{bang_name}(#{Enum.join(List.duplicate("arg", arity), ", ")})
    ```
    """

    quote do
      @doc unquote(doc)
      def unquote(bang_name)(unquote_splicing(args), options \\ []) do
        case unquote(name)(unquote_splicing(args), options) do
          {:ok, result} -> result
          {:error, error} -> raise error
        end
      end
    end
  end
end
