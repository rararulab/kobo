import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import type { KoboClient, Project } from "@kobo/sdk";
import { useState } from "react";

/** The project's one-line description, edited in place. */
export function ProjectDescription({
  project,
  client,
  onSaved,
}: {
  project: Project;
  client: KoboClient;
  onSaved: (msg: string) => void;
}) {
  const current = project.description ?? "";
  const [draft, setDraft] = useState<string | null>(null);
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState("");

  async function save(text: string) {
    setSaving(true);
    setError("");
    try {
      await client.describeProject(project.id, text);
      setDraft(null);
      onSaved("已保存项目介绍");
    } catch (err) {
      const name = err instanceof Error ? err.message : "未知错误";
      setError(name === "InvalidRequest" ? "太长了：最多约 100 个汉字" : `保存失败：${name}`);
    } finally {
      setSaving(false);
    }
  }

  if (draft === null) {
    return (
      <button
        type="button"
        title="点击修改"
        onClick={() => setDraft(current)}
        className="w-fit max-w-full cursor-pointer text-left text-label text-muted-foreground [overflow-wrap:anywhere] hover:text-foreground"
      >
        {current || "+ 加一句介绍"}
      </button>
    );
  }
  return (
    <form
      className="flex max-w-xl flex-wrap items-center gap-2"
      onSubmit={(e) => {
        e.preventDefault();
        void save(draft);
      }}
    >
      <Input
        autoFocus
        aria-label="项目介绍"
        value={draft}
        maxLength={300}
        onChange={(e) => setDraft(e.target.value)}
        placeholder="一句话说明这个项目是什么"
        className="min-w-0 flex-1 basis-56"
      />
      <Button type="submit" size="sm" disabled={saving}>
        保存
      </Button>
      <Button type="button" variant="ghost" size="sm" onClick={() => setDraft(null)}>
        取消
      </Button>
      {error ? <p className="w-full text-caption text-[var(--state-danger)]">{error}</p> : null}
    </form>
  );
}
