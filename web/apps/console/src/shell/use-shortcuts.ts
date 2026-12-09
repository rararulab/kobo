import { useEffect, useRef } from "react";

/** Keys whose character would otherwise land in the field they open. */
const PREVENT = new Set(["c", "/", "mod+k"]);

/** Single-key shortcuts, ignored while typing. `mod+k` (⌘K or Ctrl+K) works everywhere. */
export function useShortcuts(keys: Record<string, () => void>) {
  const latest = useRef(keys);
  latest.current = keys;
  useEffect(() => {
    function onKeyDown(e: KeyboardEvent) {
      const palette = (e.metaKey || e.ctrlKey) && e.key.toLowerCase() === "k";
      const typing = /^(INPUT|TEXTAREA|SELECT)$/.test(document.activeElement?.tagName ?? "");
      if (typing && !palette) return;
      const key = palette ? "mod+k" : e.key.toLowerCase();
      const run = latest.current[key];
      if (!run) return;
      if (PREVENT.has(key)) e.preventDefault();
      run();
    }
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, []);
}
