// Keep-sharp in the web client, without a host that sends its metadata (the media tests'
// hosts replay an encoded fixture):
//
//   - the core in wasm asks for keep-sharp metadata in its hello only when told to;
//   - the worker's sharp copy (src/media/sharp.ts), in the browser, keeps COPY cells,
//     shows HOLD cells from the copy through a drop to half the size, and draws its star
//     while cells hold.
//
// The plans the core makes from the host's metadata are covered by core/sharp's tests and
// the keep-sharp sims (`zig build test`, `zig build test-app`).

import { expect, test } from "@playwright/test";
import { build } from "esbuild";
import { readFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import path from "node:path";
import { CoreSession } from "../src/core";

const web = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const wasm = path.resolve(web, "../zig-out/web/telecons-client.wasm");

/** The hello's tile caps word (control_fast kind 32: envelope 8 bytes, caps at body 24). */
async function helloCaps(opts: { tiles: boolean; sharp: boolean }): Promise<{ caps: number; plan: unknown }> {
  let caps = -1;
  const core = await CoreSession.create(await readFile(wasm), { codecs: 1, channels: 0, ...opts }, (dg) => {
    if (dg.length === 8 + 28 && dg[2] === 32) caps = new DataView(dg.buffer, dg.byteOffset).getUint32(8 + 24, true);
  });
  core.step(performance.now() * 1000);
  const plan = core.sharpPlan(1);
  core.free();
  return { caps, plan };
}

test("the core asks for keep-sharp metadata only when the page follows its plans", async () => {
  expect((await helloCaps({ tiles: false, sharp: true })).caps).toBe(2); // sharp.wire.caps_sharp
  expect((await helloCaps({ tiles: true, sharp: true })).caps).toBe(3);
  const off = await helloCaps({ tiles: true, sharp: false });
  expect(off.caps).toBe(1);
  expect(off.plan).toBeNull();
});

test("the sharp copy holds cells through a drop to half the size, and shows the star", async ({ page, browserName }) => {
  test.skip(browserName !== "chromium", "VideoFrame from a canvas and OffscreenCanvas 2D checked in Chromium");
  const bundle = await build({ entryPoints: [path.join(web, "src/media/sharp.ts")], bundle: true, format: "iife", globalName: "sharp", write: false, target: "es2022" });
  await page.setContent("<!doctype html><title>sharp</title>");
  await page.addScriptTag({ content: bundle.outputFiles[0].text });
  const r = await page.evaluate(() => {
    const { SharpCopy } = (window as any).sharp;
    const W = 256;
    const H = 192;
    const out = new OffscreenCanvas(W, H);
    const ctx = out.getContext("2d", { alpha: false }) as OffscreenCanvasRenderingContext2D;
    const frame = (w: number, h: number, color: string) => {
      const c = new OffscreenCanvas(w, h);
      const g = c.getContext("2d")!;
      g.fillStyle = color;
      g.fillRect(0, 0, w, h);
      return new VideoFrame(c, { timestamp: 0 });
    };
    const px = (x: number, y: number) => Array.from(ctx.getImageData(x, y, 1, 1).data.slice(0, 3));
    // 256x192 in 64-pixel cells: 4 x 3.
    const plan = (ops: number[], held: number, copies: number, reset = false) => ({ space: 7, width: W, height: H, cols: 4, rows: 3, held, copies, reset, ops: new Uint8Array(ops), cell: 64 });
    const s = new SharpCopy();
    const got: Record<string, number[]> = {};
    let f = frame(W, H, "rgb(255,0,0)");
    s.draw(ctx, f, plan(Array(12).fill(1), 0, 12, true), 0);
    f.close();
    s.drawBadge(ctx, W, H, 0);
    got.noStar = px(238, 18);
    // Half the size and blue: the top left cell holds red, the rest is the scaled video.
    f = frame(W / 2, H / 2, "rgb(0,0,255)");
    s.draw(ctx, f, plan([2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0], 1, 0), 1000);
    f.close();
    got.held = px(20, 20);
    got.heldEdge = px(63, 63);
    got.video = px(64, 20);
    got.videoFar = px(200, 150);
    s.drawBadge(ctx, W, H, 1000);
    got.star = px(238, 18);
    // The star lasts 1.5 s after the last hold.
    s.draw(ctx, (f = frame(W / 2, H / 2, "rgb(0,0,255)")), plan(Array(12).fill(0), 0, 0), 3000);
    f.close();
    s.drawBadge(ctx, W, H, 3000);
    got.starGone = px(238, 18);
    // Copy the top left cell from blue, then hold it and the bottom right over red.
    const ops = Array(12).fill(0);
    ops[0] = 1;
    s.draw(ctx, (f = frame(W / 2, H / 2, "rgb(0,0,255)")), plan(ops, 0, 1), 3100);
    f.close();
    ops[0] = 2;
    ops[11] = 2;
    s.draw(ctx, (f = frame(W, H, "rgb(255,0,0)")), plan(ops, 2, 0), 3200);
    f.close();
    got.recopied = px(20, 20);
    got.oldCopy = px(230, 170);
    got.live = px(100, 100);
    // A new space drops the copy: nothing of the old one can show.
    s.draw(ctx, (f = frame(W, H, "rgb(0,255,0)")), { ...plan(Array(12).fill(1), 0, 12, false), space: 8 }, 3300);
    f.close();
    got.newSpace = px(20, 20);
    return { got, frames: s.frames, heldFrames: s.heldFrames };
  });
  expect(r.got.noStar).toEqual([255, 0, 0]);
  expect(r.got.held).toEqual([255, 0, 0]);
  expect(r.got.heldEdge).toEqual([255, 0, 0]);
  expect(r.got.video).toEqual([0, 0, 255]);
  expect(r.got.videoFar).toEqual([0, 0, 255]);
  expect(r.got.star).toEqual([255, 255, 255]);
  expect(r.got.starGone).toEqual([0, 0, 255]);
  expect(r.got.recopied).toEqual([0, 0, 255]);
  expect(r.got.oldCopy).toEqual([255, 0, 0]);
  expect(r.got.live).toEqual([255, 0, 0]);
  expect(r.got.newSpace).toEqual([0, 255, 0]);
  expect(r.frames).toBe(6);
  expect(r.heldFrames).toBe(2);
});
