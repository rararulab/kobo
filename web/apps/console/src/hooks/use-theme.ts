import { useCallback, useEffect, useState } from "react";

export type ThemeMode = "dark" | "light";

/** Night is Kobo's look; light is a choice, saved only when someone makes it. Mirrors public/theme.js. */
export function useTheme() {
  const [theme, setTheme] = useState<ThemeMode>(() => {
    try {
      if (window.localStorage.getItem("kobo-look") === "light") return "light";
    } catch {
      // ignore storage errors
    }
    return "dark";
  });

  useEffect(() => {
    const root = document.documentElement;
    root.classList.remove("dark", "light");
    root.classList.add(theme);
  }, [theme]);

  const toggleTheme = useCallback(() => {
    const next = theme === "dark" ? "light" : "dark";
    setTheme(next);
    try {
      window.localStorage.setItem("kobo-look", next);
    } catch {
      // ignore
    }
  }, [theme]);

  return { theme, toggleTheme };
}
