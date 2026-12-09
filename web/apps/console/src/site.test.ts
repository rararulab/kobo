import { expect, test } from "bun:test";
import { existsSync, readFileSync } from "node:fs";
import { join } from "node:path";

const root = join(import.meta.dir, "..");
const PAGES = ["index", "privacy", "terms", "404", "denied"];
const read = (path: string) => readFileSync(join(root, path), "utf8");

/** Where a site path is served from: a page, a public file or a build input. */
const resolves = (path: string) =>
  path === "/" ||
  [`${path}.html`, `public${path}`, path].some((file) => existsSync(join(root, file)));

test("every page has a title, a description and no dead internal link", () => {
  for (const page of PAGES) {
    const html = read(`${page}.html`);
    expect(html).toMatch(/<title>.+<\/title>/);
    expect(html).toMatch(/name="description" content=".+"/);
    const own = html.replaceAll("https://kobo.crownni.com/", "/");
    for (const [, path = ""] of own.matchAll(/(?:href|src|content)="(\/[^"]*)"/g)) {
      expect([page, path, resolves(path)]).toEqual([page, path, true]);
    }
  }
});

test("the sitemap lists only pages that exist", () => {
  const locs = [...read("public/sitemap.xml").matchAll(/<loc>https:\/\/[^/]+(\/[^<]*)<\/loc>/g)];
  expect(locs.length).toBe(3);
  for (const [, path = ""] of locs) expect([path, resolves(path)]).toEqual([path, true]);
});
