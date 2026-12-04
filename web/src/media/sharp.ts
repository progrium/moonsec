// Keep-sharp (core/sharp; spec/sharp-v0.md): the page keeps a sharp copy of the picture
// at the stream's top size and, per the core's plan for each frame
// (`CoreSession.sharpPlan`), draws the decoded frame scaled to that size, copies its
// COPY cells into the copy, and draws HOLD cells from the copy. So a drop in quality or
// size never blurs cells that did not change. Cells go in row runs, one drawImage each.
// While cells hold (and 1.5 s after) a small star near the top right says so.

import { SharpOp, type SharpPlan } from "../core";

const BADGE_MS = 1500;

export class SharpCopy {
  canvas: OffscreenCanvas | null = null;
  ctx: OffscreenCanvasRenderingContext2D | null = null;
  space = -1;
  badgeUntil = 0;
  /** Frames drawn with a plan, and those that held cells. */
  frames = 0;
  heldFrames = 0;

  /** Draws `frame` into `ctx` (its canvas already `plan.width` x `plan.height`) per `plan`. */
  draw(ctx: OffscreenCanvasRenderingContext2D, frame: VideoFrame, plan: SharpPlan, nowMs: number) {
    const { width: w, height: h } = plan;
    ctx.imageSmoothingEnabled = true;
    ctx.drawImage(frame, 0, 0, w, h);
    if (plan.reset || plan.space !== this.space || !this.canvas || this.canvas.width !== w || this.canvas.height !== h) {
      this.canvas = new OffscreenCanvas(Math.max(1, w), Math.max(1, h));
      this.ctx = this.canvas.getContext("2d", { alpha: false }) as OffscreenCanvasRenderingContext2D;
      this.space = plan.space;
    }
    const copy = this.ctx!;
    copy.imageSmoothingEnabled = false;
    ctx.imageSmoothingEnabled = false;
    // COPY first (from what was just drawn), then HOLD over it: the two never share a cell.
    if (plan.copies > 0) this.runs(plan, SharpOp.copy, (x, y, rw, rh) => copy.drawImage(ctx.canvas, x, y, rw, rh, x, y, rw, rh));
    if (plan.held > 0) this.runs(plan, SharpOp.hold, (x, y, rw, rh) => ctx.drawImage(this.canvas!, x, y, rw, rh, x, y, rw, rh));
    this.frames++;
    if (plan.held > 0) {
      this.heldFrames++;
      this.badgeUntil = nowMs + BADGE_MS;
    }
  }

  /** Calls `f` for each horizontal run of cells with `op`, in pixels, trimmed to the picture. */
  private runs(plan: SharpPlan, op: SharpOp, f: (x: number, y: number, w: number, h: number) => void) {
    const { cols, rows, cell, ops, width, height } = plan;
    for (let r = 0; r < rows; r++) {
      const y = r * cell;
      const rh = Math.min(cell, height - y);
      let c = 0;
      while (c < cols) {
        if (ops[r * cols + c] !== op) {
          c++;
          continue;
        }
        const start = c;
        while (c < cols && ops[r * cols + c] === op) c++;
        const x = start * cell;
        f(x, y, Math.min(c * cell, width) - x, rh);
      }
    }
  }

  /** The star near the top right of a `width` x `height` picture, while it is due. */
  drawBadge(ctx: OffscreenCanvasRenderingContext2D, width: number, height: number, nowMs: number) {
    if (nowMs >= this.badgeUntil) return;
    const r = Math.max(10, height * 0.022);
    const cx = width - 1.8 * r, cy = 1.8 * r;
    ctx.beginPath();
    ctx.moveTo(cx, cy - r);
    ctx.quadraticCurveTo(cx, cy, cx + r, cy);
    ctx.quadraticCurveTo(cx, cy, cx, cy + r);
    ctx.quadraticCurveTo(cx, cy, cx - r, cy);
    ctx.quadraticCurveTo(cx, cy, cx, cy - r);
    ctx.closePath();
    ctx.lineWidth = Math.max(2, r * 0.25);
    ctx.lineJoin = "round";
    ctx.strokeStyle = "rgba(16,16,16,0.9)";
    ctx.stroke();
    ctx.fillStyle = "#fff";
    ctx.fill();
  }
}
