/* diff.js: line-by-line comparison of two texts for page history. */
const WikiDiff = (() => {
  // Most changed lines to compare exactly; larger rewrites use whole blocks.
  const MAX_EDITS = 1500;

  function splitLines(text) {
    return text === "" ? [] : text.split(/\r?\n/);
  }
  function toRows(kind, lines) {
    return lines.map((text) => ({ kind, text }));
  }
  /*
   * Find how far each diagonal reaches after every number of edits (Myers'
   * algorithm). Returns null when the texts differ by more than MAX_EDITS.
   */
  function traceEdits(before, after) {
    const reach = new Map([[1, 0]]);
    const steps = [];
    const limit = Math.min(before.length + after.length, MAX_EDITS);
    for (let edits = 0; edits <= limit; edits++) {
      const row = new Int32Array(edits + 1);
      for (let index = 0; index <= edits; index++) {
        const diagonal = 2 * index - edits;
        const down = reach.get(diagonal + 1) ?? -1;
        const right = reach.get(diagonal - 1) ?? -1;
        const isDown =
          diagonal === -edits || (diagonal !== edits && right < down);
        let x = isDown ? down : right + 1;
        while (
          x < before.length &&
          x - diagonal < after.length &&
          before[x] === after[x - diagonal]
        )
          x++;
        reach.set(diagonal, x);
        row[index] = x;
        if (x >= before.length && x - diagonal >= after.length) {
          steps.push(row);
          return steps;
        }
      }
      steps.push(row);
    }
    return null;
  }
  // Follow the trace back from the end to list the lines in order.
  function readTrace(steps, before, after) {
    const rows = [];
    let x = before.length;
    let y = after.length;
    for (let edits = steps.length - 1; edits > 0; edits--) {
      const reach = (diagonal) =>
        steps[edits - 1][(diagonal + edits - 1) / 2] ?? -1;
      const diagonal = x - y;
      const isDown =
        diagonal === -edits ||
        (diagonal !== edits && reach(diagonal - 1) < reach(diagonal + 1));
      const fromX = isDown ? reach(diagonal + 1) : reach(diagonal - 1);
      const fromY = fromX - (isDown ? diagonal + 1 : diagonal - 1);
      while (x > fromX && y > fromY) {
        rows.push({ kind: "same", text: before[--x] });
        y--;
      }
      if (isDown) rows.push({ kind: "added", text: after[--y] });
      else rows.push({ kind: "removed", text: before[--x] });
    }
    while (x > 0) rows.push({ kind: "same", text: before[--x] });
    return rows.reverse();
  }
  function compareMiddle(before, after) {
    const steps = traceEdits(before, after);
    if (steps) return { rows: readTrace(steps, before, after), isExact: true };
    return {
      rows: [...toRows("removed", before), ...toRows("added", after)],
      isExact: false,
    };
  }
  /*
   * Compare two texts, ignoring line-ending style. Returns every line as
   * `{ kind, text }`; `isExact` is false when a large rewrite is shown as one
   * removed and one added block.
   */
  function compare(beforeText, afterText) {
    const before = splitLines(beforeText);
    const after = splitLines(afterText);
    const shorter = Math.min(before.length, after.length);
    let start = 0;
    while (start < shorter && before[start] === after[start]) start++;
    let end = 0;
    while (
      end < shorter - start &&
      before[before.length - 1 - end] === after[after.length - 1 - end]
    )
      end++;
    const { rows, isExact } = compareMiddle(
      before.slice(start, before.length - end),
      after.slice(start, after.length - end),
    );
    const count = (kind) => rows.filter((row) => row.kind === kind).length;
    return {
      rows: [
        ...toRows("same", before.slice(0, start)),
        ...rows,
        ...toRows("same", before.slice(before.length - end)),
      ],
      added: count("added"),
      removed: count("removed"),
      isExact,
    };
  }
  // Replace long unchanged runs with one `{ kind: "skipped", count }` row.
  function collapse(rows, context = 3) {
    const keep = new Uint8Array(rows.length);
    rows.forEach((row, index) => {
      if (row.kind !== "same")
        keep.fill(1, Math.max(0, index - context), index + context + 1);
    });
    const result = [];
    rows.forEach((row, index) => {
      const last = result.at(-1);
      if (keep[index]) result.push(row);
      else if (last?.kind === "skipped") last.count++;
      else result.push({ kind: "skipped", count: 1 });
    });
    return result;
  }
  return { compare, collapse };
})();
