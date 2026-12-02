import { test } from 'node:test';
import assert from 'node:assert/strict';

function sum(a: number, b: number) {
  return a + b;
}

test('node assert strictEqual', () => {
  assert.strictEqual(sum(1, 2), 3);
});

test('node assert called as a function', () => {
  assert(sum(1, 1) === 2);
});
