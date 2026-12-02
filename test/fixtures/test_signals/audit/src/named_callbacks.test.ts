import { test, expect } from 'vitest';
import { outside } from 'some-outside-lib';

const body = () => {};

function assertingBody() {
  expect(1 + 1).toBe(2);
}

test('named empty body', body);
test('named body that asserts', assertingBody);
test('named body from an outside package', outside);
test.skip('named skipped body', body);
