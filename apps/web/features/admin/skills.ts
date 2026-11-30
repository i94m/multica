import { z } from "zod";
import { adminRequest } from "./request";

// The console is the only place a skill changes scope. This module lists every
// skill in the deployment (global and workspace-owned) and toggles the scope.

const skillSchema = z.object({
  id: z.string(),
  name: z.string(),
  description: z.string().default(""),
  scope: z.enum(["global", "workspace"]).default("workspace"),
  workspace_id: z.string().default(""),
  workspace_name: z.string().default(""),
  // Older servers may send null for "no roles"; treat it as empty.
  roles: z.array(z.string()).nullish().transform((value) => value ?? []),
  creator_name: z.string().default(""),
  creator_email: z.string().default(""),
  created_at: z.string().default(""),
  updated_at: z.string().default(""),
});

const skillListSchema = z.object({ skills: z.array(skillSchema) });

const workspaceSkillSchema = z.object({
  id: z.string(),
  name: z.string(),
  description: z.string().default(""),
  updated_at: z.string().default(""),
});

export type AdminSkill = z.infer<typeof skillSchema>;
export type AdminWorkspaceSkill = z.infer<typeof workspaceSkillSchema>;

const emptySkill: AdminSkill = {
  id: "",
  name: "",
  description: "",
  scope: "workspace",
  workspace_id: "",
  workspace_name: "",
  roles: [],
  creator_name: "",
  creator_email: "",
  created_at: "",
  updated_at: "",
};

export const skillsApi = {
  listAll: (): Promise<{ skills: AdminSkill[] }> =>
    adminRequest<{ skills: AdminSkill[] }>("/api/admin/skills/all", skillListSchema, {
      skills: [],
    }),
  promote: (skillId: string): Promise<AdminSkill> =>
    adminRequest<AdminSkill>(
      `/api/admin/skills/${encodeURIComponent(skillId)}/promote`,
      skillSchema,
      emptySkill,
      "POST",
    ),
  demote: (skillId: string, workspaceId: string): Promise<AdminWorkspaceSkill> =>
    adminRequest<AdminWorkspaceSkill>(
      `/api/admin/global-skills/${encodeURIComponent(skillId)}/demote`,
      workspaceSkillSchema,
      { id: "", name: "", description: "", updated_at: "" },
      "POST",
      { workspace_id: workspaceId },
    ),
};
