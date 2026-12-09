// Before first paint, so light-theme users never see a dark flash. Mirrors use-theme.ts.
// A file, not an inline script: the Content-Security-Policy allows no inline scripts.
try {
  const saved = localStorage.getItem("kobo-theme");
  const light = saved ? saved === "light" : matchMedia("(prefers-color-scheme: light)").matches;
  if (light) document.documentElement.className = "light";
} catch {}
