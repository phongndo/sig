-- Only globals available to Sig scripts. The prelude publishes sig.
std = "none"
read_globals = {
  "assert", "error", "ipairs", "math", "pairs", "select", "table", "tonumber", "tostring", "type",
}
files["src/config/blocks.lua"] = { globals = { "sig" } }
files["examples"] = { read_globals = { "sig" } }
