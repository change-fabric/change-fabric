import { describe, it, test, expect } from 'vitest';

describe.only('focused suite', () => {
  it('inside', () => {
    expect(1 + 1).toBe(2);
  });
});

it.only('focused test', () => {
  expect(2 + 2).toBe(4);
});

it.skip('skipped test', () => {
  expect(3 + 3).toBe(6);
});

it.todo('todo test');

xit('x skipped', () => {
  expect(4 + 4).toBe(8);
});

fit('f focused', () => {
  expect(5 + 5).toBe(10);
});

test('conditional skip in the body', () => {
  test.skip(process.platform === 'win32', 'no windows');
  expect(6 + 6).toBe(12);
});

it('a plain test is not a marker', () => {
  expect(7 + 7).toBe(14);
});
