import { describe, it, expect, assert } from 'vitest';

function add(a: number, b: number) {
  return a + b;
}

describe('cart', () => {
  it('vitest expect matcher', () => {
    expect(add(1, 2)).toBe(3);
  });

  it('vitest chai assert', () => {
    assert.equal(add(2, 2), 4);
  });

  it('awaited expect with resolves', async () => {
    await expect(Promise.resolve(add(1, 1))).resolves.toBe(2);
  });
});
