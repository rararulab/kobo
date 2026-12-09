import { expect, test } from "bun:test";
import { cn } from "./utils";

test("cn keeps the custom type scale next to a text colour", () => {
  expect(cn("text-micro", "text-muted-foreground")).toBe("text-micro text-muted-foreground");
  expect(cn("text-body", "text-caption")).toBe("text-caption");
});
