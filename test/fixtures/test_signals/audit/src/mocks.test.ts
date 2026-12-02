import { it, expect, vi } from 'vitest';

vi.mock('./cart');
vi.mock('axios');

const send = vi.fn();

it('bare call check on a mock', () => {
  send();
  expect(send).toHaveBeenCalled();
});

it('count check on a mock', () => {
  send();
  expect(send).toHaveBeenCalledTimes(1);
});

it('argument check on a mock is not mock only', () => {
  send(1);
  expect(send).toHaveBeenCalledWith(1);
});

it('mixed assertions are not mock only', () => {
  send(2);
  expect(send).toHaveBeenCalled();
  expect(1 + 1).toBe(2);
});
