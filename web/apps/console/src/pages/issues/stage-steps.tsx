import { cn } from "@/lib/utils";
import type { TicketStage } from "@kobo/sdk";
import { PIPELINE_STEPS, STAGE_LABELS } from "@kobo/sdk";

/** The seven pipeline stages as a bar, with the current one marked. */
export function StageSteps({ stage }: { stage: TicketStage }) {
  const stepIdx = PIPELINE_STEPS.indexOf(stage);
  return (
    <section aria-label="流水线进度">
      <div className="mb-2 flex items-center justify-between">
        <h2 className="text-label font-medium text-muted-foreground">流水线阶段</h2>
        <span className="font-mono text-micro text-muted-foreground">
          {stepIdx >= 0 ? `第 ${stepIdx + 1} / ${PIPELINE_STEPS.length} 步` : stage}
        </span>
      </div>
      <div className="grid grid-cols-7 gap-1.5">
        {PIPELINE_STEPS.map((st, idx) => {
          const done = stepIdx >= 0 && idx < stepIdx;
          const current = idx === stepIdx;
          return (
            <div key={st} className="flex flex-col gap-1.5">
              <div
                className={cn(
                  "h-1.5 rounded-full transition-colors",
                  done && "bg-[var(--state-live)]",
                  current && "bg-[var(--state-active)]",
                  !done && !current && "bg-surface-border",
                )}
              />
              <span
                className={cn(
                  "truncate text-micro",
                  current
                    ? "font-semibold text-foreground"
                    : done
                      ? "text-muted-foreground"
                      : "text-faint-foreground",
                )}
              >
                {STAGE_LABELS[st]}
              </span>
            </div>
          );
        })}
      </div>
    </section>
  );
}
