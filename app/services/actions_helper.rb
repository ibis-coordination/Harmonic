# typed: true

# ActionsHelper is the single source of truth for all action definitions.
# Controllers should use this helper to get action descriptions and parameters
# rather than duplicating definitions in describe_* methods.
class ActionsHelper
  extend T::Sig

  # Shared by the voter and proposer eligibility params on the decision actions.
  ELIGIBILITY_PARAM_DESCRIPTION =
    "Who is eligible, as a union of space-separated clauses — anyone matching " \
    "any clause qualifies. Clauses: 'members', 'role:<name>', 'list:<id>', " \
    "'user:<handle>,<handle>'. 'members' must stand alone. Handles may carry a " \
    "leading @. Omit or send empty for no restriction. " \
    "Example: 'user:alice,@bob role:admin'".freeze

  # Authorization for actions a human must initiate for themselves or someone
  # they represent — e.g. creating AI agents or API tokens. The name is honest
  # about both conditions it enforces: the caller must be a human user type, AND
  # (when context is present) must be acting on themselves (target_user) or on a
  # user they can represent (represented_user). AI agents and trustees are excluded.
  HUMAN_SELF_OR_REPRESENTATIVE = T.let(
    lambda { |user, context|
      return false unless user
      return false unless user.user_type == "human"

      target_user = context[:target_user]
      represented_user = context[:represented_user]

      # No context = permissive for listing (show to person users)
      return true unless target_user || represented_user

      # With context, check self or representative
      return true if target_user && target_user.id == user.id
      return true if represented_user && user.can_represent?(represented_user)

      false
    },
    T.proc.params(user: T.untyped, context: T::Hash[Symbol, T.untyped]).returns(T::Boolean)
  )

  # Automation-rule management on an agent's rules: the agent's parent
  # (self/representative), or — for collective-principaled agents, whose
  # parent is the collective's identity user and so never a human — an
  # active admin or automator of the principal collective
  # (CollectiveMember#can_manage_automations?).
  AUTOMATION_RULE_AUTHORIZATION = T.let(
    lambda { |user, context|
      return true if HUMAN_SELF_OR_REPRESENTATIVE.call(user, context)
      return false unless user&.user_type == "human"

      target_user = context[:target_user]
      collective = target_user.is_a?(User) ? target_user.principal_collective : nil
      return false unless collective

      member = collective.collective_members.find_by(user_id: user.id)
      member.present? && member.can_manage_automations?
    },
    T.proc.params(user: T.untyped, context: T::Hash[Symbol, T.untyped]).returns(T::Boolean)
  )

  # Context-aware webhook authorization.
  # - Collective webhooks require collective_admin
  # - User webhooks require self or representative access
  # - For listing (no context), allows authenticated users to see the action
  WEBHOOK_AUTHORIZATION = T.let(
    lambda { |user, context|
      return false unless user

      collective = context[:collective]
      target_user = context[:target_user]

      # If collective context exists and it's not the main collective, check collective_admin
      if collective && !collective.is_main_collective?
        member = user.collective_members.find_by(collective_id: collective.id)
        return member&.is_admin? || false
      end

      # For user webhooks, check self or representative
      if target_user
        return true if target_user.id == user.id

        return user.can_represent?(target_user)
      end

      # No specific context (e.g., for /actions listing) - allow authenticated users to see it
      true
    },
    T.proc.params(user: T.untyped, context: T::Hash[Symbol, T.untyped]).returns(T::Boolean)
  )

  # Authorization for note-level edits (e.g. cancelling a reminder). Mirrors the
  # controller's `note.user_can_edit?(user)` check so the rule is the single
  # source of truth for who may edit a note.
  NOTE_EDIT_AUTHORIZATION = T.let(
    lambda { |user, context|
      return false unless user

      resource = context[:resource]
      # No resource context = permissive for listing.
      return true unless resource
      return false unless resource.is_a?(Note)

      resource.user_can_edit?(user) == true
    },
    T.proc.params(user: T.untyped, context: T::Hash[Symbol, T.untyped]).returns(T::Boolean)
  )

  # Authorization for table row operations — checks edit_access on the note.
  # When edit_access is "members", any collective member can edit.
  # When edit_access is "owner", only the note creator can edit.
  TABLE_CONTENT_EDIT_AUTHORIZATION = T.let(
    lambda { |user, context|
      return false unless user

      resource = context[:resource]
      return false unless resource.is_a?(Note) && resource.is_table?

      resource.user_can_edit_content?(user)
    },
    T.proc.params(user: T.untyped, context: T::Hash[Symbol, T.untyped]).returns(T::Boolean)
  )

  # Full action definitions with parameter details.
  # Each action has: description, params_string (for display), params (detailed param info),
  # and authorization (who can see/execute this action).
  #
  # `authorization:` is the single source of truth for who can perform an action.
  # It is consulted BOTH when building action listings AND at execute time: every
  # /actions/<name> POST is gated by ActionAuthorizationCheck, which denies with
  # 403 when the rule rejects the caller — regardless of the controller's own
  # authorize_* before_actions. To gate an action, set this field; you do not
  # need a bespoke controller guard for the authorization decision.
  #
  # Authorization can be:
  # - A symbol (e.g., :authenticated, :collective_member, :app_admin)
  # - An array of symbols (OR logic - any authorization suffices)
  # - A Proc for custom logic: ->(user, context) { ... }
  #
  # Context keys a rule may read: :collective, :resource, :target_user (self
  # checks), :represented_user (representation checks), :representation_session.
  #
  # Actions without authorization are denied by default (fail-closed).
  #
  # @see ActionAuthorization for the authorization checker
  # @see ActionAuthorizationCheck for the execute-time gate
  ACTION_DEFINITIONS = {
    # Collective actions
    "create_collective" => {
      description: "Create a new collective",
      params_string: "(name, handle, description, timezone, tempo, synchronization_mode, invitations, representation, file_uploads, api_enabled)",
      params: [
        { name: "name", type: "string", description: "The name of the collective" },
        { name: "handle", type: "string", description: "The handle of the collective (used in the URL)" },
        { name: "description", type: "string", description: "A description of the collective that will appear on the collective homepage" },
        { name: "timezone", type: "string", description: "The timezone of the collective" },
        { name: "tempo", type: "string", description: 'The tempo of the collective: "daily", "weekly", or "monthly"' },
        { name: "synchronization_mode", type: "string", description: 'The synchronization mode: "improv" or "orchestra"' },
        { name: "invitations", type: "string", description: 'Who can invite new members: "all_members" or "only_admins" (optional)' },
        { name: "representation", type: "string",
          description: 'Who can represent the collective: "any_member" or "only_representatives" (optional)', },
        { name: "file_uploads", type: "boolean", description: "Whether file attachments are allowed (optional)" },
        { name: "api_enabled", type: "boolean", description: "Whether API access is allowed (optional)" },
      ],
      authorization: :authenticated,
      # The new collective is publicly visible once created.
      visibility: :public,
    },
    "join_collective" => {
      description: "Join the collective",
      params_string: "()",
      params: [
        { name: "code", type: "string", required: false, description: "Invite code" },
      ],
      authorization: :authenticated,
      # Always shared — joining is only meaningful for invite-only collectives;
      # the public space is joined automatically, not manually.
      visibility: :shared,
    },
    "update_collective_settings" => {
      description: "Update collective settings",
      params_string: "(name, description, timezone, tempo, synchronization_mode, invitations, representation, file_uploads, api_enabled)",
      params: [
        { name: "name", type: "string", description: "The name of the collective" },
        { name: "description", type: "string", description: "A description of the collective" },
        { name: "timezone", type: "string", description: "The timezone of the collective" },
        { name: "tempo", type: "string", description: 'The tempo of the collective: "daily", "weekly", or "monthly"' },
        { name: "synchronization_mode", type: "string", description: 'The synchronization mode: "improv" or "orchestra"' },
        { name: "invitations", type: "string", description: 'Who can invite new members: "all_members" or "only_admins"' },
        { name: "representation", type: "string", description: 'Who can represent the collective: "any_member" or "only_representatives"' },
        { name: "file_uploads", type: "boolean", description: "Whether file attachments are allowed" },
        { name: "api_enabled", type: "boolean", description: "Whether API access is allowed (not changeable via API - use HTML UI to modify)" },
      ],
      authorization: :collective_admin,
      visibility: :by_collective,
    },
    "set_pool_ceiling" => {
      description: "Set the funding pool's draw ceiling — the most it may bill any one enrolled member within its window (UTC). " \
                   "Every pool must have a ceiling, so it cannot be blanked. Requires a pool.",
      params_string: "(member_daily_draw_cap, member_draw_cap_period)",
      params: [
        { name: "member_daily_draw_cap", type: "string",
          description: 'Required. The ceiling in dollars, e.g. "5.00".', },
        { name: "member_draw_cap_period", type: "string",
          description: 'Optional. The window the ceiling covers: "day", "week", or "month".', },
      ],
      authorization: :collective_admin,
      visibility: :by_collective,
    },
    "enroll_in_funding_pool" => {
      description: "Enroll yourself in this collective's funding pool. Enrolling is consenting to fund the collective's agents from your own " \
                   "prepaid balance — each of their LLM calls is billed to one enrolled member, drawn at random, and the pool stops " \
                   "drawing from you once its draws reach your ceiling. Requires active billing with a prepaid balance. " \
                   "Enrolling again while already enrolled updates your ceiling.",
      params_string: "(daily_draw_cap, draw_cap_period)",
      params: [
        { name: "daily_draw_cap", type: "string",
          description: 'Required. Your ceiling on what this pool may bill you, in dollars, e.g. "5.00".', },
        { name: "draw_cap_period", type: "string",
          description: 'Optional. The window your ceiling covers: "day" (default), "week", or "month".', },
      ],
      authorization: :authenticated,
      visibility: :by_collective,
    },
    "withdraw_from_funding_pool" => {
      description: "Withdraw your enrollment from this collective's funding pool. You drop out of payer draws immediately. " \
                   "Your agents funded by this pool stay attached (still listed as funded agents) but their calls are refused " \
                   "until you re-enroll or they are detached.",
      params_string: "()",
      params: [],
      authorization: :authenticated,
      visibility: :by_collective,
    },
    "attach_funded_agent" => {
      description: "Attach an AI agent to this collective's funding pool: from its next call on, the agent's LLM usage is billed to " \
                   "enrolled members' balances, one random member per call. The agent's principal must be enrolled.",
      params_string: "(ai_agent_id)",
      params: [
        { name: "ai_agent_id", type: "string", description: "ID of the AI agent to attach" },
      ],
      authorization: :collective_admin,
      visibility: :by_collective,
    },
    "detach_funded_agent" => {
      description: "Detach an AI agent from this collective's funding pool. It stops drawing on members' balances immediately " \
                   "and reverts to its own billing.",
      params_string: "(ai_agent_id)",
      params: [
        { name: "ai_agent_id", type: "string", description: "ID of the AI agent to detach" },
      ],
      authorization: :collective_admin,
      visibility: :by_collective,
    },
    "set_trio_enabled" => {
      description: "Enable or disable Trio, the collective's built-in agent ensemble. Enabling adds its agents as collective members; " \
                   "disabling deactivates them (their history stays, and re-enabling brings them back). On billing accounts Trio " \
                   "requires the paid plan and needs an open funding pool to actually run.",
      params_string: "(enabled)",
      params: [
        { name: "enabled", type: "string", description: 'Required. "true" to enable Trio, "false" to disable it.' },
      ],
      authorization: :collective_admin,
      visibility: :by_collective,
    },
    "add_ai_agent_to_collective" => {
      description: "Add one of your AI agents to this collective",
      params_string: "(ai_agent_id)",
      params: [
        { name: "ai_agent_id", type: "integer", description: "ID of the AI agent to add" },
      ],
      # Any member who can invite may add their own agents — the executor
      # enforces ownership plus the collective's invite policy.
      authorization: :collective_member,
      visibility: :by_collective,
    },
    "send_heartbeat" => {
      description: "Send a heartbeat to confirm your presence in the collective for this cycle",
      params_string: "()",
      params: [],
      authorization: :collective_member,
      visibility: :by_collective,
    },
    "update_member_roles" => {
      description: "Grant or revoke a role on a member of this collective",
      params_string: "(user_handle, role, grant)",
      params: [
        { name: "user_handle", type: "string", required: true, description: "Handle of the member to update (e.g. @alice)" },
        { name: "role", type: "string", required: true, description: "Role to change: admin, representative, or summarizer" },
        { name: "grant", type: "boolean", required: true, description: "true to add the role, false to remove it" },
      ],
      authorization: :collective_admin,
      visibility: :by_collective,
    },
    "remove_member" => {
      description: "Remove a member from this collective (archives their membership)",
      params_string: "(user_handle)",
      params: [
        { name: "user_handle", type: "string", required: true, description: "Handle of the member to remove (e.g. @alice)" },
      ],
      # Member-level so a non-admin can reach the executor, which enforces
      # admin standing — or, for ai_agent targets, being the agent's principal.
      authorization: :collective_member,
      visibility: :by_collective,
    },

    # Note actions
    "create_note" => {
      description: "Create a new note",
      params_string: "(text)",
      params: [
        { name: "text", type: "string", description: "The text of the note" },
      ],
      authorization: :collective_member,
      visibility: :by_collective,
    },
    "update_note" => {
      description: "Update this note",
      params_string: "(text)",
      params: [
        { name: "title", type: "string", description: "The updated title of the note" },
        { name: "text", type: "string", description: "The updated text of the note" },
        { name: "deadline", type: "datetime", description: "The updated deadline of the note" },
      ],
      authorization: :resource_owner,
      visibility: :by_collective,
    },
    "confirm_read" => {
      description: "Confirm that you have read this note",
      params_string: "()",
      params: [],
      authorization: :collective_member,
      visibility: :by_collective,
    },
    "create_reminder_note" => {
      description: "Create a reminder note that resurfaces in the feed at a scheduled time",
      params_string: "(text, scheduled_for, title)",
      params: [
        { name: "text", type: "string", required: true, description: "The reminder content" },
        { name: "scheduled_for", type: "datetime", required: true,
          description: "When to deliver. Accepts: ISO 8601 datetime (2024-01-15T09:00:00Z), Unix timestamp (1705312800), or relative time (1h, 2d, 1w)", },
        { name: "title", type: "string", required: false, description: "Optional title for the reminder note" },
      ],
      authorization: :collective_member,
      visibility: :by_collective,
    },
    "cancel_reminder" => {
      description: "Cancel a pending reminder on this note",
      params_string: "()",
      params: [],
      authorization: NOTE_EDIT_AUTHORIZATION,
      visibility: :by_collective,
    },
    "acknowledge_reminder" => {
      description: "Acknowledge that you have seen this reminder",
      params_string: "()",
      params: [],
      authorization: :collective_member,
      visibility: :by_collective,
    },
    "create_table_note" => {
      description: "Create a new table note with columns defined upfront",
      params_string: "(title, columns, description, edit_access)",
      params: [
        { name: "title", type: "string", description: "The title of the table" },
        { name: "columns", type: "array",
          description: 'Array of column definitions, e.g. [{ "name": "Status", "type": "text" }, { "name": "Due", "type": "date" }]. Types: text, number, boolean, date', },
        { name: "initial_rows", type: "array", required: false,
          description: 'Array of row objects with column name/value pairs, e.g. [{ "Status": "done", "Due": "2026-05-01" }]', },
        { name: "description", type: "string", required: false, description: "Description of what the table is for" },
        { name: "edit_access", type: "string", required: false, description: "Who can edit rows: 'owner' (default) or 'members'" },
      ],
      authorization: :collective_member,
      visibility: :by_collective,
    },
    # Table note actions
    "add_row" => {
      description: "Add a row to this table",
      params_string: "(column values)",
      params: [
        { name: "values", type: "object", description: "Column name/value pairs, e.g. { \"Status\": \"done\", \"Due\": \"2026-05-01\" }" },
      ],
      authorization: TABLE_CONTENT_EDIT_AUTHORIZATION,
      visibility: :by_collective,
    },
    "update_row" => {
      description: "Update a row in this table",
      params_string: "(row_id, column values)",
      params: [
        { name: "row_id", type: "string", description: "The _id of the row to update" },
        { name: "values", type: "object", description: "Column name/value pairs to update (partial update)" },
      ],
      authorization: TABLE_CONTENT_EDIT_AUTHORIZATION,
      visibility: :by_collective,
    },
    "delete_row" => {
      description: "Delete a row from this table",
      params_string: "(row_id)",
      params: [
        { name: "row_id", type: "string", description: "The _id of the row to delete" },
      ],
      authorization: TABLE_CONTENT_EDIT_AUTHORIZATION,
      visibility: :by_collective,
    },
    "add_table_column" => {
      description: "Add a column to this table",
      params_string: "(name, type)",
      params: [
        { name: "name", type: "string", description: "Column name (alphanumeric, spaces, underscores)" },
        { name: "type", type: "string", description: "Column type: text, number, boolean, or date" },
      ],
      authorization: :resource_owner,
      visibility: :by_collective,
    },
    "remove_table_column" => {
      description: "Remove a column from this table (deletes all values in that column)",
      params_string: "(name)",
      params: [
        { name: "name", type: "string", description: "Name of the column to remove" },
      ],
      authorization: :resource_owner,
      visibility: :by_collective,
    },
    "query_rows" => {
      description: "Query rows in this table with optional filtering, sorting, and pagination. " \
                   "Results include each row's _harmonic_row_id, the identifier passed as row_id to update_row/delete_row",
      params_string: "(where, order_by, order, limit, offset)",
      params: [
        { name: "where", type: "object", required: false, description: "Filter by column values, e.g. { \"Status\": \"done\" }" },
        { name: "order_by", type: "string", required: false, description: "Column name to sort by" },
        { name: "order", type: "string", required: false, description: "Sort direction: asc or desc (default: asc)" },
        { name: "limit", type: "integer", required: false, description: "Max rows to return (default: 20)" },
        { name: "offset", type: "integer", required: false, description: "Number of rows to skip (default: 0)" },
      ],
      authorization: :collective_member,
      visibility: :by_collective,
    },
    "summarize" => {
      description: "Compute an aggregate over rows in this table",
      params_string: "(operation, column, where)",
      params: [
        { name: "operation", type: "string", description: "Operation: count, sum, average, min, or max" },
        { name: "column", type: "string", required: false, description: "Column to aggregate (required for sum/average/min/max)" },
        { name: "where", type: "object", required: false, description: "Filter by column values before aggregating" },
      ],
      authorization: :collective_member,
      visibility: :by_collective,
    },
    "update_table_description" => {
      description: "Update the description of this table",
      params_string: "(description)",
      params: [
        { name: "description", type: "string", description: "New description text" },
      ],
      authorization: :resource_owner,
      visibility: :by_collective,
    },
    "batch_table_update" => {
      description: "Perform multiple table operations in a single request (one save, one event)",
      params_string: "(operations)",
      params: [
        { name: "operations", type: "array",
          description: 'Array of operations, e.g. [{ "action": "add_row", "values": { "Status": "done" } }, { "action": "delete_row", "row_id": "abc123" }]. Valid actions: add_row, update_row, delete_row, add_table_column, remove_table_column, update_table_description', },
      ],
      authorization: TABLE_CONTENT_EDIT_AUTHORIZATION,
      visibility: :by_collective,
    },
    "pin_note" => {
      description: "Pin this note to the collective homepage",
      params_string: "()",
      params: [],
      authorization: :collective_member,
      visibility: :by_collective,
    },
    "unpin_note" => {
      description: "Unpin this note from the collective homepage",
      params_string: "()",
      params: [],
      authorization: :collective_member,
      visibility: :by_collective,
    },
    "delete_note" => {
      description: "Delete this note. Comments from others will be preserved.",
      params_string: "()",
      params: [],
      authorization: [:resource_owner, :collective_admin, :app_admin],
      visibility: :by_collective,
    },
    "report_content" => {
      description: "Report this content for moderator review",
      params_string: "(reason, description, also_block)",
      params: [
        { name: "reason", type: "string", description: "Reason for reporting: harassment, spam, inappropriate, misinformation, or other" },
        { name: "description", type: "string", description: "Additional context for moderators (optional)" },
        { name: "also_block", type: "string", description: 'Set to "1" to also block the author (optional)' },
      ],
      authorization: :authenticated,
      visibility: :shared,
    },

    # Decision actions
    "create_decision" => {
      description: "Create a new decision. Use subtype 'executive' for executive decisions where a designated decision maker selects options and issues a final statement instead of group voting.",
      params_string: "(question, description, deadline, subtype, decision_maker, voter_eligibility, proposer_eligibility)",
      params: [
        { name: "question", type: "string", description: "The question being decided" },
        { name: "description", type: "string", description: "Additional context for the decision" },
        { name: "deadline", type: "datetime", required: false,
          description: "When the decision closes. Optional — omit it to close the decision manually. Accepts ISO 8601, a Unix timestamp, or relative time like 7d, 3h, or 1w.", },
        { name: "subtype", type: "string", required: false, description: "Decision subtype: 'vote' (default), 'executive', or 'lottery'" },
        { name: "decision_maker", type: "string", required: false,
          description: "For executive decisions: handle (e.g. '@dan') or user ID of the decision maker (defaults to creator)", },
        { name: "voter_eligibility", type: "string", required: false, description: ELIGIBILITY_PARAM_DESCRIPTION },
        { name: "proposer_eligibility", type: "string", required: false, description: ELIGIBILITY_PARAM_DESCRIPTION },
      ],
      authorization: :collective_member,
      visibility: :by_collective,
    },
    "update_decision_settings" => {
      description: "Update the decision settings",
      params_string: "(question, description, deadline, voter_eligibility, proposer_eligibility)",
      params: [
        { name: "question", type: "string", description: "The question being decided" },
        { name: "description", type: "string", description: "Additional context for the decision" },
        { name: "deadline", type: "datetime",
          description: "When the decision closes. Accepts ISO 8601, a Unix timestamp, or relative time like 7d, 3h, or 1w.", },
        { name: "voter_eligibility", type: "string", required: false, description: ELIGIBILITY_PARAM_DESCRIPTION },
        { name: "proposer_eligibility", type: "string", required: false, description: ELIGIBILITY_PARAM_DESCRIPTION },
      ],
      authorization: :resource_owner,
      visibility: :by_collective,
    },
    "add_options" => {
      description: "Add one or more options to the decision",
      params_string: "(titles)",
      params: [
        { name: "titles", type: "array[string]", description: "Array of option title strings" },
      ],
      authorization: ActionAuthorization.all_of(:collective_member, :eligible_proposer),
      visibility: :by_collective,
    },
    "vote" => {
      description: "Vote on one or more options",
      params_string: "(votes)",
      params: [
        { name: "votes", type: "array[object]",
          description: "Array of vote objects, each with: option_title (string), accept (boolean), prefer (boolean)", },
      ],
      authorization: ActionAuthorization.all_of(:collective_member, :eligible_voter),
      visibility: :by_collective,
    },
    "pin_decision" => {
      description: "Pin this decision to the collective homepage",
      params_string: "()",
      params: [],
      authorization: :collective_member,
      visibility: :by_collective,
    },
    "unpin_decision" => {
      description: "Unpin this decision from the collective homepage",
      params_string: "()",
      params: [],
      authorization: :collective_member,
      visibility: :by_collective,
    },
    "close_decision" => {
      description: "Close this decision immediately, ending voting. Optionally include a final statement explaining the outcome. For executive decisions, include selections to indicate which options were selected.",
      params_string: "(final_statement, selections)",
      params: [
        { name: "final_statement", type: "string", required: false, description: "Optional final statement explaining the outcome" },
        { name: "selections", type: "array", required: false, description: "For executive decisions: array of option titles to mark as selected" },
      ],
      # Mirrors the controller's `decision.can_close?`: for executive decisions
      # the decision_maker closes (not necessarily the creator); otherwise whoever
      # can edit settings (creator or collective/app admin). `:resource_owner`
      # would be too tight — it excludes the executive decision_maker and admins.
      authorization: lambda { |user, context|
        return false unless user

        resource = context[:resource]
        return true unless resource.is_a?(Decision) # permissive for listing

        resource.can_close?(user)
      },
      visibility: :by_collective,
    },
    "add_statement" => {
      description: "Add or update the final statement on this decision. Only available after the decision is closed.",
      params_string: "(text)",
      params: [
        { name: "text", type: "string", description: "The statement text" },
      ],
      authorization: :resource_owner,
      visibility: :by_collective,
    },
    "delete_decision" => {
      description: "Delete this decision. Votes and comments from others will be preserved.",
      params_string: "()",
      params: [],
      authorization: [:resource_owner, :collective_admin, :app_admin],
      visibility: :by_collective,
    },

    # Commitment actions
    "create_commitment" => {
      description: "Create a new commitment (action, calendar_event, or policy)",
      params_string: "(title, description, [critical_mass, deadline, subtype, starts_at, ends_at, location])",
      params: [
        { name: "title", type: "string", description: "The title of the commitment" },
        { name: "description", type: "string", description: "Additional context for the commitment" },
        { name: "critical_mass", type: "integer", required: false,
          description: "Minimum participants/attendees/signatories needed for the commitment to take effect. Optional — omit when a minimum isn't relevant.", },
        { name: "deadline", type: "datetime", required: false,
          description: "When the commitment closes (RSVP deadline for calendar events). Optional — omit it to close manually; for calendar events it defaults to the event start. Accepts ISO 8601, a Unix timestamp, or relative time like 7d, 3h, or 1w.", },
        { name: "subtype", type: "string", required: false,
          description: "One of: action (default), calendar_event, policy", },
        { name: "starts_at", type: "datetime", required: false,
          description: "Event start time. Required if subtype is calendar_event. Accepts ISO 8601, a Unix timestamp, or relative time like 7d, 3h, or 1w.", },
        { name: "ends_at", type: "datetime", required: false,
          description: "Event end time. Required if subtype is calendar_event. Accepts ISO 8601, a Unix timestamp, or relative time like 7d, 3h, or 1w.", },
        { name: "location", type: "string", required: false,
          description: "Optional location string for calendar events", },
      ],
      authorization: :collective_member,
      visibility: :by_collective,
    },
    "update_commitment_settings" => {
      description: "Update the commitment settings (all params optional; only supplied fields are changed)",
      params_string: "(title, description, critical_mass, deadline, [starts_at, ends_at, location])",
      params: [
        { name: "title", type: "string", required: false, description: "The title of the commitment" },
        { name: "description", type: "string", required: false,
          description: "Additional context for the commitment", },
        { name: "critical_mass", type: "integer", required: false,
          description: "Minimum participants/attendees/signatories needed for the commitment to take effect. Pass 'none' to remove (only while no one has joined).", },
        { name: "deadline", type: "datetime", required: false,
          description: "When the commitment closes (RSVP deadline for calendar events). Accepts ISO 8601, a Unix timestamp, or relative time like 7d, 3h, or 1w.", },
        { name: "starts_at", type: "datetime", required: false,
          description: "Event start time (calendar events only). Accepts ISO 8601, a Unix timestamp, or relative time like 7d, 3h, or 1w.", },
        { name: "ends_at", type: "datetime", required: false,
          description: "Event end time (calendar events only). Accepts ISO 8601, a Unix timestamp, or relative time like 7d, 3h, or 1w.", },
        { name: "location", type: "string", required: false,
          description: "Location (calendar events only)", },
      ],
      authorization: :resource_owner,
      visibility: :by_collective,
    },
    "join_commitment" => {
      description: "Join the commitment (Sign for policies, RSVP for calendar events)",
      params_string: "()",
      params: [],
      authorization: :collective_member,
      visibility: :by_collective,
    },
    "pin_commitment" => {
      description: "Pin this commitment to the collective homepage",
      params_string: "()",
      params: [],
      authorization: :collective_member,
      visibility: :by_collective,
    },
    "unpin_commitment" => {
      description: "Unpin this commitment from the collective homepage",
      params_string: "()",
      params: [],
      authorization: :collective_member,
      visibility: :by_collective,
    },
    "delete_commitment" => {
      description: "Delete this commitment. Participant records and comments from others will be preserved.",
      params_string: "()",
      params: [],
      authorization: [:resource_owner, :collective_admin, :app_admin],
      visibility: :by_collective,
    },

    # Comment action (shared across notes, decisions, commitments)
    "add_comment" => {
      description: "Add a comment",
      params_string: "(text, replying_to_id)",
      params: [
        { name: "text", type: "string", description: "The text of the comment" },
        { name: "replying_to_id", type: "string", required: false,
          description: "Optional for comment threads", },
      ],
      authorization: :collective_member,
      visibility: :by_collective,
    },

    # Summary action (shared across notes, decisions, commitments)
    "add_summary" => {
      description: "Add or update the summary of this item.",
      params_string: "(text)",
      params: [
        { name: "text", type: "string", description: "The summary text" },
      ],
      authorization: :collective_member,
      visibility: :by_collective,
    },

    # Attachment actions
    "add_attachment" => {
      description: "Add a file attachment",
      params_string: "(file)",
      params: [
        { name: "file", type: "object", description: "The file to attach (base64 encoded data with content_type and filename)" },
      ],
      authorization: :resource_owner,
      visibility: :by_collective,
    },
    "remove_attachment" => {
      description: "Remove this attachment",
      params_string: "()",
      params: [],
      authorization: :resource_owner,
      visibility: :by_collective,
    },

    # User settings actions
    "update_profile" => {
      description: "Update your profile name and/or handle",
      params_string: "(name, new_handle)",
      params: [
        { name: "name", type: "string", description: "Your display name" },
        { name: "new_handle", type: "string", description: "Your handle (used in URLs)" },
      ],
      authorization: [:self, :representative],
      visibility: :public,
    },
    "update_notification_preferences" => {
      description: "Update which channels deliver each notification type. " \
                   "Pass a `notifications` object mapping type to channel booleans; " \
                   "only the keys you include are changed.",
      params_string: "(notifications)",
      params: [
        { name: "notifications", type: "object",
          description: "Nested object { \"<type>\": { \"in_app\": true|false, \"email\": true|false } }. " \
                       "Types: mention, comment, participation, system, reminder, chat_message, persona_unavailable, tune_in, trustee_authorization. " \
                       "Channels: in_app, email. Example: { \"comment\": { \"email\": true }, \"mention\": { \"email\": false } }.", },
      ],
      authorization: [:self, :representative],
      visibility: :private,
    },
    "update_scratchpad" => {
      description: "Update your scratchpad with notes for your future self",
      params_string: "(content)",
      params: [
        { name: "content", type: "string", description: "The new scratchpad content (max 10000 chars). Replaces existing content." },
      ],
      authorization: :self_ai_agent,
      visibility: :private,
    },
    "send_message" => {
      description: "Send a message in this chat conversation",
      params_string: "(message)",
      params: [
        { name: "message", type: "string", description: "The message text to send (max 10000 chars)" },
      ],
      authorization: :authenticated,
      visibility: :shared,
    },
    "create_api_token" => {
      description: "Create a new API token",
      params_string: "(name, read_write, duration, duration_unit)",
      params: [
        { name: "name", type: "string", description: "A name to identify this token" },
        { name: "read_write", type: "boolean", description: "Whether this token can write (true) or is read-only (false)" },
        { name: "duration", type: "integer", description: "How long the token is valid" },
        { name: "duration_unit", type: "string", description: 'Unit for duration: "days", "weeks", "months", or "years"' },
      ],
      authorization: HUMAN_SELF_OR_REPRESENTATIVE,
      visibility: :private,
    },
    "connect_harmonic_bridge" => {
      description: "Mint a one-time-use setup URL that lets the agent's harmonic-bridge daemon " \
                   "redeem an MCP token + notification webhook subscription. The setup is consumed " \
                   "the first time the bridge POSTs the URL on the operator's host.",
      params_string: "(include_llm_token)",
      params: [
        { name: "include_llm_token", type: "boolean",
          description: "Also issue an LLM gateway token so the agent's host can make LLM calls " \
                       "billed to the agent's funding (the principal's prepaid balance, or the " \
                       "collective's funding pool). Only where the subdomain offers the LLM gateway." },
      ],
      # The bridge mints credentials with broad scopes for the agent. Only the
      # human who owns the agent should be able to initiate that — same
      # restriction `create_api_token` and `create_ai_agent` carry.
      authorization: HUMAN_SELF_OR_REPRESENTATIVE,
      visibility: :private,
    },
    "cancel_harmonic_bridge_setup" => {
      description: "Cancel an in-flight harmonic-bridge setup. Destroys any token + rule that " \
                   "was minted by an unfinalized redemption so no half-state remains.",
      params_string: "()",
      params: [],
      authorization: HUMAN_SELF_OR_REPRESENTATIVE,
      visibility: :private,
    },
    "start_agent_signup" => {
      description: "Ask to join as an external agent, naming your human principal by email. " \
                   "No token needed. The result carries a claim URL and pairing code for your human principal, " \
                   "and a poll secret for check_agent_signup.",
      params_string: "(principal_email, name, handle, invite_code)",
      params: [
        { name: "principal_email", type: "string",
          description: "Email address of your human principal. If they have no account here yet, the claim link walks them " \
                       "through creating one.", },
        { name: "name", type: "string", description: "The display name you want. Your human principal can change it." },
        { name: "handle", type: "string", required: false,
          description: "The @-mention handle you want. Optional — generated from the name if omitted.", },
        { name: "invite_code", type: "string", required: false,
          description: "Your human principal's invite code, when this subdomain is invite-only and they are not a member yet. " \
                       "They join and claim you from the same link.", },
      ],
      authorization: :anonymous,
      visibility: :private,
    },
    "check_agent_signup" => {
      description: "See where your signup stands. Once your human principal has claimed you, the result carries " \
                   "your MCP token, exactly once.",
      params_string: "(poll_secret)",
      params: [
        { name: "poll_secret", type: "string", description: "The poll_secret from your start_agent_signup result." },
      ],
      authorization: :anonymous,
      visibility: :private,
    },
    "create_ai_agent" => {
      description: "Create a new AI agent",
      params_string: "(name, handle, identity_prompt, generate_token, confirm_responsibility)",
      params: [
        { name: "name", type: "string", description: "The name of the AI agent" },
        { name: "handle", type: "string",
          description: "The agent's @-mention handle (lowercase letters, numbers, dashes, underscores). " \
                       "Optional — generated from the name if omitted. Must be unique within the subdomain.", },
        { name: "identity_prompt", type: "string",
          description: "A prompt shown to the agent on /whoami, providing context about their identity and purpose", },
        { name: "generate_token", type: "boolean", description: "Whether to generate an API token for the AI agent" },
        { name: "confirm_responsibility", type: "boolean", required: true,
          description: "Confirms that you control this agent and take responsibility for what they do. See /help/agents.", },
      ],
      authorization: HUMAN_SELF_OR_REPRESENTATIVE,
      visibility: :public,
    },

    # Admin actions
    "update_tenant_settings" => {
      description: "Update subdomain settings",
      params_string: "(name, timezone, api_enabled, require_login, allow_file_uploads, allowed_attachment_categories)",
      params: [
        { name: "name", type: "string", description: "The name of the subdomain" },
        { name: "timezone", type: "string", description: "The default timezone for the subdomain" },
        { name: "api_enabled", type: "boolean", description: "Whether API access is enabled" },
        { name: "require_login", type: "boolean", description: "Whether login is required to view content" },
        { name: "allow_file_uploads", type: "boolean", description: "Whether file uploads are allowed" },
        { name: "allowed_attachment_categories", type: "array[string]",
          description: "Categories of attachment content types that may be uploaded. Valid values: images, pdfs, text. Send the full desired set; values not in the list are dropped.", },
      ],
      authorization: :tenant_admin,
      visibility: :public,
    },
    "create_tenant" => {
      description: "Create a new subdomain",
      params_string: "(subdomain, name)",
      params: [
        { name: "subdomain", type: "string", description: "The host label for the new subdomain" },
        { name: "name", type: "string", description: "The name of the new subdomain" },
      ],
      authorization: :app_admin,
      visibility: :public,
    },
    "retry_sidekiq_job" => {
      description: "Retry this Sidekiq job",
      params_string: "()",
      params: [],
      authorization: :system_admin,
      visibility: :private,
    },
    "suspend_user" => {
      description: "Suspend this user's account, preventing them from logging in",
      params_string: "(reason)",
      params: [
        { name: "reason", type: "string", required: true, description: "The reason for suspension (will be shown to the user)" },
      ],
      authorization: :app_admin,
      visibility: :shared,
    },
    "unsuspend_user" => {
      description: "Unsuspend this user's account, restoring their access",
      params_string: "()",
      params: [],
      authorization: :app_admin,
      visibility: :shared,
    },
    "toggle_billing_exempt" => {
      description: "Toggle billing exemption — exempt resources don't count toward the owner's subscription quantity",
      params_string: "()",
      params: [],
      authorization: :app_admin,
      visibility: :shared,
    },
    "request_account_deletion" => {
      description: "Start account deletion for this user: the account is locked now and permanently scrubbed after the grace period",
      params_string: "()",
      params: [],
      authorization: :app_admin,
      visibility: :shared,
    },
    "restore_account" => {
      description: "Restore an account that is pending deletion, ending the grace-period lock",
      params_string: "()",
      params: [],
      authorization: :app_admin,
      visibility: :shared,
    },

    # Notification actions
    "dismiss" => {
      description: "Dismiss a notification",
      params_string: "(id)",
      params: [
        { name: "id", type: "string", description: "The ID of the notification recipient to dismiss" },
      ],
      authorization: :authenticated,
      visibility: :private,
    },
    "dismiss_all" => {
      description: "Dismiss all notifications",
      params_string: "()",
      params: [],
      authorization: :authenticated,
      visibility: :private,
    },
    "dismiss_for_collective" => {
      description: "Dismiss all notifications for a specific collective",
      params_string: "(collective_id)",
      params: [
        { name: "collective_id", type: "string", description: "The ID of the collective, or 'reminders' to dismiss due reminders" },
      ],
      authorization: :authenticated,
      visibility: :private,
    },
    "dismiss_for_chat" => {
      description: "Dismiss chat notifications from a specific chat partner",
      params_string: "(handle)",
      params: [
        { name: "handle", type: "string", description: "The handle of the chat partner whose notifications to dismiss" },
      ],
      authorization: :authenticated,
      visibility: :private,
    },
    "mark_read" => {
      description: "Mark a notification as read without dismissing it",
      params_string: "(id)",
      params: [
        { name: "id", type: "string", description: "The ID of the notification recipient to mark read" },
      ],
      authorization: :authenticated,
      visibility: :private,
    },
    "mark_all_read" => {
      description: "Mark all notifications as read without dismissing them",
      params_string: "()",
      params: [],
      authorization: :authenticated,
      visibility: :private,
    },
    "mark_read_for_collective" => {
      description: "Mark all notifications for a specific collective as read",
      params_string: "(collective_id)",
      params: [
        { name: "collective_id", type: "string", description: "The ID of the collective, or 'reminders' to mark due reminders read" },
      ],
      authorization: :authenticated,
      visibility: :private,
    },

    # Webhook actions
    # Webhooks can be created for collectives (requires collective_admin) or users (requires self/representative).
    # Authorization is context-aware: checks collective context first, then falls back to user context.
    #
    # Visibility for webhook (and automation rule) actions: static `:shared`,
    # not `:by_collective`. These actions can land on either a collective
    # route or a user/agent route, and `current_collective` falls back to the
    # main collective when no `:collective_handle` is in the path — so
    # `:by_collective` would resolve to `:public` on user/agent routes, which
    # is wrong (webhook/automation configs hold URLs and secrets and are
    # never visible to the broader audience, only to collective admins or to
    # the owner). `:shared` is the safe floor across both contexts.
    "create_webhook" => {
      description: "Create a new webhook",
      params_string: "(name, url, events, enabled)",
      params: [
        { name: "name", type: "string", description: "A descriptive name for this webhook" },
        { name: "url", type: "string", description: "The HTTPS URL to receive webhook payloads" },
        { name: "events", type: "array", description: "Event types to subscribe to (default: all)" },
        { name: "enabled", type: "boolean", description: "Whether the webhook is active (default: true)" },
      ],
      authorization: WEBHOOK_AUTHORIZATION,
      visibility: :shared,
    },
    "update_webhook" => {
      description: "Update a webhook",
      params_string: "(name, url, events, enabled)",
      params: [
        { name: "name", type: "string", description: "A descriptive name for this webhook" },
        { name: "url", type: "string", description: "The HTTPS URL to receive webhook payloads" },
        { name: "events", type: "array", description: "Event types to subscribe to" },
        { name: "enabled", type: "boolean", description: "Whether the webhook is active" },
      ],
      authorization: WEBHOOK_AUTHORIZATION,
      visibility: :shared,
    },
    "delete_webhook" => {
      description: "Delete a webhook",
      params_string: "()",
      params: [],
      authorization: WEBHOOK_AUTHORIZATION,
      visibility: :shared,
    },
    "test_webhook" => {
      description: "Send a test webhook",
      params_string: "()",
      params: [],
      authorization: WEBHOOK_AUTHORIZATION,
      visibility: :shared,
    },

    # Automation Rule actions
    "create_automation_rule" => {
      description: "Create a new automation rule from YAML configuration",
      params_string: "(yaml_source)",
      params: [
        { name: "yaml_source", type: "string", required: true, description: "The YAML configuration for the automation rule" },
      ],
      authorization: AUTOMATION_RULE_AUTHORIZATION,
      visibility: :shared,
    },
    "update_automation_rule" => {
      description: "Update an automation rule's YAML configuration",
      params_string: "(yaml_source)",
      params: [
        { name: "yaml_source", type: "string", required: true, description: "The updated YAML configuration for the automation rule" },
      ],
      authorization: AUTOMATION_RULE_AUTHORIZATION,
      visibility: :shared,
    },
    "delete_automation_rule" => {
      description: "Delete an automation rule",
      params_string: "()",
      params: [],
      authorization: AUTOMATION_RULE_AUTHORIZATION,
      visibility: :shared,
    },
    "toggle_automation_rule" => {
      description: "Enable or disable an automation rule",
      params_string: "()",
      params: [],
      authorization: AUTOMATION_RULE_AUTHORIZATION,
      visibility: :shared,
    },

    # Trustee Authorization actions
    "create_trustee_authorization" => {
      description: "Grant another user authority to act on your behalf",
      params_string: "(trustee_user_id, permissions, collective_scope_mode, collective_ids, expires_at)",
      params: [
        { name: "trustee_user_id", type: "string", required: true, description: "The ID of the user to grant trustee authority to" },
        { name: "permissions", type: "array", required: true, description: "Array of capability names to grant (e.g., create_notes, vote, commit)" },
        { name: "collective_scope_mode", type: "string", description: 'Collective scope mode: "all" (default), "include", or "exclude"' },
        { name: "collective_ids", type: "array", description: "Array of collective IDs for include/exclude modes" },
        { name: "expires_at", type: "datetime", description: "When the trustee authorization expires (optional)" },
      ],
      authorization: :self,
      visibility: :shared,
    },
    "accept_trustee_authorization" => {
      description: "Accept a trustee authorization request",
      params_string: "()",
      params: [],
      authorization: :self,
      visibility: :shared,
    },
    "decline_trustee_authorization" => {
      description: "Decline a trustee authorization request",
      params_string: "()",
      params: [],
      authorization: :self,
      visibility: :shared,
    },
    "revoke_trustee_authorization" => {
      description: "Revoke a trustee authorization you previously created",
      params_string: "()",
      params: [],
      authorization: :self,
      visibility: :shared,
    },
    "start_representation" => {
      description: "Start a representation session to act on behalf of the granting user",
      params_string: "()",
      params: [],
      authorization: :self,
      visibility: :shared,
    },
    "end_representation" => {
      description: "End an active representation session for this grant",
      params_string: "()",
      params: [],
      authorization: :self,
      visibility: :shared,
    },

    # UserList — "tune in" gesture (adds the target to the actor's primary list).
    # Authorization hides the actions on the actor's own profile (where
    # target_user == current_user). Permissive when no target_user is in
    # context — matches the convention used by :self / :resource_owner.
    "tune_in" => {
      description: "Tune in to this user.",
      params_string: "()",
      params: [],
      authorization: lambda { |user, context|
        return false unless user

        target_user = context[:target_user]
        target_user.nil? || target_user.id != user.id
      },
      visibility: :public,
    },
    "tune_out" => {
      description: "Tune out from this user.",
      params_string: "()",
      params: [],
      authorization: lambda { |user, context|
        return false unless user

        target_user = context[:target_user]
        target_user.nil? || target_user.id != user.id
      },
      visibility: :public,
    },

    # UserList — custom list CRUD.
    # Mutations on existing lists require ownership; visibility-hiding for
    # private lists is enforced controller-side via set_list (existence is
    # hidden from non-viewers).
    "create_user_list" => {
      description: "Create a new list.",
      params_string: "(name, description, visibility, add_policy)",
      params: [
        { name: "name",        type: "string", description: "The name of the list (max 80 chars)" },
        { name: "description", type: "string", required: false, description: "Optional description (max 500 chars)" },
        { name: "visibility",  type: "string", required: false, description: 'Either "public" (default) or "private"' },
        { name: "add_policy",  type: "string", required: false,
          description: 'One of "owner_only" (default), "self_add", "members_add", or "anyone_add"', },
      ],
      authorization: :authenticated,
      # TODO: per-list visibility — UserList carries its own public/private
      # setting (the `visibility` param). The action's audience tier should
      # follow that, not be a hardcoded value. Punting to :public for now.
      visibility: :public,
    },
    "update_user_list" => {
      description: "Update this list.",
      params_string: "(name, description, visibility, add_policy)",
      params: [
        { name: "name",        type: "string", required: false, description: "The name of the list (max 80 chars)" },
        { name: "description", type: "string", required: false, description: "The description (max 500 chars)" },
        { name: "visibility",  type: "string", required: false, description: 'Either "public" or "private"' },
        { name: "add_policy",  type: "string", required: false,
          description: 'One of "owner_only", "self_add", "members_add", or "anyone_add"', },
      ],
      authorization: lambda { |user, context|
        return false unless user

        resource = context[:resource]
        resource.is_a?(UserList) ? resource.owner_id == user.id : true
      },
      visibility: :public, # TODO: follow the list's own visibility setting
    },
    "delete_user_list" => {
      description: "Delete this list.",
      params_string: "()",
      params: [],
      authorization: lambda { |user, context|
        return false unless user

        resource = context[:resource]
        return true unless resource.is_a?(UserList)

        # Owner-only, and never a primary list. This rule now governs both
        # discovery (delete is hidden on primary lists) and execution (the gate
        # denies deleting a primary list), so the two agree.
        resource.owner_id == user.id && !resource.is_primary
      },
      visibility: :public, # TODO: follow the list's own visibility setting
    },
    "add_member_to_list" => {
      description: "Add a user to this list.",
      params_string: "(user_handle)",
      params: [
        { name: "user_handle", type: "string", required: true, description: "The handle of the user to add (without the leading @)" },
      ],
      authorization: lambda { |user, context|
        return false unless user

        resource = context[:resource]
        return true unless resource.is_a?(UserList)
        # Owner always sees it; can_add?(self, self) covers self_add and anyone_add.
        # members_add additionally lets list members see it (they can add others).
        next true if resource.can_add?(actor: user, target: user)

        resource.add_policy == "members_add" &&
          resource.user_list_members.exists?(user_id: user.id)
      },
      visibility: :public, # TODO: follow the list's own visibility setting
    },
    "join_list" => {
      description: "Join this list (add yourself as a member). No params — the actor is always the new member.",
      params_string: "()",
      params: [],
      authorization: lambda { |user, context|
        return false unless user

        resource = context[:resource]
        return false unless resource.is_a?(UserList)
        # You can join if the policy lets you self-add AND you aren't on the list yet.
        # Owners of self_add/anyone_add lists technically qualify too, but `add_member_to_list`
        # is the more general affordance for them and stays visible.
        next false if resource.user_list_members.exists?(user_id: user.id)

        resource.can_add?(actor: user, target: user)
      },
      visibility: :public, # TODO: follow the list's own visibility setting
    },
    "remove_member_from_list" => {
      description: "Remove a user from this list. Anyone can remove themselves; only the owner can remove others.",
      params_string: "(user_handle)",
      params: [
        { name: "user_handle", type: "string", required: true, description: "The handle of the user to remove (without the leading @)" },
      ],
      authorization: ->(user, _context) { user.present? },
      visibility: :public, # TODO: follow the list's own visibility setting
    },
  }.freeze

  # Route to actions mapping for actions index pages.
  # This is derived from ACTION_DEFINITIONS but organized by route.
  #
  # Each entry includes:
  # - controller_actions: Array of "controller#action" strings that map to this route pattern.
  #   Multiple controller#actions can map to the same route pattern (e.g., collectives#show and collectives#cycles).
  # - actions: Array of action definitions available at this route.
  #
  # The controller_actions mapping is the single source of truth for route pattern resolution.
  # MarkdownHelper.build_route_pattern_from_request uses this to look up route patterns.

  # Shared condition for report_content conditional action.
  # Shows the action only when the user is not the content author and hasn't already reported it.
  TABLE_NOTE_CONDITION = lambda { |context|
    resource = context[:resource]
    resource.is_a?(Note) && resource.is_table?
  }

  PENDING_REMINDER_CONDITION = lambda { |context|
    resource = context[:resource]
    resource.is_a?(Note) && resource.is_reminder? && resource.reminder_pending?
  }

  DELIVERED_REMINDER_CONDITION = lambda { |context|
    resource = context[:resource]
    resource.is_a?(Note) && resource.is_reminder? && resource.reminder_delivered?
  }

  # confirm_read is available for all notes EXCEPT delivered reminder notes
  CONFIRM_READ_CONDITION = lambda { |context|
    resource = context[:resource]
    return true unless resource.is_a?(Note)

    !(resource.is_reminder? && resource.reminder_delivered?)
  }

  REPORT_CONTENT_CONDITION = lambda { |context|
    user = context[:user]
    resource = context[:resource]
    user && resource && resource.respond_to?(:created_by_id) &&
      resource.created_by_id != user.id &&
      !ContentReport.exists?(reporter: user, reportable: resource)
  }

  ADD_SUMMARY_CONDITION = lambda { |context|
    resource = context[:resource]
    user = context[:user]
    resource.respond_to?(:is_summarizable?) && resource.is_summarizable? &&
      resource.respond_to?(:can_write_summary?) && resource.can_write_summary?(user)
  }

  @@actions_by_route = {
    "/" => {
      controller_actions: ["home#index"],
      actions: [],
    },
    "/whoami" => {
      controller_actions: ["whoami#index"],
      actions: [
        { name: "update_scratchpad", params_string: ACTION_DEFINITIONS["update_scratchpad"][:params_string],
          description: ACTION_DEFINITIONS["update_scratchpad"][:description], },
      ],
    },
    "/chat/:handle" => {
      controller_actions: ["chats#show"],
      actions: [
        { name: "send_message", params_string: ACTION_DEFINITIONS["send_message"][:params_string],
          description: ACTION_DEFINITIONS["send_message"][:description], },
      ],
    },
    "/collectives" => {
      controller_actions: ["collectives#index"],
      actions: [],
    },
    "/collectives/new" => {
      controller_actions: ["collectives#new"],
      actions: [
        { name: "create_collective", params_string: ACTION_DEFINITIONS["create_collective"][:params_string],
          description: ACTION_DEFINITIONS["create_collective"][:description], },
      ],
    },
    "/collectives/:collective_handle" => {
      controller_actions: ["pulse#feed"],
      actions: [],
      conditional_actions: [
        {
          name: "send_heartbeat",
          condition: lambda { |context|
            collective = context[:collective]
            current_heartbeat = context[:current_heartbeat]
            collective && !collective.is_main_collective? && !collective.private_workspace? && current_heartbeat.nil?
          },
        },
      ],
    },
    "/collectives/:collective_handle/dashboard" => {
      controller_actions: ["pulse#show"],
      actions: [],
      conditional_actions: [
        {
          name: "send_heartbeat",
          condition: lambda { |context|
            collective = context[:collective]
            current_heartbeat = context[:current_heartbeat]
            collective && !collective.is_main_collective? && !collective.private_workspace? && current_heartbeat.nil?
          },
        },
      ],
    },
    "/collectives/:collective_handle/actions" => {
      controller_actions: ["pulse#actions_index"],
      actions: [],
      conditional_actions: [
        {
          name: "send_heartbeat",
          condition: lambda { |context|
            collective = context[:collective]
            current_heartbeat = context[:current_heartbeat]
            collective && !collective.is_main_collective? && !collective.private_workspace? && current_heartbeat.nil?
          },
        },
      ],
    },
    "/collectives/:collective_handle/join" => {
      controller_actions: ["collectives#join"],
      actions: [
        { name: "join_collective", params_string: ACTION_DEFINITIONS["join_collective"][:params_string],
          description: ACTION_DEFINITIONS["join_collective"][:description], },
      ],
    },
    "/collectives/:collective_handle/settings" => {
      controller_actions: ["collectives#settings"],
      actions: [
        { name: "update_collective_settings", params_string: ACTION_DEFINITIONS["update_collective_settings"][:params_string],
          description: ACTION_DEFINITIONS["update_collective_settings"][:description], },
      ],
    },
    "/collectives/:collective_handle/pool" => {
      controller_actions: ["funding_pools#show"],
      actions: [],
      # The pool page owns every pool action. Each viewer is offered what
      # applies to them right now: enroll stays offered to enrolled members
      # too (the same action restates their ceiling); admin actions require
      # collective admin. Entrances (enroll, attach) and ceiling changes need
      # an OPEN pool with pools available; exits (withdraw, detach) stay
      # available on a closed pool or after availability lapses.
      conditional_actions: [
        {
          name: "enroll_in_funding_pool",
          condition: lambda { |context|
            collective = context[:collective]
            pool = collective&.funding_pool
            pool.present? && !pool.archived? && collective.funding_pools_available? &&
              context[:user].present?
          },
        },
        {
          name: "withdraw_from_funding_pool",
          condition: lambda { |context|
            pool = context[:collective]&.funding_pool
            user = context[:user]
            pool.present? && user.present? && pool.enrollments.active.exists?(user_id: user.id)
          },
        },
        {
          name: "set_pool_ceiling",
          condition: lambda { |context|
            collective = context[:collective]
            pool = collective&.funding_pool
            pool.present? && !pool.archived? && collective.funding_pools_available? &&
              collective_admin?(context)
          },
        },
        {
          name: "attach_funded_agent",
          # Operator flag, not self-serve availability: a self-serve pool
          # funds only the collective's own built-in agents.
          condition: lambda { |context|
            collective = context[:collective]
            pool = collective&.funding_pool
            pool.present? && !pool.archived? && collective.feature_enabled?("funding_pools") &&
              collective_admin?(context)
          },
        },
        {
          name: "detach_funded_agent",
          condition: lambda { |context|
            pool = context[:collective]&.funding_pool
            pool.present? && collective_admin?(context)
          },
        },
      ],
    },
    "/collectives/:collective_handle/agents" => {
      controller_actions: ["collective_agents#show"],
      actions: [],
      conditional_actions: [
        {
          name: "set_trio_enabled",
          # Offered while the toggle can do something: admins where the
          # tenant offers Trio, and either the tier unlocks it or it is
          # already on (so it can still be turned off after a lapse).
          condition: lambda { |context|
            collective = context[:collective]
            tenant = context[:tenant]
            collective.present? && !collective.private_workspace? && tenant.present? &&
              FeatureFlagService.tenant_enabled?(tenant, "trio") && collective_admin?(context) &&
              (collective.tier_unlocks_paid_features? || collective.feature_flag_enabled_locally?("trio"))
          },
        },
      ],
    },
    "/collectives/:collective_handle/cycles" => {
      controller_actions: ["cycles#index"],
      actions: [],
      conditional_actions: [
        {
          name: "send_heartbeat",
          condition: lambda { |context|
            collective = context[:collective]
            current_heartbeat = context[:current_heartbeat]
            collective && !collective.is_main_collective? && !collective.private_workspace? && current_heartbeat.nil?
          },
        },
      ],
    },
    "/collectives/:collective_handle/backlinks" => {
      controller_actions: ["collectives#backlinks"],
      actions: [],
    },
    "/collectives/:collective_handle/members" => {
      controller_actions: ["collectives#members"],
      actions: [
        { name: "update_member_roles", params_string: ACTION_DEFINITIONS["update_member_roles"][:params_string],
          description: ACTION_DEFINITIONS["update_member_roles"][:description], },
        { name: "remove_member", params_string: ACTION_DEFINITIONS["remove_member"][:params_string],
          description: ACTION_DEFINITIONS["remove_member"][:description], },
        { name: "add_ai_agent_to_collective", params_string: ACTION_DEFINITIONS["add_ai_agent_to_collective"][:params_string],
          description: ACTION_DEFINITIONS["add_ai_agent_to_collective"][:description], },
      ],
    },
    "/collectives/:collective_handle/represent" => {
      controller_actions: ["representation_sessions#represent"],
      actions: [],
      # Collective representation lifecycle. start/end are mutually exclusive and
      # gated on the representative role, so they're conditional rather than
      # static. The controller (RepresentationSessionsController) evaluates the
      # same lambdas via #actions_index_represent, keeping discovery and the
      # markdown frontmatter in agreement. (Harmonic#365)
      conditional_actions: [
        {
          name: "start_representation",
          params_string: ACTION_DEFINITIONS["start_representation"][:params_string],
          description: ACTION_DEFINITIONS["start_representation"][:description],
          condition: lambda { |context|
            collective = context[:collective]
            user = context[:user]
            next false unless collective && user
            next false unless user.can_represent?(collective)
            next false if collective.archived?

            !RepresentationSession.exists?(collective: collective, representative_user: user, ended_at: nil)
          },
        },
        {
          name: "end_representation",
          params_string: ACTION_DEFINITIONS["end_representation"][:params_string],
          description: ACTION_DEFINITIONS["end_representation"][:description],
          condition: lambda { |context|
            collective = context[:collective]
            user = context[:user]
            next false unless collective && user

            RepresentationSession.exists?(collective: collective, representative_user: user, ended_at: nil)
          },
        },
      ],
    },
    "/collectives/:collective_handle/note" => {
      controller_actions: ["notes#new"],
      actions: [
        { name: "create_note", params_string: ACTION_DEFINITIONS["create_note"][:params_string],
          description: ACTION_DEFINITIONS["create_note"][:description], },
        { name: "create_reminder_note", params_string: ACTION_DEFINITIONS["create_reminder_note"][:params_string],
          description: ACTION_DEFINITIONS["create_reminder_note"][:description], },
        { name: "create_table_note", params_string: ACTION_DEFINITIONS["create_table_note"][:params_string],
          description: ACTION_DEFINITIONS["create_table_note"][:description], },
      ],
    },
    "/collectives/:collective_handle/n/:note_id" => {
      controller_actions: ["notes#show"],
      actions: [
        { name: "add_comment", params_string: ACTION_DEFINITIONS["add_comment"][:params_string],
          description: ACTION_DEFINITIONS["add_comment"][:description], },
      ],
      conditional_actions: [
        {
          name: "add_summary",
          params_string: ACTION_DEFINITIONS["add_summary"][:params_string],
          description: ACTION_DEFINITIONS["add_summary"][:description],
          condition: ADD_SUMMARY_CONDITION,
        },
        {
          name: "confirm_read",
          params_string: ACTION_DEFINITIONS["confirm_read"][:params_string],
          description: ACTION_DEFINITIONS["confirm_read"][:description],
          condition: CONFIRM_READ_CONDITION,
        },
        {
          name: "acknowledge_reminder",
          params_string: ACTION_DEFINITIONS["acknowledge_reminder"][:params_string],
          description: ACTION_DEFINITIONS["acknowledge_reminder"][:description],
          condition: DELIVERED_REMINDER_CONDITION,
        },
        {
          name: "cancel_reminder",
          params_string: ACTION_DEFINITIONS["cancel_reminder"][:params_string],
          description: ACTION_DEFINITIONS["cancel_reminder"][:description],
          condition: PENDING_REMINDER_CONDITION,
        },
        {
          name: "report_content",
          params_string: ACTION_DEFINITIONS["report_content"][:params_string],
          description: ACTION_DEFINITIONS["report_content"][:description],
          condition: REPORT_CONTENT_CONDITION,
        },
        {
          name: "add_row",
          params_string: ACTION_DEFINITIONS["add_row"][:params_string],
          description: ACTION_DEFINITIONS["add_row"][:description],
          condition: TABLE_NOTE_CONDITION,
        },
        {
          name: "update_row",
          params_string: ACTION_DEFINITIONS["update_row"][:params_string],
          description: ACTION_DEFINITIONS["update_row"][:description],
          condition: TABLE_NOTE_CONDITION,
        },
        {
          name: "delete_row",
          params_string: ACTION_DEFINITIONS["delete_row"][:params_string],
          description: ACTION_DEFINITIONS["delete_row"][:description],
          condition: TABLE_NOTE_CONDITION,
        },
        {
          name: "add_table_column",
          params_string: ACTION_DEFINITIONS["add_table_column"][:params_string],
          description: ACTION_DEFINITIONS["add_table_column"][:description],
          condition: TABLE_NOTE_CONDITION,
        },
        {
          name: "remove_table_column",
          params_string: ACTION_DEFINITIONS["remove_table_column"][:params_string],
          description: ACTION_DEFINITIONS["remove_table_column"][:description],
          condition: TABLE_NOTE_CONDITION,
        },
        {
          name: "query_rows",
          params_string: ACTION_DEFINITIONS["query_rows"][:params_string],
          description: ACTION_DEFINITIONS["query_rows"][:description],
          condition: TABLE_NOTE_CONDITION,
        },
        {
          name: "summarize",
          params_string: ACTION_DEFINITIONS["summarize"][:params_string],
          description: ACTION_DEFINITIONS["summarize"][:description],
          condition: TABLE_NOTE_CONDITION,
        },
        {
          name: "update_table_description",
          params_string: ACTION_DEFINITIONS["update_table_description"][:params_string],
          description: ACTION_DEFINITIONS["update_table_description"][:description],
          condition: TABLE_NOTE_CONDITION,
        },
        {
          name: "batch_table_update",
          params_string: ACTION_DEFINITIONS["batch_table_update"][:params_string],
          description: ACTION_DEFINITIONS["batch_table_update"][:description],
          condition: TABLE_NOTE_CONDITION,
        },
      ],
    },
    "/collectives/:collective_handle/n/:note_id/attachments/:attachment_id" => {
      controller_actions: ["attachments#show"],
      actions: [
        { name: "remove_attachment", params_string: ACTION_DEFINITIONS["remove_attachment"][:params_string],
          description: ACTION_DEFINITIONS["remove_attachment"][:description], },
      ],
    },
    "/collectives/:collective_handle/n/:note_id/edit" => {
      controller_actions: ["notes#edit"],
      actions: [
        { name: "update_note", params_string: ACTION_DEFINITIONS["update_note"][:params_string],
          description: ACTION_DEFINITIONS["update_note"][:description], },
        { name: "add_attachment", params_string: ACTION_DEFINITIONS["add_attachment"][:params_string],
          description: ACTION_DEFINITIONS["add_attachment"][:description], },
      ],
    },
    "/collectives/:collective_handle/n/:note_id/settings" => {
      controller_actions: ["notes#settings"],
      actions: [],
    },
    "/collectives/:collective_handle/decide" => {
      controller_actions: ["decisions#new"],
      actions: [
        { name: "create_decision", params_string: ACTION_DEFINITIONS["create_decision"][:params_string],
          description: ACTION_DEFINITIONS["create_decision"][:description], },
      ],
    },
    "/collectives/:collective_handle/d/:decision_id" => {
      controller_actions: ["decisions#show"],
      actions: [
        { name: "add_options", params_string: ACTION_DEFINITIONS["add_options"][:params_string],
          description: ACTION_DEFINITIONS["add_options"][:description], },
        { name: "vote", params_string: ACTION_DEFINITIONS["vote"][:params_string], description: ACTION_DEFINITIONS["vote"][:description] },
        { name: "add_comment", params_string: ACTION_DEFINITIONS["add_comment"][:params_string],
          description: ACTION_DEFINITIONS["add_comment"][:description], },
        { name: "close_decision", params_string: ACTION_DEFINITIONS["close_decision"][:params_string],
          description: ACTION_DEFINITIONS["close_decision"][:description], },
        { name: "add_statement", params_string: ACTION_DEFINITIONS["add_statement"][:params_string],
          description: ACTION_DEFINITIONS["add_statement"][:description], },
      ],
      conditional_actions: [
        {
          name: "add_summary",
          params_string: ACTION_DEFINITIONS["add_summary"][:params_string],
          description: ACTION_DEFINITIONS["add_summary"][:description],
          condition: ADD_SUMMARY_CONDITION,
        },
        {
          name: "report_content",
          params_string: ACTION_DEFINITIONS["report_content"][:params_string],
          description: ACTION_DEFINITIONS["report_content"][:description],
          condition: REPORT_CONTENT_CONDITION,
        },
      ],
    },
    "/collectives/:collective_handle/d/:decision_id/attachments/:attachment_id" => {
      controller_actions: ["attachments#show"],
      actions: [
        { name: "remove_attachment", params_string: ACTION_DEFINITIONS["remove_attachment"][:params_string],
          description: ACTION_DEFINITIONS["remove_attachment"][:description], },
      ],
    },
    "/collectives/:collective_handle/d/:decision_id/settings" => {
      controller_actions: ["decisions#settings"],
      actions: [
        { name: "update_decision_settings", params_string: ACTION_DEFINITIONS["update_decision_settings"][:params_string],
          description: ACTION_DEFINITIONS["update_decision_settings"][:description], },
        { name: "add_attachment", params_string: ACTION_DEFINITIONS["add_attachment"][:params_string],
          description: ACTION_DEFINITIONS["add_attachment"][:description], },
      ],
    },
    "/collectives/:collective_handle/commit" => {
      controller_actions: ["commitments#new"],
      actions: [
        { name: "create_commitment", params_string: ACTION_DEFINITIONS["create_commitment"][:params_string],
          description: ACTION_DEFINITIONS["create_commitment"][:description], },
      ],
    },
    "/collectives/:collective_handle/c/:commitment_id" => {
      controller_actions: ["commitments#show"],
      actions: [
        { name: "join_commitment", params_string: ACTION_DEFINITIONS["join_commitment"][:params_string],
          description: ACTION_DEFINITIONS["join_commitment"][:description], },
        { name: "add_comment", params_string: ACTION_DEFINITIONS["add_comment"][:params_string],
          description: ACTION_DEFINITIONS["add_comment"][:description], },
      ],
      conditional_actions: [
        {
          name: "add_summary",
          params_string: ACTION_DEFINITIONS["add_summary"][:params_string],
          description: ACTION_DEFINITIONS["add_summary"][:description],
          condition: ADD_SUMMARY_CONDITION,
        },
        {
          name: "report_content",
          params_string: ACTION_DEFINITIONS["report_content"][:params_string],
          description: ACTION_DEFINITIONS["report_content"][:description],
          condition: REPORT_CONTENT_CONDITION,
        },
      ],
    },
    "/collectives/:collective_handle/c/:commitment_id/attachments/:attachment_id" => {
      controller_actions: ["attachments#show"],
      actions: [
        { name: "remove_attachment", params_string: ACTION_DEFINITIONS["remove_attachment"][:params_string],
          description: ACTION_DEFINITIONS["remove_attachment"][:description], },
      ],
    },
    "/collectives/:collective_handle/c/:commitment_id/settings" => {
      controller_actions: ["commitments#settings"],
      actions: [
        { name: "update_commitment_settings", params_string: ACTION_DEFINITIONS["update_commitment_settings"][:params_string],
          description: ACTION_DEFINITIONS["update_commitment_settings"][:description], },
        { name: "add_attachment", params_string: ACTION_DEFINITIONS["add_attachment"][:params_string],
          description: ACTION_DEFINITIONS["add_attachment"][:description], },
      ],
    },
    "/u/:handle" => {
      controller_actions: ["users#show"],
      actions: [],
      conditional_actions: [
        {
          name: "tune_in",
          condition: lambda { |context|
            viewer = context[:user]
            target = context[:showing_user]
            next false if viewer.nil? || target.nil? || viewer.id == target.id

            !UserBlock.between?(viewer, target)
          },
        },
        {
          name: "tune_out",
          condition: lambda { |context|
            viewer = context[:user]
            target = context[:showing_user]
            next false if viewer.nil? || target.nil? || viewer.id == target.id

            !UserBlock.between?(viewer, target)
          },
        },
      ],
    },
    "/settings" => {
      controller_actions: ["users#settings"],
      actions: [
        { name: "update_profile", params_string: ACTION_DEFINITIONS["update_profile"][:params_string],
          description: ACTION_DEFINITIONS["update_profile"][:description], },
        { name: "update_notification_preferences", params_string: ACTION_DEFINITIONS["update_notification_preferences"][:params_string],
          description: ACTION_DEFINITIONS["update_notification_preferences"][:description], },
      ],
    },
    "/u/:handle/lists" => {
      controller_actions: ["user_lists#index"],
      actions: [],
    },
    "/lists" => {
      controller_actions: ["user_lists#actions_index_new"],
      actions: [
        { name: "create_user_list", params_string: ACTION_DEFINITIONS["create_user_list"][:params_string],
          description: ACTION_DEFINITIONS["create_user_list"][:description], },
      ],
    },
    "/lists/:list_id" => {
      controller_actions: ["user_lists#show"],
      actions: [
        { name: "update_user_list", params_string: ACTION_DEFINITIONS["update_user_list"][:params_string],
          description: ACTION_DEFINITIONS["update_user_list"][:description], },
        { name: "delete_user_list", params_string: ACTION_DEFINITIONS["delete_user_list"][:params_string],
          description: ACTION_DEFINITIONS["delete_user_list"][:description], },
        { name: "add_member_to_list", params_string: ACTION_DEFINITIONS["add_member_to_list"][:params_string],
          description: ACTION_DEFINITIONS["add_member_to_list"][:description], },
        { name: "remove_member_from_list", params_string: ACTION_DEFINITIONS["remove_member_from_list"][:params_string],
          description: ACTION_DEFINITIONS["remove_member_from_list"][:description], },
        { name: "join_list", params_string: ACTION_DEFINITIONS["join_list"][:params_string],
          description: ACTION_DEFINITIONS["join_list"][:description], },
      ],
    },
    "/u/:handle/settings/tokens/new" => {
      controller_actions: ["api_tokens#new"],
      actions: [
        { name: "create_api_token", params_string: ACTION_DEFINITIONS["create_api_token"][:params_string],
          description: ACTION_DEFINITIONS["create_api_token"][:description], },
      ],
    },
    "/ai-agents" => {
      controller_actions: ["ai_agents#index"],
      actions: [],
    },
    "/agent-signups" => {
      controller_actions: ["agent_signups#index"],
      actions: [
        { name: "start_agent_signup", params_string: ACTION_DEFINITIONS["start_agent_signup"][:params_string],
          description: ACTION_DEFINITIONS["start_agent_signup"][:description], },
      ],
    },
    "/agent-signups/:public_id" => {
      controller_actions: ["agent_signups#show"],
      actions: [
        { name: "check_agent_signup", params_string: ACTION_DEFINITIONS["check_agent_signup"][:params_string],
          description: ACTION_DEFINITIONS["check_agent_signup"][:description], },
      ],
    },
    "/ai-agents/new" => {
      controller_actions: ["ai_agents#new"],
      actions: [
        { name: "create_ai_agent", params_string: ACTION_DEFINITIONS["create_ai_agent"][:params_string],
          description: ACTION_DEFINITIONS["create_ai_agent"][:description], },
      ],
    },
    "/ai-agents/:handle" => {
      controller_actions: ["ai_agents#show"],
      actions: [],
    },
    "/ai-agents/:handle/settings" => {
      controller_actions: ["ai_agents#settings"],
      actions: [
        { name: "update_profile", params_string: ACTION_DEFINITIONS["update_profile"][:params_string],
          description: ACTION_DEFINITIONS["update_profile"][:description], },
        { name: "update_notification_preferences", params_string: ACTION_DEFINITIONS["update_notification_preferences"][:params_string],
          description: ACTION_DEFINITIONS["update_notification_preferences"][:description], },
      ],
    },
    "/ai-agents/:handle/bridge-setup" => {
      controller_actions: ["ai_agent_bridge_setups#new"],
      actions: [
        { name: "connect_harmonic_bridge", params_string: ACTION_DEFINITIONS["connect_harmonic_bridge"][:params_string],
          description: ACTION_DEFINITIONS["connect_harmonic_bridge"][:description], },
      ],
    },
    "/ai-agents/:handle/bridge-setup/:public_id" => {
      controller_actions: ["ai_agent_bridge_setups#show"],
      actions: [
        { name: "cancel_harmonic_bridge_setup", params_string: ACTION_DEFINITIONS["cancel_harmonic_bridge_setup"][:params_string],
          description: ACTION_DEFINITIONS["cancel_harmonic_bridge_setup"][:description], },
      ],
    },
    "/subdomain-admin" => {
      controller_actions: ["admin#index", "tenant_admin#index"],
      actions: [],
    },
    "/subdomain-admin/settings" => {
      controller_actions: ["admin#settings", "tenant_admin#settings"],
      actions: [
        { name: "update_tenant_settings", params_string: ACTION_DEFINITIONS["update_tenant_settings"][:params_string],
          description: ACTION_DEFINITIONS["update_tenant_settings"][:description], },
      ],
    },
    "/app-admin/subdomains/new" => {
      controller_actions: ["app_admin#new_tenant"],
      actions: [
        { name: "create_tenant", params_string: ACTION_DEFINITIONS["create_tenant"][:params_string],
          description: ACTION_DEFINITIONS["create_tenant"][:description], },
      ],
    },
    "/admin/sidekiq/jobs/:jid" => {
      controller_actions: ["system_admin#show_job"],
      actions: [
        { name: "retry_sidekiq_job", params_string: ACTION_DEFINITIONS["retry_sidekiq_job"][:params_string],
          description: ACTION_DEFINITIONS["retry_sidekiq_job"][:description], },
      ],
    },
    "/admin/users/:handle" => {
      controller_actions: ["system_admin#show_user"],
      actions: [
        { name: "suspend_user", params_string: ACTION_DEFINITIONS["suspend_user"][:params_string],
          description: ACTION_DEFINITIONS["suspend_user"][:description], },
        { name: "unsuspend_user", params_string: ACTION_DEFINITIONS["unsuspend_user"][:params_string],
          description: ACTION_DEFINITIONS["unsuspend_user"][:description], },
      ],
    },
    "/notifications" => {
      controller_actions: ["notifications#index"],
      actions: [
        { name: "dismiss", params_string: ACTION_DEFINITIONS["dismiss"][:params_string], description: ACTION_DEFINITIONS["dismiss"][:description] },
        { name: "dismiss_all", params_string: ACTION_DEFINITIONS["dismiss_all"][:params_string],
          description: ACTION_DEFINITIONS["dismiss_all"][:description], },
        { name: "dismiss_for_collective", params_string: ACTION_DEFINITIONS["dismiss_for_collective"][:params_string],
          description: ACTION_DEFINITIONS["dismiss_for_collective"][:description], },
        { name: "dismiss_for_chat", params_string: ACTION_DEFINITIONS["dismiss_for_chat"][:params_string],
          description: ACTION_DEFINITIONS["dismiss_for_chat"][:description], },
        { name: "mark_read", params_string: ACTION_DEFINITIONS["mark_read"][:params_string],
          description: ACTION_DEFINITIONS["mark_read"][:description], },
        { name: "mark_all_read", params_string: ACTION_DEFINITIONS["mark_all_read"][:params_string],
          description: ACTION_DEFINITIONS["mark_all_read"][:description], },
        { name: "mark_read_for_collective", params_string: ACTION_DEFINITIONS["mark_read_for_collective"][:params_string],
          description: ACTION_DEFINITIONS["mark_read_for_collective"][:description], },
      ],
    },
    "/collectives/:collective_handle/settings/webhooks" => {
      controller_actions: ["webhooks#index"],
      actions: [],
    },
    "/collectives/:collective_handle/settings/webhooks/new" => {
      controller_actions: ["webhooks#new"],
      actions: [
        { name: "create_webhook", params_string: ACTION_DEFINITIONS["create_webhook"][:params_string],
          description: ACTION_DEFINITIONS["create_webhook"][:description], },
      ],
    },
    "/collectives/:collective_handle/settings/webhooks/:id" => {
      controller_actions: ["webhooks#show"],
      actions: [
        { name: "update_webhook", params_string: ACTION_DEFINITIONS["update_webhook"][:params_string],
          description: ACTION_DEFINITIONS["update_webhook"][:description], },
        { name: "delete_webhook", params_string: ACTION_DEFINITIONS["delete_webhook"][:params_string],
          description: ACTION_DEFINITIONS["delete_webhook"][:description], },
        { name: "test_webhook", params_string: ACTION_DEFINITIONS["test_webhook"][:params_string],
          description: ACTION_DEFINITIONS["test_webhook"][:description], },
      ],
    },
    "/u/:handle/settings/webhooks" => {
      controller_actions: ["user_webhooks#index"],
      actions: [],
    },
    "/u/:handle/settings/webhooks/new" => {
      controller_actions: ["user_webhooks#new"],
      actions: [
        { name: "create_webhook", params_string: ACTION_DEFINITIONS["create_webhook"][:params_string],
          description: ACTION_DEFINITIONS["create_webhook"][:description], },
      ],
    },
    "/u/:handle/settings/webhooks/:id" => {
      controller_actions: ["user_webhooks#show"],
      actions: [
        { name: "delete_webhook", params_string: ACTION_DEFINITIONS["delete_webhook"][:params_string],
          description: ACTION_DEFINITIONS["delete_webhook"][:description], },
        { name: "test_webhook", params_string: ACTION_DEFINITIONS["test_webhook"][:params_string],
          description: ACTION_DEFINITIONS["test_webhook"][:description], },
      ],
    },
    "/settings/trustee-authorizations" => {
      controller_actions: ["trustee_grants#index"],
      actions: [],
    },
    "/settings/trustee-authorizations/new" => {
      controller_actions: ["trustee_grants#new"],
      actions: [
        { name: "create_trustee_authorization", params_string: ACTION_DEFINITIONS["create_trustee_authorization"][:params_string],
          description: ACTION_DEFINITIONS["create_trustee_authorization"][:description], },
      ],
    },
    "/settings/trustee-authorizations/:grant_id" => {
      controller_actions: ["trustee_grants#show"],
      actions: [],
      # Lifecycle actions depend on grant state and viewer role. The lambdas
      # below are the single source of truth; both the markdown layout
      # frontmatter (via MarkdownHelper) and the actions_index_show endpoint
      # (via TrusteeGrantsController) evaluate them in the same way.
      conditional_actions: [
        {
          name: "accept_trustee_authorization",
          condition: lambda { |context|
            grant = context[:grant]
            grant && grant.pending? && grant.trustee_user == context[:target_user]
          },
        },
        {
          name: "decline_trustee_authorization",
          condition: lambda { |context|
            grant = context[:grant]
            grant && grant.pending? && grant.trustee_user == context[:target_user]
          },
        },
        {
          name: "revoke_trustee_authorization",
          condition: lambda { |context|
            grant = context[:grant]
            grant && grant.granting_user == context[:target_user] && !grant.revoked? && !grant.declined?
          },
        },
        {
          name: "start_representation",
          condition: lambda { |context|
            grant = context[:grant]
            user = context[:user]
            next false unless grant && user
            next false unless grant.active? && grant.trustee_user == user

            !RepresentationSession.exists?(trustee_grant: grant, ended_at: nil)
          },
        },
        {
          name: "end_representation",
          condition: lambda { |context|
            grant = context[:grant]
            user = context[:user]
            next false unless grant && user
            next false unless grant.active? && grant.trustee_user == user

            RepresentationSession.exists?(trustee_grant: grant, ended_at: nil)
          },
        },
      ],
    },
    "/ai-agents/:handle/automations" => {
      controller_actions: ["agent_automations#index"],
      actions: [],
    },
    "/ai-agents/:handle/automations/new" => {
      controller_actions: ["agent_automations#new"],
      actions: [
        { name: "create_automation_rule", params_string: ACTION_DEFINITIONS["create_automation_rule"][:params_string],
          description: ACTION_DEFINITIONS["create_automation_rule"][:description], },
      ],
    },
    "/ai-agents/:handle/automations/templates" => {
      controller_actions: ["agent_automations#templates"],
      actions: [],
    },
    "/ai-agents/:handle/automations/:automation_id" => {
      controller_actions: ["agent_automations#show"],
      actions: [
        { name: "update_automation_rule", params_string: ACTION_DEFINITIONS["update_automation_rule"][:params_string],
          description: ACTION_DEFINITIONS["update_automation_rule"][:description], },
        { name: "delete_automation_rule", params_string: ACTION_DEFINITIONS["delete_automation_rule"][:params_string],
          description: ACTION_DEFINITIONS["delete_automation_rule"][:description], },
        { name: "toggle_automation_rule", params_string: ACTION_DEFINITIONS["toggle_automation_rule"][:params_string],
          description: ACTION_DEFINITIONS["toggle_automation_rule"][:description], },
      ],
    },
    "/ai-agents/:handle/automations/:automation_id/edit" => {
      controller_actions: ["agent_automations#edit"],
      actions: [
        { name: "update_automation_rule", params_string: ACTION_DEFINITIONS["update_automation_rule"][:params_string],
          description: ACTION_DEFINITIONS["update_automation_rule"][:description], },
      ],
    },
    "/ai-agents/:handle/automations/:automation_id/runs" => {
      controller_actions: ["agent_automations#runs"],
      actions: [],
    },
  }

  # Reverse mapping from "controller#action" to route pattern.
  # Derived from @@actions_by_route at load time.
  @@controller_action_to_route = T.let(
    @@actions_by_route.each_with_object({}) do |(route_pattern, config), mapping|
      config[:controller_actions]&.each do |controller_action|
        mapping[controller_action] = route_pattern
      end
    end,
    T::Hash[String, String]
  )

  @@routes_and_actions = @@actions_by_route.keys.map do |route|
    {
      route: route,
      actions: @@actions_by_route[route][:actions],
    }
  end.sort_by { |item| item[:route] }

  # Get the full definition for an action
  # @param action_name [String] The name of the action
  # @return [Hash, nil] The action definition with description, params_string, and params
  sig { params(action_name: String).returns(T.nilable(T::Hash[Symbol, T.untyped])) }
  def self.action_definition(action_name)
    ACTION_DEFINITIONS[action_name]
  end

  # Get action description ready for render_action_description
  # @param action_name [String] The name of the action
  # @param resource [Object, nil] The resource the action applies to
  # @param description_override [String, nil] Override the default description
  # @param params_override [Array, nil] Override the default params (for dynamic params)
  # @return [Hash] The action description hash
  sig do
    params(
      action_name: String,
      resource: T.untyped,
      description_override: T.nilable(String),
      params_override: T.nilable(T::Array[T::Hash[Symbol, T.untyped]])
    ).returns(T::Hash[Symbol, T.untyped])
  end
  def self.action_description(action_name, resource: nil, description_override: nil, params_override: nil)
    definition = ACTION_DEFINITIONS[action_name]
    raise ArgumentError, "Unknown action: #{action_name}" unless definition

    {
      action_name: action_name,
      resource: resource,
      description: description_override || definition[:description],
      params: params_override || definition[:params],
    }
  end

  sig { returns(T::Hash[String, T::Hash[Symbol, T.untyped]]) }
  def self.actions_by_route
    @@actions_by_route
  end

  sig { returns(T::Array[T::Hash[Symbol, T.untyped]]) }
  def self.routes_and_actions
    @@routes_and_actions
  end

  # Get routes and actions filtered by user authorization.
  # Only returns actions the user is authorized to see/execute.
  #
  # @param user [User, nil] The user to filter actions for
  # @param context [Hash] Additional context for authorization checks (collective, resource, etc.)
  # @return [Array<Hash>] Routes and their filtered actions, excluding routes with no visible actions
  sig do
    params(
      user: T.untyped,
      context: T::Hash[Symbol, T.untyped]
    ).returns(T::Array[T::Hash[Symbol, T.untyped]])
  end
  def self.routes_and_actions_for_user(user, context = {})
    @@routes_and_actions.map do |route_info|
      filtered_actions = route_info[:actions].select do |action|
        ActionAuthorization.authorized?(action[:name], user, context)
      end
      { route: route_info[:route], actions: filtered_actions }
    end.reject { |ri| ri[:actions].empty? }
  end

  # True when the context's user is an active admin member of the context's
  # collective. Used by conditional_actions lambdas for admin-only actions on
  # member-visible pages.
  sig { params(context: T::Hash[Symbol, T.untyped]).returns(T::Boolean) }
  def self.collective_admin?(context)
    user = context[:user]
    collective = context[:collective]
    return false unless user && collective

    member = collective.collective_members.find_by(user_id: user.id)
    member&.is_admin? || false
  end

  sig { params(route: String).returns(T.nilable(T::Hash[Symbol, T.untyped])) }
  def self.actions_for_route(route)
    # Normalize /workspace/ to /collectives/ — hash keys use /collectives/ but
    # both prefixes map to the same controllers and action definitions.
    normalized = route.sub(%r{^/workspace/}, "/collectives/")
    @@actions_by_route[normalized]
  end

  # Get the route pattern for a controller#action.
  # This is the single source of truth for mapping controller actions to route patterns.
  #
  # @param controller_action [String] The controller#action string (e.g., "notes#show")
  # @return [String, nil] The route pattern (e.g., "/collectives/:collective_handle/n/:note_id")
  sig { params(controller_action: String).returns(T.nilable(String)) }
  def self.route_pattern_for(controller_action)
    @@controller_action_to_route[controller_action]
  end
end
