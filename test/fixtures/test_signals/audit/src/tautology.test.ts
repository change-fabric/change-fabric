import { it, expect } from 'vitest';
import assert from 'node:assert';

const user = { id: 1 };
const a = 1;
const b = 2;

function next() {
  return a + 1;
}

it('literal against literal', () => {
  expect(true).toBe(true);
});

it('expression against itself', () => {
  expect(user.id).toBe(user.id);
});

it('assert equal against itself', () => {
  assert.equal(a, a);
});

it('different values are not a tautology', () => {
  expect(a).toBe(b);
});

it('calls on both sides are not a tautology', () => {
  expect(next()).toBe(next());
});
