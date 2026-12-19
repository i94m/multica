-- Skill CRUD

-- name: ListSkillSummariesByWorkspace :many
-- Same as ListSkillsByWorkspace but omits the SKILL.md `content` column. Used
-- by list endpoints (CLI table, web list page) where the body is never read;
-- shipping it everywhere blew up payload size on workspaces with many skills
-- and caused 15s CLI timeouts from high-latency regions (GH multica-ai/multica#2174).
SELECT id, workspace_id, name, description, config, created_by, created_at, updated_at,
       visibility, visible_to
FROM skill
WHERE workspace_id = $1 OR workspace_id IS NULL
ORDER BY name ASC;

-- name: GetSkill :one
SELECT * FROM skill
WHERE id = $1;

-- name: GetSkillVisibleInWorkspace :one
-- A skill is visible from a workspace when it belongs to that workspace or is
-- global (workspace_id IS NULL).
SELECT * FROM skill
WHERE id = $1 AND (workspace_id = $2 OR workspace_id IS NULL);

-- name: GetSkillInWorkspace :one
SELECT * FROM skill
WHERE id = $1 AND workspace_id = $2;

-- name: GetSkillByWorkspaceAndName :one
-- Used by skill import and runtime-local skill discovery to reuse a workspace
-- skill by name rather than violating UNIQUE(workspace_id, name).
SELECT * FROM skill
WHERE workspace_id = $1 AND name = $2;

-- name: CreateSkill :one
INSERT INTO skill (workspace_id, name, description, content, config, created_by, visibility, visible_to)
VALUES ($1, $2, $3, $4, $5, $6, @visibility, @visible_to::uuid[])
RETURNING *;

-- name: UpdateSkillAccess :one
-- Who may view the skill. Kept apart from UpdateSkill so content writes,
-- imports, refreshes and version restores never touch it.
UPDATE skill SET
    visibility = @visibility,
    visible_to = @visible_to::uuid[],
    updated_at = now()
WHERE id = @id
RETURNING *;

-- name: RemoveUserFromSkillVisibleTo :exec
-- A member leaving the workspace (or becoming a guest) loses every skill
-- grant there, so a later re-invite does not restore it.
UPDATE skill SET visible_to = array_remove(visible_to, @user_id::uuid)
WHERE workspace_id = @workspace_id AND @user_id::uuid = ANY(visible_to);

-- name: ListSkillAccessMemberIDs :many
-- The non-guest members among user_ids; validates a visible_to list.
SELECT user_id FROM member
WHERE workspace_id = @workspace_id
  AND user_id = ANY(@user_ids::uuid[])
  AND role <> 'guest';

-- name: UpdateSkill :one
UPDATE skill SET
    name = COALESCE(sqlc.narg('name'), name),
    description = COALESCE(sqlc.narg('description'), description),
    content = COALESCE(sqlc.narg('content'), content),
    config = COALESCE(sqlc.narg('config'), config),
    revision = revision + 1,
    updated_at = now()
WHERE id = $1
RETURNING *;

-- name: TouchSkill :one
-- Supporting-file writes change the skill as a whole, so they bump the parent's
-- updated_at and revision in the same transaction. Updating the row also takes
-- its lock, which serializes concurrent file writes on one skill with
-- UpdateSkill.
UPDATE skill SET updated_at = now(), revision = revision + 1
WHERE id = $1 AND workspace_id = $2
RETURNING *;

-- name: DeleteSkill :exec
-- Defense-in-depth: workspace_id is a SQL-layer tenant guard. See DeleteIssue.
-- skill_version has no FK, so the skill's history is removed in the same
-- statement.
WITH deleted_versions AS (
    DELETE FROM skill_version
    WHERE skill_version.skill_id = $1 AND skill_version.workspace_id = $2
)
DELETE FROM skill WHERE skill.id = $1 AND skill.workspace_id = $2;

-- name: DeleteGlobalSkill :exec
DELETE FROM skill WHERE id = $1 AND workspace_id IS NULL;

-- name: PromoteSkillToGlobal :one
-- The explicit workspace predicate makes promotion a no-op for a row that is
-- already global or moved between workspaces.
UPDATE skill SET
    workspace_id = NULL,
    updated_at = now()
WHERE id = $1 AND workspace_id = $2
RETURNING *;

-- name: MoveSkillToWorkspace :one
-- Demotion targets one workspace at a time; the caller chooses the current
-- workspace. The NULL predicate prevents moving a workspace-owned skill.
UPDATE skill SET
    workspace_id = $2,
    updated_at = now()
WHERE id = $1 AND workspace_id IS NULL
RETURNING *;

-- Skill File CRUD

-- name: ListSkillFiles :many
SELECT * FROM skill_file
WHERE skill_id = $1
ORDER BY path ASC;

-- name: ListSkillFilesBySkillIDs :many
-- Batch variant of ListSkillFiles: loads every file for a set of skills in one
-- round trip so LoadAgentSkills doesn't issue one query per skill on the
-- task-claim hot path. Ordered by skill_id so the caller can group in a single
-- linear pass. Like ListSkillFiles it returns full file bodies — callers that
-- only need metadata must use ListSkillFileMetadata instead. Uses
-- idx_skill_file_skill.
SELECT * FROM skill_file
WHERE skill_id = ANY(sqlc.arg('skill_ids')::uuid[])
ORDER BY skill_id, path ASC;

-- name: ListSkillFileMetadata :many
-- Metadata-only variant of ListSkillFiles: path, byte size and content hash
-- without the body. Same reason as ListSkillSummariesByWorkspace — a skill
-- whose supporting files total ~600KB cannot be listed at all when every row
-- carries its full content, and the one command that would show which file is
-- oversized was the command that timed out (GH multica-ai/multica#7498).
-- size/hash are computed in Postgres so the file bodies never leave it.
--
-- convert_to(content, 'UTF8'), never content::bytea: the cast runs the bytea
-- INPUT parser over the text, so it reads backslash escapes instead of taking
-- the bytes. A file containing `\x41` would hash as the single byte `A`, and
-- one containing a bare backslash — a regex `\d+`, a Windows path, a LaTeX
-- snippet — fails outright with "invalid input syntax for type bytea",
-- turning an ordinary skill into a 500 on this endpoint.
SELECT id, skill_id, path,
       octet_length(content)::bigint AS size,
       encode(sha256(convert_to(content, 'UTF8')), 'hex') AS content_hash,
       created_at, updated_at
FROM skill_file
WHERE skill_id = $1
ORDER BY path ASC;

-- name: GetSkillFile :one
SELECT * FROM skill_file
WHERE id = $1;

-- name: UpsertSkillFile :one
INSERT INTO skill_file (skill_id, path, content)
VALUES ($1, $2, $3)
ON CONFLICT (skill_id, path) DO UPDATE SET
    content = EXCLUDED.content,
    updated_at = now()
RETURNING *;

-- name: DeleteSkillFile :exec
DELETE FROM skill_file WHERE id = $1;

-- name: DeleteSkillFilesBySkill :exec
DELETE FROM skill_file WHERE skill_id = $1;

-- Agent-Skill junction

-- name: ListAgentSkills :many
-- Deprecated union kept for callers outside the claim path. Global skills are
-- no longer applied automatically; an agent acquires a skill through its role
-- or through an enabled binding of its own.
SELECT s.* FROM skill s
WHERE EXISTS (
        SELECT 1 FROM agent_skill ask
        WHERE ask.agent_id = $1
          AND ask.skill_id = s.id
          AND ask.enabled = TRUE
    )
   OR EXISTS (
        SELECT 1 FROM agent a
        JOIN agent_role_skill ars ON ars.role_id = a.role_id
        WHERE a.id = $1 AND ars.skill_id = s.id
    )
ORDER BY s.name ASC;

-- name: ListAgentSkillsByIDs :many
-- Scoped variant of ListAgentSkills: the same effective-skill predicate,
-- narrowed to a set of requested skill IDs. The skill-bundle resolve path asks
-- for one skill per request, so loading the agent's whole set there costs a
-- full read and hash of every skill on every request. The predicate is also
-- the authorization: an ID that is neither global nor enabled for this agent
-- returns no row, which the caller reports as not-found.
SELECT s.* FROM skill s
WHERE s.id = ANY(sqlc.arg('skill_ids')::uuid[])
  AND (
      EXISTS (
          SELECT 1 FROM agent_skill ask
          WHERE ask.agent_id = $1
            AND ask.skill_id = s.id
            AND ask.enabled = TRUE
      )
      OR EXISTS (
          SELECT 1 FROM agent a
          JOIN agent_role_skill ars ON ars.role_id = a.role_id
          WHERE a.id = $1 AND ars.skill_id = s.id
      )
  )
ORDER BY s.name ASC;

-- name: ListAgentSkillSummaries :many
-- Summary variant for the agent skills list endpoint — omits `content` for
-- the same reason as ListSkillSummariesByWorkspace.
--
-- Global skills are listed for every agent and always report enabled: they
-- are applied automatically and cannot be disabled per agent. Workspace
-- skills appear only with a binding row and keep that row's enabled state.
SELECT s.id, s.workspace_id, s.name, s.description, s.config, s.created_by, s.created_at, s.updated_at,
       CASE WHEN ars.skill_id IS NOT NULL THEN TRUE ELSE ask.enabled END::boolean AS enabled,
       CASE WHEN ars.skill_id IS NOT NULL THEN 'role' ELSE 'agent' END::text AS source,
       s.visibility, s.visible_to
FROM skill s
LEFT JOIN agent_skill ask ON ask.skill_id = s.id AND ask.agent_id = $1
LEFT JOIN agent a ON a.id = $1
LEFT JOIN agent_role_skill ars ON ars.skill_id = s.id AND ars.role_id = a.role_id
WHERE ask.agent_id IS NOT NULL OR ars.skill_id IS NOT NULL
ORDER BY s.name ASC;

-- name: ListAgentSkillNamesByAgentIDs :many
-- Global skills apply to every agent, so the roster segment must list them even
-- when an agent has no binding row at all.
SELECT agents.agent_id::uuid AS agent_id, s.name
FROM unnest(sqlc.arg('agent_ids')::uuid[]) AS agents(agent_id)
JOIN skill s ON EXISTS (
                 SELECT 1 FROM agent_skill ask
                 WHERE ask.agent_id = agents.agent_id
                   AND ask.skill_id = s.id
                   AND ask.enabled = TRUE
             )
             OR EXISTS (
                 SELECT 1 FROM agent a
                 JOIN agent_role_skill ars ON ars.role_id = a.role_id
                 WHERE a.id = agents.agent_id AND ars.skill_id = s.id
             )
ORDER BY agents.agent_id, s.name ASC;

-- name: AddAgentSkill :exec
INSERT INTO agent_skill (agent_id, skill_id)
VALUES ($1, $2)
ON CONFLICT DO NOTHING;

-- name: SetAgentSkillEnabled :execrows
UPDATE agent_skill
SET enabled = $3
WHERE agent_id = $1 AND skill_id = $2;

-- name: RemoveAgentSkill :exec
DELETE FROM agent_skill
WHERE agent_id = $1 AND skill_id = $2;

-- name: RemoveAgentSkillsNotIn :exec
-- Unbinds every skill not in keep_skill_ids. Bindings that stay are left
-- untouched, so their enabled flag survives a full replace. A NULL list is
-- treated as empty and removes everything.
DELETE FROM agent_skill
WHERE agent_id = @agent_id
  AND skill_id <> ALL(COALESCE(sqlc.narg('keep_skill_ids')::uuid[], '{}'::uuid[]));

-- name: ListAgentSkillIDs :many
-- Every skill bound to the agent, enabled or not.
SELECT skill_id FROM agent_skill WHERE agent_id = $1;

-- Role-skill junction
--
-- A role is an agent's job definition; its skills are inherited by every agent
-- bound to that role and cannot be disabled per agent. See agent_role_skill.

-- name: ListGlobalSkillsForAdmin :many
-- Admin console read: the skill pool roles may draw from. Only global skills
-- are eligible (a workspace-owned skill must not ride a role into another
-- tenant), so this is the whole picker. The creator is joined for the console
-- list, which shows who added each skill.
SELECT
    s.*,
    COALESCE(u.name, '') AS creator_name,
    COALESCE(u.email, '') AS creator_email
FROM skill s
LEFT JOIN "user" u ON u.id = s.created_by
WHERE s.workspace_id IS NULL
ORDER BY lower(s.name);

-- name: ListRoleSkills :many
SELECT s.* FROM skill s
JOIN agent_role_skill ars ON ars.skill_id = s.id
WHERE ars.role_id = $1
ORDER BY ars.position ASC, s.name ASC;

-- name: ListSkillRoleNamesByWorkspace :many
-- Which roles grant each skill visible in this workspace, for the skills list's
-- role column. Roles are platform-level, so every role that carries the skill
-- is reported; the workspace filter only limits which skills are asked about.
SELECT ars.skill_id, r.name
FROM agent_role_skill ars
JOIN agent_role r ON r.id = ars.role_id
JOIN skill s ON s.id = ars.skill_id
WHERE s.workspace_id = @workspace_id OR s.workspace_id IS NULL
ORDER BY r.name ASC;

-- name: ListRoleSkillsByAgent :many
-- The role layer of an agent's effective skill set, resolved through
-- agent.role_id. Names are returned as-is; claim-time merging applies the
-- role > agent > global precedence and dedupes by name.
SELECT s.* FROM skill s
JOIN agent_role_skill ars ON ars.skill_id = s.id
JOIN agent a ON a.role_id = ars.role_id
WHERE a.id = $1
ORDER BY s.name ASC;

-- name: ListAgentBoundSkills :many
-- The agent layer only: rows the agent enabled for itself. Global skills are
-- NOT included here — they are their own (lowest) layer.
SELECT s.* FROM skill s
JOIN agent_skill ask ON ask.skill_id = s.id
WHERE ask.agent_id = $1
  AND ask.enabled = TRUE
ORDER BY s.name ASC;

-- name: ListGlobalSkills :many
SELECT * FROM skill
WHERE workspace_id IS NULL
ORDER BY name ASC;

-- name: AddRoleSkill :exec
INSERT INTO agent_role_skill (role_id, skill_id, position)
VALUES ($1, $2, $3)
ON CONFLICT (role_id, skill_id) DO UPDATE SET position = EXCLUDED.position;

-- name: DeleteRoleSkillsByRole :exec
DELETE FROM agent_role_skill WHERE role_id = $1;

-- name: DeleteRoleSkillsBySkill :exec
DELETE FROM agent_role_skill WHERE skill_id = $1;

-- name: DeleteRoleSkillsBySkills :exec
DELETE FROM agent_role_skill WHERE skill_id = ANY(sqlc.arg('skill_ids')::uuid[]);

-- name: DeleteAgentSkillBindingsForRole :exec
-- When a skill joins a role, its existing per-agent bindings under that role
-- become dead weight (role skills cannot be disabled, so the row would read
-- "disabled" while the skill still applies). Drop them so the UI and the run
-- agree.
DELETE FROM agent_skill ask
USING agent a
WHERE ask.agent_id = a.id
  AND a.role_id = $1
  AND ask.skill_id = ANY(sqlc.arg('skill_ids')::uuid[]);

-- name: ListAgentSkillsByWorkspace :many
-- Batch agent-list read. Global skills apply to every agent in the workspace,
-- so they are emitted once per agent instead of only for agents that happen to
-- have a binding row. Workspace skills keep the binding-row behaviour, and a
-- role's skills reach every agent bound to that role.
SELECT a.id AS agent_id, s.id, s.workspace_id, s.name, s.description,
       CASE WHEN ars.skill_id IS NOT NULL THEN TRUE ELSE ask.enabled END::boolean AS enabled,
       s.created_by, s.visibility, s.visible_to
FROM agent a
JOIN skill s ON EXISTS (
                 SELECT 1 FROM agent_skill bound
                 WHERE bound.agent_id = a.id AND bound.skill_id = s.id
             )
             OR EXISTS (
                 SELECT 1 FROM agent_role_skill ars
                 WHERE ars.role_id = a.role_id AND ars.skill_id = s.id
             )
LEFT JOIN agent_skill ask ON ask.agent_id = a.id AND ask.skill_id = s.id
LEFT JOIN agent_role_skill ars ON ars.role_id = a.role_id AND ars.skill_id = s.id
WHERE a.workspace_id = $1
ORDER BY s.name ASC;

-- Skill versions

-- name: LockSkillForVersioning :one
-- Serializes version-number allocation for one skill. Every content write
-- takes this row lock inside its transaction before reading the latest
-- version, so concurrent writers cannot allocate the same number. The same
-- lock makes the base_revision check and the write that follows atomic.
SELECT * FROM skill WHERE id = $1 FOR UPDATE;

-- name: GetLatestSkillVersion :one
SELECT version, content_hash FROM skill_version
WHERE skill_id = $1
ORDER BY version DESC
LIMIT 1;

-- name: CreateSkillVersion :one
INSERT INTO skill_version (
    workspace_id, skill_id, version, name, description, content, files,
    content_hash, source, restored_from_version, created_by, created_at
)
VALUES (
    @workspace_id, @skill_id, @version, @name, @description, @content, @files,
    @content_hash, @source, sqlc.narg('restored_from_version'), sqlc.narg('created_by'),
    COALESCE(sqlc.narg('created_at')::timestamptz, now())
)
RETURNING id, workspace_id, skill_id, version, name, source, restored_from_version, created_by, created_at;

-- name: ListSkillVersions :many
-- Metadata only: snapshots can be large, and the list never shows bodies.
SELECT id, workspace_id, skill_id, version, name, source, restored_from_version, created_by, created_at
FROM skill_version
WHERE skill_id = $1 AND workspace_id = $2
ORDER BY version DESC;

-- name: GetSkillVersion :one
SELECT * FROM skill_version
WHERE skill_id = $1 AND workspace_id = $2 AND version = $3;

-- name: ListWorkspaceSkillsForAdmin :many
-- Admin console read: skills a workspace owns, so the console can promote one
-- to the global pool. Global skills are excluded — they are already there.
SELECT * FROM skill
WHERE workspace_id = $1
ORDER BY lower(name);

-- name: ListGlobalSkillRoleGrants :many
-- Admin console read: which roles grant each global skill, so the pool page
-- can show impact before a skill is demoted back to a workspace.
SELECT ars.skill_id, r.name AS role_name
FROM agent_role_skill ars
JOIN agent_role r ON r.id = ars.role_id
JOIN skill s ON s.id = ars.skill_id
WHERE s.workspace_id IS NULL
ORDER BY lower(r.name);

-- name: ListAllSkillsForAdmin :many
-- Admin console read: every skill in the deployment, with its scope (a NULL
-- workspace means global), the owning workspace, and who added it.
SELECT
    s.*,
    COALESCE(w.name, '') AS workspace_name,
    COALESCE(u.name, '') AS creator_name,
    COALESCE(u.email, '') AS creator_email
FROM skill s
LEFT JOIN workspace w ON w.id = s.workspace_id
LEFT JOIN "user" u ON u.id = s.created_by
ORDER BY s.workspace_id NULLS FIRST, lower(s.name);
