import house from "@/street/house.svg";
import kiln from "@/street/kiln.svg";
import shop from "@/street/shop.svg";
import store from "@/street/store.svg";
import street from "@/street/street.svg";
import { useEffect, useState } from "react";

/** Each step of a round is one workshop; `at` is where it stands along the street. */
const STEPS = [
  { label: "发现", lights: shop, at: 0.154 },
  { label: "开发", lights: house, at: 0.5 },
  { label: "验证", lights: store, at: 0.716 },
  { label: "上线", lights: kiln, at: 0.885 },
];
/** The street, with the lights on in the `lit` workshops and a label under each. */
function StreetScene({
  lit,
  labels,
  current,
  at,
  className = "street",
}: {
  lit: boolean[];
  labels: string[];
  current?: number;
  at?: number;
  className?: string;
}) {
  return (
    <div className={className} style={{ "--at": at } as React.CSSProperties}>
      <img src={street} alt="" width={1280} height={400} />
      {STEPS.map((s, i) => (
        <img key={s.label} src={s.lights} alt="" data-lit={lit[i]} />
      ))}
      <ol aria-label="每一轮的步骤">
        {STEPS.map((s, i) => (
          <li
            key={s.label}
            style={{ left: `${s.at * 100}%` }}
            data-lit={i === current}
            aria-current={i === current ? "step" : undefined}
          >
            {labels[i]}
          </li>
        ))}
      </ol>
    </div>
  );
}

/** The console's page head: words in the same night sky, and the street lit by the real work.
 *  `counts` is the tickets in progress at each step (`streetCounts`). */
export function NightHead({
  counts,
  tall = false,
  children,
}: {
  counts: number[];
  tall?: boolean;
  children: React.ReactNode;
}) {
  return (
    <div className="dark night-head text-foreground" data-tall={tall}>
      <div className="mx-auto w-full max-w-[1200px] px-3 sm:px-6">
        <div className="night-words">{children}</div>
        <StreetScene
          className="street street-live"
          lit={counts.map((n) => n > 0)}
          labels={STEPS.map((s, i) => (counts[i] ? `${s.label} ${counts[i]}` : s.label))}
        />
      </div>
    </div>
  );
}

/** What Kobo does to itself: the 3-strikes rule, rollback first, self-upgrade. */
const ROUNDS = [
  "同一个错犯了三次，加一条自动检查",
  "新版本出了故障，先退回再修好",
  "新的自己通过验证，换下旧的自己",
];
const STEP_MS = 1500;
const DONE_MS = 2600;

/** The sign-in page's picture of Kobo: the light goes down the street, everything lights up when the
 *  round is done, and the next round starts. `children` is the sky above it. */
export function Street({ children }: { children: React.ReactNode }) {
  // One tick per step, plus one for "done".
  const [tick, setTick] = useState(0);
  const [running, setRunning] = useState(
    () => !window.matchMedia("(prefers-reduced-motion: reduce)").matches,
  );
  const step = tick % (STEPS.length + 1);
  const round = Math.floor(tick / (STEPS.length + 1));
  const done = step === STEPS.length;

  useEffect(() => {
    if (!running) return;
    const id = window.setTimeout(() => setTick(tick + 1), done ? DONE_MS : STEP_MS);
    return () => window.clearTimeout(id);
  }, [tick, done, running]);

  return (
    <>
      <div className="site-sky">
        {children}
        <StreetScene
          lit={STEPS.map((_, i) => done || i === step)}
          labels={STEPS.map((s) => s.label)}
          current={step}
          at={done ? 0.5 : STEPS[step]?.at}
        />
      </div>
      <section className="site-wrap works" aria-label="演示：Kobo 怎样迭代自己">
        <p>
          {ROUNDS[round % ROUNDS.length]}
          <b>{done ? "已完成，开始下一轮" : `${STEPS[step]?.label}中…`}</b>
        </p>
        <button type="button" onClick={() => setRunning(!running)}>
          {running ? "暂停" : "播放"}
        </button>
      </section>
    </>
  );
}
