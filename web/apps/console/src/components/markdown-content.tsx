import { cn } from "@/lib/utils";
import type { ReactNode } from "react";

interface MarkdownContentProps {
  content: string;
  className?: string;
}

function isSafeUrl(url: string): boolean {
  return /^https?:\/\//i.test(url.trim());
}

function renderInline(text: string, keyPrefix: string): ReactNode[] {
  const nodes: ReactNode[] = [];
  const tokenRe =
    /(`[^`]+`|\*\*[^*]+\*\*|~~[^~]+~~|\*[^*]+\*|\[([^\]]+)\]\(([^)]+)\)|(https?:\/\/[^\s<)]+))/g;
  let last = 0;
  let idx = 0;

  for (const m of text.matchAll(tokenRe)) {
    const start = m.index ?? 0;
    if (start > last) {
      nodes.push(text.slice(last, start));
    }
    const raw = m[0];
    const k = `${keyPrefix}-${idx++}`;
    if (raw.startsWith("`") && raw.endsWith("`")) {
      nodes.push(<code key={k}>{raw.slice(1, -1)}</code>);
    } else if (raw.startsWith("**") && raw.endsWith("**")) {
      nodes.push(<strong key={k}>{renderInline(raw.slice(2, -2), `${k}b`)}</strong>);
    } else if (raw.startsWith("~~") && raw.endsWith("~~")) {
      nodes.push(<del key={k}>{renderInline(raw.slice(2, -2), `${k}d`)}</del>);
    } else if (raw.startsWith("*") && raw.endsWith("*")) {
      nodes.push(<em key={k}>{renderInline(raw.slice(1, -1), `${k}i`)}</em>);
    } else if (m[2] !== undefined && m[3] !== undefined) {
      const href = m[3].trim();
      if (isSafeUrl(href)) {
        nodes.push(
          <a key={k} href={href} target="_blank" rel="noreferrer noopener">
            {m[2]}
          </a>,
        );
      } else {
        nodes.push(m[2]);
      }
    } else if (m[4] !== undefined && isSafeUrl(m[4])) {
      nodes.push(
        <a key={k} href={m[4]} target="_blank" rel="noreferrer noopener">
          {m[4]}
        </a>,
      );
    } else {
      nodes.push(raw);
    }
    last = start + raw.length;
  }

  if (last < text.length) {
    nodes.push(text.slice(last));
  }
  return nodes;
}

function parseTableRow(line: string): string[] {
  return line
    .trim()
    .replace(/^\|/, "")
    .replace(/\|$/, "")
    .split("|")
    .map((c) => c.trim());
}

function isTableSeparator(line: string): boolean {
  return /^\|?(\s*:?-{2,}:?\s*\|)+\s*:?-{2,}:?\s*\|?$/.test(line.trim());
}

export function MarkdownContent({ content, className }: MarkdownContentProps) {
  const lines = content.replace(/\r\n/g, "\n").split("\n");
  const blocks: ReactNode[] = [];
  let i = 0;

  while (i < lines.length) {
    const line = lines[i] ?? "";
    const trimmed = line.trim();

    if (!trimmed) {
      i++;
      continue;
    }

    // Fenced code block
    if (trimmed.startsWith("```")) {
      const lang = trimmed.slice(3).trim();
      const codeLines: string[] = [];
      i++;
      while (i < lines.length && !(lines[i] ?? "").trim().startsWith("```")) {
        codeLines.push(lines[i] ?? "");
        i++;
      }
      if (i < lines.length) i++;
      blocks.push(
        <pre key={`code-${i}`}>
          {lang ? (
            <div className="mb-1.5 font-mono text-micro uppercase text-faint-foreground">
              {lang}
            </div>
          ) : null}
          <code>{codeLines.join("\n")}</code>
        </pre>,
      );
      continue;
    }

    // Horizontal rule
    if (/^(-{3,}|\*{3,}|_{3,})$/.test(trimmed)) {
      blocks.push(<hr key={`hr-${i}`} className="my-3 border-border" />);
      i++;
      continue;
    }

    // Headings
    const headingMatch = trimmed.match(/^(#{1,4})\s+(.+)$/);
    if (headingMatch) {
      const level = (headingMatch[1] ?? "#").length;
      const headingText = headingMatch[2] ?? "";
      const inner = renderInline(headingText, `h-${i}`);
      if (level === 1) blocks.push(<h1 key={`h-${i}`}>{inner}</h1>);
      else if (level === 2) blocks.push(<h2 key={`h-${i}`}>{inner}</h2>);
      else blocks.push(<h3 key={`h-${i}`}>{inner}</h3>);
      i++;
      continue;
    }

    // GFM Table
    if (line.includes("|") && i + 1 < lines.length && isTableSeparator(lines[i + 1] ?? "")) {
      const tableStart = i;
      const headers = parseTableRow(line).map((text, col) => ({
        id: `th-${tableStart}-${col}-${text}`,
        text,
      }));
      const rows: { id: string; cells: { id: string; text: string }[] }[] = [];
      i += 2;
      while (i < lines.length && (lines[i] ?? "").includes("|") && (lines[i] ?? "").trim()) {
        const rowLine = i;
        rows.push({
          id: `tr-${rowLine}`,
          cells: parseTableRow(lines[i] ?? "").map((text, col) => ({
            id: `td-${rowLine}-${col}-${text}`,
            text,
          })),
        });
        i++;
      }
      blocks.push(
        <div key={`tbl-${tableStart}`} className="scrollbar-slim overflow-x-auto">
          <table>
            <thead>
              <tr>
                {headers.map((h) => (
                  <th key={h.id}>{renderInline(h.text, h.id)}</th>
                ))}
              </tr>
            </thead>
            <tbody>
              {rows.map((row) => (
                <tr key={row.id}>
                  {row.cells.map((cell) => (
                    <td key={cell.id}>{renderInline(cell.text, cell.id)}</td>
                  ))}
                </tr>
              ))}
            </tbody>
          </table>
        </div>,
      );
      continue;
    }

    // Blockquote
    if (trimmed.startsWith(">")) {
      const quoteLines: string[] = [];
      while (i < lines.length && (lines[i] ?? "").trim().startsWith(">")) {
        quoteLines.push((lines[i] ?? "").trim().replace(/^>\s?/, ""));
        i++;
      }
      blocks.push(
        <blockquote key={`bq-${i}`}>{renderInline(quoteLines.join(" "), `bq-${i}`)}</blockquote>,
      );
      continue;
    }

    // Unordered or task list
    if (/^[-*+]\s+/.test(trimmed)) {
      const items: { checked: boolean | null; text: string; lineNo: number }[] = [];
      while (i < lines.length && /^[-*+]\s+/.test((lines[i] ?? "").trim())) {
        const rawItem = (lines[i] ?? "").trim().replace(/^[-*+]\s+/, "");
        const taskMatch = rawItem.match(/^\[([ xX])\]\s+(.*)$/);
        if (taskMatch) {
          items.push({
            checked: (taskMatch[1] ?? "").toLowerCase() === "x",
            text: taskMatch[2] ?? "",
            lineNo: i,
          });
        } else {
          items.push({ checked: null, text: rawItem, lineNo: i });
        }
        i++;
      }
      blocks.push(
        <ul key={`ul-${i}`}>
          {items.map((it) => (
            <li
              key={`li-${it.lineNo}`}
              className={it.checked !== null ? "list-none -ml-4 flex items-start gap-2" : undefined}
            >
              {it.checked !== null ? (
                <span
                  aria-hidden="true"
                  className={cn(
                    "mt-[3px] inline-flex h-3.5 w-3.5 shrink-0 items-center justify-center rounded border text-[10px]",
                    it.checked
                      ? "border-[var(--state-live)] bg-[var(--state-live-soft)] text-[var(--state-live)]"
                      : "border-surface-border text-transparent",
                  )}
                >
                  ✓
                </span>
              ) : null}
              <span>{renderInline(it.text, `li-${it.lineNo}`)}</span>
            </li>
          ))}
        </ul>,
      );
      continue;
    }

    // Ordered list
    if (/^\d+\.\s+/.test(trimmed)) {
      const items: { text: string; lineNo: number }[] = [];
      while (i < lines.length && /^\d+\.\s+/.test((lines[i] ?? "").trim())) {
        items.push({ text: (lines[i] ?? "").trim().replace(/^\d+\.\s+/, ""), lineNo: i });
        i++;
      }
      blocks.push(
        <ol key={`ol-${i}`}>
          {items.map((it) => (
            <li key={`oli-${it.lineNo}`}>{renderInline(it.text, `oli-${it.lineNo}`)}</li>
          ))}
        </ol>,
      );
      continue;
    }

    // Paragraph (join contiguous plain lines)
    const paraLines: string[] = [];
    while (i < lines.length) {
      const cur = (lines[i] ?? "").trim();
      if (
        !cur ||
        cur.startsWith("```") ||
        cur.startsWith("#") ||
        cur.startsWith(">") ||
        /^[-*+]\s+/.test(cur) ||
        /^\d+\.\s+/.test(cur)
      ) {
        break;
      }
      paraLines.push(cur);
      i++;
    }
    if (paraLines.length > 0) {
      blocks.push(<p key={`p-${i}`}>{renderInline(paraLines.join(" "), `p-${i}`)}</p>);
    }
  }

  return <div className={cn("kobo-prose [overflow-wrap:anywhere]", className)}>{blocks}</div>;
}
