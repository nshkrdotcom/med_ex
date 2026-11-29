#!/usr/bin/env elixir
# Source-checkout convenience entry; installed-artifact qualification uses the
# standalone Mix example copied outside both source repositories.
example = Path.expand("../examples/standalone_owner", __DIR__)
Code.require_file(Path.join(example, "lib/root_owner.ex"))
Code.require_file(Path.join(example, "lib/standalone_owner.ex"))
Code.require_file(Path.join(example, "capture.exs"))
