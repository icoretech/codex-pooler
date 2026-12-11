import assert from "node:assert/strict";
import test from "node:test";

import { buildPublicDashboard } from "../dashboards/runtime-triage.mjs";

test("the classic import places every panel inside the 24-column grid without overlap", () => {
  const { panels } = buildPublicDashboard();
  const bottom = Array(24).fill(0);

  for (const { title, type, gridPos } of panels) {
    const { x, y, w, h } = gridPos;
    assert.ok([x, y, w, h].every(Number.isInteger), title);
    assert.ok(x >= 0 && w > 0 && x + w <= bottom.length && h > 0, title);
    if (type === "row") assert.equal(w, bottom.length, title);

    for (let column = x; column < x + w; column++) {
      assert.ok(y >= bottom[column], `${title} overlaps an earlier panel in column ${column}`);
      bottom[column] = y + h;
    }
  }
});
