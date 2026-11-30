"use client";

import { useMemo, useState } from "react";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { useLocale } from "@multica/views/i18n";
import { Button } from "@multica/ui/components/ui/button";
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from "@multica/ui/components/ui/dialog";
import {
  Select,
  SelectContent,
  SelectItem,
  SelectTrigger,
  SelectValue,
} from "@multica/ui/components/ui/select";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@multica/ui/components/ui/table";
import { useAdminCopy } from "../i18n";
import {
  EmptyState,
  ErrorState,
  LoadingState,
  PageHeader,
  formatDateTime,
} from "../components/shared";
import { adminKeys, adminWorkspacesOptions } from "../queries";
import { skillsApi, type AdminSkill } from "../skills";

// Every skill in the deployment. Global skills are marked, and this page is
// where a skill gains or loses global scope; it replaced the old pool-only view,
// which forced an admin to guess what was missing.
export default function SkillsPage() {
  const copy = useAdminCopy();
  const locale = useLocale();
  const queryClient = useQueryClient();

  const skillsQuery = useQuery({
    queryKey: [...adminKeys.all(), "skills-all"],
    queryFn: skillsApi.listAll,
  });
  const workspaces = useQuery(adminWorkspacesOptions({ page: 1, page_size: 100 }));
  const workspaceItems = useMemo(
    () => (workspaces.data?.items ?? []).map((ws) => ({ value: ws.id, label: ws.name })),
    [workspaces.data],
  );

  const [demoting, setDemoting] = useState<AdminSkill | null>(null);
  const [demoteWorkspace, setDemoteWorkspace] = useState("");
  const [error, setError] = useState("");

  const invalidate = () => {
    queryClient.invalidateQueries({ queryKey: [...adminKeys.all(), "skills-all"] });
    // The roles dialog draws its picker from the global pool.
    queryClient.invalidateQueries({ queryKey: ["admin", "role-skills-pool"] });
  };

  const promote = useMutation({
    mutationFn: (skillId: string) => skillsApi.promote(skillId),
    onSuccess: () => {
      invalidate();
      setError("");
    },
    onError: (err: Error) => setError(err.message),
  });

  const demote = useMutation({
    mutationFn: (vars: { skillId: string; workspaceId: string }) =>
      skillsApi.demote(vars.skillId, vars.workspaceId),
    onSuccess: () => {
      invalidate();
      setDemoting(null);
      setDemoteWorkspace("");
      setError("");
    },
    onError: (err: Error) => setError(err.message),
  });

  const skills = skillsQuery.data?.skills ?? [];

  return (
    <div className="flex flex-col gap-4">
      <PageHeader title={copy.skills.title} description={copy.skills.description} />

      {skillsQuery.isLoading ? (
        <LoadingState label={copy.common.loading} />
      ) : skillsQuery.isError ? (
        <ErrorState
          label={copy.common.error}
          onRetry={() => skillsQuery.refetch()}
          retryLabel={copy.common.refresh}
        />
      ) : skills.length === 0 ? (
        <EmptyState label={copy.skills.empty} />
      ) : (
        <>
          {error ? <p className="text-caption text-destructive">{error}</p> : null}
          <Table className="table-fixed">
            <TableHeader>
              <TableRow>
                <TableHead className="w-[19rem]">{copy.skills.name}</TableHead>
                <TableHead className="w-28">{copy.skills.scope}</TableHead>
                <TableHead className="w-44">{copy.skills.workspaceColumn}</TableHead>
                <TableHead className="w-52">{copy.skills.creator}</TableHead>
                <TableHead>{copy.skills.rolesColumn}</TableHead>
                <TableHead className="w-44">{copy.skills.updated}</TableHead>
                <TableHead className="w-48" />
              </TableRow>
            </TableHeader>
            <TableBody>
              {skills.map((skill) => (
                <TableRow key={skill.id}>
                  <TableCell className="max-w-[19rem]">
                    <div className="truncate font-medium" title={skill.name}>
                      {skill.name}
                    </div>
                    {skill.description ? (
                      <div
                        className="truncate text-caption text-muted-foreground"
                        title={skill.description}
                      >
                        {skill.description}
                      </div>
                    ) : null}
                  </TableCell>
                  <TableCell>
                    <span
                      className={
                        skill.scope === "global"
                          ? "text-caption font-medium text-primary"
                          : "text-caption text-muted-foreground"
                      }
                    >
                      {skill.scope === "global"
                        ? copy.skills.scopeGlobal
                        : copy.skills.scopeWorkspace}
                    </span>
                  </TableCell>
                  <TableCell className="truncate text-muted-foreground">
                    {skill.scope === "global"
                      ? copy.skills.scopeGlobalHint
                      : skill.workspace_name || "—"}
                  </TableCell>
                  <TableCell className="truncate text-muted-foreground">
                    {skill.creator_name || skill.creator_email || copy.skills.unknownCreator}
                  </TableCell>
                  <TableCell className="truncate text-muted-foreground">
                    {skill.roles.length > 0 ? skill.roles.join(" · ") : copy.skills.noRoles}
                  </TableCell>
                  <TableCell className="text-muted-foreground">
                    {formatDateTime(skill.updated_at, locale)}
                  </TableCell>
                  <TableCell className="text-right">
                    {skill.scope === "global" ? (
                      <Button
                        size="sm"
                        variant="outline"
                        onClick={() => {
                          setError("");
                          setDemoteWorkspace("");
                          setDemoting(skill);
                        }}
                      >
                        {copy.skills.cancelGlobal}
                      </Button>
                    ) : (
                      <Button
                        size="sm"
                        variant="outline"
                        disabled={promote.isPending}
                        onClick={() => promote.mutate(skill.id)}
                      >
                        {copy.skills.makeGlobal}
                      </Button>
                    )}
                  </TableCell>
                </TableRow>
              ))}
            </TableBody>
          </Table>
        </>
      )}

      <Dialog
        open={demoting !== null}
        onOpenChange={(next) => {
          if (!next) {
            setDemoting(null);
            setError("");
          }
        }}
      >
        <DialogContent className="sm:max-w-md">
          <DialogHeader>
            <DialogTitle>{copy.skills.demoteTitle}</DialogTitle>
            <DialogDescription>
              {copy.skills.demoteBody.replace("{name}", demoting?.name ?? "")}
            </DialogDescription>
          </DialogHeader>
          <div className="flex flex-col gap-3">
            <Select
              items={workspaceItems}
              value={demoteWorkspace}
              onValueChange={(next) => setDemoteWorkspace(next ?? "")}
            >
              <SelectTrigger className="w-full" aria-label={copy.skills.workspace}>
                <SelectValue />
              </SelectTrigger>
              <SelectContent alignItemWithTrigger={false}>
                {workspaceItems.map((item) => (
                  <SelectItem key={item.value} value={item.value}>
                    {item.label}
                  </SelectItem>
                ))}
              </SelectContent>
            </Select>
            {demoting && demoting.roles.length > 0 ? (
              <p className="text-caption text-muted-foreground">
                {copy.skills.demoteImpact.replace("{roles}", demoting.roles.join(" · "))}
              </p>
            ) : null}
            {error ? <p className="text-caption text-destructive">{error}</p> : null}
          </div>
          <DialogFooter>
            <Button variant="outline" onClick={() => setDemoting(null)}>
              {copy.common.cancel}
            </Button>
            <Button
              disabled={demoteWorkspace === "" || demote.isPending}
              onClick={() => {
                if (demoting && demoteWorkspace) {
                  demote.mutate({ skillId: demoting.id, workspaceId: demoteWorkspace });
                }
              }}
            >
              {copy.skills.cancelGlobal}
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>
    </div>
  );
}
