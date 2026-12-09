// Before first paint, so light-theme users never see a dark flash. Mirrors use-theme.ts.
// A file, not an inline script: the Content-Security-Policy allows no inline scripts.
try {
  if (localStorage.getItem("kobo-look") === "light") document.documentElement.className = "light";
} catch {}
