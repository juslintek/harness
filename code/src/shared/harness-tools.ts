// The MCP tools the harness registers for agents. The guard allows a call only when its full
// name is one of these, and the mcp slice types its tool names with this list, so the two
// cannot drift apart.
export const HARNESS_TOOL_NAMES = [
  "whoami",
  "report",
  "chat_channels",
  "chat_read",
  "chat_post",
  "chat_dm",
  "board_list",
  "task_get",
  "task_create",
  "task_update",
  "task_checkout",
  "task_release",
  "task_move",
  "task_comment",
  "task_depend",
  "approvals_list",
  "approvals_decide",
  "profile_get",
  "profile_card_submit",
  "team_roster",
  "task_delegate",
  "task_estimate",
  "hire_request",
  "hire_list",
  "interview_answer",
  "interview_ask",
  "interview_pass",
  "interview_score",
  "hire_decide",
  "policy_get",
  "policy_propose",
  "policy_review",
  "policy_decide",
  "memory",
  "lesson_propose",
  "lesson_review",
  "harness_exec",
] as const;

export const HARNESS_DISCOVERY_TOOL_NAMES = [
  "search_tools",
  "describe_tool",
  "call_tool",
  "search_skills",
  "read_skill",
] as const;

export type HarnessToolName = (typeof HARNESS_TOOL_NAMES)[number];

export const HARNESS_DISCOVERY_INSTRUCTIONS =
  "Use search_tools to find Harness tools by keyword, describe_tool for one tool's schema, and call_tool with its arguments as a JSON object string in arguments_json. Use search_skills to find skills and read_skill to load one.";
