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

defmodule Hoarddb do
  @moduledoc """
  A client for the hoardDB ring wire protocol.

  Ring mode only: a connection names one node, and the node routes each request to
  the bucket's owner. The connection, the codec and the routing live in their own
  modules; this one is the entry point the later steps fill in.
  """
end
