import { test, expect } from 'vitest';

test('declared but never called helpers do not count', () => {
  function unused() {
    expect(1 + 1).toBe(2);
  }
  const alsoUnused = () => {
    expect(2 + 2).toBe(4);
  };
});

test('a declared helper that is called counts', () => {
  function used() {
    expect(3 + 3).toBe(6);
  }
  used();
});

test('an inline callback runs and counts', () => {
  [1].forEach((n) => {
    expect(n).toBe(1);
  });
});
