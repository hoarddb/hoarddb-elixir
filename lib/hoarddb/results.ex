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

defmodule Hoarddb.WriteResult do
  @moduledoc """
  What the owner answered to a write.

    * `outcome` - `"applied"`, `"applied_degraded"`, `"not_applied"` or `"unknown"`.
    * `copies` - how many copies confirmed the write.
    * `position` - where the write sits in the log, as `"epoch:seq"`.
    * `deduped` - the owner had already applied this request id.
    * `not_applied` - the write was valid but did not apply (a guard failed, say);
      `reason` and `guard_field` say why.
    * `document` - the document before or after the write when `return:` asked for it.
  """

  defstruct outcome: "",
            copies: 0,
            position: "",
            deduped: false,
            not_applied: false,
            reason: "",
            guard_field: "",
            document: nil,
            document_truncated: false

  @type t :: %__MODULE__{
          outcome: String.t(),
          copies: integer(),
          position: String.t(),
          deduped: boolean(),
          not_applied: boolean(),
          reason: String.t(),
          guard_field: String.t(),
          document: Hoarddb.Bson.Document.t() | nil,
          document_truncated: boolean()
        }
end

defmodule Hoarddb.Entry do
  @moduledoc "One document of a list: its id and its stored scalar fields."

  @enforce_keys [:id, :body]
  defstruct [:id, :body]

  @type t :: %__MODULE__{id: String.t(), body: Hoarddb.Bson.Document.t()}
end

defmodule Hoarddb.EntryPage do
  @moduledoc """
  One page of a list. `more` says whether another page follows; pass `cursor` as
  the `:cursor` option of the next call to read it.
  """

  defstruct entries: [], more: false, cursor: nil

  @type t :: %__MODULE__{
          entries: [Hoarddb.Entry.t()],
          more: boolean(),
          cursor: binary() | nil
        }
end

defmodule Hoarddb.ElementPage do
  @moduledoc """
  One page of a store's elements, next first. A heap page also carries the entry
  ids (`keys`) and the `priorities`, in the order of the elements; a hash or btree
  page carries its `keys`.
  """

  defstruct elements: [], keys: [], priorities: [], more: false, cursor: nil

  @type t :: %__MODULE__{
          elements: [Hoarddb.Bson.Document.t()],
          keys: [String.t()],
          priorities: [integer()],
          more: boolean(),
          cursor: binary() | nil
        }
end

defmodule Hoarddb.IncResult do
  @moduledoc "An add that also returned the element as it stands after it."

  defstruct element: nil, write: nil

  @type t :: %__MODULE__{
          element: Hoarddb.Bson.Document.t() | nil,
          write: Hoarddb.WriteResult.t()
        }
end
