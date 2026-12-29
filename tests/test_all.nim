{.hint[DuplicateModuleImport]: off.}
# Master unit and integration test suite for `niya`.

include ./test_config_trust
include ./test_provider_agent
include ./test_tools_skills_mcp
when not defined(unitOnly):
  include ./test_cli_e2e
include ./test_tui_markdown_rpc
include ./test_rewind_checkpoint
include ./test_safety
include ./test_hooks
include ./test_goal
include ./test_subagents
include ./test_sdk
include ./test_properties
include ./test_browser
include ./test_harness_web_fetch
include ./test_mote_ris_alignment
